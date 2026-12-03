//! The native `mc lsp` server: LSP lifecycle, full-text document sync and
//! libtcc-backed diagnostics. Single-threaded: one message is handled at a
//! time, and buffers changed by a burst of messages are compiled once the
//! burst has been read (see `run`).
//!
//! Navigation (documentSymbol, workspace/symbol, definition, hover),
//! completion (complete.zig), references, highlights and rename (refs.zig),
//! signature help (signature.zig), semantic tokens (semantic.zig), inlay
//! hints (inlay.zig) and folding/selection ranges (folding.zig) run on the
//! symbol index in index.zig. Formatting (formatting.zig) runs mc's
//! formatter on the buffer; code actions (codeaction.zig) are quick fixes for
//! the server's own diagnostics. New features add a capability in `InitializeResult` and a
//! case in `dispatchRequest`.

const std = @import("std");
const jsonrpc = @import("jsonrpc.zig");
const documents = @import("documents.zig");
const diagnostics = @import("diagnostics.zig");
const uri_mod = @import("uri.zig");
const index_mod = @import("index.zig");
const csyntax = @import("cparse").csyntax;
const ctoken = @import("cparse").ctoken;
const complete = @import("complete.zig");
const refs = @import("refs.zig");
const signature = @import("signature.zig");
const semantic = @import("semantic.zig");
const inlay = @import("inlay.zig");
const folding = @import("folding.zig");
const inactive = @import("inactive.zig");
const formatting = @import("formatting.zig");
const codeaction = @import("codeaction.zig");
const fmt_pkg = @import("fmt");
const lint_pkg = @import("lint");

const Value = std.json.Value;

pub const State = enum { uninitialized, running, shutting_down };

pub const Server = struct {
    gpa: std.mem.Allocator,
    out: *std.Io.Writer,
    compile_options: diagnostics.CompileOptions,
    docs: documents.Store,
    index: index_mod.Index,
    /// URIs whose diagnostics are stale (opened/changed since last publish).
    dirty: std.StringArrayHashMapUnmanaged(void) = .empty,
    state: State = .uninitialized,
    /// The client renders snippet completions (from `initialize`).
    snippets: bool = false,
    /// The client accepts `documentChanges` in a WorkspaceEdit.
    document_changes: bool = false,
    /// The client folds whole lines only (`foldingRange.lineFoldingOnly`).
    line_folding_only: bool = false,
    /// The last semanticTokens/full result per URI, for full/delta.
    semantic_results: std.StringHashMapUnmanaged(SemanticResult) = .empty,
    /// Inactive preprocessor regions per open URI, from its last check.
    inactive_regions: std.StringHashMapUnmanaged(InactiveEntry) = .empty,
    /// The client handles `workspace/semanticTokens/refresh` and
    /// `workspace/inlayHint/refresh` (sent when inactive regions change).
    semantic_refresh: bool = false,
    inlay_refresh: bool = false,
    next_request_id: u64 = 0,
    next_result_id: u64 = 0,
    /// Set by the `exit` notification: 0 after `shutdown`, 1 otherwise.
    exit_code: ?u8 = null,
    /// The formatter behind textDocument/formatting, found at startup (see
    /// lsp.zig); null leaves the formatting capabilities unadvertised.
    formatter: ?formatting.Tool = null,
    /// Publish `mc lint`'s native findings (source "mc lint") with the
    /// compiler's diagnostics. Off with `MC_LINT_ENGINE=clang-tidy`.
    lint: bool = true,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, compile_options: diagnostics.CompileOptions, index_cfg: index_mod.Config) Server {
        return .{
            .gpa = gpa,
            .out = out,
            .compile_options = co: {
                var co = compile_options;
                co.io = co.io orelse io;
                break :co co;
            },
            .docs = .init(gpa),
            .index = .init(gpa, io, index_cfg),
        };
    }

    pub fn deinit(self: *Server) void {
        for (self.dirty.keys()) |k| self.gpa.free(k);
        self.dirty.deinit(self.gpa);
        var it = self.semantic_results.iterator();
        while (it.next()) |kv| {
            self.gpa.free(kv.key_ptr.*);
            self.gpa.free(kv.value_ptr.data);
        }
        self.semantic_results.deinit(self.gpa);
        var ii = self.inactive_regions.iterator();
        while (ii.next()) |kv| {
            self.gpa.free(kv.key_ptr.*);
            kv.value_ptr.deinit(self.gpa);
        }
        self.inactive_regions.deinit(self.gpa);
        self.docs.deinit();
        self.index.deinit();
    }

    /// Serve until `exit` or end of input; returns the process exit code.
    pub fn run(self: *Server, reader: *std.Io.Reader) !u8 {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        while (true) {
            _ = arena_state.reset(.retain_capacity);
            const arena = arena_state.allocator();
            const body = jsonrpc.readMessage(reader, arena) catch |err| {
                // A framing error desynchronizes the stream; there is no way
                // to find the next message boundary, so stop.
                std.debug.print("mc lsp: unreadable message: {s}\n", .{@errorName(err)});
                return 1;
            } orelse {
                // Client went away without `exit`.
                return if (self.state == .shutting_down) 0 else 1;
            };
            try self.handleMessage(arena, body);
            if (self.exit_code) |code| return code;
            // Poor man's debounce: while more input is already buffered (a
            // burst of didChange from fast typing), keep reading and only
            // compile the final text of each changed buffer.
            if (reader.bufferedLen() == 0) try self.publishPending(arena);
        }
    }

    /// Handle one decoded message body.
    pub fn handleMessage(self: *Server, arena: std.mem.Allocator, body: []const u8) !void {
        const root = std.json.parseFromSliceLeaky(Value, arena, body, .{}) catch {
            return jsonrpc.writeError(self.out, arena, .null, .parse_error, "invalid JSON");
        };
        if (root != .object) {
            return jsonrpc.writeError(self.out, arena, .null, .invalid_request, "message is not an object");
        }
        const msg = root.object;
        const id = msg.get("id");
        const method = if (msg.get("method")) |m| switch (m) {
            .string => |s| s,
            else => return jsonrpc.writeError(self.out, arena, id orelse .null, .invalid_request, "method is not a string"),
        } else {
            // A response to a server->client request; we send none yet.
            return;
        };
        const params = msg.get("params") orelse .null;

        if (std.mem.eql(u8, method, "exit")) {
            self.exit_code = if (self.state == .shutting_down) 0 else 1;
            return;
        }

        if (id) |request_id| {
            switch (self.state) {
                .uninitialized => if (!std.mem.eql(u8, method, "initialize")) {
                    return jsonrpc.writeError(self.out, arena, request_id, .server_not_initialized, "server not initialized");
                },
                .shutting_down => return jsonrpc.writeError(self.out, arena, request_id, .invalid_request, "server is shutting down"),
                .running => {},
            }
            return self.dispatchRequest(arena, request_id, method, params);
        }
        // Notifications before initialize / after shutdown are dropped.
        if (self.state != .running) return;
        return self.dispatchNotification(arena, method, params);
    }

    fn dispatchRequest(self: *Server, arena: std.mem.Allocator, id: Value, method: []const u8, params: Value) !void {
        if (std.mem.eql(u8, method, "initialize")) {
            if (self.state != .uninitialized) {
                return jsonrpc.writeError(self.out, arena, id, .invalid_request, "initialize sent twice");
            }
            self.state = .running;
            const item_caps = field(field(field(field(params, "capabilities"), "textDocument"), "completion"), "completionItem");
            self.snippets = boolField(item_caps, "snippetSupport") orelse false;
            self.document_changes = boolField(field(field(field(params, "capabilities"), "workspace"), "workspaceEdit"), "documentChanges") orelse false;
            self.line_folding_only = boolField(field(field(field(params, "capabilities"), "textDocument"), "foldingRange"), "lineFoldingOnly") orelse false;
            const ws = field(field(params, "capabilities"), "workspace");
            self.semantic_refresh = boolField(field(ws, "semanticTokens"), "refreshSupport") orelse false;
            self.inlay_refresh = boolField(field(ws, "inlayHint"), "refreshSupport") orelse false;
            return jsonrpc.writeResultWith(self.out, arena, id, initializeResult(self.formatter != null), .{ .emit_null_optional_fields = false });
        }
        if (std.mem.eql(u8, method, "shutdown")) {
            self.state = .shutting_down;
            return jsonrpc.writeResult(self.out, arena, id, null);
        }
        const navigation = [_]struct { []const u8, *const fn (*Server, std.mem.Allocator, Value, Value) anyerror!void }{
            .{ "textDocument/documentSymbol", documentSymbol },
            .{ "workspace/symbol", workspaceSymbol },
            .{ "textDocument/definition", definition },
            .{ "textDocument/hover", hover },
            .{ "textDocument/completion", completion },
            .{ "textDocument/references", references },
            .{ "textDocument/documentHighlight", documentHighlight },
            .{ "textDocument/prepareRename", prepareRename },
            .{ "textDocument/rename", rename },
            .{ "textDocument/signatureHelp", signatureHelp },
            .{ "textDocument/semanticTokens/full", semanticTokensFull },
            .{ "textDocument/semanticTokens/full/delta", semanticTokensDelta },
            .{ "textDocument/semanticTokens/range", semanticTokensRange },
            .{ "textDocument/inlayHint", inlayHint },
            .{ "textDocument/foldingRange", foldingRange },
            .{ "textDocument/selectionRange", selectionRange },
            .{ "textDocument/formatting", documentFormatting },
            .{ "textDocument/rangeFormatting", rangeFormatting },
            .{ "textDocument/codeAction", codeAction },
        };
        for (navigation) |entry| {
            if (std.mem.eql(u8, method, entry[0])) {
                self.index.beginRequest();
                return entry[1](self, arena, id, params);
            }
        }
        const message = try std.fmt.allocPrint(arena, "method not implemented: {s}", .{method});
        return jsonrpc.writeError(self.out, arena, id, .method_not_found, message);
    }

    fn dispatchNotification(self: *Server, arena: std.mem.Allocator, method: []const u8, params: Value) !void {
        if (std.mem.eql(u8, method, "textDocument/didOpen")) {
            // A new file may not be in the project file list yet.
            self.index.invalidateFileList();
            return self.didOpen(params);
        }
        if (std.mem.eql(u8, method, "textDocument/didChange")) return self.didChange(params);
        if (std.mem.eql(u8, method, "textDocument/didClose")) return self.didClose(arena, params);
        // `initialized`, `$/cancelRequest`, `$/setTrace`, and anything else
        // we don't implement: notifications get no reply.
    }

    fn didOpen(self: *Server, params: Value) !void {
        const td = field(params, "textDocument");
        const uri = stringField(td, "uri") orelse return;
        const text = stringField(td, "text") orelse return;
        const version = intField(td, "version") orelse 0;
        const path = self.uriPath(self.gpa, uri);
        defer if (path) |p| self.gpa.free(p);
        _ = try self.docs.open(uri, path, version, text);
        self.forgetProbes(uri);
        try self.markDirty(uri);
    }

    fn didChange(self: *Server, params: Value) !void {
        const td = field(params, "textDocument");
        const uri = stringField(td, "uri") orelse return;
        const version = intField(td, "version") orelse 0;
        const changes = field(params, "contentChanges");
        if (changes != .array or changes.array.items.len == 0) return;
        // Full sync: each change carries the whole text; the last one wins.
        const text = stringField(changes.array.items[changes.array.items.len - 1], "text") orelse return;
        if (try self.docs.replace(uri, version, text) != null) {
            self.forgetProbes(uri);
            try self.markDirty(uri);
        }
    }

    fn didClose(self: *Server, arena: std.mem.Allocator, params: Value) !void {
        const uri = stringField(field(params, "textDocument"), "uri") orelse return;
        if (!self.docs.close(uri)) return;
        if (self.dirty.fetchSwapRemove(uri)) |kv| self.gpa.free(kv.key);
        if (self.semantic_results.fetchRemove(uri)) |kv| {
            self.gpa.free(kv.key);
            self.gpa.free(kv.value.data);
        }
        if (self.inactive_regions.fetchRemove(uri)) |kv| {
            self.gpa.free(kv.key);
            var entry = kv.value;
            entry.deinit(self.gpa);
        }
        // Clear the problems panel for the closed file.
        try self.publish(arena, uri, null, &.{});
    }

    // ── navigation ──────────────────────────────────────────────────────────

    /// The parsed text of `uri`: its open buffer, else the file on disk.
    fn viewFor(self: *Server, arena: std.mem.Allocator, uri: []const u8) !?index_mod.View {
        if (self.docs.get(uri)) |doc| return try self.index.document(arena, doc);
        const path = self.uriPath(arena, uri) orelse return null;
        return self.index.file(arena, &self.docs, path);
    }

    /// The file path for a `file:` URI, resolved to its real on-disk spelling
    /// (8.3 short names, symlinks) when it exists, so a buffer opened under one
    /// spelling and the same file found by the project walk under another are
    /// one file to the index.
    fn uriPath(self: *Server, allocator: std.mem.Allocator, uri: []const u8) ?[]u8 {
        const path = uri_mod.toPath(allocator, uri) catch return null;
        const real = uri_mod.canonicalPath(self.index.io, allocator, path) catch return path;
        allocator.free(path);
        return real;
    }

    const At = struct { view: index_mod.View, offset: u32 };

    /// The document and byte offset named by TextDocumentPositionParams.
    fn positionParams(self: *Server, arena: std.mem.Allocator, params: Value) !?At {
        const uri = stringField(field(params, "textDocument"), "uri") orelse return null;
        const pos = field(params, "position");
        const line = intField(pos, "line") orelse return null;
        const character = intField(pos, "character") orelse return null;
        if (line < 0 or character < 0) return null;
        const view = try self.viewFor(arena, uri) orelse return null;
        const off = view.file.offset(.{
            .line = @intCast(@min(line, std.math.maxInt(u32))),
            .character = @intCast(@min(character, std.math.maxInt(u32))),
        });
        return .{ .view = view, .offset = off };
    }

    fn documentSymbol(self: *Server, arena: std.mem.Allocator, id: Value, params: Value) !void {
        const uri = stringField(field(params, "textDocument"), "uri") orelse
            return jsonrpc.writeError(self.out, arena, id, .invalid_params, "missing textDocument.uri");
        const view = try self.viewFor(arena, uri) orelse return jsonrpc.writeResult(self.out, arena, id, null);
        return jsonrpc.writeResult(self.out, arena, id, try documentSymbols(arena, view.file));
    }

    fn workspaceSymbol(self: *Server, arena: std.mem.Allocator, id: Value, params: Value) !void {
        const query = stringField(params, "query") orelse "";
        const matches = try self.index.search(arena, &self.docs, query, max_workspace_symbols);
        const out = try arena.alloc(SymbolInformation, matches.len);
        for (matches, out) |m, *o| {
            o.* = .{
                .name = m.symbol.name,
                .kind = symbolKind(m.symbol),
                .location = .{ .uri = m.view.uri, .range = rangeOf(m.view.file, m.symbol.name_start, m.symbol.name_end) },
                .containerName = if (m.symbol.parent) |p| m.view.file.symbols[p].name else null,
            };
        }
        return jsonrpc.writeResultWith(self.out, arena, id, out, .{ .emit_null_optional_fields = false });
    }

    fn definition(self: *Server, arena: std.mem.Allocator, id: Value, params: Value) !void {
        const at = try self.positionParams(arena, params) orelse return jsonrpc.writeResult(self.out, arena, id, null);
        // On an `#include` line: go to the header.
        if (at.view.file.includeAt(at.offset)) |inc| {
            const path = try self.index.resolveInclude(arena, at.view.path, inc) orelse
                return jsonrpc.writeResult(self.out, arena, id, null);
            const zero: Position = .{ .line = 0, .character = 0 };
            const loc: Location = .{ .uri = try uri_mod.fromPath(arena, path), .range = .{ .start = zero, .end = zero } };
            return jsonrpc.writeResult(self.out, arena, id, [_]Location{loc});
        }
        const found = try self.index.lookup(arena, &self.docs, at.view, at.offset) orelse
            return jsonrpc.writeResult(self.out, arena, id, null);
        const out = try arena.alloc(Location, found.targets.len);
        for (found.targets, out) |t, *o| o.* = .{ .uri = t.view.uri, .range = rangeOf(t.view.file, t.name_start, t.name_end) };
        return jsonrpc.writeResult(self.out, arena, id, out);
    }

    fn hover(self: *Server, arena: std.mem.Allocator, id: Value, params: Value) !void {
        const at = try self.positionParams(arena, params) orelse return jsonrpc.writeResult(self.out, arena, id, null);
        const found = try self.index.lookup(arena, &self.docs, at.view, at.offset) orelse
            return jsonrpc.writeResult(self.out, arena, id, null);
        const t = found.targets[0];
        var md: std.ArrayList(u8) = .empty;
        try md.appendSlice(arena, "```c\n");
        if (t.local) |local| {
            try md.appendSlice(arena, local.signature);
        } else {
            const sym = t.symbol.?;
            if (sym.parent) |p| try md.print(arena, "// in {s}\n", .{t.view.file.symbols[p].signature});
            try md.appendSlice(arena, csyntax.File.hoverText(sym));
        }
        try md.appendSlice(arena, "\n```");
        if (try hoverDoc(arena, t, found.all)) |doc| {
            try md.appendSlice(arena, "\n\n");
            try md.appendSlice(arena, doc);
        }
        return jsonrpc.writeResult(self.out, arena, id, .{
            .contents = .{ .kind = "markdown", .value = md.items },
            .range = rangeOf(at.view.file, found.ident.start, found.ident.end),
        });
    }

    fn completion(self: *Server, arena: std.mem.Allocator, id: Value, params: Value) !void {
        const at = try self.positionParams(arena, params) orelse return jsonrpc.writeResult(self.out, arena, id, null);
        const ctx = field(params, "context");
        // CompletionTriggerKind.TriggerCharacter = 2.
        const trigger: ?u8 = if (intField(ctx, "triggerKind") == 2) blk: {
            const ch = stringField(ctx, "triggerCharacter") orelse break :blk null;
            break :blk if (ch.len == 1) ch[0] else null;
        } else null;
        const list = try complete.complete(arena, &self.index, &self.docs, at.view, at.offset, .{ .snippets = self.snippets, .trigger = trigger });
        return jsonrpc.writeResultWith(self.out, arena, id, list, .{ .emit_null_optional_fields = false });
    }

    fn references(self: *Server, arena: std.mem.Allocator, id: Value, params: Value) !void {
        const at = try self.positionParams(arena, params) orelse return jsonrpc.writeResult(self.out, arena, id, null);
        const e = try refs.resolve(arena, &self.index, &self.docs, at.view, at.offset) orelse
            return jsonrpc.writeResult(self.out, arena, id, null);
        const with_decl = boolField(field(params, "context"), "includeDeclaration") orelse true;
        var out: std.ArrayList(Location) = .empty;
        for (try refs.references(arena, &self.index, &self.docs, at.view, e, false)) |r| {
            if (r.declaration and !with_decl) continue;
            try out.append(arena, .{ .uri = r.view.uri, .range = rangeOf(r.view.file, r.start, r.end) });
        }
        return jsonrpc.writeResult(self.out, arena, id, out.items);
    }

    fn documentHighlight(self: *Server, arena: std.mem.Allocator, id: Value, params: Value) !void {
        const at = try self.positionParams(arena, params) orelse return jsonrpc.writeResult(self.out, arena, id, null);
        const e = try refs.resolve(arena, &self.index, &self.docs, at.view, at.offset) orelse
            return jsonrpc.writeResult(self.out, arena, id, null);
        const found = try refs.references(arena, &self.index, &self.docs, at.view, e, true);
        const out = try arena.alloc(DocumentHighlight, found.len);
        for (found, out) |r, *o| o.* = .{ .range = rangeOf(r.view.file, r.start, r.end) };
        return jsonrpc.writeResult(self.out, arena, id, out);
    }

    const RenameTarget = union(enum) { ok: refs.Entity, refused: []const u8, none };

    /// The entity a rename at `at` would change, or why it can't be renamed.
    fn renameTarget(self: *Server, arena: std.mem.Allocator, at: At) !RenameTarget {
        const f = at.view.file;
        const ident = f.identifierAt(at.offset) orelse return .none;
        const name = ident.text(f.text);
        if (refs.isReserved(name)) return .{ .refused = try std.fmt.allocPrint(arena, "cannot rename the keyword '{s}'", .{name}) };
        const e = try refs.resolve(arena, &self.index, &self.docs, at.view, at.offset) orelse
            return .{ .refused = try std.fmt.allocPrint(arena, "cannot rename '{s}': no declaration found", .{name}) };
        if (try refs.checkRenamable(arena, &self.index, e)) |msg| return .{ .refused = msg };
        return .{ .ok = e };
    }

    fn prepareRename(self: *Server, arena: std.mem.Allocator, id: Value, params: Value) !void {
        const at = try self.positionParams(arena, params) orelse return jsonrpc.writeResult(self.out, arena, id, null);
        const e = switch (try self.renameTarget(arena, at)) {
            .ok => |e| e,
            .refused => |msg| return jsonrpc.writeError(self.out, arena, id, .request_failed, msg),
            .none => return jsonrpc.writeResult(self.out, arena, id, null),
        };
        return jsonrpc.writeResult(self.out, arena, id, .{
            .range = rangeOf(at.view.file, e.ident.start, e.ident.end),
            .placeholder = e.name,
        });
    }

    fn rename(self: *Server, arena: std.mem.Allocator, id: Value, params: Value) !void {
        const new = stringField(params, "newName") orelse
            return jsonrpc.writeError(self.out, arena, id, .invalid_params, "missing newName");
        const at = try self.positionParams(arena, params) orelse return jsonrpc.writeResult(self.out, arena, id, null);
        const e = switch (try self.renameTarget(arena, at)) {
            .ok => |e| e,
            .refused => |msg| return jsonrpc.writeError(self.out, arena, id, .request_failed, msg),
            .none => return jsonrpc.writeError(self.out, arena, id, .request_failed, "no symbol to rename at the cursor"),
        };
        if (try refs.checkNewName(arena, new)) |msg| return jsonrpc.writeError(self.out, arena, id, .request_failed, msg);
        const found = try refs.references(arena, &self.index, &self.docs, at.view, e, false);
        if (try refs.checkCollision(arena, &self.index, &self.docs, at.view, e, found, new)) |msg| {
            return jsonrpc.writeError(self.out, arena, id, .request_failed, msg);
        }
        // Edits grouped per document, in the order found, each offset once.
        var by_uri: std.StringArrayHashMapUnmanaged(std.ArrayList(TextEdit)) = .empty;
        var seen: std.AutoHashMapUnmanaged(struct { usize, u32 }, void) = .empty;
        for (found) |r| {
            const gop = try by_uri.getOrPut(arena, r.view.uri);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            if ((try seen.getOrPut(arena, .{ gop.index, r.start })).found_existing) continue;
            try gop.value_ptr.append(arena, .{ .range = rangeOf(r.view.file, r.start, r.end), .newText = new });
        }
        if (self.document_changes) {
            const out = try arena.alloc(TextDocumentEdit, by_uri.count());
            for (by_uri.keys(), by_uri.values(), out) |uri, edits, *o| {
                // Open buffers carry their version so the client can
                // refuse the edit if the buffer moved on.
                const version: ?i64 = if (self.docs.get(uri)) |doc| doc.version else null;
                o.* = .{ .textDocument = .{ .uri = uri, .version = version }, .edits = edits.items };
            }
            return jsonrpc.writeResult(self.out, arena, id, .{ .documentChanges = out });
        }
        var changes: std.json.ArrayHashMap([]const TextEdit) = .{};
        for (by_uri.keys(), by_uri.values()) |uri, edits| try changes.map.put(arena, uri, edits.items);
        return jsonrpc.writeResult(self.out, arena, id, .{ .changes = changes });
    }

    fn signatureHelp(self: *Server, arena: std.mem.Allocator, id: Value, params: Value) !void {
        const at = try self.positionParams(arena, params) orelse return jsonrpc.writeResult(self.out, arena, id, null);
        const f = at.view.file;
        const call = signature.callAt(f, at.offset) orelse return jsonrpc.writeResult(self.out, arena, id, null);
        const callee = f.tokens[call.callee];
        const name = callee.text(f.text);
        const found = try self.index.lookup(arena, &self.docs, at.view, callee.start) orelse
            return jsonrpc.writeResult(self.out, arena, id, null);
        for ([_][]const index_mod.Target{ found.targets, found.all }) |list| {
            for (list) |t| {
                const sig = (if (t.local) |local|
                    try signature.parse(arena, local.signature, name, false)
                else if (t.symbol.?.kind == .macro)
                    try signature.parse(arena, t.view.file.text[t.symbol.?.start..t.symbol.?.end], name, true)
                else
                    try signature.parse(arena, t.symbol.?.signature, name, false)) orelse continue;
                const param_info = try arena.alloc(ParameterInformation, sig.params.len);
                for (sig.params, param_info) |p, *o| o.* = .{ .label = .{
                    signature.utf16Len(sig.label[0..p[0]]),
                    signature.utf16Len(sig.label[0..p[1]]),
                } };
                const doc = try hoverDoc(arena, t, found.all);
                const active = sig.activeParam(call.active);
                const info = [_]SignatureInformation{.{
                    .label = sig.label,
                    .documentation = if (doc) |d| .{ .kind = "markdown", .value = d } else null,
                    .parameters = param_info,
                    .activeParameter = active,
                }};
                return jsonrpc.writeResultWith(self.out, arena, id, .{
                    .signatures = &info,
                    .activeSignature = @as(u32, 0),
                    .activeParameter = active,
                }, .{ .emit_null_optional_fields = false });
            }
        }
        return jsonrpc.writeResult(self.out, arena, id, null);
    }

    /// The view and byte range named by `textDocument` and an optional
    /// `range` (the whole document without one).
    fn rangeParams(self: *Server, arena: std.mem.Allocator, params: Value) !?struct { view: index_mod.View, start: u32, end: u32 } {
        const uri = stringField(field(params, "textDocument"), "uri") orelse return null;
        const view = try self.viewFor(arena, uri) orelse return null;
        const f = view.file;
        const range = field(params, "range");
        if (range == .null) return .{ .view = view, .start = 0, .end = @intCast(f.text.len) };
        const s = positionOf(field(range, "start")) orelse return null;
        const e = positionOf(field(range, "end")) orelse return null;
        return .{ .view = view, .start = f.offset(s), .end = f.offset(e) };
    }

    /// Encoded semantic tokens for the identifiers starting in `[start, end)`,
    /// leaving out inactive preprocessor regions.
    fn semanticData(self: *Server, arena: std.mem.Allocator, view: index_mod.View, start: u32, end: u32) ![]u32 {
        const names = try semantic.Names.build(arena, &self.index, &self.docs, view);
        const all = try semantic.classify(arena, &names, view.file, start, end);
        const regions = self.inactiveFor(view);
        var kept: std.ArrayList(semantic.Classified) = try .initCapacity(arena, all.len);
        for (all) |c| {
            if (!inactive.contains(regions, view.file.lines.lineOf(c.start))) kept.appendAssumeCapacity(c);
        }
        return semantic.encode(arena, view.file, kept.items);
    }

    /// The inactive regions of the open document in `view`, from its last
    /// check. Between an edit and the check that follows, the previous
    /// version's regions are used while the line count is unchanged (typing
    /// within lines), so inactive code doesn't flash colored; otherwise none
    /// are, and the check sends a refresh (see `storeInactive`).
    fn inactiveFor(self: *Server, view: index_mod.View) []const inactive.Region {
        const doc = self.docs.get(view.uri) orelse return &.{};
        const entry = self.inactive_regions.getPtr(view.uri) orelse return &.{};
        if (entry.version == doc.version or entry.line_count == view.file.lines.starts.len) return entry.regions;
        entry.served_without = true;
        return &.{};
    }

    /// Keep `data` as the latest full result for `uri`; returns its id.
    fn rememberTokens(self: *Server, arena: std.mem.Allocator, uri: []const u8, data: []const u32) ![]const u8 {
        self.next_result_id += 1;
        const owned = try self.gpa.dupe(u32, data);
        errdefer self.gpa.free(owned);
        const gop = try self.semantic_results.getOrPut(self.gpa, uri);
        if (gop.found_existing) {
            self.gpa.free(gop.value_ptr.data);
        } else {
            gop.key_ptr.* = self.gpa.dupe(u8, uri) catch |err| {
                self.semantic_results.removeByPtr(gop.key_ptr);
                return err;
            };
        }
        gop.value_ptr.* = .{ .id = self.next_result_id, .data = owned };
        return std.fmt.allocPrint(arena, "{d}", .{self.next_result_id});
    }

    fn semanticTokensFull(self: *Server, arena: std.mem.Allocator, id: Value, params: Value) !void {
        const r = try self.rangeParams(arena, params) orelse return jsonrpc.writeResult(self.out, arena, id, null);
        const data = try self.semanticData(arena, r.view, r.start, r.end);
        const result_id = try self.rememberTokens(arena, stringField(field(params, "textDocument"), "uri").?, data);
        return jsonrpc.writeResult(self.out, arena, id, .{ .resultId = result_id, .data = data });
    }

    fn semanticTokensDelta(self: *Server, arena: std.mem.Allocator, id: Value, params: Value) !void {
        const r = try self.rangeParams(arena, params) orelse return jsonrpc.writeResult(self.out, arena, id, null);
        const uri = stringField(field(params, "textDocument"), "uri").?;
        const data = try self.semanticData(arena, r.view, r.start, r.end);
        // The previous result, if it is the one the client holds.
        const previous: ?[]const u32 = blk: {
            const prev_id = stringField(params, "previousResultId") orelse break :blk null;
            const last = self.semantic_results.get(uri) orelse break :blk null;
            const want = std.fmt.parseInt(u64, prev_id, 10) catch break :blk null;
            if (want != last.id) break :blk null;
            break :blk try arena.dupe(u32, last.data);
        };
        const result_id = try self.rememberTokens(arena, uri, data);
        const old = previous orelse return jsonrpc.writeResult(self.out, arena, id, .{ .resultId = result_id, .data = data });
        const edits: []const semantic.Edit = if (semantic.diff(old, data)) |e| try arena.dupe(semantic.Edit, &.{e}) else &.{};
        return jsonrpc.writeResult(self.out, arena, id, .{ .resultId = result_id, .edits = edits });
    }

    fn semanticTokensRange(self: *Server, arena: std.mem.Allocator, id: Value, params: Value) !void {
        const r = try self.rangeParams(arena, params) orelse return jsonrpc.writeResult(self.out, arena, id, null);
        return jsonrpc.writeResult(self.out, arena, id, .{ .data = try self.semanticData(arena, r.view, r.start, r.end) });
    }

    fn inlayHint(self: *Server, arena: std.mem.Allocator, id: Value, params: Value) !void {
        const r = try self.rangeParams(arena, params) orelse return jsonrpc.writeResult(self.out, arena, id, null);
        const names = try semantic.Names.build(arena, &self.index, &self.docs, r.view);
        const found = try inlay.hints(arena, &names, r.view.file, r.start, r.end);
        const regions = self.inactiveFor(r.view);
        var out: std.ArrayList(InlayHint) = try .initCapacity(arena, found.len);
        for (found) |h| {
            const p = r.view.file.position(h.offset);
            if (inactive.contains(regions, p.line)) continue;
            out.appendAssumeCapacity(.{ .position = .{ .line = p.line, .character = p.character }, .label = h.label });
        }
        return jsonrpc.writeResult(self.out, arena, id, out.items);
    }

    fn foldingRange(self: *Server, arena: std.mem.Allocator, id: Value, params: Value) !void {
        const uri = stringField(field(params, "textDocument"), "uri") orelse return jsonrpc.writeResult(self.out, arena, id, null);
        const view = try self.viewFor(arena, uri) orelse return jsonrpc.writeResult(self.out, arena, id, null);
        const f = view.file;
        const folds = try folding.foldingRanges(arena, f, self.line_folding_only);
        const out = try arena.alloc(FoldingRange, folds.len);
        for (folds, out) |r, *o| {
            o.* = .{ .startLine = r.start_line, .endLine = r.end_line, .kind = if (r.kind) |k| @tagName(k) else null };
            if (!self.line_folding_only) {
                if (r.start) |s| o.startCharacter = f.position(s).character;
                if (r.end) |e| o.endCharacter = f.position(e).character;
            }
        }
        return jsonrpc.writeResultWith(self.out, arena, id, out, .{ .emit_null_optional_fields = false });
    }

    fn selectionRange(self: *Server, arena: std.mem.Allocator, id: Value, params: Value) !void {
        const uri = stringField(field(params, "textDocument"), "uri") orelse return jsonrpc.writeResult(self.out, arena, id, null);
        const view = try self.viewFor(arena, uri) orelse return jsonrpc.writeResult(self.out, arena, id, null);
        const positions = field(params, "positions");
        if (positions != .array) return jsonrpc.writeError(self.out, arena, id, .invalid_params, "missing positions");
        const out = try arena.alloc(SelectionRange, positions.array.items.len);
        for (positions.array.items, out) |pos, *o| {
            const p = positionOf(pos) orelse return jsonrpc.writeError(self.out, arena, id, .invalid_params, "bad position");
            const chain = try folding.selectionChain(arena, view.file, view.file.offset(p));
            // Outermost first, so each range can point at its parent.
            var parent: ?*const SelectionRange = null;
            var n = chain.len;
            while (n > 1) {
                n -= 1;
                const node = try arena.create(SelectionRange);
                node.* = .{ .range = rangeOf(view.file, chain[n][0], chain[n][1]), .parent = parent };
                parent = node;
            }
            o.* = .{ .range = rangeOf(view.file, chain[0][0], chain[0][1]), .parent = parent };
        }
        return jsonrpc.writeResultWith(self.out, arena, id, out, .{ .emit_null_optional_fields = false });
    }

    // ── formatting and code actions ────────────────────────────────────────

    fn documentFormatting(self: *Server, arena: std.mem.Allocator, id: Value, params: Value) !void {
        return self.format(arena, id, params, false);
    }

    fn rangeFormatting(self: *Server, arena: std.mem.Allocator, id: Value, params: Value) !void {
        return self.format(arena, id, params, true);
    }

    /// Format the open buffer (not the file on disk) with the project's
    /// `mc fmt` style and answer with line-based edits. `formattingOptions`
    /// (tab size, spaces) are ignored: the project's style decides.
    fn format(self: *Server, arena: std.mem.Allocator, id: Value, params: Value, ranged: bool) !void {
        const tool = self.formatter orelse
            return jsonrpc.writeError(self.out, arena, id, .request_failed, no_formatter_message);
        const uri = stringField(field(params, "textDocument"), "uri") orelse
            return jsonrpc.writeError(self.out, arena, id, .invalid_params, "missing textDocument.uri");
        const doc = self.docs.get(uri) orelse return jsonrpc.writeResult(self.out, arena, id, null);
        var lines: ?[2]u32 = null;
        if (ranged) {
            const range = field(params, "range");
            const s = positionOf(field(range, "start")) orelse
                return jsonrpc.writeError(self.out, arena, id, .invalid_params, "missing range");
            const e = positionOf(field(range, "end")) orelse
                return jsonrpc.writeError(self.out, arena, id, .invalid_params, "missing range");
            lines = formatting.rangeLines(s, e);
        }
        const root = self.index.cfg.project_root;
        const io = self.index.io;
        const style = if (tool == .clang_format) try fmt_pkg.resolveStyle(io, root, arena) else "";
        const path = doc.path orelse try std.fs.path.join(arena, &.{ root, "untitled.c" });
        const outcome = try formatting.format(tool, arena, io, .{
            .text = doc.text,
            .path = path,
            .style = style,
            .project_root = root,
            .lines = lines,
            .cwd = if (fmt_pkg.fileExists(io, root)) root else null,
        });
        switch (outcome) {
            .failed => |msg| return jsonrpc.writeError(self.out, arena, id, .request_failed, msg),
            .formatted => |text| {
                const edits = try formatting.lineEdits(arena, doc.text, text);
                return jsonrpc.writeResult(self.out, arena, id, try formatting.toTextEdits(arena, doc.text, edits));
            },
        }
    }

    /// Quick fixes for the `mc` and `mc lint` diagnostics in
    /// `context.diagnostics`, and "fix all" (`source.fixAll.mc-lint`) for
    /// the `mc lint` findings of the document.
    fn codeAction(self: *Server, arena: std.mem.Allocator, id: Value, params: Value) !void {
        const uri = stringField(field(params, "textDocument"), "uri") orelse
            return jsonrpc.writeError(self.out, arena, id, .invalid_params, "missing textDocument.uri");
        const context = field(params, "context");
        var actions: std.ArrayList(CodeAction) = .empty;
        // `only` lists kinds or their parents (`source` covers
        // `source.fixAll.mc-lint`).
        const only = field(context, "only");
        const want_quickfix = only != .array or kindWanted(only, "quickfix");
        const want_fix_all = only != .array or kindWanted(only, fix_all_kind);
        if (!want_quickfix and !want_fix_all) return jsonrpc.writeResult(self.out, arena, id, actions.items);
        const view = try self.viewFor(arena, uri) orelse return jsonrpc.writeResult(self.out, arena, id, actions.items);
        const doc = self.docs.get(uri);
        const version: ?i64 = if (doc) |dc| dc.version else null;
        // The buffer's lint findings with their fixes, computed once.
        var linted: ?lint_pkg.engine.Result = null;
        const diags = field(context, "diagnostics");
        const diag_items: []const Value = if (diags == .array) diags.array.items else &.{};
        var lint_diag_seen = false;
        for (diag_items) |d| {
            const source = stringField(d, "source") orelse "mc";
            const is_lint = std.mem.eql(u8, source, "mc lint");
            if (!is_lint and !std.mem.eql(u8, source, "mc")) continue;
            if (!want_quickfix) continue;
            const message = stringField(d, "message") orelse continue;
            const start = positionOf(field(field(d, "range"), "start")) orelse continue;
            const at = view.file.offset(start);
            const for_diag = try arena.dupe(Value, &.{d});
            if (is_lint) {
                lint_diag_seen = true;
                const check = stringField(d, "code") orelse continue;
                const dc = doc orelse continue;
                if (linted == null) linted = try self.lintDocument(arena, dc);
                const r = linted orelse continue;
                for (r.findings) |f| {
                    if (f.offset != at or !std.mem.eql(u8, f.check, check)) continue;
                    for (f.fixes) |x| try actions.append(arena, .{
                        .title = x.title,
                        .diagnostics = for_diag,
                        .isPreferred = x.preferred,
                        .edit = .{ .uri = uri, .version = version, .document_changes = self.document_changes, .edits = try lintEdits(arena, view.file, x.edits) },
                    });
                }
                continue;
            }
            if (codeaction.undeclaredName(message)) |name| {
                const headers = try codeaction.headersDeclaring(arena, &self.index, &self.docs, view, name, max_include_fixes);
                for (headers) |h| {
                    const line = try std.fmt.allocPrint(arena, "#include \"{s}\"", .{h.spelling});
                    const ins = try codeaction.includeInsertion(arena, view.file, line);
                    try appendAction(arena, &actions, .{
                        .title = try std.fmt.allocPrint(arena, "Add {s}", .{line}),
                        .diagnostics = for_diag,
                        .isPreferred = headers.len == 1,
                        .edit = .{ .uri = uri, .version = version, .document_changes = self.document_changes, .edits = try arena.dupe(TextEdit, &.{
                            .{ .range = rangeOf(view.file, ins.offset, ins.offset), .newText = ins.text },
                        }) },
                    });
                }
            } else if (codeaction.missingSemicolon(message)) |got| {
                const off = codeaction.semicolonOffset(view.file, at, got) orelse continue;
                try appendAction(arena, &actions, .{
                    .title = "Insert missing ';'",
                    .diagnostics = for_diag,
                    .isPreferred = true,
                    .edit = .{ .uri = uri, .version = version, .document_changes = self.document_changes, .edits = try arena.dupe(TextEdit, &.{
                        .{ .range = rangeOf(view.file, off, off), .newText = ";" },
                    }) },
                });
            }
        }
        // "Fix all": asked for by kind (on save, a menu), or offered next
        // to a quick fix for an `mc lint` finding.
        if (want_fix_all and (only == .array or lint_diag_seen)) if (doc) |dc| {
            if (linted == null) linted = try self.lintDocument(arena, dc);
            if (linted) |r| {
                const plan = try lint_pkg.planFixes(arena, r);
                var edits: std.ArrayList(lint_pkg.Edit) = .empty;
                for (r.findings, plan.state) |f, st| if (st == .applied) try edits.appendSlice(arena, lint_pkg.autoFix(f).?.edits);
                if (edits.items.len > 0) try actions.append(arena, .{
                    .title = "Fix all mc lint findings",
                    .kind = fix_all_kind,
                    .diagnostics = &.{},
                    .isPreferred = false,
                    .edit = .{ .uri = uri, .version = version, .document_changes = self.document_changes, .edits = try lintEdits(arena, view.file, edits.items) },
                });
            }
        };
        return jsonrpc.writeResult(self.out, arena, id, actions.items);
    }

    /// The `mc lint` findings of an open document (with their fixes), as
    /// published, reusing its last inactive regions. Null when linting is
    /// off or fails.
    fn lintDocument(self: *Server, arena: std.mem.Allocator, doc: *const documents.Document) !?lint_pkg.engine.Result {
        if (!self.lint) return null;
        const regions: []const inactive.Region = if (self.inactive_regions.get(doc.uri)) |e| e.regions else &.{};
        const ranges = try arena.alloc(lint_pkg.LineRange, regions.len);
        for (regions, ranges) |r, *o| o.* = .{ .first = r.start_line, .last = r.end_line };
        return lint_pkg.lintBuffer(self.index.io, arena, self.index.cfg.project_root, doc.path, doc.text, ranges) catch |err| {
            std.debug.print("mc lsp: cannot lint {s}: {s}\n", .{ doc.uri, @errorName(err) });
            return null;
        };
    }

    fn markDirty(self: *Server, uri: []const u8) !void {
        if (self.dirty.contains(uri)) return;
        const owned = try self.gpa.dupe(u8, uri);
        errdefer self.gpa.free(owned);
        try self.dirty.put(self.gpa, owned, {});
    }

    /// Compile every dirty buffer and publish its diagnostics (an empty list
    /// clears previously published ones once the code is fixed).
    pub fn publishPending(self: *Server, arena: std.mem.Allocator) !void {
        while (self.dirty.pop()) |kv| {
            defer self.gpa.free(kv.key);
            const doc = self.docs.get(kv.key) orelse continue;
            const previous = if (self.inactive_regions.get(doc.uri)) |e| e.probed else null;
            const result = diagnostics.check(arena, self.compile_options, doc.path, doc.text, previous) catch |err| {
                std.debug.print("mc lsp: cannot check {s}: {s}\n", .{ doc.uri, @errorName(err) });
                continue;
            };
            const found = result.diagnostics;
            const linted = if (self.lint) try self.lintFindings(arena, doc, result.inactive) else &.{};
            const out = try arena.alloc(LspDiagnostic, found.len + result.inactive.len + linted.len);
            for (found, out[0..found.len]) |d, *o| {
                const span = try diagnostics.narrow(arena, doc.text, d.line, d.message) orelse diagnostics.lineSpan(doc.text, d.line);
                o.* = .{
                    .range = .{
                        .start = .{ .line = d.line, .character = span.start },
                        .end = .{ .line = d.line, .character = span.end },
                    },
                    .severity = @intFromEnum(d.severity),
                    .message = d.message,
                };
            }
            // Inactive regions as faded hints (DiagnosticTag.Unnecessary),
            // which editors render greyed out.
            for (result.inactive, out[found.len .. found.len + result.inactive.len]) |r, *o| o.* = .{
                .range = .{
                    .start = .{ .line = r.start_line, .character = 0 },
                    .end = .{ .line = r.end_line, .character = diagnostics.lineLength(doc.text, r.end_line) },
                },
                .severity = 4,
                .message = "inactive preprocessor region",
                .tags = &.{1},
            };
            @memcpy(out[found.len + result.inactive.len ..], linted);
            try self.publish(arena, doc.uri, doc.version, out);
            try self.storeInactive(arena, doc.uri, doc.version, @intCast(std.mem.count(u8, doc.text, "\n") + 1), result);
        }
    }

    /// The native `mc lint` findings for `doc`, configured as `mc lint`
    /// configures them for its path (`.clang-tidy`, `[lint]`). Only the
    /// token-level checks run: the compiler's warnings are already
    /// published under source "mc".
    fn lintFindings(self: *Server, arena: std.mem.Allocator, doc: *const documents.Document, regions: []const inactive.Region) ![]LspDiagnostic {
        const ranges = try arena.alloc(lint_pkg.LineRange, regions.len);
        for (regions, ranges) |r, *o| o.* = .{ .first = r.start_line, .last = r.end_line };
        const r = lint_pkg.lintBuffer(self.index.io, arena, self.index.cfg.project_root, doc.path, doc.text, ranges) catch |err| {
            std.debug.print("mc lsp: cannot lint {s}: {s}\n", .{ doc.uri, @errorName(err) });
            return &.{};
        };
        const lines: ctoken.LineMap = .{ .starts = @constCast(r.line_starts) };
        var out: std.ArrayList(LspDiagnostic) = .empty;
        for (r.findings) |f| {
            // The compiler's own findings are the "mc" diagnostics above.
            if (std.mem.eql(u8, f.check, "clang-diagnostic-error")) continue;
            const end = lint_pkg.findingEnd(doc.text, f.offset);
            try out.append(arena, .{
                .range = .{ .start = lspPosition(lines.position(doc.text, f.offset)), .end = lspPosition(lines.position(doc.text, end)) },
                .severity = if (f.severity == .@"error") 1 else 2,
                .source = "mc lint",
                .code = f.check,
                .message = f.message,
            });
        }
        return out.items;
    }

    /// Remember the inactive regions of `uri` at `version` (`line_count`
    /// lines), and ask the client to re-request semantic tokens and inlay
    /// hints when they changed, or when a request was answered without them
    /// (see `inactiveFor`).
    fn storeInactive(self: *Server, arena: std.mem.Allocator, uri: []const u8, version: i64, line_count: u32, result: diagnostics.Result) !void {
        const regions = result.inactive;
        var entry: InactiveEntry = .{ .version = version, .line_count = line_count, .regions = try self.gpa.dupe(inactive.Region, regions) };
        errdefer entry.deinit(self.gpa);
        if (result.probed) |p| entry.probed = .{ .key = p.key, .fired = try self.gpa.dupe(bool, p.fired), .reached = p.reached };
        const gop = try self.inactive_regions.getOrPut(self.gpa, uri);
        var refresh = regions.len > 0;
        if (gop.found_existing) {
            refresh = !inactive.eql(gop.value_ptr.regions, regions) or (gop.value_ptr.served_without and regions.len > 0);
            gop.value_ptr.deinit(self.gpa);
        } else {
            gop.key_ptr.* = self.gpa.dupe(u8, uri) catch |err| {
                self.inactive_regions.removeByPtr(gop.key_ptr);
                return err;
            };
        }
        gop.value_ptr.* = entry;
        if (!refresh) return;
        if (self.semantic_refresh) try self.request(arena, "workspace/semanticTokens/refresh");
        if (self.inlay_refresh) try self.request(arena, "workspace/inlayHint/refresh");
    }

    /// Another document changed: it may be a header the others include, so
    /// their branch probes must run again.
    fn forgetProbes(self: *Server, uri: []const u8) void {
        var it = self.inactive_regions.iterator();
        while (it.next()) |kv| {
            if (std.mem.eql(u8, kv.key_ptr.*, uri)) continue;
            const p = kv.value_ptr.probed orelse continue;
            self.gpa.free(p.fired);
            kv.value_ptr.probed = null;
        }
    }

    /// Send a parameterless server-to-client request. The client's response
    /// is ignored (see `handleMessage`).
    fn request(self: *Server, arena: std.mem.Allocator, method: []const u8) !void {
        self.next_request_id += 1;
        const id = try std.fmt.allocPrint(arena, "mc-{d}", .{self.next_request_id});
        try jsonrpc.writeRequest(self.out, arena, id, method);
    }

    fn publish(self: *Server, arena: std.mem.Allocator, uri: []const u8, version: ?i64, diags: []const LspDiagnostic) !void {
        try jsonrpc.writeNotification(self.out, arena, "textDocument/publishDiagnostics", PublishParams{
            .uri = uri,
            .version = version,
            .diagnostics = diags,
        });
    }
};

const Position = struct { line: u32, character: u32 };
const Range = struct { start: Position, end: Position };
const LspDiagnostic = struct {
    range: Range,
    severity: u8,
    source: []const u8 = "mc",
    /// The check name, for "mc lint" findings; left out when empty.
    code: []const u8 = "",
    message: []const u8,
    /// DiagnosticTag values (1 = Unnecessary); left out when empty.
    tags: []const u8 = &.{},

    pub fn jsonStringify(self: LspDiagnostic, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("range");
        try jw.write(self.range);
        try jw.objectField("severity");
        try jw.write(self.severity);
        if (self.code.len > 0) {
            try jw.objectField("code");
            try jw.write(self.code);
        }
        try jw.objectField("source");
        try jw.write(self.source);
        try jw.objectField("message");
        try jw.write(self.message);
        if (self.tags.len > 0) {
            try jw.objectField("tags");
            try jw.beginArray();
            for (self.tags) |t| try jw.write(t);
            try jw.endArray();
        }
        try jw.endObject();
    }
};
const PublishParams = struct {
    uri: []const u8,
    version: ?i64,
    diagnostics: []const LspDiagnostic,
};

const max_workspace_symbols = 500;

/// Most "Add #include" fixes offered for one undeclared name.
const max_include_fixes = 5;

const no_formatter_message = "formatting needs clang-format (MC_FMT_ENGINE=clang-format), which mc lsp did not find on PATH " ++
    "or in .tools/ when it started (install clang-format, or unset MC_FMT_ENGINE to use mc's own formatter, then restart the server)";

/// The code action kind of "fix all mc lint findings".
const fix_all_kind = "source.fixAll.mc-lint";

/// Is `kind` among the kinds `only` asks for (itself or a parent kind)?
fn kindWanted(only: Value, kind: []const u8) bool {
    for (only.array.items) |k| {
        if (k != .string) continue;
        if (std.mem.eql(u8, k.string, kind)) return true;
        if (std.mem.startsWith(u8, kind, k.string) and kind[k.string.len] == '.') return true;
    }
    return false;
}

/// Fix-it edits (byte ranges of the buffer) as LSP text edits.
fn lintEdits(arena: std.mem.Allocator, file: *const csyntax.File, edits: []const lint_pkg.Edit) ![]const TextEdit {
    const out = try arena.alloc(TextEdit, edits.len);
    for (edits, out) |e, *o| o.* = .{ .range = rangeOf(file, e.start, e.end), .newText = e.text };
    return out;
}

const CodeAction = struct {
    title: []const u8,
    kind: []const u8 = "quickfix",
    diagnostics: []const Value,
    isPreferred: bool,
    edit: WorkspaceEdit,
};

/// Add `a` unless an action with the same title is already there (two
/// diagnostics about one name): then it lists both diagnostics.
fn appendAction(arena: std.mem.Allocator, actions: *std.ArrayList(CodeAction), a: CodeAction) !void {
    for (actions.items) |*have| if (std.mem.eql(u8, have.title, a.title)) {
        have.diagnostics = try std.mem.concat(arena, Value, &.{ have.diagnostics, a.diagnostics });
        return;
    };
    try actions.append(arena, a);
}

/// Edits to one document: `documentChanges` (with the buffer's version)
/// when the client supports it, else `changes`, as rename does.
const WorkspaceEdit = struct {
    uri: []const u8,
    version: ?i64,
    edits: []const TextEdit,
    document_changes: bool,

    pub fn jsonStringify(self: WorkspaceEdit, jw: anytype) !void {
        try jw.beginObject();
        if (self.document_changes) {
            try jw.objectField("documentChanges");
            try jw.write([_]TextDocumentEdit{.{ .textDocument = .{ .uri = self.uri, .version = self.version }, .edits = self.edits }});
        } else {
            try jw.objectField("changes");
            try jw.beginObject();
            try jw.objectField(self.uri);
            try jw.write(self.edits);
            try jw.endObject();
        }
        try jw.endObject();
    }
};

const Location = struct { uri: []const u8, range: Range };

const DocumentHighlight = struct { range: Range };

const TextEdit = struct { range: Range, newText: []const u8 };

const TextDocumentEdit = struct {
    textDocument: struct { uri: []const u8, version: ?i64 },
    edits: []const TextEdit,
};

const ParameterInformation = struct { label: [2]u32 };

const SemanticResult = struct { id: u64, data: []u32 };

const InactiveEntry = struct {
    version: i64,
    line_count: u32,
    regions: []inactive.Region,
    /// A semantic tokens or inlay hint request for a newer version was
    /// answered without regions since these were stored.
    served_without: bool = false,
    /// The branch probe outcome (`fired` owned), reused by the next check
    /// while the document's preprocessor lines stay the same.
    probed: ?diagnostics.Probed = null,

    fn deinit(self: *InactiveEntry, gpa: std.mem.Allocator) void {
        gpa.free(self.regions);
        if (self.probed) |p| gpa.free(p.fired);
    }
};

const InlayHint = struct {
    position: Position,
    label: []const u8,
    /// InlayHintKind.Parameter.
    kind: u8 = 2,
    paddingRight: bool = true,
};

const FoldingRange = struct {
    startLine: u32,
    startCharacter: ?u32 = null,
    endLine: u32,
    endCharacter: ?u32 = null,
    kind: ?[]const u8 = null,
};

const SelectionRange = struct {
    range: Range,
    parent: ?*const SelectionRange = null,
};

const SignatureInformation = struct {
    label: []const u8,
    documentation: ?struct { kind: []const u8, value: []const u8 },
    parameters: []const ParameterInformation,
    activeParameter: u32,
};

const SymbolInformation = struct {
    name: []const u8,
    kind: u8,
    location: Location,
    containerName: ?[]const u8,
};

const DocumentSymbol = struct {
    name: []const u8,
    detail: []const u8,
    kind: u8,
    range: Range,
    selectionRange: Range,
    children: []const DocumentSymbol,
};

fn lspPosition(p: ctoken.Position) Position {
    return .{ .line = p.line, .character = p.character };
}

fn rangeOf(file: *const csyntax.File, start: u32, end: u32) Range {
    const s = file.position(start);
    const e = file.position(end);
    return .{ .start = .{ .line = s.line, .character = s.character }, .end = .{ .line = e.line, .character = e.character } };
}

/// LSP SymbolKind for a recognized declaration.
fn symbolKind(sym: csyntax.Symbol) u8 {
    return switch (sym.kind) {
        .function => 12, // Function
        .variable => 13, // Variable
        .field => 8, // Field
        .@"struct", .@"union" => 23, // Struct
        .@"enum" => 10, // Enum
        .enum_member => 22, // EnumMember
        .typedef => 26, // TypeParameter (what clangd uses for typedefs)
        .macro => 14, // Constant
    };
}

/// The file's symbols as a DocumentSymbol tree: members under their
/// struct/union/enum.
fn documentSymbols(arena: std.mem.Allocator, file: *const csyntax.File) ![]const DocumentSymbol {
    const syms = file.symbols;
    const kids = try arena.alloc(std.ArrayList(u32), syms.len);
    for (kids) |*k| k.* = .empty;
    var roots: std.ArrayList(u32) = .empty;
    for (syms, 0..) |s, i| {
        if (s.parent) |p| try kids[p].append(arena, @intCast(i)) else try roots.append(arena, @intCast(i));
    }
    return buildSymbols(arena, file, kids, roots.items);
}

fn buildSymbols(arena: std.mem.Allocator, file: *const csyntax.File, kids: []const std.ArrayList(u32), which: []const u32) error{OutOfMemory}![]const DocumentSymbol {
    const out = try arena.alloc(DocumentSymbol, which.len);
    for (which, out) |i, *o| {
        const s = file.symbols[i];
        o.* = .{
            .name = s.name,
            .detail = s.signature,
            .kind = symbolKind(s),
            .range = rangeOf(file, s.start, s.end),
            .selectionRange = rangeOf(file, s.name_start, s.name_end),
            .children = try buildSymbols(arena, file, kids, kids[i].items),
        };
    }
    return out;
}

/// The doc comment for a hover: the target's own, else one on another
/// declaration of the same symbol (a definition in a .c file usually has
/// its documentation on the prototype in the header).
fn hoverDoc(arena: std.mem.Allocator, t: index_mod.Target, all: []const index_mod.Target) !?[]const u8 {
    const sym = t.symbol orelse return null;
    if (try t.view.file.docComment(arena, sym)) |d| return d;
    for (all) |other| {
        const o = other.symbol orelse continue;
        if (o.kind != sym.kind) continue;
        if (try other.view.file.docComment(arena, o)) |d| return d;
    }
    return null;
}

/// Capabilities advertised to the client: only what is implemented, and
/// formatting only when the formatter was found.
fn initializeResult(can_format: bool) InitializeResult {
    var r: InitializeResult = .{};
    if (can_format) {
        r.capabilities.documentFormattingProvider = true;
        r.capabilities.documentRangeFormattingProvider = true;
    }
    return r;
}

const InitializeResult = struct {
    capabilities: struct {
        positionEncoding: []const u8 = "utf-16",
        /// openClose + full-text change sync (TextDocumentSyncKind.Full = 1).
        textDocumentSync: struct { openClose: bool = true, change: u8 = 1 } = .{},
        documentSymbolProvider: bool = true,
        workspaceSymbolProvider: bool = true,
        definitionProvider: bool = true,
        hoverProvider: bool = true,
        referencesProvider: bool = true,
        documentHighlightProvider: bool = true,
        renameProvider: struct { prepareProvider: bool = true } = .{},
        signatureHelpProvider: struct {
            triggerCharacters: []const []const u8 = &.{ "(", "," },
            retriggerCharacters: []const []const u8 = &.{")"},
        } = .{},
        semanticTokensProvider: struct {
            legend: struct {
                tokenTypes: []const []const u8 = &semantic.token_types,
                tokenModifiers: []const []const u8 = &semantic.token_modifiers,
            } = .{},
            range: bool = true,
            full: struct { delta: bool = true } = .{},
        } = .{},
        inlayHintProvider: bool = true,
        foldingRangeProvider: bool = true,
        selectionRangeProvider: bool = true,
        completionProvider: struct {
            /// `>` completes after `->`; `"`, `<` and `/` in `#include`.
            triggerCharacters: []const []const u8 = &.{ ".", ">", "\"", "<", "/" },
            resolveProvider: bool = false,
        } = .{},
        codeActionProvider: struct { codeActionKinds: []const []const u8 = &.{ "quickfix", fix_all_kind } } = .{},
        /// Left out (null) when no formatter was found at startup.
        documentFormattingProvider: ?bool = null,
        documentRangeFormattingProvider: ?bool = null,
    } = .{},
    serverInfo: struct { name: []const u8 = "mc" } = .{},
};

fn field(v: Value, key: []const u8) Value {
    if (v != .object) return .null;
    return v.object.get(key) orelse .null;
}

fn stringField(v: Value, key: []const u8) ?[]const u8 {
    return switch (field(v, key)) {
        .string => |s| s,
        else => null,
    };
}

fn boolField(v: Value, key: []const u8) ?bool {
    return switch (field(v, key)) {
        .bool => |b| b,
        else => null,
    };
}

/// An LSP Position object (negative fields clamp to 0).
fn positionOf(v: Value) ?ctoken.Position {
    const line = intField(v, "line") orelse return null;
    const character = intField(v, "character") orelse return null;
    return .{
        .line = @intCast(std.math.clamp(line, 0, std.math.maxInt(u32))),
        .character = @intCast(std.math.clamp(character, 0, std.math.maxInt(u32))),
    };
}

fn intField(v: Value, key: []const u8) ?i64 {
    return switch (field(v, key)) {
        .integer => |i| i,
        else => null,
    };
}

// ── tests (protocol only: no compile is triggered without publishPending) ───

const TestHarness = struct {
    out: std.Io.Writer.Allocating,
    arena: std.heap.ArenaAllocator,
    server: Server,

    fn init(self: *TestHarness) void {
        self.out = .init(std.testing.allocator);
        self.arena = .init(std.testing.allocator);
        self.server = .init(std.testing.allocator, std.testing.io, &self.out.writer, .{
            .runtime_dir = "",
            .include_dirs = &.{},
            .defines = &.{},
        }, .{ .project_root = "/nonexistent-mc-lsp-test" });
    }

    fn deinit(self: *TestHarness) void {
        self.server.deinit();
        self.arena.deinit();
        self.out.deinit();
    }

    fn send(self: *TestHarness, body: []const u8) ![]const u8 {
        self.out.clearRetainingCapacity();
        try self.server.handleMessage(self.arena.allocator(), body);
        const written = self.out.written();
        const sep = std.mem.indexOf(u8, written, "\r\n\r\n") orelse return written;
        return written[sep + 4 ..];
    }
};

test "lifecycle: initialize, shutdown, exit" {
    var h: TestHarness = undefined;
    h.init();
    defer h.deinit();

    const early = try h.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"textDocument/hover\",\"params\":{}}");
    try std.testing.expect(std.mem.indexOf(u8, early, "-32002") != null);

    const init_resp = try h.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{}}");
    try std.testing.expect(std.mem.indexOf(u8, init_resp, "\"textDocumentSync\":{\"openClose\":true,\"change\":1}") != null);
    try std.testing.expectEqual(State.running, h.server.state);

    try std.testing.expectEqualStrings("", try h.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}"));

    const unknown = try h.send("{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"method\":\"textDocument/codeLens\",\"params\":{}}");
    try std.testing.expect(std.mem.indexOf(u8, unknown, "\"id\":\"x\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, unknown, "-32601") != null);

    try std.testing.expectEqualStrings("", try h.send("{\"jsonrpc\":\"2.0\",\"method\":\"$/unknownThing\"}"));

    const bad = try h.send("{not json");
    try std.testing.expect(std.mem.indexOf(u8, bad, "-32700") != null);

    const shut = try h.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"shutdown\"}");
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":null}", shut);

    const after = try h.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"shutdown\"}");
    try std.testing.expect(std.mem.indexOf(u8, after, "-32600") != null);

    _ = try h.send("{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}");
    try std.testing.expectEqual(@as(?u8, 0), h.server.exit_code);
}

test "exit without shutdown reports failure" {
    var h: TestHarness = undefined;
    h.init();
    defer h.deinit();
    _ = try h.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}");
    _ = try h.send("{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}");
    try std.testing.expectEqual(@as(?u8, 1), h.server.exit_code);
}

test "document sync tracks text and clears diagnostics on close" {
    var h: TestHarness = undefined;
    h.init();
    defer h.deinit();
    _ = try h.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}");
    _ = try h.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///tmp/a.c","languageId":"c","version":1,"text":"int x"}}}
    );
    try std.testing.expectEqualStrings("int x", h.server.docs.get("file:///tmp/a.c").?.text);
    try std.testing.expect(h.server.dirty.contains("file:///tmp/a.c"));

    _ = try h.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":"file:///tmp/a.c","version":2},"contentChanges":[{"text":"int y;"}]}}
    );
    const doc = h.server.docs.get("file:///tmp/a.c").?;
    try std.testing.expectEqualStrings("int y;", doc.text);
    try std.testing.expectEqual(@as(i64, 2), doc.version);

    const closed = try h.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didClose","params":{"textDocument":{"uri":"file:///tmp/a.c"}}}
    );
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///tmp/a.c","version":null,"diagnostics":[]}}
    , closed);
    try std.testing.expect(!h.server.dirty.contains("file:///tmp/a.c"));
}

test "navigation requests on an open buffer" {
    var h: TestHarness = undefined;
    h.init();
    defer h.deinit();
    const init_resp = try h.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}");
    try std.testing.expect(std.mem.indexOf(u8, init_resp, "\"definitionProvider\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, init_resp, "\"hoverProvider\":true") != null);
    _ = try h.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"untitled:1","languageId":"c","version":1,
        \\"text":"struct P { int x; };\n// Twice.\nstatic int twice(int v) { return v * 2; }\nint main(void) { return twice(3); }\n"}}}
    );

    const syms = try h.send(
        \\{"jsonrpc":"2.0","id":2,"method":"textDocument/documentSymbol","params":{"textDocument":{"uri":"untitled:1"}}}
    );
    try std.testing.expect(std.mem.indexOf(u8, syms, "\"name\":\"P\",\"detail\":\"struct P\",\"kind\":23") != null);
    try std.testing.expect(std.mem.indexOf(u8, syms, "\"children\":[{\"name\":\"x\",\"detail\":\"int x\",\"kind\":8") != null);

    // The `twice` in `return twice(3);` on line 3.
    const def = try h.send(
        \\{"jsonrpc":"2.0","id":3,"method":"textDocument/definition","params":{"textDocument":{"uri":"untitled:1"},"position":{"line":3,"character":26}}}
    );
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":3,"result":[{"uri":"untitled:1","range":{"start":{"line":2,"character":11},"end":{"line":2,"character":16}}}]}
    , def);

    const hov = try h.send(
        \\{"jsonrpc":"2.0","id":4,"method":"textDocument/hover","params":{"textDocument":{"uri":"untitled:1"},"position":{"line":3,"character":26}}}
    );
    try std.testing.expect(std.mem.indexOf(u8, hov,
        \\```c\nstatic int twice(int v)\n```\n\nTwice.
    ) != null);

    // The parameter `v` used in the body resolves to the parameter.
    const param = try h.send(
        \\{"jsonrpc":"2.0","id":5,"method":"textDocument/definition","params":{"textDocument":{"uri":"untitled:1"},"position":{"line":2,"character":33}}}
    );
    try std.testing.expect(std.mem.indexOf(u8, param, "\"start\":{\"line\":2,\"character\":21}") != null);

    const nothing = try h.send(
        \\{"jsonrpc":"2.0","id":6,"method":"textDocument/hover","params":{"textDocument":{"uri":"untitled:1"},"position":{"line":0,"character":0}}}
    );
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":6,\"result\":null}", nothing);
}

test "completion request: members and snippets" {
    var h: TestHarness = undefined;
    h.init();
    defer h.deinit();
    const init_resp = try h.send(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"textDocument":{"completion":{"completionItem":{"snippetSupport":true}}}}}}
    );
    try std.testing.expect(std.mem.indexOf(u8, init_resp,
        \\"completionProvider":{"triggerCharacters":[".",">","\"","<","/"],"resolveProvider":false}
    ) != null);
    try std.testing.expect(h.server.snippets);
    _ = try h.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"untitled:1","languageId":"c","version":1,
        \\"text":"struct P { int x; };\nint twice(int v);\nint main(void) { struct P p; p.\n;\n tw\n}\n"}}}
    );
    const members = try h.send(
        \\{"jsonrpc":"2.0","id":2,"method":"textDocument/completion","params":{"textDocument":{"uri":"untitled:1"},"position":{"line":2,"character":31},"context":{"triggerKind":2,"triggerCharacter":"."}}}
    );
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":2,"result":{"isIncomplete":false,"items":[{"label":"x","kind":5,"detail":"int x","sortText":"0000","textEdit":{"range":{"start":{"line":2,"character":31},"end":{"line":2,"character":31}},"newText":"x"}}]}}
    , members);
    const call = try h.send(
        \\{"jsonrpc":"2.0","id":3,"method":"textDocument/completion","params":{"textDocument":{"uri":"untitled:1"},"position":{"line":4,"character":3},"context":{"triggerKind":1}}}
    );
    try std.testing.expect(std.mem.indexOf(u8, call,
        \\{"label":"twice","kind":3,"detail":"int twice(int v)","sortText":"0000","insertTextFormat":2,"textEdit":{"range":{"start":{"line":4,"character":1},"end":{"line":4,"character":3}},"newText":"twice($1)"}}
    ) != null);
    // A `>` that is not `->` offers nothing.
    const gt = try h.send(
        \\{"jsonrpc":"2.0","id":4,"method":"textDocument/completion","params":{"textDocument":{"uri":"untitled:1"},"position":{"line":4,"character":3},"context":{"triggerKind":2,"triggerCharacter":">"}}}
    );
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":4,"result":{"isIncomplete":false,"items":[]}}
    , gt);
}

test "references, rename and signature help requests" {
    var h: TestHarness = undefined;
    h.init();
    defer h.deinit();
    const init_resp = try h.send(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"workspace":{"workspaceEdit":{"documentChanges":true}}}}}
    );
    try std.testing.expect(std.mem.indexOf(u8, init_resp,
        \\"referencesProvider":true,"documentHighlightProvider":true,"renameProvider":{"prepareProvider":true},"signatureHelpProvider":{"triggerCharacters":["(",","],"retriggerCharacters":[")"]}
    ) != null);
    _ = try h.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"untitled:1","languageId":"c","version":7,
        \\"text":"// Adds.\nint add(int a, int b);\nint main(void) { return add(1, 2); }\n"}}}
    );
    const found = try h.send(
        \\{"jsonrpc":"2.0","id":2,"method":"textDocument/references","params":{"textDocument":{"uri":"untitled:1"},"position":{"line":2,"character":25},"context":{"includeDeclaration":false}}}
    );
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":2,"result":[{"uri":"untitled:1","range":{"start":{"line":2,"character":24},"end":{"line":2,"character":27}}}]}
    , found);
    const renamed = try h.send(
        \\{"jsonrpc":"2.0","id":3,"method":"textDocument/rename","params":{"textDocument":{"uri":"untitled:1"},"position":{"line":2,"character":25},"newName":"sum"}}
    );
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":3,"result":{"documentChanges":[{"textDocument":{"uri":"untitled:1","version":7},"edits":[{"range":{"start":{"line":1,"character":4},"end":{"line":1,"character":7}},"newText":"sum"},{"range":{"start":{"line":2,"character":24},"end":{"line":2,"character":27}},"newText":"sum"}]}]}}
    , renamed);
    const bad = try h.send(
        \\{"jsonrpc":"2.0","id":4,"method":"textDocument/rename","params":{"textDocument":{"uri":"untitled:1"},"position":{"line":2,"character":25},"newName":"return"}}
    );
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":4,"error":{"code":-32803,"message":"'return' is a C keyword"}}
    , bad);
    const keyword = try h.send(
        \\{"jsonrpc":"2.0","id":5,"method":"textDocument/prepareRename","params":{"textDocument":{"uri":"untitled:1"},"position":{"line":1,"character":1}}}
    );
    try std.testing.expect(std.mem.indexOf(u8, keyword, "cannot rename the keyword 'int'") != null);
    const sig = try h.send(
        \\{"jsonrpc":"2.0","id":6,"method":"textDocument/signatureHelp","params":{"textDocument":{"uri":"untitled:1"},"position":{"line":2,"character":31}}}
    );
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":6,"result":{"signatures":[{"label":"int add(int a, int b)","documentation":{"kind":"markdown","value":"Adds."},"parameters":[{"label":[8,13]},{"label":[15,20]}],"activeParameter":1}],"activeSignature":0,"activeParameter":1}}
    , sig);
}

/// A harness after `initialize` (with `capabilities_json`) and a didOpen of
/// `untitled:1` with two calls to `add`; returns the initialize response.
fn openCalls(h: *TestHarness, capabilities_json: []const u8) ![]const u8 {
    const init_body = try std.fmt.allocPrint(h.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{{\"capabilities\":{s}}}}}", .{capabilities_json});
    const init_resp = try h.arena.allocator().dupe(u8, try h.send(init_body));
    _ = try h.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"untitled:1","languageId":"c","version":1,
        \\"text":"int add(int a, int b);\nint main(void) {\n  int x = add(1, 2);\n  return x;\n}\n"}}}
    );
    return init_resp;
}

test "semantic tokens requests: full, delta, range" {
    var h: TestHarness = undefined;
    h.init();
    defer h.deinit();
    const init_resp = try openCalls(&h, "{}");
    try std.testing.expect(std.mem.indexOf(u8, init_resp,
        \\"semanticTokensProvider":{"legend":{"tokenTypes":["type","struct","enum","enumMember","function","macro","variable","parameter","property","keyword"],"tokenModifiers":["declaration","definition","readonly","static","defaultLibrary"]},"range":true,"full":{"delta":true}}
    ) != null);
    const full = try h.send(
        \\{"jsonrpc":"2.0","id":2,"method":"textDocument/semanticTokens/full","params":{"textDocument":{"uri":"untitled:1"}}}
    );
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":2,"result":{"resultId":"1","data":[0,4,3,4,1,0,8,1,7,1,0,7,1,7,1,1,4,4,4,3,1,6,1,6,3,0,4,3,4,0,1,9,1,6,0]}}
    , full);
    _ = try h.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":"untitled:1","version":2},"contentChanges":[{"text":"int add(int a, int b);\nint main(void) {\n  int x = add(1, 2);\n  return add(x, 0);\n}\n"}]}}
    );
    const delta = try h.send(
        \\{"jsonrpc":"2.0","id":3,"method":"textDocument/semanticTokens/full/delta","params":{"textDocument":{"uri":"untitled:1"},"previousResultId":"1"}}
    );
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":3,"result":{"resultId":"2","edits":[{"start":32,"deleteCount":0,"data":[3,4,0,0,4]}]}}
    , delta);
    // An unknown previous result gets full tokens.
    const stale = try h.send(
        \\{"jsonrpc":"2.0","id":4,"method":"textDocument/semanticTokens/full/delta","params":{"textDocument":{"uri":"untitled:1"},"previousResultId":"1"}}
    );
    try std.testing.expect(std.mem.indexOf(u8, stale, "\"resultId\":\"3\",\"data\":[0,4,3,4,1,") != null);
    const range = try h.send(
        \\{"jsonrpc":"2.0","id":5,"method":"textDocument/semanticTokens/range","params":{"textDocument":{"uri":"untitled:1"},"range":{"start":{"line":3,"character":0},"end":{"line":4,"character":0}}}}
    );
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":5,"result":{"data":[3,9,3,4,0,0,4,1,6,0]}}
    , range);
}

test "inlay hint request" {
    var h: TestHarness = undefined;
    h.init();
    defer h.deinit();
    const init_resp = try openCalls(&h, "{}");
    try std.testing.expect(std.mem.indexOf(u8, init_resp, "\"inlayHintProvider\":true") != null);
    const hints = try h.send(
        \\{"jsonrpc":"2.0","id":6,"method":"textDocument/inlayHint","params":{"textDocument":{"uri":"untitled:1"},"range":{"start":{"line":2,"character":0},"end":{"line":3,"character":0}}}}
    );
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":6,"result":[{"position":{"line":2,"character":14},"label":"a:","kind":2,"paddingRight":true},{"position":{"line":2,"character":17},"label":"b:","kind":2,"paddingRight":true}]}
    , hints);
}

test "inactive regions hide semantic tokens and inlay hints, and trigger a refresh" {
    var h: TestHarness = undefined;
    h.init();
    defer h.deinit();
    _ = try openCalls(&h, "{\"workspace\":{\"semanticTokens\":{\"refreshSupport\":true},\"inlayHint\":{\"refreshSupport\":true}}}");
    // As a check of version 1 would store them: line 2 is inactive.
    h.out.clearRetainingCapacity();
    var regions = [_]inactive.Region{.{ .start_line = 2, .end_line = 2 }};
    var fired = [_]bool{ false, false };
    try h.server.storeInactive(h.arena.allocator(), "untitled:1", 1, 6, .{
        .diagnostics = &.{},
        .inactive = &regions,
        .probed = .{ .key = 7, .fired = &fired, .reached = 1 },
    });
    try std.testing.expect(std.mem.indexOf(u8, h.out.written(), "{\"jsonrpc\":\"2.0\",\"id\":\"mc-1\",\"method\":\"workspace/semanticTokens/refresh\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, h.out.written(), "{\"jsonrpc\":\"2.0\",\"id\":\"mc-2\",\"method\":\"workspace/inlayHint/refresh\"}") != null);
    // The client's response to the refresh is ignored.
    try std.testing.expectEqualStrings("", try h.send("{\"jsonrpc\":\"2.0\",\"id\":\"mc-1\",\"result\":null}"));

    const full = try h.send(
        \\{"jsonrpc":"2.0","id":2,"method":"textDocument/semanticTokens/full","params":{"textDocument":{"uri":"untitled:1"}}}
    );
    // Line 0 (add, a, b), line 1 (main), nothing from line 2, then `x` on line 3.
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":2,"result":{"resultId":"1","data":[0,4,3,4,1,0,8,1,7,1,0,7,1,7,1,1,4,4,4,3,2,9,1,6,0]}}
    , full);
    const hints = try h.send(
        \\{"jsonrpc":"2.0","id":3,"method":"textDocument/inlayHint","params":{"textDocument":{"uri":"untitled:1"},"range":{"start":{"line":2,"character":0},"end":{"line":3,"character":0}}}}
    );
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":[]}", hints);

    // An edit within lines: the last regions still apply until the check.
    _ = try h.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":"untitled:1","version":2},"contentChanges":[{"text":"int add(int a, int b);\nint main(void) {\n  int y = add(1, 2);\n  return y;\n}\n"}]}}
    );
    const same_lines = try h.send(
        \\{"jsonrpc":"2.0","id":4,"method":"textDocument/inlayHint","params":{"textDocument":{"uri":"untitled:1"},"range":{"start":{"line":2,"character":0},"end":{"line":3,"character":0}}}}
    );
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":[]}", same_lines);
    // Its check finds the same regions: no refresh.
    h.out.clearRetainingCapacity();
    try h.server.storeInactive(h.arena.allocator(), "untitled:1", 2, 6, .{ .diagnostics = &.{}, .inactive = &regions, .probed = null });
    try std.testing.expectEqualStrings("", h.out.written());

    // A line added: the regions can't be trusted until the check, which
    // then asks for a refresh even though they are the same.
    _ = try h.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":"untitled:1","version":3},"contentChanges":[{"text":"int add(int a, int b);\nint main(void) {\n  int y = add(1, 2);\n  return y;\n}\n\n"}]}}
    );
    const moved = try h.send(
        \\{"jsonrpc":"2.0","id":5,"method":"textDocument/inlayHint","params":{"textDocument":{"uri":"untitled:1"},"range":{"start":{"line":2,"character":0},"end":{"line":3,"character":0}}}}
    );
    try std.testing.expect(std.mem.indexOf(u8, moved, "\"label\":\"a:\"") != null);
    try std.testing.expect(h.server.inactive_regions.get("untitled:1").?.served_without);
    h.out.clearRetainingCapacity();
    try h.server.storeInactive(h.arena.allocator(), "untitled:1", 3, 7, .{ .diagnostics = &.{}, .inactive = &regions, .probed = null });
    try std.testing.expect(std.mem.indexOf(u8, h.out.written(), "workspace/semanticTokens/refresh") != null);
}

test "folding and selection range requests" {
    var h: TestHarness = undefined;
    h.init();
    defer h.deinit();
    const init_resp = try openCalls(&h, "{\"textDocument\":{\"foldingRange\":{\"lineFoldingOnly\":true}}}");
    try std.testing.expect(std.mem.indexOf(u8, init_resp, "\"foldingRangeProvider\":true,\"selectionRangeProvider\":true") != null);
    try std.testing.expect(h.server.line_folding_only);
    const folds = try h.send(
        \\{"jsonrpc":"2.0","id":7,"method":"textDocument/foldingRange","params":{"textDocument":{"uri":"untitled:1"}}}
    );
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":7,"result":[{"startLine":1,"endLine":3}]}
    , folds);
    const sel = try h.send(
        \\{"jsonrpc":"2.0","id":8,"method":"textDocument/selectionRange","params":{"textDocument":{"uri":"untitled:1"},"positions":[{"line":2,"character":14}]}}
    );
    try std.testing.expect(std.mem.startsWith(u8, sel,
        \\{"jsonrpc":"2.0","id":8,"result":[{"range":{"start":{"line":2,"character":14},"end":{"line":2,"character":15}},"parent":{"range":{"start":{"line":2,"character":14},"end":{"line":2,"character":18}},"parent":{"range":{"start":{"line":2,"character":13},"end":{"line":2,"character":19}},"parent":
    ));
}

test "code action request: mc lint fix-its and fix all" {
    var h: TestHarness = undefined;
    h.init();
    defer h.deinit();
    _ = try h.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}");
    _ = try h.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"untitled:1","languageId":"c","version":3,"text":"#define ADD(a,b) a+b\n#include <a.h>\n#include <a.h>\n"}}}
    );
    const diag =
        \\{"range":{"start":{"line":0,"character":18},"end":{"line":0,"character":19}},"severity":2,"code":"bugprone-macro-parentheses","source":"mc lint","message":"macro replacement list should be enclosed in parentheses"}
    ;
    const req = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/codeAction\",\"params\":{\"textDocument\":{\"uri\":\"untitled:1\"}," ++
        "\"range\":{\"start\":{\"line\":0,\"character\":18},\"end\":{\"line\":0,\"character\":18}},\"context\":{\"diagnostics\":[" ++ diag ++ "]}}}";
    const resp = try h.send(req);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":[" ++
        "{\"title\":\"Enclose the replacement list in parentheses\",\"kind\":\"quickfix\",\"diagnostics\":[" ++ diag ++ "],\"isPreferred\":true," ++
        "\"edit\":{\"changes\":{\"untitled:1\":[{\"range\":{\"start\":{\"line\":0,\"character\":17},\"end\":{\"line\":0,\"character\":17}},\"newText\":\"(\"}," ++
        "{\"range\":{\"start\":{\"line\":0,\"character\":20},\"end\":{\"line\":0,\"character\":20}},\"newText\":\")\"}]}}}," ++
        "{\"title\":\"Fix all mc lint findings\",\"kind\":\"source.fixAll.mc-lint\",\"diagnostics\":[],\"isPreferred\":false," ++
        "\"edit\":{\"changes\":{\"untitled:1\":[{\"range\":{\"start\":{\"line\":0,\"character\":17},\"end\":{\"line\":0,\"character\":17}},\"newText\":\"(\"}," ++
        "{\"range\":{\"start\":{\"line\":0,\"character\":20},\"end\":{\"line\":0,\"character\":20}},\"newText\":\")\"}," ++
        "{\"range\":{\"start\":{\"line\":1,\"character\":14},\"end\":{\"line\":2,\"character\":14}},\"newText\":\"\"}]}}}]}", resp);

    // Asked for by kind (`source` covers `source.fixAll.mc-lint`), without
    // diagnostics; a quickfix-only request leaves it out.
    const all = try h.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/codeAction\",\"params\":{\"textDocument\":{\"uri\":\"untitled:1\"}," ++
        "\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":0}},\"context\":{\"only\":[\"source\"],\"diagnostics\":[]}}}");
    try std.testing.expect(std.mem.indexOf(u8, all, "\"title\":\"Fix all mc lint findings\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "quickfix") == null);
    const quick = try h.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"textDocument/codeAction\",\"params\":{\"textDocument\":{\"uri\":\"untitled:1\"}," ++
        "\"range\":{\"start\":{\"line\":0,\"character\":18},\"end\":{\"line\":0,\"character\":18}},\"context\":{\"only\":[\"quickfix\"],\"diagnostics\":[" ++ diag ++ "]}}}");
    try std.testing.expect(std.mem.indexOf(u8, quick, "Enclose the replacement list") != null);
    try std.testing.expect(std.mem.indexOf(u8, quick, "fixAll") == null);
}

test "code action request: missing ';' and formatting without a formatter" {
    var h: TestHarness = undefined;
    h.init();
    defer h.deinit();
    const init_resp = try h.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}");
    try std.testing.expect(std.mem.indexOf(u8, init_resp, "\"codeActionProvider\":{\"codeActionKinds\":[\"quickfix\",\"source.fixAll.mc-lint\"]}") != null);
    // No formatter: the capabilities are left out, and a request still
    // gets an error that says what is missing.
    try std.testing.expect(std.mem.indexOf(u8, init_resp, "FormattingProvider") == null);
    _ = try h.send(
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"untitled:1","languageId":"c","version":3,"text":"int f(void) {\n    return 1\n}\n"}}}
    );
    const fmt_resp = try h.send(
        \\{"jsonrpc":"2.0","id":2,"method":"textDocument/formatting","params":{"textDocument":{"uri":"untitled:1"},"options":{"tabSize":4,"insertSpaces":true}}}
    );
    try std.testing.expect(std.mem.indexOf(u8, fmt_resp, "-32803") != null);
    try std.testing.expect(std.mem.indexOf(u8, fmt_resp, "formatting needs clang-format") != null);

    const diag =
        \\{"range":{"start":{"line":2,"character":0},"end":{"line":2,"character":1}},"severity":1,"source":"mc","message":"';' expected (got \"}\")"}
    ;
    const fix = try h.send("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"textDocument/codeAction\",\"params\":{\"textDocument\":{\"uri\":\"untitled:1\"}," ++
        "\"range\":{\"start\":{\"line\":2,\"character\":0},\"end\":{\"line\":2,\"character\":0}},\"context\":{\"diagnostics\":[" ++ diag ++ "]}}}");
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":[{\"title\":\"Insert missing ';'\",\"kind\":\"quickfix\",\"diagnostics\":[" ++ diag ++
        "],\"isPreferred\":true,\"edit\":{\"changes\":{\"untitled:1\":[{\"range\":{\"start\":{\"line\":1,\"character\":12},\"end\":{\"line\":1,\"character\":12}},\"newText\":\";\"}]}}}]}", fix);

    // Other sources' diagnostics and other kinds get nothing.
    const other = try h.send("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"textDocument/codeAction\",\"params\":{\"textDocument\":{\"uri\":\"untitled:1\"}," ++
        "\"range\":{\"start\":{\"line\":2,\"character\":0},\"end\":{\"line\":2,\"character\":0}},\"context\":{\"only\":[\"refactor\"],\"diagnostics\":[" ++ diag ++ "]}}}");
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":[]}", other);
}
