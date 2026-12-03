//! Breaking comments that run past the column limit (ReflowComments), the
//! way clang-format's BreakableToken does: a comment is split at the last
//! blank that keeps a piece within the limit, and each continuation repeats
//! the comment's prefix (`// `) at the comment's column.

const std = @import("std");
const lex = @import("lex.zig");

/// Prefixes of line comments, longest first.
const line_prefixes = [_][]const u8{ "///<", "//!<", "///", "//!", "//:", "//" };

fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// A line comment as the formatter prints it: trailing blanks dropped and
/// at least `min_spaces` spaces after the `//` before a word.
pub fn normalizeLine(arena: std.mem.Allocator, s0: []const u8, min_spaces: u32) error{OutOfMemory}![]const u8 {
    const s = std.mem.trimEnd(u8, s0, " \t\r");
    const prefix = linePrefix(s);
    const rest = s[prefix.len..];
    if (min_spaces > 0 and rest.len > 0 and (std.ascii.isAlphanumeric(rest[0]) or rest[0] == '#')) {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, prefix);
        try out.appendNTimes(arena, ' ', min_spaces);
        try out.appendSlice(arena, rest);
        return out.items;
    }
    return s;
}

fn linePrefix(s: []const u8) []const u8 {
    if (std.mem.startsWith(u8, s, "////")) return "//";
    for (line_prefixes) |p| if (std.mem.startsWith(u8, s, p)) return p;
    return s[0..@min(s.len, 2)];
}

/// The prefix of a (normalized) line comment with the blanks after it.
pub fn linePrefixWithBlanks(s: []const u8) []const u8 {
    var n = linePrefix(s).len;
    while (n < s.len and s[n] == ' ') n += 1;
    return s[0..n];
}

fn width(s: []const u8, col: u32, tab_width: u32) u32 {
    return @intCast(lex.columnAfter(s, col, tab_width) - col);
}

pub const Split = struct { start: usize, len: usize };

fn numberedListAt(s: []const u8) bool {
    const t = std.mem.trimStart(u8, s, " \t");
    if (t.len < 2 or t[0] < '1' or t[0] > '9') return false;
    if (t[1] == '.') return true;
    return t.len >= 3 and std.ascii.isDigit(t[1]) and t[2] == '.';
}

/// Where to split `text` (comment content starting at `col`) to keep the
/// first part within `limit` (clang-format's getCommentSplit).
pub fn commentSplit(text: []const u8, col: u32, limit: u32, tab_width: u32) ?Split {
    if (limit <= col + 1) return null;
    const max_split = limit - col + 1;
    var max_bytes: usize = 0;
    var chars: u32 = 0;
    while (chars < max_split and max_bytes < text.len) {
        var n: usize = 1;
        if (text[max_bytes] >= 0xC0) {
            while (max_bytes + n < text.len and text[max_bytes + n] & 0xC0 == 0x80) n += 1;
        }
        chars += width(text[max_bytes .. max_bytes + n], col + chars, tab_width);
        max_bytes += n;
    }
    // (Searches backwards start before the given index, as LLVM's
    // StringRef::find_last_of does.)
    var space: ?usize = lastBlankBefore(text, max_bytes);
    while (space) |sp| {
        var lnb: ?usize = null;
        var j = sp;
        while (j > 0) {
            j -= 1;
            if (!isBlank(text[j])) {
                lnb = j;
                break;
            }
        }
        if (lnb != null and text[lnb.?] == '\\') {
            space = lastBlankBefore(text, lnb.?);
            continue;
        }
        if (numberedListAt(text[sp..])) {
            space = lastBlankBefore(text, sp);
            continue;
        }
        break;
    }
    const all_blank_before = if (space) |sp| blk: {
        for (text[0..sp]) |c| if (!isBlank(c)) break :blk false;
        break :blk true;
    } else true;
    if (space == null or all_blank_before) {
        var first: ?usize = null;
        for (text, 0..) |c, i| if (!isBlank(c)) {
            first = i;
            break;
        };
        if (first == null) return null;
        space = null;
        var i = @max(max_bytes, first.?);
        while (i < text.len) : (i += 1) if (isBlank(text[i])) {
            space = i;
            break;
        };
    }
    const sp = space orelse return null;
    if (sp == 0) return null;
    if (sp == 1 and text[0] == '*') return null;
    const before = std.mem.trimEnd(u8, text[0..sp], " \t");
    var after = sp;
    while (after < text.len and isBlank(text[after])) after += 1;
    return .{ .start = before.len, .len = after - before.len };
}

fn lastBlankBefore(text: []const u8, pos: usize) ?usize {
    var i = @min(pos, text.len);
    while (i > 0) {
        i -= 1;
        if (isBlank(text[i])) return i;
    }
    return null;
}

pub const Broken = struct {
    pieces: []const []const u8,
    penalty: u32,
    /// Column after the last piece.
    end_col: u32,
};

/// Breaks the (normalized) line comment `text` starting at column `col` so
/// its pieces end within `limit`. `pieces` is left empty when `arena` is
/// null (only the penalty is wanted).
pub fn breakLineComment(arena: ?std.mem.Allocator, text: []const u8, col: u32, limit: u32, tab_width: u32, penalty_break: u32, penalty_excess: u32) error{OutOfMemory}!Broken {
    const prefix = linePrefixWithBlanks(text);
    const content = std.mem.trimEnd(u8, text[prefix.len..], " \t");
    const prefix_w = width(prefix, col, tab_width);
    var pieces: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    if (arena) |a| try cur.appendSlice(a, prefix);
    var csc = col + prefix_w;
    var tail: usize = 0;
    var remaining = width(content, csc, tab_width);
    var penalty: u32 = 0;
    while (csc + remaining > limit) {
        const rest = content[tail..];
        const split = commentSplit(rest, csc, limit, tab_width) orelse break;
        const to_split = width(rest[0..split.start], csc, tab_width);
        const after = split.start + split.len;
        const next = commentSplit(rest[after..], csc + to_split + 1, limit, tab_width);
        var to_next = if (next) |n| width(rest[0 .. after + n.start], csc, tab_width) else width(rest, csc, tab_width);
        to_next = to_next + 1 -| @as(u32, @intCast(split.len));
        var cont = csc + to_next <= limit;
        if (!cont) {
            const excess = (csc + to_next - limit) *| penalty_excess;
            if (excess < penalty_break) {
                cont = true;
                penalty +|= excess;
            }
        }
        if (cont) {
            if (arena) |a| {
                try cur.appendSlice(a, rest[0..split.start]);
                try cur.append(a, ' ');
            }
            csc += to_split + 1;
            tail += after;
            remaining = width(content[tail..], csc, tab_width);
            continue;
        }
        const new_csc = col + prefix_w;
        const new_remaining = width(rest[after..], new_csc, tab_width);
        if (new_remaining >= remaining) break;
        if (arena) |a| {
            try cur.appendSlice(a, rest[0..split.start]);
            try pieces.append(a, cur.items);
            cur = .empty;
            try cur.appendSlice(a, prefix);
        }
        penalty +|= penalty_break;
        tail += after;
        csc = new_csc;
        remaining = new_remaining;
    }
    if (arena) |a| {
        try cur.appendSlice(a, content[tail..]);
        try pieces.append(a, cur.items);
    }
    const end_col = csc + remaining;
    if (end_col > limit) penalty +|= (end_col - limit) *| penalty_excess;
    return .{ .pieces = pieces.items, .penalty = penalty, .end_col = end_col };
}

test "line comment split" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const b = try breakLineComment(arena, "// boolean is cast to int* in doom. so to keep size the same, make boolean an int.", 0, 80, 8, 300, 1000000);
    try std.testing.expectEqual(@as(usize, 2), b.pieces.len);
    try std.testing.expectEqualStrings("// boolean is cast to int* in doom. so to keep size the same, make boolean an", b.pieces[0]);
    try std.testing.expectEqualStrings("// int.", b.pieces[1]);
}
