//! Inactive preprocessor regions for `mc lsp`: which lines of a document
//! are excluded by `#if`/`#ifdef`/`#ifndef`/`#elif`/`#else` under the
//! project's defines, include dirs and tcc's predefined macros.
//!
//! The answer comes from tcc's own preprocessor, not from a separate
//! evaluator. `buildProbe` turns the document into a *probe*: every
//! preprocessor line is kept (so `#define`, `#undef`, `#include` and
//! `#pragma push_macro` still shape the macro table exactly as in a real
//! compile), every other byte is blanked, and right after each conditional
//! directive a `#warning mc-probe <k>` line is inserted, followed by a
//! `#line` that restores the document's numbering. diagnostics.zig runs it
//! through libtcc preprocess-only (no output, see `probe` there): the
//! warnings that fire name the segments tcc kept, and the rest were skipped.
//!
//! The pure parts (probe text, turning the fired warnings into line
//! regions, region lookups) live here so they can be unit tested without
//! libtcc.

const std = @import("std");
const ctoken = @import("cparse").ctoken;

/// A run of inactive lines, 0-based and inclusive.
pub const Region = struct { start_line: u32, end_line: u32 };

/// A conditional directive (`#if` ... `#endif`), by line span.
const Cond = struct { first_line: u32, last_line: u32 };

pub const Probe = struct {
    /// The source to preprocess.
    text: [:0]const u8,
    /// Conditional directives in order. Segment `k` (1-based, the number in
    /// `#warning mc-probe k`) is the run of lines after `conds[k-1]` up to
    /// the next conditional; segment 0, before the first one, is always
    /// active and has no probe.
    conds: []const Cond,
    /// Lines in the document.
    line_count: u32,
    /// Hash of the preprocessor lines the probe keeps, in order. Which
    /// branches tcc takes depends only on them (and on the headers and
    /// defines), not on the code in between or on line numbers, so a run's
    /// result can be reused while the key stays the same.
    key: u64,
};

pub const marker = "#warning mc-probe ";

const conditionals = std.StaticStringMap(void).initComptime(.{
    .{"if"}, .{"ifdef"}, .{"ifndef"}, .{"elif"}, .{"elifdef"}, .{"elifndef"}, .{"else"}, .{"endif"},
});

/// Directives that would add messages or renumber lines; they don't affect
/// which branches are taken, so the probe drops them.
const dropped = std.StaticStringMap(void).initComptime(.{
    .{"error"}, .{"warning"}, .{"line"},
});

/// The name of the directive in a `#...` token (`if`, `define`, ...).
fn directiveName(text: []const u8) []const u8 {
    var i: usize = 1;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
    const start = i;
    while (i < text.len and ctoken.isIdentChar(text[i])) i += 1;
    return text[start..i];
}

/// Append `src` with everything but newlines replaced by spaces.
fn appendBlank(out: *std.ArrayList(u8), arena: std.mem.Allocator, src: []const u8) !void {
    for (src) |c| try out.append(arena, if (c == '\n') '\n' else ' ');
}

/// Build the probe for `text`, compiled under the file name `name` (already
/// safe for a `#line` string: forward slashes, no quotes). Returns null when
/// the document has no conditional directives (nothing can be inactive).
pub fn buildProbe(arena: std.mem.Allocator, name: []const u8, text: []const u8) !?Probe {
    const lexed = try ctoken.tokenize(arena, text);
    const lines = try ctoken.LineMap.init(arena, text);
    var out: std.ArrayList(u8) = .empty;
    var conds: std.ArrayList(Cond) = .empty;
    // `__TCC_PP__` is predefined in preprocess-only mode but not when
    // compiling; drop it so `#ifdef __TCC_PP__` answers as in a compile.
    try out.print(arena, "#undef __TCC_PP__\n#line 1 \"{s}\"\n", .{name});
    var hash = std.hash.Wyhash.init(0);
    var at: usize = 0;
    for (lexed.tokens) |t| {
        if (t.kind != .directive) continue;
        try appendBlank(&out, arena, text[at..t.start]);
        at = t.end;
        const d = t.text(text);
        const dname = directiveName(d);
        if (dropped.has(dname)) {
            try appendBlank(&out, arena, d);
            continue;
        }
        try out.appendSlice(arena, d);
        hash.update(d);
        hash.update("\x00");
        if (!conditionals.has(dname)) continue;
        const last_line = lines.lineOf(t.end);
        try conds.append(arena, .{ .first_line = lines.lineOf(t.start), .last_line = last_line });
        // The probe and a `#line` naming the next line (1-based).
        try out.print(arena, "\n" ++ marker ++ "{d}\n#line {d}", .{ conds.items.len, last_line + 2 });
    }
    if (conds.items.len == 0) return null;
    try appendBlank(&out, arena, text[at..]);
    try out.append(arena, '\n');
    return .{
        .text = try out.toOwnedSliceSentinel(arena, 0),
        .conds = try conds.toOwnedSlice(arena),
        .line_count = @intCast(lines.starts.len),
        .key = hash.final(),
    };
}

/// The segment number a tcc message reports as reached, if it is a probe.
pub fn firedSegment(message: []const u8) ?u32 {
    const i = std.mem.indexOf(u8, message, marker) orelse return null;
    var j = i + marker.len;
    const start = j;
    while (j < message.len and std.ascii.isDigit(message[j])) j += 1;
    return std.fmt.parseInt(u32, message[start..j], 10) catch null;
}

/// How many segment probes a run got to: all of them, or, when it stopped
/// at an error on 0-based document line `abort_line`, those placed before
/// that line.
pub fn reachedCount(probe: Probe, abort_line: ?u32) u32 {
    const a = abort_line orelse return @intCast(probe.conds.len);
    var n: u32 = 0;
    for (probe.conds) |c| {
        if (c.last_line >= a) break;
        n += 1;
    }
    return n;
}

/// Inactive regions from a probe run. `fired[k]` is true when segment `k`'s
/// warning was reported (index 0 is unused). Only segments `1..reached`
/// were reached (see `reachedCount`); the rest count as active.
pub fn regions(arena: std.mem.Allocator, probe: Probe, fired: []const bool, reached: u32) ![]Region {
    const n = probe.conds.len;
    std.debug.assert(fired.len == n + 1);
    // inactive[k] for segments 0..n.
    const inactive = try arena.alloc(bool, n + 1);
    inactive[0] = false;
    for (1..n + 1) |k| inactive[k] = k <= reached and !fired[k];
    // Mark lines, then collect runs.
    const marks = try arena.alloc(bool, probe.line_count);
    @memset(marks, false);
    for (1..n + 1) |k| {
        if (!inactive[k]) continue;
        const first = probe.conds[k - 1].last_line + 1;
        const last = if (k < n) probe.conds[k].first_line else probe.line_count;
        var l = first;
        while (l < last and l < probe.line_count) : (l += 1) marks[l] = true;
        // A conditional nested in a skipped region (both neighbours
        // inactive) is part of the region too.
        if (k < n and inactive[k + 1]) {
            var c = probe.conds[k].first_line;
            while (c <= probe.conds[k].last_line and c < probe.line_count) : (c += 1) marks[c] = true;
        }
    }
    var out: std.ArrayList(Region) = .empty;
    var l: u32 = 0;
    while (l < probe.line_count) : (l += 1) {
        if (!marks[l]) continue;
        const start = l;
        while (l + 1 < probe.line_count and marks[l + 1]) l += 1;
        try out.append(arena, .{ .start_line = start, .end_line = l });
    }
    return out.toOwnedSlice(arena);
}

/// Whether 0-based `line` lies in one of `rs` (sorted, disjoint).
pub fn contains(rs: []const Region, line: u32) bool {
    var lo: usize = 0;
    var hi: usize = rs.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (rs[mid].end_line < line) {
            lo = mid + 1;
        } else if (rs[mid].start_line > line) {
            hi = mid;
        } else return true;
    }
    return false;
}

pub fn eql(a: []const Region, b: []const Region) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x.start_line != y.start_line or x.end_line != y.end_line) return false;
    return true;
}

// ── tests ───────────────────────────────────────────────────────────────────

test "buildProbe keeps directives, blanks code and probes each branch" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        "#include \"a.h\"\n" ++ // 0
        "int x; /* c */\n" ++ // 1
        "#ifdef A\n" ++ // 2
        "int a;\n" ++ // 3
        "#error no\n" ++ // 4
        "#else\n" ++ // 5
        "int b;\n" ++ // 6
        "#endif\n"; // 7
    const p = (try buildProbe(arena, "D:/p/m.c", text)).?;
    try std.testing.expectEqual(@as(usize, 3), p.conds.len);
    try std.testing.expectEqual(@as(u32, 9), p.line_count);
    try std.testing.expectEqualStrings(
        "#undef __TCC_PP__\n#line 1 \"D:/p/m.c\"\n" ++
            "#include \"a.h\"\n" ++
            "              \n" ++
            "#ifdef A\n#warning mc-probe 1\n#line 4\n" ++
            "      \n" ++
            "         \n" ++
            "#else\n#warning mc-probe 2\n#line 7\n" ++
            "      \n" ++
            "#endif\n#warning mc-probe 3\n#line 9\n\n",
        p.text,
    );
    try std.testing.expectEqual(@as(?Probe, null), try buildProbe(arena, "m.c", "int x;\n#define A 1\n"));

    // Edited code and moved lines keep the key; a changed directive doesn't.
    const moved = (try buildProbe(arena, "D:/p/m.c", "\n" ++ text ++ "int more;\n")).?;
    try std.testing.expectEqual(p.key, moved.key);
    const other = (try buildProbe(arena, "D:/p/m.c", "#ifdef B\n#endif\n")).?;
    try std.testing.expect(other.key != p.key);
}

test "buildProbe keeps multi-line directives whole" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const p = (try buildProbe(arena, "m.c", "#if A && \\\n    B\nx\n#endif")).?;
    try std.testing.expectEqual(@as(u32, 0), p.conds[0].first_line);
    try std.testing.expectEqual(@as(u32, 1), p.conds[0].last_line);
    try std.testing.expect(std.mem.indexOf(u8, p.text, "#if A && \\\n    B\n#warning mc-probe 1\n#line 3\n \n#endif\n#warning mc-probe 2\n#line 5") != null);
}

test "regions: skipped branches, nested conditionals and early abort" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text =
        "int a;\n" ++ // 0
        "#if 0\n" ++ // 1  cond 1 -> seg 1
        "dead;\n" ++ // 2
        "#ifdef X\n" ++ // 3  cond 2 -> seg 2
        "deader;\n" ++ // 4
        "#endif\n" ++ // 5  cond 3 -> seg 3
        "dead2;\n" ++ // 6
        "#else\n" ++ // 7  cond 4 -> seg 4
        "live;\n" ++ // 8
        "#endif\n" ++ // 9  cond 5 -> seg 5
        "tail;\n"; // 10
    const p = (try buildProbe(arena, "m.c", text)).?;
    // tcc reached segments 4 and 5 only.
    const fired = [_]bool{ false, false, false, false, true, true };
    const rs = try regions(arena, p, &fired, reachedCount(p, null));
    try std.testing.expectEqual(@as(usize, 1), rs.len);
    try std.testing.expectEqual(Region{ .start_line = 2, .end_line = 6 }, rs[0]);
    try std.testing.expect(contains(rs, 4));
    try std.testing.expect(!contains(rs, 1));
    try std.testing.expect(!contains(rs, 7));

    // An error on line 3 (say, a bad include): segments probed at or after
    // it are unknown, so only line 2 is reported.
    const early = [_]bool{ false, false, false, false, false, false };
    try std.testing.expectEqual(@as(u32, 1), reachedCount(p, 3));
    const partial = try regions(arena, p, &early, reachedCount(p, 3));
    try std.testing.expectEqual(@as(usize, 1), partial.len);
    try std.testing.expectEqual(Region{ .start_line = 2, .end_line = 2 }, partial[0]);
}

test "firedSegment reads the probe number from a tcc message" {
    try std.testing.expectEqual(@as(?u32, 12), firedSegment("D:/p/m.c:4: warning: #warning mc-probe 12"));
    try std.testing.expectEqual(@as(?u32, null), firedSegment("m.c:4: warning: #warning hello"));
}
