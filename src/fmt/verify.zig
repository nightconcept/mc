//! The formatter's safety net: formatted text must lex to the same tokens as
//! the input. Whitespace may change; inside comments only whitespace may
//! change; directives must still start and end at the same tokens (so a
//! line break was not added or removed where it matters). When this check
//! fails the caller keeps the original text.

const std = @import("std");
const lex = @import("lex.zig");

pub const Mismatch = struct {
    /// Byte offsets of the first differing token in each text.
    before: u32,
    after: u32,
};

/// null when `before` and `after` have the same tokens.
pub fn check(arena: std.mem.Allocator, before: []const u8, after: []const u8) error{OutOfMemory}!?Mismatch {
    const a = try lex.tokenize(arena, before, 8);
    const b = try lex.tokenize(arena, after, 8);
    if (a.len != b.len) {
        const n = @min(a.len, b.len);
        for (0..n) |k| if (!same(before, a[k], after, b[k])) return .{ .before = a[k].start, .after = b[k].start };
        return .{ .before = if (n < a.len) a[n].start else @intCast(before.len), .after = if (n < b.len) b[n].start else @intCast(after.len) };
    }
    for (a, b) |x, y| if (!same(before, x, after, y)) return .{ .before = x.start, .after = y.start };
    return null;
}

fn same(sa: []const u8, a: lex.Token, sb: []const u8, b: lex.Token) bool {
    if (a.kind != b.kind) return false;
    const ta = a.text(sa);
    const tb = b.text(sb);
    switch (a.kind) {
        .line_comment, .block_comment, .pp_text => return eqlIgnoringSpace(ta, tb),
        else => return std.mem.eql(u8, ta, tb),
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
    // Splitting `+ +` into `++` changes tokens.
    try std.testing.expect(try check(arena, "a + +b;", "a ++b;") != null);
}
