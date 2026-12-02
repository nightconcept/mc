//! textDocument/foldingRange and textDocument/selectionRange for the
//! native `mc lsp`, straight from the cached token list (no symbols needed
//! beyond the top-level declaration ranges).
//!
//! Folds: `{...}` blocks, multi-line `/* */` comments and runs of `//`
//! lines, `#if`/`#ifdef`/`#ifndef` regions (each `#elif`/`#else` branch
//! folds on its own), and runs of consecutive `#include` lines.
//!
//! Selection ranges grow from the token under the cursor (or the word in a
//! preprocessor line, or the comment) through each enclosing bracket pair,
//! first its contents and then the brackets themselves, to the top-level
//! declaration and the whole document.

const std = @import("std");
const ctoken = @import("cparse").ctoken;
const csyntax = @import("cparse").csyntax;

const File = csyntax.File;

pub const Kind = enum { comment, imports, region };

/// A fold. With `line_only`, only the lines are meaningful (the client
/// folds whole lines); otherwise the characters too.
pub const Fold = struct {
    start_line: u32,
    end_line: u32,
    /// Byte offsets for clients that fold within lines.
    start: ?u32 = null,
    end: ?u32 = null,
    kind: ?Kind = null,
};

/// The folds of `f`, sorted by start line. With `line_only` (the client's
/// `lineFoldingOnly`), a `{...}` block ends on the line before its `}` so
/// the brace stays visible, and folds of a single line are dropped.
pub fn foldingRanges(arena: std.mem.Allocator, f: *const File, line_only: bool) ![]Fold {
    var out: std.ArrayList(Fold) = .empty;
    const src = f.text;

    // Braces.
    var stack: std.ArrayList(u32) = .empty;
    for (f.tokens) |t| {
        if (t.isPunct(src, '{')) {
            try stack.append(arena, t.end);
        } else if (t.isPunct(src, '}')) {
            const open = stack.pop() orelse continue;
            const s = f.lines.lineOf(open);
            const e = f.lines.lineOf(t.start);
            if (line_only) {
                if (e > s + 1) try out.append(arena, .{ .start_line = s, .end_line = e - 1 });
            } else if (e > s) {
                try out.append(arena, .{ .start_line = s, .end_line = e, .start = open, .end = t.start });
            }
        }
    }

    // Comments: multi-line blocks and runs of whole-line `//` comments.
    var run_start: ?u32 = null;
    var run_last: u32 = 0;
    var run_end: u32 = 0;
    var run_begin: u32 = 0;
    for (f.comments) |c| {
        const s = f.lines.lineOf(c.start);
        const e = f.lines.lineOf(c.end);
        const line_comment = std.mem.startsWith(u8, c.text(src), "//");
        if (!line_comment) {
            if (e > s) try out.append(arena, .{ .start_line = s, .end_line = e, .start = c.start, .end = c.end, .kind = .comment });
        }
        const whole_line = line_comment and onlySpaceBefore(src, c.start);
        if (whole_line and run_start != null and s == run_last + 1) {
            run_last = s;
            run_end = c.end;
            continue;
        }
        if (run_start) |rs| if (run_last > rs) {
            try out.append(arena, .{ .start_line = rs, .end_line = run_last, .start = run_begin, .end = run_end, .kind = .comment });
        };
        run_start = if (whole_line) s else null;
        run_last = s;
        run_begin = c.start;
        run_end = c.end;
    }
    if (run_start) |rs| if (run_last > rs) {
        try out.append(arena, .{ .start_line = rs, .end_line = run_last, .start = run_begin, .end = run_end, .kind = .comment });
    };

    // Preprocessor: conditional regions and `#include` runs.
    var conds: std.ArrayList(u32) = .empty;
    var inc_first: ?u32 = null;
    var inc_last: u32 = 0;
    for (f.tokens) |t| {
        if (t.kind != .directive) continue;
        const line = f.lines.lineOf(t.start);
        const name = directiveName(t.text(src));
        const is_include = std.mem.eql(u8, name, "include") or std.mem.eql(u8, name, "include_next") or std.mem.eql(u8, name, "import");
        if (is_include and inc_first != null and line == inc_last + 1) {
            inc_last = line;
        } else {
            if (inc_first) |first| if (inc_last > first) try out.append(arena, .{ .start_line = first, .end_line = inc_last, .kind = .imports });
            inc_first = if (is_include) line else null;
            inc_last = line;
        }
        if (std.mem.startsWith(u8, name, "if")) {
            try conds.append(arena, line);
        } else if (std.mem.startsWith(u8, name, "el") or std.mem.eql(u8, name, "endif")) {
            const open = conds.pop() orelse continue;
            if (line > open + 1) try out.append(arena, .{ .start_line = open, .end_line = line - 1, .kind = .region });
            if (!std.mem.eql(u8, name, "endif")) try conds.append(arena, line);
        }
    }
    if (inc_first) |first| if (inc_last > first) try out.append(arena, .{ .start_line = first, .end_line = inc_last, .kind = .imports });

    std.mem.sort(Fold, out.items, {}, struct {
        fn lessThan(_: void, a: Fold, b: Fold) bool {
            if (a.start_line != b.start_line) return a.start_line < b.start_line;
            return a.end_line > b.end_line;
        }
    }.lessThan);
    return out.items;
}

fn onlySpaceBefore(src: []const u8, off: u32) bool {
    var i = off;
    while (i > 0) {
        i -= 1;
        if (src[i] == '\n') return true;
        if (src[i] != ' ' and src[i] != '\t') return false;
    }
    return true;
}

/// `if`, `define`, ... from a directive's text.
fn directiveName(text: []const u8) []const u8 {
    var s: usize = 1;
    while (s < text.len and (text[s] == ' ' or text[s] == '\t')) s += 1;
    var e = s;
    while (e < text.len and ctoken.isIdentChar(text[e])) e += 1;
    return text[s..e];
}

/// Byte ranges around `off`, innermost first, each strictly containing
/// the one before: the token (or comment, or word in a preprocessor line),
/// the contents and then the whole of each enclosing bracket pair, the
/// top-level declaration, the document.
pub fn selectionChain(arena: std.mem.Allocator, f: *const File, off_in: u32) ![]const [2]u32 {
    const src = f.text;
    const off = @min(off_in, @as(u32, @intCast(src.len)));
    var out: std.ArrayList([2]u32) = .empty;

    var in_comment = false;
    for (f.comments) |c| {
        if (c.start > off) break;
        if (off < c.end) {
            try add(arena, &out, .{ c.start, c.end });
            in_comment = true;
            break;
        }
    }
    // The token at the cursor (touching it from either side).
    const at: ?u32 = if (in_comment) null else blk: {
        const k = f.lastTokenBefore(off + 1) orelse break :blk null;
        const t = f.tokens[k];
        if (off <= t.end) break :blk k;
        break :blk null;
    };
    if (at) |k| {
        const t = f.tokens[k];
        if (t.kind == .directive) {
            var s = off;
            while (s > t.start and ctoken.isIdentChar(src[s - 1])) s -= 1;
            var e = off;
            while (e < t.end and ctoken.isIdentChar(src[e])) e += 1;
            if (e > s) try add(arena, &out, .{ s, e });
        }
        try add(arena, &out, .{ t.start, t.end });
    }

    // Enclosing brackets: those still open at the cursor.
    var open: std.ArrayList(u32) = .empty;
    for (f.tokens, 0..) |t, k| {
        if (t.start >= off and !(at != null and at.? == k)) break;
        if (at != null and at.? == k) break;
        if (t.kind != .punct or t.end - t.start != 1) continue;
        switch (src[t.start]) {
            '(', '[', '{' => try open.append(arena, @intCast(k)),
            ')', ']', '}' => _ = open.pop(),
            else => {},
        }
    }
    var n = open.items.len;
    while (n > 0) {
        n -= 1;
        const o = open.items[n];
        const close = matching(f, o);
        if (close > o + 1) try add(arena, &out, .{ f.tokens[o + 1].start, f.tokens[close - 1].end });
        try add(arena, &out, .{ f.tokens[o].start, f.tokens[close].end });
    }

    // The top-level declaration around it.
    for (f.symbols) |s| {
        if (s.parent != null or s.start > off or off > s.end) continue;
        try add(arena, &out, .{ s.start, s.end });
        break;
    }
    try add(arena, &out, .{ 0, @intCast(src.len) });
    return out.items;
}

/// Append `r` if it strictly contains the last range.
fn add(arena: std.mem.Allocator, out: *std.ArrayList([2]u32), r: [2]u32) !void {
    if (out.items.len > 0) {
        const last = out.items[out.items.len - 1];
        if (r[0] > last[0] or r[1] < last[1] or (r[0] == last[0] and r[1] == last[1])) return;
    }
    try out.append(arena, r);
}

/// The bracket closing the one at token `open` (the last token when
/// unterminated).
fn matching(f: *const File, open: u32) u32 {
    var depth: u32 = 0;
    var j = open;
    while (j < f.tokens.len) : (j += 1) {
        const t = f.tokens[j];
        if (t.kind != .punct or t.end - t.start != 1) continue;
        switch (f.text[t.start]) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                depth -|= 1;
                if (depth == 0) return j;
            },
            else => {},
        }
    }
    return @intCast(f.tokens.len - 1);
}

// ── tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

fn describeFolds(arena: std.mem.Allocator, src: []const u8, line_only: bool) ![]const u8 {
    const f = try File.parse(testing.allocator, src);
    defer f.destroy();
    var out: std.ArrayList(u8) = .empty;
    for (try foldingRanges(arena, f, line_only)) |r| {
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.print(arena, "{d}-{d}", .{ r.start_line, r.end_line });
        if (r.kind) |k| try out.print(arena, ":{s}", .{@tagName(k)});
    }
    return out.items;
}

test "folding: blocks, comments, conditionals, includes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\#include <stdio.h>
        \\#include <stdlib.h>
        \\#include "x.h"
        \\/* A
        \\   block. */
        \\// one
        \\// two
        \\int f(void) {
        \\    if (1) {
        \\        return 1;
        \\    }
        \\    return 0; // trailing
        \\}
        \\#ifdef A
        \\int a;
        \\int b;
        \\#else
        \\int c;
        \\#endif
        \\struct S { int x; };
    ;
    try testing.expectEqualStrings(
        "0-2:imports 3-4:comment 5-6:comment 7-11 8-9 13-15:region 16-17:region",
        try describeFolds(a, src, true),
    );
    // Character folding ends blocks at the closing brace.
    try testing.expectEqualStrings(
        "0-2:imports 3-4:comment 5-6:comment 7-12 8-10 13-15:region 16-17:region",
        try describeFolds(a, src, false),
    );
    // Unbalanced input doesn't crash.
    _ = try describeFolds(a, "}\n#endif\n#else\nint f() {\n{\n", true);
}

fn describeSelection(arena: std.mem.Allocator, src: []const u8, needle: []const u8) ![]const u8 {
    const f = try File.parse(testing.allocator, src);
    defer f.destroy();
    const off: u32 = @intCast(std.mem.indexOf(u8, src, needle).?);
    var out: std.ArrayList(u8) = .empty;
    for (try selectionChain(arena, f, off)) |r| {
        if (out.items.len > 0) try out.appendSlice(arena, " | ");
        try out.appendSlice(arena, src[r[0]..r[1]]);
    }
    return out.items;
}

test "selection: token, brackets, declaration, document" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "int x;\nint f(int a) { return g(a, b[1]); }";
    try testing.expectEqualStrings(
        "1 | [1] | a, b[1] | (a, b[1]) | return g(a, b[1]); | { return g(a, b[1]); } | int f(int a) { return g(a, b[1]); } | " ++ src,
        try describeSelection(a, src, "1]"),
    );
    const with_macro = "#define LIMIT 10\n/* note */ int y;";
    try testing.expectEqualStrings(
        "LIMIT | #define LIMIT 10 | " ++ with_macro,
        try describeSelection(a, with_macro, "MIT"),
    );
    try testing.expectEqualStrings("/* note */ | " ++ with_macro, try describeSelection(a, with_macro, "note"));
}
