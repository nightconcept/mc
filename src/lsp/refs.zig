//! textDocument/references, documentHighlight, prepareRename and rename
//! for the native `mc lsp`. Like definition, this works on names and the
//! cached parses of index.zig; nothing is compiled.
//!
//! The identifier under the cursor is first resolved (`resolve`) to either
//! a local (a parameter or local variable, via `File.findLocal`) or a
//! file-scope symbol in one of the three C name spaces (ordinary, tags,
//! members), using the same lookup as definition. References are then the
//! identifier tokens with that name (comments and literals are never
//! tokens) that pass the same rules:
//! - a local's references are confined to its function, and each candidate
//!   must resolve to the same declaration;
//! - an ordinary symbol matches tokens not preceded by `.`/`->` or
//!   `struct`/`union`/`enum`, and not shadowed by a local or parameter of
//!   the same name in the enclosing function;
//! - a member matches only after `.`/`->` (designated initializers
//!   included) and at member declarations; a tag only after
//!   `struct`/`union`/`enum`;
//! - identifiers in preprocessor lines (macro bodies, `#ifdef`, `#undef`)
//!   count, except a function-like macro's own parameters;
//! - a `static` function or variable of a `.c` file is searched in that
//!   file only.
//!
//! Remaining imprecision is the usual name-based kind: every member named
//! `x` matches `p->x` whatever `p`'s type, and two unrelated non-static
//! symbols with the same name in different files are treated as one.

const std = @import("std");
const ctoken = @import("ctoken.zig");
const csyntax = @import("csyntax.zig");
const index_mod = @import("index.zig");
const documents = @import("documents.zig");
const complete = @import("complete.zig");

const View = index_mod.View;
const Index = index_mod.Index;
const Namespace = index_mod.Namespace;

/// What an identifier refers to.
pub const Entity = struct {
    name: []const u8,
    /// The identifier under the cursor.
    ident: csyntax.Ident,
    what: What,

    pub const What = union(enum) {
        local: Local,
        symbol: Global,
    };

    pub const Local = struct {
        view: View,
        decl: csyntax.Local,
        /// The function definition the local belongs to.
        func: csyntax.Symbol,
    };

    pub const Global = struct {
        ns: Namespace,
        /// Every declaration the definition lookup considered.
        decls: []const index_mod.Target,
        /// Set for a `static` symbol of a `.c` file: only it is searched.
        file_only: ?View,
    };
};

/// One occurrence of an entity.
pub const Ref = struct {
    view: View,
    start: u32,
    end: u32,
    /// The token, or null inside a preprocessor line.
    token: ?u32,
    /// A declaration or definition of the entity rather than a use.
    declaration: bool,
};

/// Resolve the identifier at `offset` of `cur`. Null on keywords,
/// non-identifiers and names nothing declares.
pub fn resolve(arena: std.mem.Allocator, index: *Index, docs: *documents.Store, cur: View, offset: u32) !?Entity {
    const f = cur.file;
    const ident = f.identifierAt(offset) orelse return null;
    const name = ident.text(f.text);
    if (isReserved(name)) return null;
    if (ident.token) |tok| {
        if (operatorBefore(f, tok) == .none) {
            if (try f.findLocal(arena, tok)) |decl| {
                const func = f.enclosingFunction(tok).?;
                return .{ .name = name, .ident = ident, .what = .{ .local = .{ .view = cur, .decl = decl, .func = func.* } } };
            }
        }
    }
    const found = try index.lookup(arena, docs, cur, offset) orelse return null;
    const first = found.targets[0].symbol orelse return null;
    const ns: Namespace = if (first.kind == .field) .member else if (first.tag) .tag else .ordinary;
    return .{ .name = name, .ident = ident, .what = .{ .symbol = .{
        .ns = ns,
        .decls = found.all,
        .file_only = fileOnly(found.all),
    } } };
}

/// The view all declarations share when they are `static` in one `.c`
/// file.
fn fileOnly(decls: []const index_mod.Target) ?View {
    if (decls.len == 0) return null;
    const first = decls[0].view;
    const path = first.path orelse return null;
    if (!std.mem.endsWith(u8, path, ".c")) return null;
    for (decls) |d| {
        const sym = d.symbol orelse return null;
        if (!std.mem.eql(u8, d.view.uri, first.uri)) return null;
        if (!isStatic(sym)) return null;
    }
    return first;
}

/// A function or variable declared `static`.
fn isStatic(sym: csyntax.Symbol) bool {
    if (sym.kind != .function and sym.kind != .variable) return false;
    var words = std.mem.tokenizeAny(u8, sym.signature, " \t*()[],;");
    while (words.next()) |w| {
        if (std.mem.eql(u8, w, sym.name)) return false;
        if (std.mem.eql(u8, w, "static")) return true;
    }
    return false;
}

/// Every occurrence of `e`: in `cur` only when `document_only` (for
/// documentHighlight), else across the project, the open buffers and the
/// files that declare it.
pub fn references(arena: std.mem.Allocator, index: *Index, docs: *documents.Store, cur: View, e: Entity, document_only: bool) ![]Ref {
    var out: std.ArrayList(Ref) = .empty;
    switch (e.what) {
        .local => |l| try scanLocal(arena, &out, l, e.name),
        .symbol => |g| {
            const views: []const View = if (document_only)
                &.{cur}
            else if (g.file_only) |v|
                &.{v}
            else
                try searchScope(arena, index, docs, cur, g.decls);
            for (views) |v| try scanView(arena, &out, v, e.name, g.ns);
        },
    }
    return out.items;
}

/// The project's views plus `cur` and the declaring files, each once.
fn searchScope(arena: std.mem.Allocator, index: *Index, docs: *documents.Store, cur: View, decls: []const index_mod.Target) ![]const View {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var out: std.ArrayList(View) = .empty;
    const extra = try arena.alloc(View, decls.len + 1);
    extra[0] = cur;
    for (decls, extra[1..]) |d, *x| x.* = d.view;
    for ([_][]const View{ try index.projectViews(arena, docs), extra }) |list| {
        for (list) |v| {
            const key = if (v.path) |p| try index_mod.normalize(arena, p) else v.uri;
            const gop = try seen.getOrPut(arena, key);
            if (gop.found_existing) continue;
            try out.append(arena, v);
        }
    }
    return out.items;
}

fn scanLocal(arena: std.mem.Allocator, out: *std.ArrayList(Ref), l: Entity.Local, name: []const u8) !void {
    const f = l.view.file;
    const src = f.text;
    const params = l.func.params orelse return;
    const body = l.func.body orelse return;
    var i = params[0];
    while (i <= body[1]) : (i += 1) {
        const t = f.tokens[i];
        if (t.kind != .identifier or !std.mem.eql(u8, t.text(src), name)) continue;
        if (operatorBefore(f, i) != .none) continue;
        const d = try f.findLocal(arena, i) orelse continue;
        if (d.name_start != l.decl.name_start) continue;
        try out.append(arena, .{ .view = l.view, .start = t.start, .end = t.end, .token = i, .declaration = t.start == l.decl.name_start });
    }
}

fn scanView(arena: std.mem.Allocator, out: *std.ArrayList(Ref), v: View, name: []const u8, ns: Namespace) !void {
    const f = v.file;
    const src = f.text;
    if (std.mem.indexOf(u8, src, name) == null) return;
    var decls: std.ArrayList(csyntax.Symbol) = .empty;
    for (f.symbols) |s| if (std.mem.eql(u8, s.name, name)) try decls.append(arena, s);
    for (f.tokens, 0..) |t, idx| {
        const i: u32 = @intCast(idx);
        switch (t.kind) {
            .identifier => {
                if (!std.mem.eql(u8, t.text(src), name)) continue;
                const decl = declAt(decls.items, t.start);
                if (!try accepts(arena, f, i, operatorBefore(f, i), decl, ns)) continue;
                try out.append(arena, .{ .view = v, .start = t.start, .end = t.end, .token = i, .declaration = isDeclOf(decl, ns) });
            },
            .directive => if (std.mem.indexOf(u8, t.text(src), name) != null) {
                try scanDirective(arena, out, v, t, name, ns, decls.items);
            },
            else => {},
        }
    }
}

/// Identifiers named `name` inside one preprocessor line.
fn scanDirective(arena: std.mem.Allocator, out: *std.ArrayList(Ref), v: View, d: ctoken.Token, name: []const u8, ns: Namespace, decls: []const csyntax.Symbol) !void {
    const body = d.text(v.file.text)[1..]; // after the `#`
    const base = d.start + 1;
    const toks = (try ctoken.tokenize(arena, body)).tokens;
    if (toks.len < 2 or toks[0].kind != .identifier) return;
    const directive = toks[0].text(body);
    if (std.mem.eql(u8, directive, "include") or std.mem.eql(u8, directive, "include_next") or std.mem.eql(u8, directive, "import")) return;
    // `#define F(a, b) ...`: a parameter named `name` hides it in the body.
    if (std.mem.eql(u8, directive, "define") and toks.len > 2 and toks[2].isPunct(body, '(') and toks[2].start == toks[1].end) {
        var k: usize = 3;
        while (k < toks.len and !toks[k].isPunct(body, ')')) : (k += 1) {
            if (toks[k].kind == .identifier and std.mem.eql(u8, toks[k].text(body), name)) return;
        }
    }
    for (toks[1..], 1..) |t, k| {
        if (t.kind != .identifier or !std.mem.eql(u8, t.text(body), name)) continue;
        const start = base + t.start;
        const decl = declAt(decls, start);
        if (!try accepts(arena, v.file, null, classify(toks[k - 1].text(body)), decl, ns)) continue;
        try out.append(arena, .{ .view = v, .start = start, .end = base + t.end, .token = null, .declaration = isDeclOf(decl, ns) });
    }
}

fn declAt(decls: []const csyntax.Symbol, start: u32) ?csyntax.Symbol {
    for (decls) |s| if (s.name_start == start) return s;
    return null;
}

fn isDeclOf(decl: ?csyntax.Symbol, ns: Namespace) bool {
    const d = decl orelse return false;
    return index_mod.matchesNamespace(d, ns);
}

/// Whether an occurrence (token `tok`, null in a preprocessor line) after
/// `op` refers to a symbol in name space `ns`.
fn accepts(arena: std.mem.Allocator, f: *const csyntax.File, tok: ?u32, op: Operator, decl: ?csyntax.Symbol, ns: Namespace) !bool {
    switch (ns) {
        .member => return op == .member or (decl != null and decl.?.kind == .field),
        .tag => return op == .tag,
        .ordinary, .any => {
            if (op != .none) return false;
            if (decl) |d| return d.kind != .field and !d.tag;
            // Shadowed by a parameter or local of the enclosing function.
            if (tok) |i| if (try f.findLocal(arena, i) != null) return false;
            return true;
        },
    }
}

const Operator = enum { none, member, tag };

fn operatorBefore(f: *const csyntax.File, tok: u32) Operator {
    const prev = f.previousToken(tok) orelse return .none;
    return classify(prev.text(f.text));
}

fn classify(prev: []const u8) Operator {
    if (std.mem.eql(u8, prev, ".") or std.mem.eql(u8, prev, "->")) return .member;
    if (std.mem.eql(u8, prev, "struct") or std.mem.eql(u8, prev, "union") or std.mem.eql(u8, prev, "enum")) return .tag;
    return .none;
}

// ── rename ──────────────────────────────────────────────────────────────────

/// Keywords of C (through C23) and the extensions tcc accepts: never
/// renamed, never a valid new name.
pub fn isReserved(w: []const u8) bool {
    for (complete.c_keywords) |k| if (std.mem.eql(u8, k, w)) return true;
    const extra = [_][]const u8{
        "_Atomic", "_Complex", "_Imaginary",    "_Thread_local", "alignas",    "alignof",       "bool",          "constexpr",
        "false",   "nullptr",  "static_assert", "thread_local",  "true",       "typeof",        "typeof_unqual", "__attribute__",
        "__asm__", "asm",      "__typeof__",    "__inline__",    "__restrict", "__extension__",
    };
    for (extra) |k| if (std.mem.eql(u8, k, w)) return true;
    return false;
}

/// Why `new` can't be a C identifier, or null if it can.
pub fn checkNewName(arena: std.mem.Allocator, new: []const u8) !?[]const u8 {
    if (new.len == 0) return "the new name is empty";
    const valid = (std.ascii.isAlphabetic(new[0]) or new[0] == '_') and for (new[1..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) break false;
    } else true;
    if (!valid) return try std.fmt.allocPrint(arena, "'{s}' is not a valid C identifier", .{new});
    if (isReserved(new)) return try std.fmt.allocPrint(arena, "'{s}' is a C keyword", .{new});
    return null;
}

/// Why `e` can't be renamed (it is declared outside the project: a
/// system header or a package cache), or null if it can.
pub fn checkRenamable(arena: std.mem.Allocator, index: *const Index, e: Entity) !?[]const u8 {
    const g = switch (e.what) {
        .local => return null,
        .symbol => |g| g,
    };
    for (g.decls) |d| {
        const path = d.view.path orelse continue;
        if (try index.inProject(arena, path)) continue;
        const what = if (d.symbol != null and d.symbol.?.kind == .macro) "a macro defined" else "declared";
        return try std.fmt.allocPrint(arena, "cannot rename '{s}': it is {s} outside the project, in {s}", .{ e.name, what, path });
    }
    return null;
}

/// Why renaming `e` (with occurrences `refs`) to `new` would change what
/// some name means, or null. Checks a clash with an existing declaration
/// in the same scope (the function for a local; the searched files, or the
/// same struct for a member) and, for file-scope symbols, a local named
/// `new` that would capture a renamed use.
pub fn checkCollision(arena: std.mem.Allocator, index: *Index, docs: *documents.Store, cur: View, e: Entity, refs: []const Ref, new: []const u8) !?[]const u8 {
    if (std.mem.eql(u8, new, e.name)) return null;
    switch (e.what) {
        .local => |l| {
            const f = l.view.file;
            var i = l.func.params.?[0];
            while (i <= l.func.body.?[1]) : (i += 1) {
                const t = f.tokens[i];
                if (t.kind == .identifier and std.mem.eql(u8, t.text(f.text), new)) {
                    return try std.fmt.allocPrint(arena, "'{s}' is already used in {s}", .{ new, l.func.name });
                }
            }
            return null;
        },
        .symbol => |g| {
            const views: []const View = if (g.file_only) |v| &.{v} else try searchScope(arena, index, docs, cur, g.decls);
            const parent = memberParent(g);
            for (views) |v| {
                for (v.file.symbols) |s| {
                    if (!std.mem.eql(u8, s.name, new) or !index_mod.matchesNamespace(s, g.ns)) continue;
                    if (g.ns == .member) {
                        const p = parent orelse continue;
                        if (!std.mem.eql(u8, v.uri, p.uri) or s.parent != p.index) continue;
                    }
                    const pos = v.file.position(s.name_start);
                    return try std.fmt.allocPrint(arena, "'{s}' is already declared at {s}:{d}", .{ new, v.path orelse v.uri, pos.line + 1 });
                }
            }
            if (g.ns != .ordinary) return null;
            for (refs) |r| {
                const tok = r.token orelse continue;
                const func = r.view.file.enclosingFunction(tok) orelse continue;
                for (try r.view.file.localsBefore(arena, r.start)) |local| {
                    if (std.mem.eql(u8, local.text(r.view.file.text), new)) {
                        return try std.fmt.allocPrint(arena, "'{s}' would be hidden by a local of the same name in {s}", .{ new, func.name });
                    }
                }
            }
            return null;
        },
    }
}

/// The aggregate a renamed member belongs to (its first declaration's).
fn memberParent(g: Entity.Global) ?struct { uri: []const u8, index: ?u32 } {
    for (g.decls) |d| {
        const s = d.symbol orelse continue;
        if (s.kind == .field) return .{ .uri = d.view.uri, .index = s.parent };
    }
    return null;
}

// ── tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

const TestEnv = struct {
    arena: std.heap.ArenaAllocator,
    index: Index,
    docs: documents.Store,
    version: i64 = 0,

    fn init(self: *TestEnv) void {
        self.version = 0;
        self.arena = .init(testing.allocator);
        self.index = .init(testing.allocator, testing.io, .{ .project_root = "/nonexistent-mc-lsp-test" });
        self.docs = .init(testing.allocator);
    }

    fn deinit(self: *TestEnv) void {
        self.index.deinit();
        self.docs.deinit();
        self.arena.deinit();
    }

    fn open(self: *TestEnv, uri: []const u8, path: ?[]const u8, text: []const u8) !View {
        self.version += 1;
        const doc = try self.docs.open(uri, path, self.version, text);
        return self.index.document(self.arena.allocator(), doc);
    }

    /// References of the `n`th (0-based) occurrence of `needle` in `cur`,
    /// as `line:col` pairs (0-based) joined by spaces, declarations
    /// marked with `*`.
    fn refsOf(self: *TestEnv, cur: View, needle: []const u8, n: usize) ![]const u8 {
        const a = self.arena.allocator();
        var at: usize = 0;
        var k: usize = 0;
        while (true) : (k += 1) {
            at = std.mem.indexOfPos(u8, cur.file.text, if (k == 0) 0 else at + 1, needle).?;
            if (k == n) break;
        }
        const e = (try resolve(a, &self.index, &self.docs, cur, @intCast(at))).?;
        const refs = try references(a, &self.index, &self.docs, cur, e, false);
        var out: std.ArrayList(u8) = .empty;
        for (refs, 0..) |r, i| {
            const p = r.view.file.position(r.start);
            if (i > 0) try out.append(a, ' ');
            try out.print(a, "{s}{d}:{d}", .{ if (r.declaration) "*" else "", p.line, p.character });
        }
        return out.items;
    }
};

test "references: globals, shadowing locals, members, tags, macros" {
    var env: TestEnv = undefined;
    env.init();
    defer env.deinit();
    const src =
        \\#define TWICE(count) ((count) * 2)
        \\#define USE_COUNT (count + 1)
        \\struct S { int count; };
        \\int count;
        \\int f(int count) { return count; }
        \\int g(void) { struct S s = { .count = 1 }; s.count = count; return TWICE(count); }
        \\int h(void) { int count = 2; return count; }
        \\
    ;
    const v = try env.open("untitled:a", null, src);
    // The global: line 1 macro body, the definition, uses in g; not the
    // parameter in f, the member, the macro parameter or h's local.
    try testing.expectEqualStrings("1:19 *3:4 5:53 5:73", try env.refsOf(v, "count;\nint f", 0));
    // The parameter of f: only inside f.
    try testing.expectEqualStrings("*4:10 4:26", try env.refsOf(v, "count) {", 0));
    // The member: its declaration and accesses after `.`.
    try testing.expectEqualStrings("*2:15 5:30 5:45", try env.refsOf(v, "count = 1", 0));
    // h's local.
    try testing.expectEqualStrings("*6:18 6:36", try env.refsOf(v, "count = 2", 0));
    // A tag.
    try testing.expectEqualStrings("*2:7 5:21", try env.refsOf(v, "S s", 0));
    // A function-like macro.
    try testing.expectEqualStrings("*0:8 5:67", try env.refsOf(v, "TWICE", 0));
}

test "references: static symbols stay in their file" {
    var env: TestEnv = undefined;
    env.init();
    defer env.deinit();
    _ = try env.open("file:///p/other.c", "/p/other.c", "static int helper(void) { return 0; }\nint x = helper();\n");
    const v = try env.open("file:///p/main.c", "/p/main.c", "static int helper(void);\nint main(void) { return helper(); }\n");
    try testing.expectEqualStrings("*0:11 1:24", try env.refsOf(v, "helper", 0));
    // Without `static`, every file with the name is searched.
    _ = try env.open("file:///p/other.c", "/p/other.c", "int helper(void) { return 0; }\nint x = helper();\n");
    const w = try env.open("file:///p/main.c", "/p/main.c", "int helper(void);\nint main(void) { return helper(); }\n");
    try testing.expectEqualStrings("*0:4 1:8 *0:4 1:24", try env.refsOf(w, "helper", 0));
}

test "rename validation" {
    const a = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    try testing.expect(try checkNewName(aa, "good_name2") == null);
    try testing.expect(try checkNewName(aa, "_x") == null);
    try testing.expectEqualStrings("the new name is empty", (try checkNewName(aa, "")).?);
    try testing.expectEqualStrings("'2bad' is not a valid C identifier", (try checkNewName(aa, "2bad")).?);
    try testing.expectEqualStrings("'a-b' is not a valid C identifier", (try checkNewName(aa, "a-b")).?);
    try testing.expectEqualStrings("'while' is a C keyword", (try checkNewName(aa, "while")).?);
    try testing.expectEqualStrings("'bool' is a C keyword", (try checkNewName(aa, "bool")).?);

    var env: TestEnv = undefined;
    env.init();
    defer env.deinit();
    const src =
        \\int total;
        \\int other;
        \\int f(int v) { int tmp = v; return tmp + total; }
        \\int g(void) { int other_local = 0; return total + other_local; }
        \\
    ;
    const v = try env.open("untitled:r", null, src);
    const ea = env.arena.allocator();
    const total = (try resolve(ea, &env.index, &env.docs, v, 5)).?;
    const total_refs = try references(ea, &env.index, &env.docs, v, total, false);
    try testing.expectEqual(@as(usize, 3), total_refs.len);
    try testing.expect(try checkCollision(ea, &env.index, &env.docs, v, total, total_refs, "sum") == null);
    try testing.expectEqualStrings("'other' is already declared at untitled:r:2", (try checkCollision(ea, &env.index, &env.docs, v, total, total_refs, "other")).?);
    try testing.expectEqualStrings("'tmp' would be hidden by a local of the same name in f", (try checkCollision(ea, &env.index, &env.docs, v, total, total_refs, "tmp")).?);
    // A local can't take a name already used in its function.
    const tmp_at: u32 = @intCast(std.mem.indexOf(u8, src, "tmp").?);
    const tmp = (try resolve(ea, &env.index, &env.docs, v, tmp_at)).?;
    try testing.expect(tmp.what == .local);
    try testing.expectEqualStrings("'total' is already used in f", (try checkCollision(ea, &env.index, &env.docs, v, tmp, &.{}, "total")).?);
    try testing.expect(try checkCollision(ea, &env.index, &env.docs, v, tmp, &.{}, "fresh") == null);
    // Keywords don't resolve.
    try testing.expect(try resolve(ea, &env.index, &env.docs, v, 1) == null);
}
