//! The native `mc lsp` server: LSP lifecycle, full-text document sync and
//! libtcc-backed diagnostics. Single-threaded: one message is handled at a
//! time, and buffers changed by a burst of messages are compiled once the
//! burst has been read (see `run`).
//!
//! New features (Phase 3+: documentSymbol, definition, hover, ...) add a
//! capability in `initializeResult` and a case in `dispatchRequest`.

const std = @import("std");
const jsonrpc = @import("jsonrpc.zig");
const documents = @import("documents.zig");
const diagnostics = @import("diagnostics.zig");
const uri_mod = @import("uri.zig");

const Value = std.json.Value;

pub const State = enum { uninitialized, running, shutting_down };

pub const Server = struct {
    gpa: std.mem.Allocator,
    out: *std.Io.Writer,
    compile_options: diagnostics.CompileOptions,
    docs: documents.Store,
    /// URIs whose diagnostics are stale (opened/changed since last publish).
    dirty: std.StringArrayHashMapUnmanaged(void) = .empty,
    state: State = .uninitialized,
    /// Set by the `exit` notification: 0 after `shutdown`, 1 otherwise.
    exit_code: ?u8 = null,

    pub fn init(gpa: std.mem.Allocator, out: *std.Io.Writer, compile_options: diagnostics.CompileOptions) Server {
        return .{ .gpa = gpa, .out = out, .compile_options = compile_options, .docs = .init(gpa) };
    }

    pub fn deinit(self: *Server) void {
        for (self.dirty.keys()) |k| self.gpa.free(k);
        self.dirty.deinit(self.gpa);
        self.docs.deinit();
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
        _ = params;
        if (std.mem.eql(u8, method, "initialize")) {
            if (self.state != .uninitialized) {
                return jsonrpc.writeError(self.out, arena, id, .invalid_request, "initialize sent twice");
            }
            self.state = .running;
            return jsonrpc.writeResult(self.out, arena, id, initializeResult());
        }
        if (std.mem.eql(u8, method, "shutdown")) {
            self.state = .shutting_down;
            return jsonrpc.writeResult(self.out, arena, id, null);
        }
        const message = try std.fmt.allocPrint(arena, "method not implemented: {s}", .{method});
        return jsonrpc.writeError(self.out, arena, id, .method_not_found, message);
    }

    fn dispatchNotification(self: *Server, arena: std.mem.Allocator, method: []const u8, params: Value) !void {
        if (std.mem.eql(u8, method, "textDocument/didOpen")) return self.didOpen(params);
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
        const path = uri_mod.toPath(self.gpa, uri) catch null;
        defer if (path) |p| self.gpa.free(p);
        _ = try self.docs.open(uri, path, version, text);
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
        if (try self.docs.replace(uri, version, text) != null) try self.markDirty(uri);
    }

    fn didClose(self: *Server, arena: std.mem.Allocator, params: Value) !void {
        const uri = stringField(field(params, "textDocument"), "uri") orelse return;
        if (!self.docs.close(uri)) return;
        if (self.dirty.fetchSwapRemove(uri)) |kv| self.gpa.free(kv.key);
        // Clear the problems panel for the closed file.
        try self.publish(arena, uri, null, &.{});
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
            const found = diagnostics.check(arena, self.compile_options, doc.path, doc.text) catch |err| {
                std.debug.print("mc lsp: cannot check {s}: {s}\n", .{ doc.uri, @errorName(err) });
                continue;
            };
            const out = try arena.alloc(LspDiagnostic, found.len);
            for (found, out) |d, *o| {
                const span = diagnostics.lineSpan(doc.text, d.line);
                o.* = .{
                    .range = .{
                        .start = .{ .line = d.line, .character = span.start },
                        .end = .{ .line = d.line, .character = span.end },
                    },
                    .severity = @intFromEnum(d.severity),
                    .message = d.message,
                };
            }
            try self.publish(arena, doc.uri, doc.version, out);
        }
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
    message: []const u8,
};
const PublishParams = struct {
    uri: []const u8,
    version: ?i64,
    diagnostics: []const LspDiagnostic,
};

/// Capabilities advertised to the client: only what is implemented.
fn initializeResult() InitializeResult {
    return .{};
}

const InitializeResult = struct {
    capabilities: struct {
        positionEncoding: []const u8 = "utf-16",
        /// openClose + full-text change sync (TextDocumentSyncKind.Full = 1).
        textDocumentSync: struct { openClose: bool = true, change: u8 = 1 } = .{},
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
        self.server = .init(std.testing.allocator, &self.out.writer, .{
            .runtime_dir = "",
            .c_standard = "c99",
            .include_dirs = &.{},
            .defines = &.{},
        });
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

    const unknown = try h.send("{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"method\":\"textDocument/hover\",\"params\":{}}");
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
