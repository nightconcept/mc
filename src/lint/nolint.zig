//! clang-tidy's suppression comments:
//!
//! - `NOLINT` on a line suppresses findings on that line,
//! - `NOLINTNEXTLINE` on the line before,
//! - `NOLINTBEGIN` ... `NOLINTEND` everything between them,
//!
//! each optionally followed by a check list in parentheses, `NOLINT(a, b-*)`,
//! with the same globs as `Checks`. Without a list they suppress every
//! check. Like clang-tidy, the markers are found anywhere in the line's text
//! (in practice, in a comment), and a `NOLINTBEGIN` must be closed by a
//! `NOLINTEND` with the same check list; an unmatched one is an error
//! (`clang-tidy-nolint`). Compiler errors are never suppressed.

const std = @import("std");
const config = @import("config.zig");

pub const Kind = enum { line, next_line, begin, end };

const Marker = struct {
    kind: Kind,
    /// 0-based line.
    line: u32,
    offset: u32,
    /// The text between the parentheses; null for "all checks".
    checks: ?[]const u8,
    globs: config.GlobList,
};

const Region = struct { first: u32, last: u32, globs: ?config.GlobList };

pub const Unmatched = struct { offset: u32, message: []const u8 };

pub const LineMark = struct { line: u32, globs: ?config.GlobList };

pub const Suppressions = struct {
    /// Line markers (NOLINT, NOLINTNEXTLINE resolved to their target line).
    lines: []const LineMark,
    regions: []const Region,
    unmatched: []const Unmatched,

    pub fn suppressed(self: *const Suppressions, line: u32, check: []const u8) bool {
        for (self.lines) |l| {
            if (l.line != line) continue;
            if (l.globs) |g| {
                if (g.contains(check)) return true;
            } else return true;
        }
        for (self.regions) |r| {
            if (line < r.first or line > r.last) continue;
            if (r.globs) |g| {
                if (g.contains(check)) return true;
            } else return true;
        }
        return false;
    }
};

pub fn scan(arena: std.mem.Allocator, text: []const u8) !Suppressions {
    var markers: std.ArrayList(Marker) = .empty;
    var line: u32 = 0;
    var line_start: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, "NOLINT")) |at| {
        while (std.mem.indexOfScalarPos(u8, text, line_start, '\n')) |nl| {
            if (nl >= at) break;
            line += 1;
            line_start = nl + 1;
        }
        var p = at + "NOLINT".len;
        var kind: Kind = .line;
        if (std.mem.startsWith(u8, text[p..], "NEXTLINE")) {
            kind = .next_line;
            p += "NEXTLINE".len;
        } else if (std.mem.startsWith(u8, text[p..], "BEGIN")) {
            kind = .begin;
            p += "BEGIN".len;
        } else if (std.mem.startsWith(u8, text[p..], "END")) {
            kind = .end;
            p += "END".len;
        }
        var checks: ?[]const u8 = null;
        if (p < text.len and text[p] == '(') {
            const line_end = std.mem.indexOfScalarPos(u8, text, p, '\n') orelse text.len;
            if (std.mem.indexOfScalarPos(u8, text[0..line_end], p, ')')) |close| {
                checks = text[p + 1 .. close];
                p = close + 1;
            }
        }
        try markers.append(arena, .{
            .kind = kind,
            .line = line,
            .offset = @intCast(at),
            .checks = checks,
            .globs = if (checks) |c| try config.GlobList.parse(arena, c) else .{},
        });
        i = p;
    }

    var lines: std.ArrayList(LineMark) = .empty;
    var regions: std.ArrayList(Region) = .empty;
    var unmatched: std.ArrayList(Unmatched) = .empty;
    var open: std.ArrayList(Marker) = .empty;
    for (markers.items) |m| {
        const globs: ?config.GlobList = if (m.checks != null) m.globs else null;
        switch (m.kind) {
            .line => try lines.append(arena, .{ .line = m.line, .globs = globs }),
            .next_line => try lines.append(arena, .{ .line = m.line + 1, .globs = globs }),
            .begin => try open.append(arena, m),
            .end => {
                // The innermost BEGIN with the same check list.
                var k = open.items.len;
                const found = while (k > 0) {
                    k -= 1;
                    if (sameChecks(open.items[k].checks, m.checks)) break k;
                } else null;
                if (found) |f| {
                    const b = open.orderedRemove(f);
                    try regions.append(arena, .{ .first = b.line, .last = m.line, .globs = globs });
                } else {
                    try unmatched.append(arena, .{ .offset = m.offset, .message = "unmatched 'NOLINTEND' comment without a previous 'NOLINTBEGIN' comment" });
                }
            },
        }
    }
    for (open.items) |b| {
        try unmatched.append(arena, .{ .offset = b.offset, .message = "unmatched 'NOLINTBEGIN' comment without a subsequent 'NOLINTEND' comment" });
    }
    return .{ .lines = lines.items, .regions = regions.items, .unmatched = unmatched.items };
}

fn sameChecks(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, std.mem.trim(u8, a.?, " "), std.mem.trim(u8, b.?, " "));
}

test "NOLINT, NOLINTNEXTLINE, check lists and BEGIN/END regions" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const s = try scan(arena_state.allocator(),
        \\a; // NOLINT
        \\b; // NOLINT(bugprone-*, -bugprone-macro-parentheses)
        \\// NOLINTNEXTLINE(readability-braces-around-statements)
        \\c;
        \\/* NOLINTBEGIN(cert-err33-c) */
        \\d;
        \\/* NOLINTEND(cert-err33-c) */
        \\e; // NOLINTEND
        \\// NOLINTBEGIN
    );
    try std.testing.expect(s.suppressed(0, "anything"));
    try std.testing.expect(s.suppressed(1, "bugprone-suspicious-semicolon"));
    try std.testing.expect(!s.suppressed(1, "bugprone-macro-parentheses"));
    try std.testing.expect(!s.suppressed(2, "readability-braces-around-statements"));
    try std.testing.expect(s.suppressed(3, "readability-braces-around-statements"));
    try std.testing.expect(!s.suppressed(3, "cert-err33-c"));
    try std.testing.expect(s.suppressed(5, "cert-err33-c"));
    try std.testing.expect(!s.suppressed(5, "bugprone-x"));
    try std.testing.expect(!s.suppressed(7, "cert-err33-c"));
    try std.testing.expectEqual(@as(usize, 2), s.unmatched.len);
    try std.testing.expect(std.mem.startsWith(u8, s.unmatched[0].message, "unmatched 'NOLINTEND'"));
    try std.testing.expect(std.mem.startsWith(u8, s.unmatched[1].message, "unmatched 'NOLINTBEGIN'"));
}
