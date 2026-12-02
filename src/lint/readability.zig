//! `readability-*` checks.

const std = @import("std");
const cparse = @import("cparse");
const csyntax = cparse.csyntax;
const source = @import("source.zig");
const rules = @import("rules.zig");
const engine = @import("engine.zig");

const Ctx = rules.Ctx;
const Source = source.Source;
const Stmt = source.Stmt;
const none = source.none;

/// Bodies of `if`/`else`/`for`/`while`/`do` that are not compound
/// statements. `else if` chains are exempt. ShortStatementLines (default
/// 0): bodies spanning fewer lines, counted from the end of the condition
/// (or the `else`/`do`), are exempt.
pub fn bracesAroundStatements(ctx: *Ctx) !void {
    const src = ctx.src;
    const short_lines = ctx.optionInt("ShortStatementLines", 0);
    for (src.functions) |f| for (f.stmts) |s| {
        switch (s.kind) {
            .@"if" => {
                try checkBody(ctx, f.stmts, s.body, s.cond_close, short_lines);
                if (s.else_body != none and f.stmts[s.else_body].kind != .@"if") {
                    try checkBody(ctx, f.stmts, s.else_body, s.else_tok, short_lines);
                }
            },
            .@"for", .@"while" => try checkBody(ctx, f.stmts, s.body, s.cond_close, short_lines),
            .do => try checkBody(ctx, f.stmts, s.body, s.first, short_lines),
            else => {},
        }
    };
}

fn checkBody(ctx: *Ctx, stmts: []const Stmt, body: u32, after: u32, short_lines: i64) !void {
    if (body == none) return;
    const b = stmts[body];
    if (b.kind == .compound) return;
    const src = ctx.src;
    if (short_lines > 0) {
        const lines: i64 = @as(i64, src.lineOfTok(b.last)) - @as(i64, src.lineOfTok(after)) + 1;
        if (lines < short_lines) return;
    }
    // At the end of the condition (or `else`/`do`), where the `{` goes.
    try ctx.report(src.toks[after].end, "statement should be inside braces", .{});
}

/// `else` after a then-branch that is, or directly contains, a `return`,
/// `break` or `continue`, for an `if` directly inside a block (clang-tidy's
/// ElseAfterReturnCheck; an `else if` link of a chain is not checked).
pub fn elseAfterReturn(ctx: *Ctx) !void {
    const src = ctx.src;
    for (src.functions) |f| for (f.stmts) |s| {
        if (s.kind != .@"if" or !s.direct or s.else_tok == none or s.body == none) continue;
        const then = f.stmts[s.body];
        var interrupt: u32 = none;
        if (isInterrupt(then.kind)) {
            interrupt = s.body;
        } else if (then.kind == .compound) {
            for (f.stmts, 0..) |c, ci| {
                if (c.parent == s.body and c.direct and isInterrupt(c.kind)) {
                    interrupt = @intCast(ci);
                    break;
                }
            }
        }
        if (interrupt == none) continue;
        const it = f.stmts[interrupt];
        // clang-tidy skips an `else` that a conditional directive separates
        // from the interrupting statement; any `#if` counts here, since
        // which branch is active is not known.
        if (src.directiveBetween(it.first, s.else_tok, &.{ "if", "ifdef", "ifndef", "else", "elif", "elifdef", "elifndef", "endif" })) continue;
        try ctx.reportTok(s.else_tok, "do not use 'else' after '{s}'", .{@tagName(it.kind)});
    };
}

fn isInterrupt(k: source.StmtKind) bool {
    return k == .@"return" or k == .@"break" or k == .@"continue";
}

/// A header included a second time in the same file, with no `#define` or
/// `#undef` in between (clang-tidy's DuplicateIncludeCheck). Only the
/// first branch of an `#if` counts, as the preprocessor would see one.
pub fn duplicateInclude(ctx: *Ctx) !void {
    const src = ctx.src;
    var seen: std.ArrayList([]const u8) = .empty;
    // Snapshot of `seen` at each open `#if`, and whether a later branch
    // is being skipped.
    const Cond = struct { at_if: usize, in_else: bool };
    var conds: std.ArrayList(Cond) = .empty;
    var skipping: u32 = 0;
    for (src.toks) |t| {
        if (t.kind != .directive) continue;
        const text = t.text(src.text);
        const name = csyntax.directiveName(text);
        if (std.mem.startsWith(u8, name, "if")) {
            try conds.append(ctx.arena, .{ .at_if = seen.items.len, .in_else = false });
        } else if (std.mem.eql(u8, name, "else") or std.mem.startsWith(u8, name, "elif")) {
            if (conds.items.len == 0) continue;
            const c = &conds.items[conds.items.len - 1];
            if (!c.in_else) skipping += 1;
            c.in_else = true;
        } else if (std.mem.eql(u8, name, "endif")) {
            const c = conds.pop() orelse continue;
            if (c.in_else) skipping -= 1;
        } else if (skipping > 0) {
            continue;
        } else if (std.mem.eql(u8, name, "define") or std.mem.eql(u8, name, "undef")) {
            seen.clearRetainingCapacity();
        } else if (std.mem.eql(u8, name, "include")) {
            const header = includedName(text) orelse continue;
            const dup = for (seen.items) |h| {
                if (std.mem.eql(u8, h, header)) break true;
            } else false;
            if (dup) {
                try ctx.report(t.start, "duplicate include", .{});
            } else try seen.append(ctx.arena, header);
        }
    }
}

/// `x.h` of `#include <x.h>` or `#include "x.h"`.
fn includedName(text: []const u8) ?[]const u8 {
    const i = std.mem.indexOf(u8, text, "include") orelse return null;
    const rest = std.mem.trimStart(u8, text[i + "include".len ..], " \t");
    if (rest.len < 2) return null;
    const close: u8 = switch (rest[0]) {
        '<' => '>',
        '"' => '"',
        else => return null,
    };
    const end = std.mem.indexOfScalarPos(u8, rest, 1, close) orelse return null;
    return rest[1..end];
}

// ── tests ───────────────────────────────────────────────────────────────────

const expect = engine.expectFindings;

test "readability-braces-around-statements" {
    try expect("a.c", "readability-braces-around-statements",
        \\int f(int a) {
        \\    if (a) a++;
        \\    else if (a > 1) { a--; }
        \\    else a = 0;
        \\    for (;;) break;
        \\    while (a) { a--; }
        \\    do a--; while (a);
        \\    if (a) return 1; // NOLINT
        \\    if (a);
        \\    return a;
        \\}
    , &.{
        .{ .line = 2, .col = 11, .check = "readability-braces-around-statements" },
        .{ .line = 4, .col = 9, .check = "readability-braces-around-statements" },
        .{ .line = 5, .col = 13, .check = "readability-braces-around-statements" },
        .{ .line = 7, .col = 7, .check = "readability-braces-around-statements" },
        .{ .line = 9, .col = 11, .check = "readability-braces-around-statements" },
    });
}

test "readability-else-after-return" {
    try expect("a.c", "readability-else-after-return",
        \\int f(int a) {
        \\    if (a) return 1; else a++;
        \\    if (a) { a++; return 2; } else { a--; }
        \\    if (a) { a++; } else { return 3; }
        \\    while (a) { if (a > 2) break; else a--; }
        \\    if (a) return 4; else if (a > 1) return 5; else a++;
        \\    for (;;) if (a) continue; else break;
        \\    if (a) return 7; else a++; // NOLINT
        \\    return a;
        \\}
    , &.{
        .{ .line = 2, .col = 22, .check = "readability-else-after-return" },
        .{ .line = 3, .col = 31, .check = "readability-else-after-return" },
        .{ .line = 5, .col = 35, .check = "readability-else-after-return" },
        .{ .line = 6, .col = 22, .check = "readability-else-after-return" },
    });
    // Not oracle-comparable: clang sees one branch (and warns on its
    // `else`); without knowing which, mc stays silent.
    try expect("a.c", "readability-else-after-return",
        \\int f(int a) {
        \\    if (a) {
        \\        return 6;
        \\#ifdef X
        \\    } else {
        \\#else
        \\    } else {
        \\#endif
        \\        a++;
        \\    }
        \\    return a;
        \\}
    , &.{});
}

test "readability-duplicate-include" {
    try expect("a.c", "readability-duplicate-include",
        \\#include <stdio.h>
        \\#include "stdio.h"
        \\#ifdef X
        \\#include <stddef.h>
        \\#else
        \\#include <stddef.h>
        \\#endif
        \\#include <stddef.h>
        \\#define Y 1
        \\#include <stdio.h>
        \\#include <stdio.h> // NOLINT
    , &.{
        .{ .line = 2, .col = 1, .check = "readability-duplicate-include" },
        .{ .line = 8, .col = 1, .check = "readability-duplicate-include" },
    });
}
