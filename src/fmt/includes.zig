//! SortIncludes: sort the `#include` lines of each include block, as
//! clang-format does before formatting. A block is a run of consecutive
//! include lines (IncludeBlocks: Preserve); Merge also joins runs separated
//! only by blank lines, and Regroup re-splits the merged run by category.
//! Lines are ordered by category priority, then by the include text;
//! duplicates are dropped. IncludeCategories are the preset's (LLVM's, or
//! Google's for Google and Chromium): custom categories are not read yet.

const std = @import("std");
const style_mod = @import("style.zig");
const Style = style_mod.Style;

const Line = struct {
    /// Without its line break.
    text: []const u8,
    /// `<a.h>` or `"a.h"`; null for other lines.
    name: ?[]const u8,
    blank: bool,
    priority: u32 = 0,
};

pub fn sort(arena: std.mem.Allocator, src: []const u8, path: []const u8, s: Style) error{OutOfMemory}![]const u8 {
    var lines: std.ArrayList(Line) = .empty;
    var ends: std.ArrayList([]const u8) = .empty;
    var pos: usize = 0;
    var off = false;
    while (pos < src.len) {
        const nl = std.mem.indexOfScalarPos(u8, src, pos, '\n');
        var end = nl orelse src.len;
        const line_end = if (nl) |n| n + 1 else src.len;
        if (end > pos and src[end - 1] == '\r') end -= 1;
        const text = src[pos..end];
        const trimmed = std.mem.trim(u8, text, " \t");
        if (std.mem.indexOf(u8, trimmed, "clang-format off") != null and isComment(trimmed)) off = true;
        if (std.mem.indexOf(u8, trimmed, "clang-format on") != null and isComment(trimmed)) off = false;
        const l: Line = .{ .text = text, .name = if (off) null else includeName(text), .blank = trimmed.len == 0 };
        try lines.append(arena, l);
        try ends.append(arena, src[end..line_end]);
        pos = line_end;
    }

    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, src.len);
    var i: usize = 0;
    var changed = false;
    // Only the first include block can hold the main header (clang-format's
    // CheckMainHeader).
    var first_block = true;
    while (i < lines.items.len) {
        if (lines.items[i].name == null) {
            try out.appendSlice(arena, lines.items[i].text);
            try out.appendSlice(arena, ends.items[i]);
            i += 1;
            continue;
        }
        // The block [i, j): includes, and with Merge/Regroup blank lines
        // between includes.
        var j = i;
        var last_include = i;
        while (j < lines.items.len) : (j += 1) {
            const l = lines.items[j];
            if (l.name != null) {
                last_include = j;
                continue;
            }
            if (l.blank and s.include_blocks != .preserve) continue;
            break;
        }
        j = last_include + 1;
        const block = lines.items[i..j];
        for (block) |*l| if (l.name) |n| {
            l.priority = priority(n, path, s, first_block);
        };
        first_block = false;
        var incs: std.ArrayList(Line) = .empty;
        for (block) |l| if (l.name != null) try incs.append(arena, l);
        const sorted = try arena.dupe(Line, incs.items);
        std.mem.sort(Line, sorted, s, lessThan);
        var result: std.ArrayList(Line) = .empty;
        for (sorted, 0..) |l, k| {
            if (k > 0 and std.mem.eql(u8, l.name.?, sorted[k - 1].name.?)) continue;
            if (s.include_blocks == .regroup and result.items.len > 0 and
                result.items[result.items.len - 1].priority != l.priority and result.items[result.items.len - 1].name != null)
            {
                try result.append(arena, .{ .text = "", .name = null, .blank = true });
            }
            try result.append(arena, l);
        }
        const nl = ends.items[i];
        const last_end = ends.items[j - 1];
        // Unchanged blocks are copied as they are.
        var same = result.items.len == block.len;
        if (same) for (result.items, block) |a, b| {
            if (!std.mem.eql(u8, a.text, b.text)) same = false;
        };
        if (same) {
            for (block, i..) |l, k| {
                try out.appendSlice(arena, l.text);
                try out.appendSlice(arena, ends.items[k]);
            }
        } else {
            changed = true;
            for (result.items, 0..) |l, k| {
                try out.appendSlice(arena, l.text);
                try out.appendSlice(arena, if (k + 1 == result.items.len) last_end else if (nl.len > 0) nl else "\n");
            }
        }
        i = j;
    }
    return if (changed) out.items else src;
}

fn isComment(t: []const u8) bool {
    return std.mem.startsWith(u8, t, "//") or std.mem.startsWith(u8, t, "/*");
}

fn lessThan(s: Style, a: Line, b: Line) bool {
    if (a.priority != b.priority) return a.priority < b.priority;
    if (s.sort_includes_ignore_case) {
        switch (std.ascii.orderIgnoreCase(a.name.?, b.name.?)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
    }
    return std.mem.order(u8, a.name.?, b.name.?) == .lt;
}

/// `<x.h>` / `"x.h"` of an include line.
fn includeName(line: []const u8) ?[]const u8 {
    var t = std.mem.trimStart(u8, line, " \t");
    if (!std.mem.startsWith(u8, t, "#")) return null;
    t = std.mem.trimStart(u8, t[1..], " \t");
    inline for (.{ "include_next", "include", "import" }) |w| {
        if (std.mem.startsWith(u8, t, w)) {
            t = std.mem.trimStart(u8, t[w.len..], " \t");
            if (t.len == 0) return null;
            const close: u8 = switch (t[0]) {
                '<' => '>',
                '"' => '"',
                else => return null,
            };
            const e = std.mem.indexOfScalarPos(u8, t, 1, close) orelse return null;
            return t[0 .. e + 1];
        }
    }
    return null;
}

/// The include's category priority under the preset's IncludeCategories;
/// 0 for the main header of a `.c` file.
fn priority(name: []const u8, path: []const u8, s: Style, check_main: bool) u32 {
    if (check_main and name[0] == '"' and isMainHeader(name, path)) return 0;
    const inner = name[1 .. name.len - 1];
    switch (s.based_on) {
        .google, .chromium => {
            if (name[0] == '<') {
                if (std.mem.startsWith(u8, inner, "ext/") and std.mem.endsWith(u8, inner, ".h")) return 2;
                if (std.mem.endsWith(u8, inner, ".h")) return 1;
                return 2;
            }
            return 3;
        },
        else => {
            if (name[0] == '"') {
                for ([_][]const u8{ "llvm/", "llvm-c/", "clang/", "clang-c/" }) |p| {
                    if (startsWithIgnoreCase(inner, p)) return 2;
                }
                for ([_][]const u8{ "gtest/", "gmock/", "isl/", "json/" }) |p| {
                    if (startsWithIgnoreCase(inner, p)) return 3;
                }
                return 1;
            }
            return 3;
        },
    }
}

fn startsWithIgnoreCase(s: []const u8, p: []const u8) bool {
    return s.len >= p.len and std.ascii.eqlIgnoreCase(s[0..p.len], p);
}

fn isMainHeader(name: []const u8, path: []const u8) bool {
    const base = std.fs.path.basename(path);
    if (!std.mem.endsWith(u8, base, ".c")) return false;
    var stem = base[0 .. base.len - 2];
    if (std.mem.endsWith(u8, stem, "Test")) stem = stem[0 .. stem.len - 4];
    const inc = std.fs.path.basename(name[1 .. name.len - 1]);
    const dot = std.mem.lastIndexOfScalar(u8, inc, '.') orelse inc.len;
    return std.ascii.eqlIgnoreCase(inc[0..dot], stem);
}

test "sorts each block, drops duplicates, keeps the main header first" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = Style.preset(.llvm);
    const src = "#include \"foo.h\"\n#include <stdio.h>\n#include \"b.h\"\n#include \"a.h\" // c\n#include \"b.h\"\n\n#include <z.h>\n#include <y.h>\nint x;\n";
    const out = try sort(arena, src, "src/foo.c", s);
    try std.testing.expectEqualStrings("#include \"foo.h\"\n#include \"a.h\" // c\n#include \"b.h\"\n#include <stdio.h>\n\n#include <y.h>\n#include <z.h>\nint x;\n", out);
    // Sorted input comes back unchanged (the same slice).
    try std.testing.expect(src.ptr != out.ptr);
    const again = try sort(arena, out, "src/foo.c", s);
    try std.testing.expect(again.ptr == out.ptr);
}

test "Google categories and Regroup" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = Style.preset(.google);
    const out = try sort(arena, "#include \"x.h\"\n\n#include <string>\n#include <stdio.h>\n", "a.c", s);
    try std.testing.expectEqualStrings("#include <stdio.h>\n\n#include <string>\n\n#include \"x.h\"\n", out);
}
