//! textDocument/signatureHelp for the native `mc lsp`: find the call the
//! cursor is in (`callAt`) and split the callee's declaration into
//! parameters (`parse`). The declaration itself comes from the definition
//! lookup in index.zig. Nothing is compiled.

const std = @import("std");
const ctoken = @import("cparse").ctoken;
const csyntax = @import("cparse").csyntax;

/// The innermost call around a cursor.
pub const Call = struct {
    /// Token index of the callee's name.
    callee: u32,
    /// Index of the argument the cursor is in (commas before it at the
    /// call's own nesting level).
    active: u32,
};

/// How far back `callAt` walks before giving up (a call spanning more
/// tokens than this is not worth a signature popup).
const max_walk = 20_000;

/// The call whose argument list contains byte offset `off`, or null when
/// the cursor is not inside one (or is in a comment or preprocessor
/// line). Brackets nested inside arguments are skipped whole, string and
/// character literals are single tokens, and a parenthesis that is not a
/// call (`(a + b)`, `if (`, `sizeof(`) is stepped out of, so the
/// enclosing call is found instead.
pub fn callAt(file: *const csyntax.File, off: u32) ?Call {
    const src = file.text;
    for (file.comments) |c| {
        if (c.start >= off) break;
        const line_comment = std.mem.startsWith(u8, c.text(src), "//");
        if (off < c.end or (line_comment and off == c.end)) return null;
    }
    var i = file.lastTokenBefore(off) orelse return null;
    if (file.tokens[i].kind == .directive and off <= file.tokens[i].end) return null;
    // Inside an unterminated string the token runs past the cursor; that
    // is still an argument.
    var depth: u32 = 0;
    var commas: u32 = 0;
    var steps: u32 = 0;
    while (steps < max_walk) : (steps += 1) {
        const t = file.tokens[i];
        if (t.kind == .punct and t.end - t.start == 1) {
            switch (src[t.start]) {
                ')', ']', '}' => depth += 1,
                ',' => if (depth == 0) {
                    commas += 1;
                },
                ';' => if (depth == 0) return null,
                '{' => if (depth == 0) return null else {
                    depth -= 1;
                },
                '[' => if (depth == 0) {
                    commas = 0;
                } else {
                    depth -= 1;
                },
                '(' => if (depth == 0) {
                    if (callee(file, i)) |name| return .{ .callee = name, .active = commas };
                    // A grouping paren or a keyword's: step out of it.
                    commas = 0;
                } else {
                    depth -= 1;
                },
                else => {},
            }
        }
        if (i == 0) return null;
        i -= 1;
    }
    return null;
}

/// The identifier naming the function called by the `(` at token `open`.
pub fn callee(file: *const csyntax.File, open: u32) ?u32 {
    var k = open;
    while (k > 0) {
        k -= 1;
        const t = file.tokens[k];
        if (t.kind == .directive) continue;
        if (t.kind != .identifier) return null;
        const w = t.text(file.text);
        if (not_callees.has(w) or csyntax.keywords.has(w) or csyntax.isTccKeyword(w)) return null;
        return k;
    }
    return null;
}

/// Words followed by `(` that are not calls.
const not_callees = std.StaticStringMap(void).initComptime(.{
    .{"if"},             .{"while"},         .{"for"},        .{"switch"},   .{"return"},
    .{"sizeof"},         .{"_Alignof"},      .{"alignof"},    .{"_Alignas"}, .{"alignas"},
    .{"__attribute__"},  .{"__attribute"},   .{"__typeof__"}, .{"typeof"},   .{"_Generic"},
    .{"_Static_assert"}, .{"static_assert"}, .{"__asm__"},    .{"asm"},      .{"defined"},
});

/// A declaration split for display.
pub const Signature = struct {
    label: []const u8,
    /// Byte ranges of each parameter inside `label`.
    params: []const [2]u32,
    /// The last parameter is `...` (or a GNU `args...` macro parameter).
    variadic: bool,

    /// The parameter to highlight for argument `active`: variadic
    /// arguments map to the `...`.
    pub fn activeParam(self: Signature, active: u32) u32 {
        if (self.variadic and self.params.len > 0 and active >= self.params.len) return @intCast(self.params.len - 1);
        return active;
    }
};

/// Split the declaration `decl` of `name` into its parameters. `decl` is a
/// one-line declaration (`int add(int a, int b)`, a function pointer
/// `int (*cb)(int, int)`) or, with `macro`, a whole `#define` line, of
/// which only function-like macros qualify. Null when `decl` declares
/// nothing callable.
pub fn parse(arena: std.mem.Allocator, decl: []const u8, name: []const u8, macro: bool) !?Signature {
    // A leading `#` would make the whole text one directive token.
    const text = if (macro) std.mem.trimStart(u8, decl, " \t")[1..] else decl;
    const toks = (try ctoken.tokenize(arena, text)).tokens;
    var k: usize = 0;
    const open: usize = while (k < toks.len) : (k += 1) {
        const t = toks[k];
        if (t.kind != .identifier or !std.mem.eql(u8, t.text(text), name)) continue;
        if (k + 1 >= toks.len) return null;
        const next = toks[k + 1];
        if (macro) {
            if (!next.isPunct(text, '(') or next.start != t.end) return null;
            break k + 1;
        }
        if (next.isPunct(text, '(')) break k + 1;
        // `(*name)(params)`: the group after the one holding the name.
        if (next.isPunct(text, ')') and k + 2 < toks.len and toks[k + 2].isPunct(text, '(')) break k + 2;
        return null;
    } else return null;

    // Parameter segments: token ranges split at top-level commas.
    var segs: std.ArrayList([2]usize) = .empty;
    var depth: u32 = 0;
    var seg_start = open + 1;
    var close = toks.len;
    var j = open + 1;
    while (j < toks.len) : (j += 1) {
        const t = toks[j];
        if (t.kind != .punct or t.end - t.start != 1) continue;
        switch (text[t.start]) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                if (depth == 0) {
                    close = j;
                    break;
                }
                depth -= 1;
            },
            ',' => if (depth == 0) {
                try segs.append(arena, .{ seg_start, j });
                seg_start = j + 1;
            },
            else => {},
        }
    }
    if (close == toks.len) return null; // unterminated
    if (seg_start < close or segs.items.len > 0) try segs.append(arena, .{ seg_start, close });
    // `(void)` takes nothing.
    if (segs.items.len == 1 and close == open + 2 and toks[open + 1].is(text, .identifier, "void")) segs.clearRetainingCapacity();

    var label: std.ArrayList(u8) = .empty;
    var params: std.ArrayList([2]u32) = .empty;
    if (macro) {
        // `NAME(a, b)`, rebuilt with normalized spacing.
        try label.appendSlice(arena, name);
        try label.append(arena, '(');
        for (segs.items, 0..) |seg, n| {
            if (n > 0) try label.appendSlice(arena, ", ");
            const start: u32 = @intCast(label.items.len);
            if (seg[0] < seg[1]) try label.appendSlice(arena, text[toks[seg[0]].start..toks[seg[1] - 1].end]);
            try params.append(arena, .{ start, @intCast(label.items.len) });
        }
        try label.append(arena, ')');
    } else {
        try label.appendSlice(arena, decl);
        for (segs.items) |seg| {
            if (seg[0] >= seg[1]) {
                try params.append(arena, .{ toks[seg[0]].start, toks[seg[0]].start });
            } else try params.append(arena, .{ toks[seg[0]].start, toks[seg[1] - 1].end });
        }
    }
    var variadic = false;
    if (params.items.len > 0) {
        const last = params.items[params.items.len - 1];
        variadic = std.mem.endsWith(u8, label.items[last[0]..last[1]], "...");
    }
    return .{ .label = label.items, .params = params.items, .variadic = variadic };
}

/// Number of UTF-16 code units in `s` (LSP label offsets).
pub fn utf16Len(s: []const u8) u32 {
    var n: u32 = 0;
    for (s) |c| {
        if (c & 0xC0 != 0x80) n += 1; // a lead byte or ASCII
        if (c >= 0xF0) n += 1; // 4-byte sequence: a surrogate pair
    }
    return n;
}

// ── tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

/// The callee name and active argument at the `|` in `src_marked`.
fn expectCall(src_marked: []const u8, want: ?struct { []const u8, u32 }) !void {
    const bar = std.mem.indexOfScalar(u8, src_marked, '|').?;
    const text = try std.mem.concat(testing.allocator, u8, &.{ src_marked[0..bar], src_marked[bar + 1 ..] });
    defer testing.allocator.free(text);
    const file = try csyntax.File.parse(testing.allocator, text);
    defer file.destroy();
    const got = callAt(file, @intCast(bar));
    errdefer std.debug.print("callAt `{s}`: {?}\n", .{ src_marked, got });
    if (want) |w| {
        try testing.expect(got != null);
        try testing.expectEqualStrings(w[0], file.tokens[got.?.callee].text(text));
        try testing.expectEqual(w[1], got.?.active);
    } else try testing.expect(got == null);
}

test "callAt: nesting, strings, comments" {
    try expectCall("int x = f(|", .{ "f", 0 });
    try expectCall("int x = f(a, |", .{ "f", 1 });
    try expectCall("int x = f(a, g(b, c), |)", .{ "f", 2 });
    try expectCall("int x = f(a, g(b, |c), d)", .{ "g", 1 });
    try expectCall("int x = f(\"a, b\", 'c', |", .{ "f", 2 });
    try expectCall("int x = f(a /* , */, |", .{ "f", 1 });
    try expectCall("int x = f(a, (b + |c))", .{ "f", 1 });
    try expectCall("int x = f(a[1, 2], arr[|", .{ "f", 1 });
    try expectCall("int x = f(a[i], (struct P){1, 2}, |", .{ "f", 2 });
    try expectCall("int x = f(sizeof(int), |", .{ "f", 1 });
    try expectCall("void g(void) { if (f(1, |", .{ "f", 1 });
    try expectCall("void g(void) { if (a|", null);
    try expectCall("void g(void) { f(1); |", null);
    try expectCall("int x = f(a, b)|", null);
    try expectCall("int x = f(a, \"b, |", .{ "f", 1 });
    try expectCall("int x = f(a, // note |\n", null);
    try expectCall("#define M f(a, |", null);
    try expectCall("int x = s.cb(1, |", .{ "cb", 1 });
    // A `typeof` group is not a call: step out to the call around it.
    try expectCall("int x = f(a, (typeof_unqual(|", .{ "f", 1 });
    try expectCall("int x = f(a, (__typeof_unqual__(b, |", .{ "f", 1 });
    try expectCall("int x = f(sizeof(__typeof__(a)), |", .{ "f", 1 });
}

fn expectParams(decl: []const u8, name: []const u8, macro: bool, want: []const []const u8, variadic: bool) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sig = (try parse(arena.allocator(), decl, name, macro)) orelse return error.TestExpectedSignature;
    errdefer std.debug.print("parse `{s}` -> `{s}`\n", .{ decl, sig.label });
    try testing.expectEqual(want.len, sig.params.len);
    for (want, sig.params) |w, p| try testing.expectEqualStrings(w, sig.label[p[0]..p[1]]);
    try testing.expectEqual(variadic, sig.variadic);
}

test "parse: parameters, function pointers, variadics, macros" {
    try expectParams("int add(int a, int b)", "add", false, &.{ "int a", "int b" }, false);
    try expectParams("void f(void)", "f", false, &.{}, false);
    try expectParams("void f()", "f", false, &.{}, false);
    try expectParams("int printf(const char *fmt, ...)", "printf", false, &.{ "const char *fmt", "..." }, true);
    try expectParams(
        "void qsort(void *base, size_t n, size_t size, int (*cmp)(const void *, const void *))",
        "qsort",
        false,
        &.{ "void *base", "size_t n", "size_t size", "int (*cmp)(const void *, const void *)" },
        false,
    );
    try expectParams("void (*signal(int sig, void (*func)(int)))(int)", "signal", false, &.{ "int sig", "void (*func)(int)" }, false);
    try expectParams("int (*cb)(int x, char c)", "cb", false, &.{ "int x", "char c" }, false);
    try expectParams(
        "int pick(typeof_unqual(limit) a, __typeof_unqual__(f(1, 2)) b, _Atomic(int) *c)",
        "pick",
        false,
        &.{ "typeof_unqual(limit) a", "__typeof_unqual__(f(1, 2)) b", "_Atomic(int) *c" },
        false,
    );
    try expectParams("#define MAX(a, b) ((a) > (b) ? (a) : (b))", "MAX", true, &.{ "a", "b" }, false);
    try expectParams("#  define LOG(fmt, ...) printf(fmt, __VA_ARGS__)", "LOG", true, &.{ "fmt", "..." }, true);
    try expectParams("#define NONE() 0", "NONE", true, &.{}, false);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(try parse(a, "#define VALUE (1 + 2)", "VALUE", true) == null);
    try testing.expect(try parse(a, "int arr[N]", "arr", false) == null);
    const sig = (try parse(a, "#define MAX(a,b) a", "MAX", true)).?;
    try testing.expectEqualStrings("MAX(a, b)", sig.label);
    try testing.expectEqual(@as(u32, 1), sig.activeParam(1));
    const p = (try parse(a, "int printf(const char *fmt, ...)", "printf", false)).?;
    try testing.expectEqual(@as(u32, 1), p.activeParam(4));
    try testing.expectEqual(@as(u32, 2), utf16Len("aé"));
    try testing.expectEqual(@as(u32, 3), utf16Len("a\u{1F600}"));
}
