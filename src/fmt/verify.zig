//! The formatter's safety net: formatted text must lex to the same tokens as
//! the input. Whitespace may change; inside comments only whitespace may
//! change; directives must still start and end at the same tokens (so a
//! line break was not added or removed where it matters). A run of line
//! comments may be broken into more lines (ReflowComments): the words of
//! the run must stay the same. When this check fails the caller keeps the
//! original text.

const std = @import("std");
const lex = @import("lex.zig");
const comment = @import("comment.zig");

pub const Mismatch = struct {
    /// Byte offsets of the first differing token in each text.
    before: u32,
    after: u32,
};

/// null when `before` and `after` have the same tokens.
pub fn check(arena: std.mem.Allocator, before: []const u8, after: []const u8) error{OutOfMemory}!?Mismatch {
    const a = try mergeLineComments(arena, before, try lex.tokenize(arena, before, 8));
    const b = try mergeLineComments(arena, after, try lex.tokenize(arena, after, 8));
    if (a.len != b.len) {
        const n = @min(a.len, b.len);
        for (0..n) |k| if (!same(before, a[k], after, b[k])) return .{ .before = a[k].start, .after = b[k].start };
        return .{ .before = if (n < a.len) a[n].start else @intCast(before.len), .after = if (n < b.len) b[n].start else @intCast(after.len) };
    }
    for (a, b) |x, y| if (!same(before, x, after, y)) return .{ .before = x.start, .after = y.start };
    return null;
}

const Tok = struct {
    kind: lex.Kind,
    start: u32,
    end: u32,
    nl_before: u32,
    in_pp: bool,
    /// The words of a run of line comments (their prefixes dropped).
    words: ?[]const u8 = null,
};

/// Each run of adjacent line comments becomes one token.
fn mergeLineComments(arena: std.mem.Allocator, src: []const u8, toks: []const lex.Token) error{OutOfMemory}![]Tok {
    var out: std.ArrayList(Tok) = .empty;
    var k: usize = 0;
    while (k < toks.len) {
        const t = toks[k];
        if (t.kind == .string) {
            // Adjacent string literals compare by their concatenation, so a
            // literal split in two (BreakStringLiterals) is the same.
            const first_text = t.text(src);
            const pre = comment.stringPrefixLen(first_text);
            var words: std.ArrayList(u8) = .empty;
            const first = k;
            while (k < toks.len and toks[k].kind == .string) : (k += 1) {
                const s = toks[k].text(src);
                const p = comment.stringPrefixLen(s);
                if (k > first and pre != null and p != null and std.mem.eql(u8, s[0..p.?], first_text[0..pre.?])) {
                    try words.appendSlice(arena, s[p.? .. s.len - 1]);
                } else {
                    if (k > first) try words.append(arena, 0);
                    try words.appendSlice(arena, if (p != null) s[0 .. s.len - 1] else s);
                }
            }
            try out.append(arena, .{ .kind = .string, .start = t.start, .end = toks[k - 1].end, .nl_before = toks[first].nl_before, .in_pp = t.in_pp, .words = words.items });
            continue;
        }
        if (t.kind != .line_comment) {
            try out.append(arena, .{ .kind = t.kind, .start = t.start, .end = t.end, .nl_before = t.nl_before, .in_pp = t.in_pp });
            k += 1;
            continue;
        }
        var words: std.ArrayList(u8) = .empty;
        const first = k;
        while (k < toks.len and toks[k].kind == .line_comment) : (k += 1) {
            const s = toks[k].text(src);
            const p = comment.linePrefixWithBlanks(s);
            for (s[p.len..]) |c| if (!std.ascii.isWhitespace(c)) try words.append(arena, c);
        }
        try out.append(arena, .{ .kind = .line_comment, .start = t.start, .end = toks[k - 1].end, .nl_before = toks[first].nl_before, .in_pp = t.in_pp, .words = words.items });
    }
    return out.items;
}

fn same(sa: []const u8, a: Tok, sb: []const u8, b: Tok) bool {
    if (a.kind != b.kind) return false;
    if (a.words != null and b.words != null) return std.mem.eql(u8, a.words.?, b.words.?);
    const ta = sa[a.start..a.end];
    const tb = sb[b.start..b.end];
    switch (a.kind) {
        .block_comment => return eqlBlockComment(ta, tb),
        .line_comment, .pp_text => return eqlIgnoringSpace(ta, tb),
        else => return std.mem.eql(u8, ta, tb),
    }
}

/// Characters of a block comment that matter: not whitespace, and not the
/// decoration `*` starting a continuation line (ReflowComments moves words
/// between lines, adding or dropping decorations).
const BlockChars = struct {
    s: []const u8,
    i: usize = 0,
    line_start: bool = false,

    fn next(it: *BlockChars) ?u8 {
        while (it.i < it.s.len) {
            const c = it.s[it.i];
            it.i += 1;
            if (c == '\n') {
                it.line_start = true;
                continue;
            }
            if (std.ascii.isWhitespace(c)) continue;
            // A line splice (a comment broken in a directive).
            if (c == '\\' and it.i < it.s.len and (it.s[it.i] == '\n' or it.s[it.i] == '\r')) continue;
            if (it.line_start) {
                it.line_start = false;
                if (c == '*' and !(it.i < it.s.len and it.s[it.i] == '/')) continue;
            }
            return c;
        }
        return null;
    }
};

fn eqlBlockComment(a: []const u8, b: []const u8) bool {
    var x: BlockChars = .{ .s = a };
    var y: BlockChars = .{ .s = b };
    while (true) {
        const ca = x.next();
        const cb = y.next();
        if (ca != cb) return false;
        if (ca == null) return true;
    }
}

fn eqlIgnoringSpace(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < a.len and std.ascii.isWhitespace(a[i])) i += 1;
        while (j < b.len and std.ascii.isWhitespace(b[j])) j += 1;
        if (i == a.len or j == b.len) return i == a.len and j == b.len;
        if (a[i] != b[j]) return false;
        i += 1;
        j += 1;
    }
}

test "whitespace changes pass, token changes fail" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expect(try check(arena, "int  x=1;/*a  b*/\n", "int x = 1; /* a b */\n") == null);
    try std.testing.expect(try check(arena, "int x;", "int y;") != null);
    // Joining a line comment with the next line swallows code.
    try std.testing.expect(try check(arena, "a; // c\nb;\n", "a; // c b;\n") != null);
    // Moving code onto a directive line changes the directive.
    try std.testing.expect(try check(arena, "#define X 1\nint y;\n", "#define X 1 int y;\n") != null);
    // Block comments may gain or lose decorations when reflowed.
    try std.testing.expect(try check(arena, "/* a\n * b c */\n", "/* a b\n * c */\n") == null);
    try std.testing.expect(try check(arena, "/* a\n * b c */\n", "/* a b\n * d */\n") != null);
    // Splitting `+ +` into `++` changes tokens.
    try std.testing.expect(try check(arena, "a + +b;", "a ++b;") != null);
}
