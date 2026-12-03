//! Breaking comments (ReflowComments) and string literals
//! (BreakStringLiterals) that run past the column limit, the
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
    return commentSplitDeco(text, col, limit, tab_width, false);
}

/// `commentSplit`; with `star_decoration` (a block comment whose decoration
/// ends in `*`) the blanks after the split stay with the next line.
fn commentSplitDeco(text: []const u8, col: u32, limit: u32, tab_width: u32, star_decoration: bool) ?Split {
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
    if (!star_decoration) {
        while (after < text.len and isBlank(text[after])) after += 1;
    }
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

// ---------------------------------------------------------------------------
// Block comments (ReflowComments): clang-format's BreakableBlockComment and
// the reflowing loop of ContinuationIndenter::breakProtrudingToken. Every
// continuation line is re-indented (`*` decorations under the `*` of `/*`,
// other lines moved with the comment); lines past the limit are broken at a
// blank, and once a line was broken the next ones are reflowed into it.

/// A row of a block comment as printed: its column relative to the
/// comment's start column, and its text.
pub const Row = struct { off: i32, text: []const u8 };

pub const BlockParams = struct {
    /// Column of the `/*` in the output, and in the original.
    start_col: u32,
    orig_col: u32,
    /// The comment starts its (unwrapped) line.
    first_in_line: bool,
    /// Column limit (0: none).
    limit: u32,
    /// Columns after the comment that cannot be broken from it.
    tail: u32 = 0,
    /// In a directive: a `\` ending a line is not content (the rows get
    /// theirs back when printed).
    in_pp: bool = false,
    tab_width: u32,
    penalty_break: u32,
    penalty_excess: u32,
    /// Break and reflow lines (ReflowComments: Always); false only
    /// re-indents (IndentOnly).
    reflow: bool = true,
};

pub const BlockResult = struct {
    penalty: u32,
    /// Column after the comment's last row (before the tail).
    end_col: u32,
    /// A line break was inserted.
    broken: bool,
    /// The printed rows (when asked for).
    rows: []const Row = &.{},
};

const blanks = " \t\x0b\x0c\r";

fn isBlankC(c: u8) bool {
    return std.mem.indexOfScalar(u8, blanks, c) != null;
}

fn trimStartBlanks(s: []const u8) []const u8 {
    return std.mem.trimStart(u8, s, blanks);
}

/// The comment's lines as clang-format's BreakableBlockComment sees them.
const BlockModel = struct {
    lines: []const []const u8,
    content: [][]const u8,
    content_col: []i32,
    decoration: []const u8,
    decoration_col: i32,
    indent_at_break: u32,
    last_needs_decoration: bool,
    p: BlockParams,

    fn init(a: std.mem.Allocator, text: []const u8, p: BlockParams) error{OutOfMemory}!BlockModel {
        const body = text[2 .. text.len - 2];
        var lines: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, body, '\n');
        while (it.next()) |l| try lines.append(a, if (l.len > 0 and l[l.len - 1] == '\r' and it.index != null) l[0 .. l.len - 1] else l);
        const n = lines.items.len;
        var m: BlockModel = .{
            .lines = lines.items,
            .content = try a.alloc([]const u8, n),
            .content_col = try a.alloc(i32, n),
            .decoration = "* ",
            .decoration_col = @as(i32, @intCast(p.start_col)) + 1,
            .indent_at_break = 0,
            .last_needs_decoration = true,
            .p = p,
        };
        const delta: i32 = @as(i32, @intCast(p.start_col)) - @as(i32, @intCast(p.orig_col));
        m.content[0] = m.lines[0];
        m.content_col[0] = @as(i32, @intCast(p.start_col)) + 2;
        for (1..n) |i| {
            // adjustWhitespace: trailing blanks of the line before and
            // leading blanks of this one are not content.
            const prev = m.lines[i - 1];
            const prev_start = @intFromPtr(m.content[i - 1].ptr) - @intFromPtr(prev.ptr);
            var eop: usize = prev.len;
            if (p.in_pp and eop > 0 and prev[eop - 1] == '\\') eop -= 1;
            while (eop > 0 and isBlankC(prev[eop - 1])) eop -= 1;
            m.content[i - 1] = prev[prev_start..@max(prev_start, eop)];
            const line = m.lines[i];
            var sol: usize = 0;
            while (sol < line.len and isBlankC(line[sol])) sol += 1;
            m.content[i] = line[sol..];
            m.content_col[i] = @as(i32, @intCast(width(line[0..sol], 0, p.tab_width))) + delta;
        }
        if (n >= 2 and std.mem.startsWith(u8, m.content[1], "**") and m.content_col[1] == @as(i32, @intCast(p.start_col))) {
            m.decoration_col = @intCast(p.start_col);
        }
        if (n == 1 and !p.first_in_line) m.decoration = "";
        var i: usize = 1;
        while (i < n and m.decoration.len > 0) : (i += 1) {
            const t = m.content[i];
            if (i + 1 == n) {
                if (t.len == 0) break;
            } else if (t.len > 0 and std.mem.startsWith(u8, m.decoration, t)) continue;
            while (!std.mem.startsWith(u8, t, m.decoration)) m.decoration = m.decoration[0 .. m.decoration.len - 1];
        }
        var iab: i32 = m.content_col[0] + 1;
        for (1..n) |j| {
            if (m.content[j].len == 0) {
                if (j + 1 == n) {
                    m.last_needs_decoration = false;
                    if (n >= 2 and m.decoration.len > 0) m.content_col[j] = m.decoration_col;
                } else if (m.decoration.len == 0) m.content_col[j] = 0;
                continue;
            }
            const dsz = if (std.mem.startsWith(u8, m.decoration, m.content[j])) m.content[j].len else m.decoration.len;
            if (dsz > 0) m.content_col[j] = m.decoration_col + @as(i32, @intCast(dsz));
            m.content[j] = m.content[j][dsz..];
            if (!std.mem.startsWith(u8, m.decoration, m.content[j])) iab = @min(iab, @max(0, m.content_col[j]));
        }
        m.indent_at_break = @intCast(@max(iab, @as(i32, @intCast(m.decoration.len))));
        return m;
    }

    fn count(m: *const BlockModel) usize {
        return m.lines.len;
    }

    fn rangeLen(m: *const BlockModel, i: usize, off: usize, len: usize, col: u32) u32 {
        const c = m.content[i];
        const a = @min(off, c.len);
        return width(c[a..@min(c.len, a + len)], col, m.p.tab_width);
    }

    fn remaining(m: *const BlockModel, i: usize, off: usize, col: u32) u32 {
        const c = m.content[i];
        var len = m.p.tail + width(c[@min(off, c.len)..], col, m.p.tab_width);
        if (i + 1 == m.count()) {
            len += 2;
            if (off >= c.len and std.mem.startsWith(u8, std.mem.trimStart(u8, m.lines[i], " \t\n\x0b\x0c\r"), m.decoration)) {
                len -|= @intCast(m.decoration.len);
            }
        }
        return len;
    }

    fn contentStart(m: *const BlockModel, i: usize, brk: bool) u32 {
        if (brk) return m.indent_at_break;
        return @intCast(@max(0, m.content_col[i]));
    }

    fn isPragma(c: []const u8) bool {
        return std.mem.startsWith(u8, c, " IWYU pragma:");
    }

    fn split(m: *const BlockModel, i: usize, off: usize, limit: u32, col: u32) ?Split {
        if (!m.p.reflow or isPragma(m.content[i])) return null;
        const c = m.content[i];
        return commentSplitDeco(c[@min(off, c.len)..], col, limit, m.p.tab_width, std.mem.endsWith(u8, m.decoration, "*"));
    }

    fn mayReflow(m: *const BlockModel, i: usize) bool {
        if (i == 0 or !m.p.reflow) return false;
        var indent_content = m.content[i];
        const lt = trimStartBlanks(m.lines[i]);
        if (std.mem.startsWith(u8, lt, "*")) indent_content = lt[1..];
        return !isPragma(indent_content) and mayReflowContent(m.content[i]);
    }

    fn reflowSplit(m: *const BlockModel, i: usize) ?Split {
        if (!m.mayReflow(i)) return null;
        const c = m.content[i];
        var t: usize = 0;
        while (t < c.len and isBlankC(c[t])) t += 1;
        return .{ .start = 0, .len = if (t == c.len) 0 else t };
    }
};

fn isPunct(c: u8) bool {
    return c > 0x20 and c < 0x7f and !std.ascii.isAlphanumeric(c);
}

fn mayReflowContent(c0: []const u8) bool {
    const c = std.mem.trim(u8, c0, blanks);
    for ([_][]const u8{ "@", "\\", "TODO", "FIXME", "XXX", "-# ", "- ", "+ ", "* " }) |pre| {
        if (std.mem.startsWith(u8, c, pre)) return false;
    }
    // A numbered list item: `1. `, `12. `.
    if (c.len >= 3 and c[0] >= '1' and c[0] <= '9') {
        if (c[1] == '.' and c[2] == ' ') return false;
        if (c.len >= 4 and std.ascii.isDigit(c[1]) and c[2] == '.' and c[3] == ' ') return false;
    }
    return c.len >= 2 and !std.mem.endsWith(u8, c, "\\") and (!isPunct(c[0]) or !isPunct(c[1]));
}

/// Whether a comment switches formatting off or on (left alone).
pub fn switchesFormatting(text: []const u8) bool {
    if (text.len < 2) return false;
    const c = std.mem.trimStart(u8, text[2..], " \t\n\x0b\x0c\r");
    return std.mem.startsWith(u8, c, "clang-format on") or std.mem.startsWith(u8, c, "clang-format off");
}

/// Collects the printed rows while the loop runs.
const RowBuilder = struct {
    a: std.mem.Allocator,
    m: *const BlockModel,
    rows: std.ArrayList(Row) = .empty,
    cur: std.ArrayList(u8) = .empty,
    cur_col: i32 = 0,
    line: usize = 0,
    emitted: usize = 0,

    fn flushTo(b: *RowBuilder, upto: usize) error{OutOfMemory}!void {
        const c = b.m.content[b.line];
        const to = @min(upto, c.len);
        if (to > b.emitted) try b.cur.appendSlice(b.a, c[b.emitted..to]);
        b.emitted = @max(b.emitted, to);
    }

    fn newRow(b: *RowBuilder, col: i32, prefix: []const u8) error{OutOfMemory}!void {
        try b.rows.append(b.a, .{ .off = b.cur_col, .text = b.cur.items });
        b.cur = .empty;
        b.cur_col = col;
        try b.cur.appendSlice(b.a, prefix);
    }

    fn compress(b: *RowBuilder, tail: usize, s: Split) error{OutOfMemory}!void {
        try b.flushTo(tail + s.start);
        try b.cur.append(b.a, ' ');
        b.emitted = tail + s.start + s.len;
    }

    fn insertBreak(b: *RowBuilder, tail: usize, s: Split) error{OutOfMemory}!void {
        const m = b.m;
        var prefix = m.decoration;
        var indent = m.indent_at_break;
        if (b.line + 1 == m.count() and m.content[b.line].len -| tail == s.start + s.len) {
            prefix = "";
            if (indent >= 2) indent -= 2;
        }
        try b.flushTo(tail + s.start);
        try b.newRow(@as(i32, @intCast(indent)) - @as(i32, @intCast(prefix.len)), prefix);
        b.emitted = tail + s.start + s.len;
    }

    /// Line `i` continues the current row after a blank.
    fn reflow(b: *RowBuilder, i: usize, off: usize) error{OutOfMemory}!void {
        try b.flushTo(b.m.content[b.line].len);
        try b.cur.append(b.a, ' ');
        b.line = i;
        b.emitted = off;
    }

    /// Line `i` starts a row of its own, re-indented and decorated.
    fn adapt(b: *RowBuilder, i: usize) error{OutOfMemory}!void {
        const m = b.m;
        try b.flushTo(m.content[b.line].len);
        var prefix = m.decoration;
        if (m.content[i].len == 0) {
            if (i + 1 == m.count()) {
                if (!m.last_needs_decoration) prefix = "";
            } else if (m.decoration.len > 0) prefix = prefix[0..1];
        } else if (m.content_col[i] == 1) {
            prefix = prefix[0..@min(1, prefix.len)];
        }
        try b.newRow(m.content_col[i] - @as(i32, @intCast(prefix.len)), prefix);
        b.line = i;
        b.emitted = 0;
    }

    fn finish(b: *RowBuilder) error{OutOfMemory}![]const Row {
        try b.flushTo(b.m.content[b.line].len);
        try b.cur.appendSlice(b.a, "*/");
        try b.rows.append(b.a, .{ .off = b.cur_col, .text = b.cur.items });
        const start: i32 = @intCast(b.m.p.start_col);
        for (b.rows.items) |*r| {
            r.off -= start;
            // No trailing blanks on rows that continue (an empty decorated
            // line is just `*`).
            if (r != &b.rows.items[b.rows.items.len - 1]) r.text = std.mem.trimEnd(u8, r.text, " \t");
        }
        b.rows.items[0].off = 0;
        return b.rows.items;
    }
};

fn blockPass(a: std.mem.Allocator, m: *const BlockModel, strict: bool, rows: ?*RowBuilder) error{OutOfMemory}!struct { penalty: u32, exceeded: bool, end_col: u32, broken: bool } {
    const p = m.p;
    const limit: u32 = if (p.limit == 0) std.math.maxInt(u32) / 2 else p.limit;
    _ = a;
    var exceeded = false;
    var broken = false;
    var reflow = false;
    var tail_off: usize = 0;
    var csc = m.contentStart(0, false);
    var rem = m.remaining(0, 0, csc);
    var penalty: u32 = 0;
    const n = m.count();
    for (0..n) |li| {
        var new_break_before = false;
        var try_reflow = reflow;
        while (csc + rem > limit) {
            const sp = m.split(li, tail_off, limit, csc) orelse {
                if (li + 1 < n) penalty +|= p.penalty_excess *| (csc + rem - limit);
                break;
            };
            const to_split = m.rangeLen(li, tail_off, sp.start, csc);
            const next = m.split(li, tail_off + sp.start + sp.len, limit, csc + to_split + 1);
            var to_next = if (next) |nx| m.rangeLen(li, tail_off, sp.start + sp.len + nx.start, csc) else m.remaining(li, tail_off, csc);
            to_next = to_next + 1 -| @as(u32, @intCast(sp.len));
            var cont = csc + to_next <= limit;
            var excess_pen: u32 = 0;
            if (!cont and !strict) {
                excess_pen = (csc + to_next - limit) *| p.penalty_excess;
                if (excess_pen < p.penalty_break) {
                    exceeded = true;
                    cont = true;
                }
            }
            if (cont) {
                try_reflow = true;
                if (rows) |b| try b.compress(tail_off, sp);
                csc += to_split + 1;
                penalty +|= excess_pen;
                tail_off += sp.start + sp.len;
                rem = m.remaining(li, tail_off, csc);
                continue;
            }
            csc = m.contentStart(li, true);
            const new_rem = m.remaining(li, tail_off + sp.start + sp.len, csc);
            if (new_rem >= rem) break;
            if (rows) |b| try b.insertBreak(tail_off, sp);
            penalty +|= p.penalty_break;
            tail_off += sp.start + sp.len;
            rem = new_rem;
            broken = true;
            new_break_before = true;
        }
        if (li + 1 == n) break;
        const nli = li + 1;
        if (new_break_before) try_reflow = true;
        if (try_reflow) {
            reflow = false;
            csc += rem + 1;
            if (m.reflowSplit(nli)) |sb| {
                tail_off = sb.start + sb.len;
                rem = m.remaining(nli, tail_off, csc);
                reflow = true;
                if (csc + rem > limit) {
                    if (m.split(nli, tail_off, limit, csc)) |sp| {
                        const to_split = m.rangeLen(nli, tail_off, sp.start, csc);
                        if (csc + to_split > limit) {
                            const excess_pen = (csc + to_split - limit) *| p.penalty_excess;
                            if (p.penalty_break < excess_pen) reflow = false;
                        }
                    } else reflow = false;
                }
            }
        }
        if (!reflow) {
            tail_off = 0;
            csc = m.contentStart(nli, false);
            rem = m.remaining(nli, 0, csc);
            if (rows) |b| try b.adapt(nli);
        } else {
            if (new_break_before) penalty -|= p.penalty_break;
            if (rows) |b| try b.reflow(nli, tail_off);
        }
    }
    return .{ .penalty = penalty, .exceeded = exceeded, .end_col = csc + rem -| p.tail, .broken = broken };
}

/// Lays out block comment `text` starting at column `p.start_col`
/// (ContinuationIndenter::handleEndOfLine for a block comment): the penalty
/// (without the excess of the last row), the column after it and, when
/// `want_rows`, the rows to print.
pub fn breakBlockComment(a: std.mem.Allocator, text: []const u8, p: BlockParams, want_rows: bool) error{OutOfMemory}!BlockResult {
    const limit: u32 = if (p.limit == 0) std.math.maxInt(u32) / 2 else p.limit;
    if (p.tail >= limit or switchesFormatting(text) or text.len < 4) {
        const nl = std.mem.lastIndexOfScalar(u8, text, '\n');
        const end = if (nl) |x| lex.columnAfter(text[x + 1 ..], 0, p.tab_width) else p.start_col + width(text, p.start_col, p.tab_width);
        return .{ .penalty = 0, .end_col = end, .broken = false };
    }
    const m = try BlockModel.init(a, text, p);
    var r = try blockPass(a, &m, false, null);
    var strict = false;
    if (r.exceeded) {
        const rs = try blockPass(a, &m, true, null);
        if (rs.penalty <= r.penalty) {
            strict = true;
            r = rs;
        }
    }
    var res: BlockResult = .{ .penalty = r.penalty, .end_col = r.end_col, .broken = r.broken };
    if (want_rows) {
        var b: RowBuilder = .{ .a = a, .m = &m };
        try b.cur.appendSlice(a, "/*");
        _ = try blockPass(a, &m, strict, &b);
        res.rows = try b.finish();
    }
    return res;
}

test "block comment rows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const base: BlockParams = .{ .start_col = 0, .orig_col = 0, .first_in_line = true, .limit = 80, .tab_width = 8, .penalty_break = 300, .penalty_excess = 1000000 };
    // Decorations go under the first star; a long line breaks and the next
    // one is reflowed into it.
    const r = try breakBlockComment(a, "/* Only enable HIDAPI support if you want to support Steam Controllers on iOS and tvOS */", base, true);
    try std.testing.expectEqual(@as(usize, 2), r.rows.len);
    try std.testing.expectEqualStrings("/* Only enable HIDAPI support if you want to support Steam Controllers on iOS", r.rows[0].text);
    try std.testing.expectEqualStrings("* and tvOS */", r.rows[1].text);
    try std.testing.expectEqual(@as(i32, 1), r.rows[1].off);
    var p2 = base;
    p2.start_col = 2;
    p2.orig_col = 0;
    const r2 = try breakBlockComment(a, "/*\n   * a\n   *\n   */", p2, true);
    try std.testing.expectEqual(@as(usize, 4), r2.rows.len);
    try std.testing.expectEqualStrings("* a", r2.rows[1].text);
    try std.testing.expectEqualStrings("*", r2.rows[2].text);
    try std.testing.expectEqualStrings("*/", r2.rows[3].text);
    try std.testing.expectEqual(@as(i32, 1), r2.rows[3].off);
}

// ---------------------------------------------------------------------------
// String literals (BreakStringLiterals): `"abc def"` past the limit becomes
// `"abc "` and `"def"` on the next line, at the literal's column.

/// Length of the encoding prefix and opening quote of a string literal this
/// can break (`"`, `u"`, `U"`, `u8"`, `L"`), or null.
pub fn stringPrefixLen(text: []const u8) ?usize {
    if (text.len < 2 or text[text.len - 1] != '"') return null;
    for ([_][]const u8{ "\"", "u8\"", "u\"", "U\"", "L\"" }) |p| {
        if (std.mem.startsWith(u8, text, p) and text.len >= p.len + 1) return p.len;
    }
    return null;
}

fn escapeLen(text: []const u8) usize {
    if (text.len < 2) return text.len;
    var n: usize = switch (text[1]) {
        'u' => 6,
        'U' => 10,
        'x' => blk: {
            var i: usize = 2;
            while (i < text.len and std.ascii.isHex(text[i])) i += 1;
            break :blk i;
        },
        '0'...'7' => blk: {
            var i: usize = 1;
            while (i < text.len and i < 4 and text[i] >= '0' and text[i] <= '7') i += 1;
            break :blk i;
        },
        else => 1 + (std.unicode.utf8ByteSequenceLength(text[1]) catch 1),
    };
    n = @min(n, text.len);
    return n;
}

/// Where to split string content `text` (starting at column `used`) so the
/// first part ends by `limit`: after the last blank, else after the last
/// `/`, else after the last punctuation, else as late as possible
/// (clang-format's getStringSplit). Returns the byte length of the first
/// part.
pub fn stringSplit(text: []const u8, used: u32, limit: u32, tab_width: u32) ?usize {
    if (text.len == 0 or limit <= used) return null;
    const max_split = limit - used;
    var chars: u32 = 0;
    var space: usize = 0;
    var slash: usize = 0;
    var word: usize = 0;
    var i: usize = 0;
    while (true) {
        var adv: usize = undefined;
        if (text[i] == '\\') {
            adv = escapeLen(text[i..]);
            chars += @intCast(adv);
        } else {
            adv = @min(text.len - i, std.unicode.utf8ByteSequenceLength(text[i]) catch 1);
            chars += width(text[i .. i + adv], used + chars, tab_width);
        }
        if (chars > max_split or text.len - i <= adv) break;
        if (isBlank(text[i])) space = i;
        if (text[i] == '/') slash = i;
        if (adv == 1 and !std.ascii.isAlphanumeric(text[i])) word = i;
        i += adv;
    }
    if (space != 0) return space + 1;
    if (slash != 0) return slash + 1;
    if (word != 0) return word + 1;
    if (i != 0) return i;
    return null;
}

pub const BrokenString = struct {
    penalty: u32,
    /// Column after the last piece (before the unbreakable tail).
    end_col: u32,
    broken: bool,
};

/// Breaks string literal `text` starting at column `col`; `tail` columns
/// that cannot be broken follow it. Offsets of the splits in `text` go to
/// `splits` when given.
pub fn breakString(text: []const u8, col: u32, limit: u32, tail: u32, tab_width: u32, penalty_break: u32, splits: ?*std.ArrayList(u32), arena: std.mem.Allocator) error{OutOfMemory}!BrokenString {
    const pre = stringPrefixLen(text) orelse return .{ .penalty = 0, .end_col = col + width(text, col, tab_width), .broken = false };
    const content = text[pre .. text.len - 1];
    const content_col = col + @as(u32, @intCast(pre));
    var csc = content_col;
    var off: usize = 0;
    var remaining = tail + 1 + width(content, csc, tab_width);
    var penalty: u32 = 0;
    var broken = false;
    while (csc + remaining > limit) {
        const sp = stringSplit(content[off..], csc, limit -| 1, tab_width) orelse break;
        const new_remaining = tail + 1 + width(content[off + sp ..], content_col, tab_width);
        if (new_remaining >= remaining) break;
        if (splits) |l| try l.append(arena, @intCast(pre + off + sp));
        penalty +|= penalty_break;
        off += sp;
        remaining = new_remaining;
        csc = content_col;
        broken = true;
    }
    return .{ .penalty = penalty, .end_col = csc + remaining - tail, .broken = broken };
}

test "string split" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var splits: std.ArrayList(u32) = .empty;
    const text = "\"  -b           compile with built-in memory and bounds checker (implies -g)\\n\"";
    const b = try breakString(text, 4, 80, 0, 8, 1000, &splits, arena);
    try std.testing.expect(b.broken);
    try std.testing.expectEqual(@as(usize, 1), splits.items.len);
    try std.testing.expectEqualStrings("\"  -b           compile with built-in memory and bounds checker (implies ", text[0..splits.items[0]]);
}
