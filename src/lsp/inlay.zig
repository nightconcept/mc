//! textDocument/inlayHint for the native `mc lsp`: parameter names before
//! call arguments (`add(a: 1, b: 2)`), from the callee's declaration split
//! by signature.zig. Callees are resolved with the semantic-token name
//! table (the document and its headers), locals first, so calls through
//! function-pointer variables and members get hints too. Nothing is
//! compiled.
//!
//! Leading and trailing underscores are dropped from parameter names
//! (`_Dst` shows as `Dst:`), as clangd does.
//!
//! No hint is shown when it would only repeat what the code says: for a
//! function with a single parameter, for arguments in a variadic tail, for
//! unnamed parameters, when the argument is a name (`len`, `&len`,
//! `s.len`, `buf_len`) that equals or ends with the parameter name
//! (case-insensitively), when a comment already precedes the argument
//! (`f(/*len=*/ 3)`), and for function-like macros.

const std = @import("std");
const ctoken = @import("cparse").ctoken;
const csyntax = @import("cparse").csyntax;
const signature = @import("signature.zig");
const semantic = @import("semantic.zig");

const File = csyntax.File;

pub const Hint = struct {
    /// Byte offset of the argument the hint precedes.
    offset: u32,
    /// `name:`
    label: []const u8,
};

/// Parameter-name hints for the call arguments of `f` that start in
/// `[start_off, end_off]`, in source order.
pub fn hints(arena: std.mem.Allocator, names: *const semantic.Names, f: *const File, start_off: u32, end_off: u32) ![]Hint {
    var out: std.ArrayList(Hint) = .empty;
    // Parameter names per callee, by name (null: no hints for it).
    var cache: std.StringHashMapUnmanaged(?[]const ?[]const u8) = .empty;
    for (f.symbols) |s| {
        const body = s.body orelse continue;
        if (f.tokens[body[1]].end < start_off or f.tokens[body[0]].start > end_off) continue;
        var i = body[0] + 1;
        while (i + 1 < body[1]) : (i += 1) {
            const t = f.tokens[i];
            if (t.kind != .identifier or !f.tokens[i + 1].isPunct(f.text, '(')) continue;
            if (signature.callee(f, i + 1) != i) continue;
            if (t.start > end_off) break;
            // `T name(...)` inside a body is a declaration, not a call.
            if (f.previousToken(i)) |prev| {
                if (prev.kind == .identifier and !after_words.has(prev.text(f.text))) continue;
            }
            const params = try paramNames(arena, names, f, i, &cache) orelse continue;
            try argumentHints(arena, &out, f, i + 1, params, start_off, end_off);
        }
    }
    // An outer call's later arguments were added before the inner calls'.
    std.mem.sort(Hint, out.items, {}, struct {
        fn lessThan(_: void, x: Hint, y: Hint) bool {
            return x.offset < y.offset;
        }
    }.lessThan);
    return out.items;
}

/// Words a call may follow.
const after_words = std.StaticStringMap(void).initComptime(.{
    .{"return"}, .{"else"}, .{"do"}, .{"case"},
});

/// The parameter names of the function called at token `callee`, or null
/// when it gets no hints (unknown, a macro, a single parameter).
fn paramNames(arena: std.mem.Allocator, names: *const semantic.Names, f: *const File, callee: u32, cache: *std.StringHashMapUnmanaged(?[]const ?[]const u8)) !?[]const ?[]const u8 {
    const name = f.tokens[callee].text(f.text);
    const member = if (f.previousToken(callee)) |p| p.is(f.text, .punct, ".") or p.is(f.text, .punct, "->") else false;
    if (!member) {
        if (try f.findLocal(arena, callee)) |local| return fromDecl(arena, local.signature, name);
    }
    const key = if (member) try std.mem.concat(arena, u8, &.{ ".", name }) else name;
    if (cache.get(key)) |cached| return cached;
    const result = try resolve(arena, names, name, member);
    try cache.put(arena, key, result);
    return result;
}

fn resolve(arena: std.mem.Allocator, names: *const semantic.Names, name: []const u8, member: bool) !?[]const ?[]const u8 {
    if (member) {
        const e = names.members.get(name) orelse return null;
        return fromDecl(arena, e.symbol.signature, name);
    }
    if (names.macros.get(name)) |m| if (m.function_like) return null;
    const e = names.ordinary.get(name) orelse return null;
    const first = try fromDecl(arena, e.symbol.signature, name) orelse return null;
    if (!allUnnamed(first)) return first;
    // `int add(int, int);` first: another declaration may name them.
    for (names.views) |v| {
        for (v.file.symbols) |s| {
            if (s.kind != e.symbol.kind or !std.mem.eql(u8, s.name, name)) continue;
            const other = try fromDecl(arena, s.signature, name) orelse continue;
            if (other.len == first.len and !allUnnamed(other)) return other;
        }
    }
    return first;
}

fn allUnnamed(params: []const ?[]const u8) bool {
    for (params) |p| if (p != null) return false;
    return true;
}

/// The names of the non-variadic parameters declared by `decl`, or null
/// when it declares nothing callable or takes a single parameter.
fn fromDecl(arena: std.mem.Allocator, decl: []const u8, name: []const u8) !?[]const ?[]const u8 {
    const sig = try signature.parse(arena, decl, name, false) orelse return null;
    const count = sig.params.len - @intFromBool(sig.variadic);
    if (count <= 1) return null;
    const out = try arena.alloc(?[]const u8, count);
    for (sig.params[0..count], out) |p, *o| {
        // Reserved spellings in system headers (`_Dst`, `__s`) read as `Dst`, `s`.
        const raw = try paramName(arena, sig.label[p[0]..p[1]]) orelse {
            o.* = null;
            continue;
        };
        const trimmed = std.mem.trim(u8, raw, "_");
        o.* = if (trimmed.len > 0) trimmed else raw;
    }
    return out;
}

/// The name a parameter declaration introduces (`const char *fmt` ->
/// `fmt`, `int (*cmp)(const void *, const void *)` -> `cmp`), or null
/// for an unnamed one (`int`, `size_t`, `struct S *`).
pub fn paramName(arena: std.mem.Allocator, decl: []const u8) !?[]const u8 {
    // The contents of a `typeof(...)`, `_Atomic(...)` or `__attribute__((...))`
    // group are not the declarator: keep only the word.
    const all = (try ctoken.tokenize(arena, decl)).tokens;
    var kept: std.ArrayList(ctoken.Token) = .empty;
    var type_group = false;
    var g: usize = 0;
    while (g < all.len) : (g += 1) {
        try kept.append(arena, all[g]);
        if (all[g].kind != .identifier or g + 1 >= all.len or !all[g + 1].isPunct(decl, '(')) continue;
        const word = all[g].text(decl);
        if (!csyntax.specifier_groups.has(word)) continue;
        type_group = type_group or csyntax.groupIsType(word);
        var depth: usize = 0;
        g += 1;
        while (g < all.len) : (g += 1) {
            if (all[g].isPunct(decl, '(')) depth += 1;
            if (all[g].isPunct(decl, ')')) {
                depth -= 1;
                if (depth == 0) break;
            }
        }
    }
    const toks = kept.items;
    // `(*name)`: a function pointer or a pointer to an array.
    for (toks, 0..) |t, k| {
        if (!t.isPunct(decl, '(')) continue;
        if (k + 2 < toks.len and (toks[k + 1].isPunct(decl, '*') or toks[k + 1].isPunct(decl, '^')) and toks[k + 2].kind == .identifier) {
            return toks[k + 2].text(decl);
        }
        break;
    }
    var end = toks.len;
    for (toks, 0..) |t, k| if (t.isPunct(decl, '[') or t.isPunct(decl, '(')) {
        end = k;
        break;
    };
    var last: ?usize = null;
    var k = end;
    while (k > 0) {
        k -= 1;
        if (toks[k].kind == .identifier) {
            last = k;
            break;
        }
    }
    const l = last orelse return null;
    const w = toks[l].text(decl);
    if (csyntax.keywords.has(w) or csyntax.isTccKeyword(w)) return null;
    // A name needs a type before it: a `*` or a word other than a
    // qualifier and other than `struct`/`union`/`enum` right before it.
    if (l == 0) return null;
    if (toks[l - 1].isPunct(decl, '*')) return w;
    var types: usize = if (type_group) 1 else 0;
    for (toks[0..l]) |t| {
        if (t.kind != .identifier) continue;
        if (!qualifiers.has(t.text(decl))) types += 1;
    }
    const prev = toks[l - 1].text(decl);
    if (std.mem.eql(u8, prev, "struct") or std.mem.eql(u8, prev, "union") or std.mem.eql(u8, prev, "enum")) return null;
    return if (types > 0) w else null;
}

const qualifiers = std.StaticStringMap(void).initComptime(.{
    .{"const"}, .{"volatile"}, .{"restrict"}, .{"__restrict"}, .{"__restrict__"}, .{"register"}, .{"_Atomic"},
});

/// Hints for the arguments of the call whose `(` is token `open`.
fn argumentHints(arena: std.mem.Allocator, out: *std.ArrayList(Hint), f: *const File, open: u32, params: []const ?[]const u8, start_off: u32, end_off: u32) !void {
    const src = f.text;
    var depth: u32 = 0;
    var arg: usize = 0;
    var arg_start = open + 1;
    var j = open + 1;
    while (j < f.tokens.len) : (j += 1) {
        const t = f.tokens[j];
        if (t.kind != .punct or t.end - t.start != 1) continue;
        const c = src[t.start];
        const ends_arg = switch (c) {
            '(', '[', '{' => blk: {
                depth += 1;
                break :blk false;
            },
            ')', ']', '}' => blk: {
                if (depth == 0) break :blk true;
                depth -= 1;
                break :blk false;
            },
            ',' => depth == 0,
            // An unterminated call (still being typed).
            ';' => if (depth == 0) return else false,
            else => false,
        };
        if (!ends_arg) continue;
        if (arg >= params.len) return;
        if (arg_start < j) {
            if (params[arg]) |pname| {
                const first = f.tokens[arg_start];
                if (first.start >= start_off and first.start <= end_off and
                    !namedLike(f, arg_start, j, pname) and !commentBefore(f, arg_start))
                {
                    try out.append(arena, .{ .offset = first.start, .label = try std.fmt.allocPrint(arena, "{s}:", .{pname}) });
                }
            }
        }
        if (c != ',') return;
        arg += 1;
        arg_start = j + 1;
    }
}

/// The argument in tokens `[s, e)` is a name (`x`, `&x`, `*p`, `a.b->x`)
/// whose last part equals or ends with `pname`.
fn namedLike(f: *const File, s: u32, e: u32, pname: []const u8) bool {
    const src = f.text;
    var k = s;
    while (k < e and (f.tokens[k].isPunct(src, '&') or f.tokens[k].isPunct(src, '*'))) k += 1;
    if (k >= e or f.tokens[k].kind != .identifier) return false;
    var last = f.tokens[k];
    k += 1;
    while (k + 1 < e) : (k += 2) {
        const op = f.tokens[k];
        if (!(op.isPunct(src, '.') or op.is(src, .punct, "->")) or f.tokens[k + 1].kind != .identifier) return false;
        last = f.tokens[k + 1];
    }
    if (k != e) return false;
    const w = last.text(src);
    return w.len >= pname.len and std.ascii.eqlIgnoreCase(w[w.len - pname.len ..], pname);
}

/// A comment sits between token `k` and the token before it.
fn commentBefore(f: *const File, k: u32) bool {
    if (k == 0) return false;
    const lo = f.tokens[k - 1].end;
    const hi = f.tokens[k].start;
    var a: usize = 0;
    var b: usize = f.comments.len;
    while (a < b) {
        const mid = (a + b) / 2;
        if (f.comments[mid].start < lo) a = mid + 1 else b = mid;
    }
    return a < f.comments.len and f.comments[a].start < hi;
}

// ── tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
const index_mod = @import("index.zig");

/// `label@arg` pairs for every hint in `src`.
fn describe(arena: std.mem.Allocator, src: []const u8) ![]const u8 {
    const f = try File.parse(testing.allocator, src);
    defer f.destroy();
    const v: index_mod.View = .{ .file = f, .path = null, .uri = "untitled:t" };
    const names = try semantic.Names.fromFile(arena, v);
    var out: std.ArrayList(u8) = .empty;
    for (try hints(arena, &names, f, 0, @intCast(src.len))) |h| {
        if (out.items.len > 0) try out.append(arena, ' ');
        var e = h.offset;
        while (e < src.len and src[e] != ',' and src[e] != ')') e += 1;
        try out.print(arena, "{s}{s}", .{ h.label, src[h.offset..e] });
    }
    return out.items;
}

test "paramName: named, unnamed, pointers, function pointers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "int len", "len" },                 .{ "const char *fmt", "fmt" },
        .{ "char *const p", "p" },             .{ "unsigned n", "n" },
        .{ "int buf[16]", "buf" },             .{ "int (*cmp)(const void *, const void *)", "cmp" },
        .{ "int", null },                      .{ "size_t", null },
        .{ "const size_t", null },             .{ "struct S", null },
        .{ "struct S *", null },               .{ "unsigned long", null },
        .{ "...", null },                      .{ "int (*)(void)", null },
        // `typeof` and `_Atomic` groups are type specifiers.
        .{ "typeof_unqual(limit) b", "b" },    .{ "__typeof_unqual__(f(1, 2)) *c", "c" },
        .{ "typeof(int (*)(void)) fp", "fp" }, .{ "_Atomic(int) n", "n" },
        .{ "typeof_unqual(limit)", null },     .{ "__typeof__(x) *", null },
    };
    for (cases) |c| {
        errdefer std.debug.print("paramName `{s}`\n", .{c[0]});
        const got = try paramName(a, c[0]);
        if (c[1]) |want| try testing.expectEqualStrings(want, got.?) else try testing.expect(got == null);
    }
}

test "hints: suppression rules" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        "dst:buf src:\"x\" len:n + 1 dst:p->buf dst:buf len:4 a:2 b:g(1 a:1 b:2 Dst:buf n:3",
        try describe(a,
            \\struct S { char buf[8]; int len; int (*op)(int a, int b); };
            \\void copy(char *dst, const char *src, int len);
            \\int one(int x);
            \\int logf(const char *fmt, ...);
            \\int g(int a, int b);
            \\void mcpy(void *_Dst, const void *__src, int n);
            \\#define MAC(x, y) ((x) + (y))
            \\void f(struct S *p, char *buf, int n, int len, const char *src) {
            \\    copy(buf, "x", n + 1);
            \\    copy(p->buf, src, p->len);
            \\    copy(buf, /*src=*/ "y", 4);
            \\    one(3);
            \\    logf("%d %d", 1, 2);
            \\    MAC(1, 2);
            \\    g(2, g(1, 2));
            \\    mcpy(buf, src, 3);
            \\    int (*fp)(int u, int v) = g;
            \\    (void)fp;
            \\}
        ),
    );
}

test "hints: locals, members, ranges, prototype fallback" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        "w:1 h:2 u:3 v:4 a:5 b:6",
        try describe(a,
            \\int area(int, int);
            \\int area(int w, int h);
            \\struct Ops { int (*op)(int a, int b); };
            \\void f(struct Ops o) {
            \\    int (*fp)(int u, int v) = 0;
            \\    area(1, 2);
            \\    fp(3, 4);
            \\    o.op(5, 6);
            \\    int unrelated(int p, int q);
            \\}
        ),
    );
    // Only hints inside the range.
    const src = "int g(int a, int b);\nvoid f(void) {\n  g(1, 2);\n  g(3, 4);\n}\n";
    const f = try File.parse(testing.allocator, src);
    defer f.destroy();
    const v: index_mod.View = .{ .file = f, .path = null, .uri = "untitled:t" };
    const names = try semantic.Names.fromFile(a, v);
    const from: u32 = @intCast(std.mem.indexOf(u8, src, "g(3").?);
    const got = try hints(a, &names, f, from, @intCast(src.len));
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("a:", got[0].label);
    try testing.expectEqual(from + 2, got[0].offset);
}
