//! Fix-its: text edits attached to findings, as clang-tidy attaches them to
//! its diagnostics. `mc lint --fix` applies the fixes of the findings it
//! reports (`apply`), the language server offers them as quick fixes. A
//! check attaches a fix only where the edit is unambiguous and keeps the
//! code compiling; text helpers for building them live here too.

const std = @import("std");

/// Replace the bytes `start..end` of the file with `text` (an insertion
/// when `start == end`, a removal when `text` is empty).
pub const Edit = struct {
    start: u32,
    end: u32,
    text: []const u8 = "",
};

pub const Fix = struct {
    /// What the editor shows ("Add braces").
    title: []const u8,
    /// Non-overlapping edits, applied together.
    edits: []const Edit,
    /// `mc lint --fix` and the editor's "fix all" apply it: the fix
    /// clang-tidy attaches to the diagnostic itself. False for alternatives
    /// clang only offers in notes (`clang-diagnostic-parentheses`), which
    /// the editor lists and nothing applies on its own.
    auto: bool = true,
    /// The editor's preferred quick fix for the finding (false when the
    /// fix guesses the intent, as removing a suspicious `;` does).
    preferred: bool = true,
};

/// Do `a` and `b` edit the same text? Ranges that share bytes overlap; so
/// does an insertion strictly inside a replaced range. An insertion where
/// a removal starts or ends does not (it goes before, or after, it), and
/// neither do two insertions at one offset: as in clang-tidy, they go in
/// the order of their findings (nested `if`s closing two braces at once).
pub fn overlaps(a: []const Edit, b: []const Edit) bool {
    for (a) |x| for (b) |y| {
        if (x.start == x.end and y.start == y.end) {
            continue;
        } else if (x.start == x.end) {
            if (x.start > y.start and x.start < y.end) return true;
        } else if (y.start == y.end) {
            if (y.start > x.start and y.start < x.end) return true;
        } else if (x.start < y.end and y.start < x.end) return true;
    };
    return false;
}

fn editLess(_: void, a: Edit, b: Edit) bool {
    if (a.start != b.start) return a.start < b.start;
    return a.end < b.end;
}

/// `text` with `edits` applied (they must not overlap). Insertions at one
/// offset go in the order given (the sort is stable).
pub fn applyEdits(arena: std.mem.Allocator, text: []const u8, edits: []const Edit) ![]const u8 {
    const sorted = try arena.dupe(Edit, edits);
    std.mem.sort(Edit, sorted, {}, editLess);
    var out: std.ArrayList(u8) = .empty;
    var at: u32 = 0;
    for (sorted) |e| {
        std.debug.assert(e.start >= at and e.end >= e.start and e.end <= text.len);
        try out.appendSlice(arena, text[at..e.start]);
        try out.appendSlice(arena, e.text);
        at = e.end;
    }
    try out.appendSlice(arena, text[at..]);
    return out.items;
}

/// Which of `fixes` to apply, in order: each one that overlaps none taken
/// before it (clang-tidy's "this fix will not be applied because it
/// overlaps with another fix"; running again picks it up).
pub fn select(arena: std.mem.Allocator, fixes: []const []const Edit) ![]bool {
    const taken = try arena.alloc(bool, fixes.len);
    for (fixes, taken, 0..) |f, *t, k| {
        t.* = for (fixes[0..k], taken[0..k]) |g, gt| {
            if (gt and overlaps(f, g)) break false;
        } else true;
    }
    return taken;
}

/// What `apply` did.
pub const Applied = struct {
    text: []const u8,
    /// Per input fix: applied, or skipped because it overlaps an earlier one.
    taken: []const bool,
    count: u32,
};

/// Apply the fixes `select` takes.
pub fn apply(arena: std.mem.Allocator, text: []const u8, fixes: []const []const Edit) !Applied {
    const taken = try select(arena, fixes);
    var all: std.ArrayList(Edit) = .empty;
    var count: u32 = 0;
    for (fixes, taken) |f, t| {
        if (!t) continue;
        try all.appendSlice(arena, f);
        count += 1;
    }
    return .{ .text = try applyEdits(arena, text, all.items), .taken = taken, .count = count };
}

// ── text helpers for building fixes ─────────────────────────────────────────

/// The line break the file uses (CRLF when it has one).
pub fn eolOf(text: []const u8) []const u8 {
    return if (std.mem.indexOf(u8, text, "\r\n") != null) "\r\n" else "\n";
}

/// Offset of the first byte of the line holding `off`.
pub fn lineStart(text: []const u8, off: u32) u32 {
    var i = @min(off, @as(u32, @intCast(text.len)));
    while (i > 0 and text[i - 1] != '\n') i -= 1;
    return i;
}

/// Offset of the line break (`\r\n` or `\n`) ending the line holding
/// `off`, or the end of the text.
pub fn lineEnd(text: []const u8, off: u32) u32 {
    var i = off;
    while (i < text.len and text[i] != '\n') i += 1;
    if (i > 0 and i < text.len and text[i - 1] == '\r') i -= 1;
    return i;
}

/// The offset after the line break ending the line holding `off` (the
/// next line's start), or the end of the text.
pub fn nextLineStart(text: []const u8, off: u32) u32 {
    var i = off;
    while (i < text.len and text[i] != '\n') i += 1;
    return if (i < text.len) i + 1 else i;
}

/// The leading blanks of the line holding `off`.
pub fn indentOf(text: []const u8, off: u32) []const u8 {
    const s = lineStart(text, off);
    var e = s;
    while (e < text.len and (text[e] == ' ' or text[e] == '\t')) e += 1;
    return text[s..e];
}

/// Only spaces, tabs and line breaks in `text[a..b]` (no comment, no code).
pub fn blank(text: []const u8, a: u32, b: u32) bool {
    if (a > b) return false;
    for (text[a..b]) |c| if (c != ' ' and c != '\t' and c != '\r' and c != '\n') return false;
    return true;
}

/// Only spaces and tabs in `text[a..b]`.
pub fn hblank(text: []const u8, a: u32, b: u32) bool {
    if (a > b) return false;
    for (text[a..b]) |c| if (c != ' ' and c != '\t') return false;
    return true;
}

/// Is `off` the first non-blank byte of its line?
pub fn firstOnLine(text: []const u8, off: u32) bool {
    return hblank(text, lineStart(text, off), off);
}

// ── tests ───────────────────────────────────────────────────────────────────

test "overlaps: shared bytes and insertions inside, not insertions at one point" {
    const ins = struct {
        fn f(at: u32) [1]Edit {
            return .{.{ .start = at, .end = at, .text = "x" }};
        }
    }.f;
    const del: [1]Edit = .{.{ .start = 4, .end = 8 }};
    try std.testing.expect(!overlaps(&ins(3), &ins(3)));
    try std.testing.expect(!overlaps(&ins(3), &ins(4)));
    try std.testing.expect(overlaps(&ins(5), &del));
    try std.testing.expect(!overlaps(&ins(4), &del));
    try std.testing.expect(!overlaps(&ins(8), &del));
    try std.testing.expect(overlaps(&del, &.{.{ .start = 7, .end = 9 }}));
    try std.testing.expect(!overlaps(&del, &.{.{ .start = 8, .end = 9 }}));
}

test "apply: in order, skipping overlapping fixes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r = try apply(arena, "a = b + c;", &.{
        &.{ .{ .start = 4, .end = 4, .text = "(" }, .{ .start = 9, .end = 9, .text = ")" } },
        &.{.{ .start = 3, .end = 5, .text = "d" }},
        &.{.{ .start = 0, .end = 1, .text = "z" }},
        &.{.{ .start = 4, .end = 5, .text = "d" }},
    });
    // An insertion where a replacement starts goes before it.
    try std.testing.expectEqualStrings("z = (d + c);", r.text);
    try std.testing.expectEqualSlices(bool, &.{ true, false, true, true }, r.taken);
    const s = try apply(arena, "abc", &.{
        &.{.{ .start = 1, .end = 1, .text = "x" }},
        &.{.{ .start = 1, .end = 1, .text = "y" }},
        &.{.{ .start = 0, .end = 2, .text = "z" }},
    });
    try std.testing.expectEqualStrings("axybc", s.text);
    try std.testing.expectEqual(@as(u32, 2), s.count);
}

test "line helpers" {
    const t = "a\r\n    b c\r\nd";
    try std.testing.expectEqual(@as(u32, 3), lineStart(t, 8));
    try std.testing.expectEqual(@as(u32, 10), lineEnd(t, 8));
    try std.testing.expectEqual(@as(u32, 12), nextLineStart(t, 8));
    try std.testing.expectEqual(@as(u32, 13), lineEnd(t, 12));
    try std.testing.expectEqualStrings("    ", indentOf(t, 9));
    try std.testing.expectEqualStrings("\r\n", eolOf(t));
    try std.testing.expect(firstOnLine(t, 7) and !firstOnLine(t, 9));
}
