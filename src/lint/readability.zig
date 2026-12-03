//! `readability-*` checks.

const std = @import("std");
const cparse = @import("cparse");
const csyntax = cparse.csyntax;
const source = @import("source.zig");
const rules = @import("rules.zig");
const engine = @import("engine.zig");
const fix = @import("fix.zig");

const Ctx = rules.Ctx;
const Edit = fix.Edit;
const Fix = fix.Fix;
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
                try checkBody(ctx, f.stmts, s.body, s.cond_close, s.first, s.else_tok, short_lines);
                if (s.else_body != none and f.stmts[s.else_body].kind != .@"if") {
                    try checkBody(ctx, f.stmts, s.else_body, s.else_tok, s.else_tok, none, short_lines);
                }
            },
            .@"for", .@"while" => try checkBody(ctx, f.stmts, s.body, s.cond_close, s.first, none, short_lines),
            .do => {
                const wh = if (s.body == none) none else src.next(f.stmts[s.body].last);
                try checkBody(ctx, f.stmts, s.body, s.first, s.first, if (src.isWord(wh, "while")) wh else none, short_lines);
            },
            else => {},
        }
    };
}

/// `body` of the statement whose `keyword` (`if`, `else`, `for`, ...)
/// starts the line its indentation comes from; the `{` goes after token
/// `after`; `follow` is the `else`/`while` after the body, or `none`.
fn checkBody(ctx: *Ctx, stmts: []const Stmt, body: u32, after: u32, keyword: u32, follow: u32, short_lines: i64) !void {
    if (body == none) return;
    const b = stmts[body];
    if (b.kind == .compound) return;
    const src = ctx.src;
    if (short_lines > 0) {
        const lines: i64 = @as(i64, src.lineOfTok(b.last)) - @as(i64, src.lineOfTok(after)) + 1;
        if (lines < short_lines) return;
    }
    // At the end of the condition (or `else`/`do`), where the `{` goes.
    const fx = try ctx.oneFix(try bracesFix(ctx, b, after, keyword, follow));
    try ctx.reportFix(src.toks[after].end, fx, "statement should be inside braces", .{});
}

/// clang-tidy's fix, with the closing brace placed by the file's own
/// indentation: ` {` after the condition; then ` }` after a body on the
/// condition's line (`if (x) { y; }`), `} ` before a following `else` or
/// `while`, else the brace on a line of its own, indented as the line of
/// `keyword` (after a trailing comment). None when a preprocessor line or
/// a macro that may hold the `;` is in the body.
fn bracesFix(ctx: *Ctx, b: Stmt, after: u32, keyword: u32, follow: u32) !?Fix {
    const src = ctx.src;
    const text = src.text;
    if (src.anyDirectiveBetween(after, b.last + 1)) return null;
    if (!src.isPunct(b.last, ';') and !src.isPunct(b.last, '}')) return null;
    if (macroStatement(src, b.first, b.last)) return null;
    // `} ` before an `else` behind a preprocessor line could be compiled
    // out with it.
    if (follow != none and src.anyDirectiveBetween(b.last, follow)) return null;
    var j = b.first;
    while (j < b.last) : (j += 1) {
        if (src.isIdent(j) and src.isPunct(j + 1, '(') and statementsMacro(src, src.tokText(j))) return null;
    }
    const open_at = src.toks[after].end;
    const body_end = src.toks[b.last].end;
    const close: Edit = blk: {
        if (src.lineOfTok(b.first) == src.lineOfTok(after)) break :blk .{ .start = body_end, .end = body_end, .text = " }" };
        if (follow != none) {
            const at = src.toks[follow].start;
            break :blk .{ .start = at, .end = at, .text = "} " };
        }
        if (endOfLineAfter(text, body_end)) |at| break :blk .{
            .start = at,
            .end = at,
            .text = try std.mem.concat(ctx.arena, u8, &.{ fix.eolOf(text), fix.indentOf(text, src.toks[keyword].start), "}" }),
        };
        break :blk .{ .start = body_end, .end = body_end, .text = " }" };
    };
    return .{ .title = "Add braces", .edits = try ctx.arena.dupe(Edit, &.{ .{ .start = open_at, .end = open_at, .text = " {" }, close }) };
}

/// Where a closing brace on its own line goes after a statement ending at
/// `off`: the end of the line, past trailing comments. Null when more code
/// or a multi-line comment follows on the line.
fn endOfLineAfter(text: []const u8, off: u32) ?u32 {
    var i = off;
    while (true) {
        while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
        if (i >= text.len or text[i] == '\n' or (text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n')) return i;
        if (std.mem.startsWith(u8, text[i..], "//")) return fix.lineEnd(text, i);
        if (!std.mem.startsWith(u8, text[i..], "/*")) return null;
        const close = std.mem.indexOfPos(u8, text, i + 2, "*/") orelse return null;
        if (std.mem.indexOfScalar(u8, text[i..close], '\n') != null) return null;
        i = @intCast(close + 2);
    }
}

/// A function-like macro of this file whose body is several statements (a
/// `;` outside any bracket). As an unbraced body only its first statement
/// is conditional; braces would make them all so. (clang-tidy, which sees
/// expansions, offers no fix for a body that ends in a macro at all.)
fn statementsMacro(src: *const Source, name: []const u8) bool {
    for (src.toks) |t| {
        if (t.kind != .directive) continue;
        const d = t.text(src.text);
        const kw = csyntax.directiveName(d);
        if (!std.mem.eql(u8, kw, "define")) continue;
        var i = @intFromPtr(kw.ptr) - @intFromPtr(d.ptr) + kw.len;
        while (i < d.len and (d[i] == ' ' or d[i] == '\t')) i += 1;
        const n0 = i;
        while (i < d.len and cparse.ctoken.isIdentChar(d[i])) i += 1;
        if (!std.mem.eql(u8, d[n0..i], name) or i >= d.len or d[i] != '(') continue;
        i = (std.mem.indexOfScalarPos(u8, d, i, ')') orelse continue) + 1;
        var depth: u32 = 0;
        while (i < d.len) : (i += 1) switch (d[i]) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            ';' => if (depth == 0) return true,
            '"', '\'' => {
                const q = d[i];
                i += 1;
                while (i < d.len and d[i] != q) : (i += 1) {
                    if (d[i] == '\\') i += 1;
                }
            },
            '/' => if (i + 1 < d.len and d[i + 1] == '/') break,
            else => {},
        };
        return false;
    }
    return false;
}

/// A call-like macro used as a statement with its own `;` inside
/// (`LOG(x)` followed by more code): `NAME(...)` directly followed by a
/// word or literal, which C itself never has.
fn macroStatement(src: *const Source, first: u32, last: u32) bool {
    var j = first;
    while (j < last) : (j += 1) {
        if (!src.isPunct(j, ')') or src.match[j] == none) continue;
        const open = src.match[j];
        if (open == 0 or !src.isIdent(open - 1) or source.isKeyword(src.tokText(open - 1))) continue;
        switch (src.toks[j + 1].kind) {
            .identifier, .number, .string, .char => return true,
            else => {},
        }
    }
    return false;
}

/// `else` after a then-branch that is, or directly contains, a `return`,
/// `break` or `continue`, for an `if` directly inside a block (clang-tidy's
/// ElseAfterReturnCheck; an `else if` link of a chain is not checked).
pub fn elseAfterReturn(ctx: *Ctx) !void {
    const src = ctx.src;
    for (src.functions) |f| for (f.stmts, 0..) |s, si| {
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
        const fx = try ctx.oneFix(try elseFix(ctx, f, @intCast(si), @tagName(it.kind)));
        try ctx.reportFix(src.toks[s.else_tok].start, fx, "do not use 'else' after '{s}'", .{@tagName(it.kind)});
    };
}

/// Remove the `else` and, for a block, its braces, moving the branch's
/// lines to the `if`'s indentation. Like clang-tidy, none when the block
/// declares something and the `if` is not the last statement of its block
/// (unwrapped, the name would live on); stricter, also none when a name it
/// declares appears earlier in the function (it could clash). None as well
/// when a comment sits where the `else` and the braces are removed, or the
/// braces share lines with code in an unusual layout.
fn elseFix(ctx: *Ctx, f: source.Function, si: u32, what: []const u8) !?Fix {
    const stmts = f.stmts;
    const s = stmts[si];
    const src = ctx.src;
    const text = src.text;
    const arena = ctx.arena;
    if (s.else_body == none) return null;
    const b = stmts[s.else_body];
    const e = src.toks[s.else_tok];
    const p_idx = s.else_tok - 1;
    if (src.toks[p_idx].kind == .directive) return null;
    const p_end = src.toks[p_idx].end;
    const target = fix.indentOf(text, src.toks[s.first].start);
    const eol = fix.eolOf(text);
    var edits: std.ArrayList(Edit) = .empty;
    if (b.kind == .compound) {
        var declares = false;
        for (stmts) |c| if (c.parent == s.else_body and c.direct and looksLikeDeclaration(src, c)) {
            declares = true;
        };
        if (declares and !try declarationsMayJoin(ctx, f, si)) return null;
        const l = src.toks[b.first];
        const r = src.toks[b.last];
        if (!fix.blank(text, e.end, l.start)) return null;
        if (src.lineOfTok(b.first) == src.lineOfTok(b.last)) {
            // `else { x; }` on one line: keep `x;`.
            var c1 = l.end;
            while (c1 < r.start and (text[c1] == ' ' or text[c1] == '\t')) c1 += 1;
            var c2 = r.start;
            while (c2 > c1 and (text[c2 - 1] == ' ' or text[c2 - 1] == '\t')) c2 -= 1;
            if (c1 == c2) {
                if (!fix.blank(text, p_end, e.start)) return null;
                try edits.append(arena, .{ .start = p_end, .end = r.end });
            } else {
                try edits.append(arena, .{ .start = e.start, .end = c1 });
                try edits.append(arena, .{ .start = c2, .end = r.end });
            }
        } else {
            // A block: `{` ends its line, `}` stands on its own.
            if (!fix.hblank(text, l.end, fix.lineEnd(text, l.end))) return null;
            if (!fix.firstOnLine(text, r.start) or !fix.hblank(text, r.end, fix.lineEnd(text, r.end))) return null;
            if (src.lineOfTok(p_idx) == src.lineOfTok(s.else_tok)) {
                // `} else {`: the then-branch's line ends at its `}`.
                if (!fix.hblank(text, p_end, e.start)) return null;
                try edits.append(arena, .{ .start = p_end, .end = fix.lineEnd(text, l.end) });
            } else {
                // `else` (and `{`) on lines of their own: drop the lines.
                const ls = fix.lineStart(text, e.start);
                if (!fix.firstOnLine(text, e.start) or ls == 0) return null;
                try edits.append(arena, .{ .start = fix.lineEnd(text, ls - 1), .end = fix.lineEnd(text, l.end) });
            }
            const rs = fix.lineStart(text, r.start);
            try edits.append(arena, .{ .start = fix.lineEnd(text, rs - 1), .end = fix.lineEnd(text, r.end) });
            try dedent(ctx, &edits, fix.nextLineStart(text, l.end), rs, target);
        }
    } else {
        const bf = src.toks[b.first].start;
        if (!fix.blank(text, e.end, bf)) return null;
        if (src.lineOfTok(b.first) == src.lineOfTok(s.else_tok)) {
            // `else x;`: keep `x;` where it is.
            try edits.append(arena, .{ .start = e.start, .end = bf });
        } else {
            // `else` then the statement on the next line: the statement
            // moves to the `if`'s indentation.
            if (fix.firstOnLine(text, e.start)) {
                try edits.append(arena, .{ .start = fix.lineStart(text, e.start), .end = bf, .text = target });
            } else {
                if (!fix.hblank(text, p_end, e.start)) return null;
                try edits.append(arena, .{ .start = p_end, .end = bf, .text = try std.mem.concat(arena, u8, &.{ eol, target }) });
            }
            const body_last = src.toks[b.last].start;
            if (body_last > bf) try dedentBy(ctx, &edits, fix.nextLineStart(text, bf), fix.nextLineStart(text, body_last), target, fix.indentOf(text, bf));
        }
    }
    return .{
        .title = try std.fmt.allocPrint(arena, "Remove 'else' after '{s}'", .{what}),
        .edits = edits.items,
    };
}

/// Move the lines starting in `from..to` one level out, to `target`: the
/// level is what the first line (not a preprocessor line) is indented
/// beyond `target`.
fn dedent(ctx: *Ctx, edits: *std.ArrayList(Edit), from: u32, to: u32, target: []const u8) !void {
    const text = ctx.src.text;
    var ls = from;
    while (ls < to) : (ls = fix.nextLineStart(text, ls)) {
        const ind = fix.indentOf(text, ls);
        const at = ls + @as(u32, @intCast(ind.len));
        if (at >= text.len or text[at] == '\n' or text[at] == '\r' or text[at] == '#') continue;
        return dedentBy(ctx, edits, from, to, target, ind);
    }
}

/// Remove what `indent` adds to `target` from the lines starting in
/// `from..to` that are indented at least that much. Lines inside a string
/// literal (a `\`-continued one) are left alone.
fn dedentBy(ctx: *Ctx, edits: *std.ArrayList(Edit), from: u32, to: u32, target: []const u8, indent: []const u8) !void {
    const src = ctx.src;
    const text = src.text;
    if (!std.mem.startsWith(u8, indent, target) or indent.len == target.len) return;
    var ls = from;
    while (ls < to) : (ls = fix.nextLineStart(text, ls)) {
        if (!std.mem.startsWith(u8, text[ls..], indent)) continue;
        if (insideLiteral(src, ls)) continue;
        const a = ls + @as(u32, @intCast(target.len));
        try edits.append(ctx.arena, .{ .start = a, .end = ls + @as(u32, @intCast(indent.len)) });
    }
}

fn insideLiteral(src: *const Source, off: u32) bool {
    for (src.toks) |t| {
        if (t.start >= off) return false;
        if ((t.kind == .string or t.kind == .char) and t.end > off) return true;
    }
    return false;
}

/// May the declarations directly in the `else` block of `stmts[si]` move
/// out into the `if`'s block? Only when the `if` ends that block and no
/// name they declare appears earlier in the function (parameters
/// included). A declarator the scan can't read (`int (*f)(void)`) says no.
fn declarationsMayJoin(ctx: *Ctx, f: source.Function, si: u32) !bool {
    const src = ctx.src;
    const stmts = f.stmts;
    const s = stmts[si];
    for (stmts, 0..) |c, ci| if (ci > si and c.parent == s.parent and c.direct) return false;
    const from = if (f.sym.params) |p| p[0] else f.sym.body.?[0];
    for (stmts) |c| {
        if (c.parent != s.else_body or !c.direct or !looksLikeDeclaration(src, c)) continue;
        var depth: u32 = 0;
        var assigned = false;
        var j = c.first;
        while (j <= c.last) : (j += 1) {
            if (src.isPunct(j, '(') or src.isPunct(j, '[') or src.isPunct(j, '{')) {
                if (depth == 0 and !assigned and src.isPunct(j, '(')) return false;
                depth += 1;
                continue;
            }
            if (src.isPunct(j, ')') or src.isPunct(j, ']') or src.isPunct(j, '}')) {
                depth -|= 1;
                continue;
            }
            if (depth > 0) continue;
            if (src.isPunct(j, ',')) assigned = false;
            if (src.isOp(j, "=")) assigned = true;
            if (assigned or !src.isIdent(j)) continue;
            const n = j + 1;
            if (!(src.isOp(n, "=") or src.isPunct(n, ',') or src.isPunct(n, ';') or src.isPunct(n, '['))) continue;
            const name = src.tokText(j);
            var k = from;
            while (k < s.first) : (k += 1) {
                if (src.isIdent(k) and std.mem.eql(u8, src.tokText(k), name)) return false;
            }
        }
    }
    return true;
}

/// A statement that may declare a name: it starts with a type word, a
/// storage class or qualifier, or a name followed by a name or `*` (a
/// typedef'd type). Errs towards "yes".
fn looksLikeDeclaration(src: *const Source, c: Stmt) bool {
    if (c.kind != .other or !src.isIdent(c.first)) return false;
    const w = src.tokText(c.first);
    const decl_words = [_][]const u8{
        "auto",           "char",     "const",    "double",        "enum",          "extern",   "float",         "inline",
        "int",            "long",     "register", "restrict",      "short",         "signed",   "static",        "struct",
        "typedef",        "union",    "unsigned", "void",          "volatile",      "_Alignas", "_Atomic",       "_Bool",
        "_Complex",       "typeof",   "__typeof", "__typeof__",    "_Thread_local", "__thread", "__attribute__", "__extension__",
        "_Static_assert", "__int128", "bool",     "typeof_unqual",
    };
    for (decl_words) |d| if (std.mem.eql(u8, w, d)) return true;
    if (source.isKeyword(w)) return false;
    const n = c.first + 1;
    return src.isIdent(n) or src.isPunct(n, '*');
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
                // The line goes, with the break before it (clang-tidy's
                // range); on the first line, with the break after it.
                const ls = fix.lineStart(src.text, t.start);
                const del: Edit = if (ls > 0)
                    .{ .start = fix.lineEnd(src.text, ls - 1), .end = fix.lineEnd(src.text, t.end) }
                else
                    .{ .start = 0, .end = fix.nextLineStart(src.text, t.end) };
                const fx: []const Fix = if (fix.firstOnLine(src.text, t.start))
                    try ctx.oneFix(.{ .title = "Remove the duplicate #include", .edits = try ctx.arena.dupe(Edit, &.{del}) })
                else
                    &.{};
                try ctx.reportFix(t.start, fx, "duplicate include", .{});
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

const expectFixed = engine.expectFixed;

test "readability-braces-around-statements fixes" {
    try expectFixed("a.c", "readability-braces-around-statements",
        \\#define ONE(x) do { x++; } while (0)
        \\int f(int a) {
        \\    if (a) a++;
        \\    else if (a > 1) { a--; }
        \\    else a = 0;
        \\    for (;;) break;
        \\    while (a)
        \\        a--; // c
        \\    do a--; while (a);
        \\    if (a)
        \\        a++;
        \\    else
        \\        a--;
        \\    if (a) if (a > 2) a++;
        \\    if (a) ONE(a);
        \\    return a;
        \\}
        \\
    ,
        \\#define ONE(x) do { x++; } while (0)
        \\int f(int a) {
        \\    if (a) { a++; }
        \\    else if (a > 1) { a--; }
        \\    else { a = 0; }
        \\    for (;;) { break; }
        \\    while (a) {
        \\        a--; // c
        \\    }
        \\    do { a--; } while (a);
        \\    if (a) {
        \\        a++;
        \\    } else {
        \\        a--;
        \\    }
        \\    if (a) { if (a > 2) { a++; } }
        \\    if (a) { ONE(a); }
        \\    return a;
        \\}
        \\
    );
    // CRLF and tabs are kept.
    try expectFixed("a.c", "readability-braces-around-statements", "void f(int a) {\r\n\tfor (;;)\r\n\t\ta++;\r\n}\r\n", "void f(int a) {\r\n\tfor (;;) {\r\n\t\ta++;\r\n\t}\r\n}\r\n");
    // A macro that may hold the `;`, a macro of several statements, or a
    // preprocessor line in the body or before the `else`: reported, not
    // fixed.
    const kept =
        \\#define SWAP(x, y) t = x; x = y; y = t
        \\void f(int a, int b, int t) {
        \\    if (a) SWAP(a, b);
        \\    if (a > 1)
        \\        return;
        \\#ifdef X
        \\    else if (b) { b--; }
        \\#endif
        \\    if (a) LOG(a)
        \\    a++;
        \\    while (a)
        \\#ifdef X
        \\        a--;
        \\#else
        \\        a -= 2;
        \\#endif
        \\}
    ;
    try expectFixed("a.c", "readability-braces-around-statements", kept, kept);
}

test "readability-else-after-return fixes" {
    try expectFixed("a.c", "readability-else-after-return",
        \\int f(int a) {
        \\    if (a) return 1; else a++;
        \\    if (a) { a++; return 2; } else { a--; }
        \\    if (a) {
        \\        return 3;
        \\    } else {
        \\        a++;
        \\
        \\        a--;
        \\    }
        \\    if (a)
        \\        return 4;
        \\    else
        \\        a += 1 +
        \\             2;
        \\    if (a) {
        \\        return 5;
        \\    }
        \\    else
        \\    {
        \\        a--;
        \\    }
        \\    while (a) { if (a > 2) break; else a--; }
        \\    if (a) return 6; else if (a > 1) return 7; else a++;
        \\    if (a) {
        \\        return 8;
        \\    } else
        \\        a++;
        \\    if (a) return 9; else {}
        \\    return a;
        \\}
        \\
    ,
        \\int f(int a) {
        \\    if (a) return 1; a++;
        \\    if (a) { a++; return 2; } a--;
        \\    if (a) {
        \\        return 3;
        \\    }
        \\    a++;
        \\
        \\    a--;
        \\    if (a)
        \\        return 4;
        \\    a += 1 +
        \\         2;
        \\    if (a) {
        \\        return 5;
        \\    }
        \\    a--;
        \\    while (a) { if (a > 2) break; a--; }
        \\    if (a) return 6; if (a > 1) return 7; else a++;
        \\    if (a) {
        \\        return 8;
        \\    }
        \\    a++;
        \\    if (a) return 9;
        \\    return a;
        \\}
        \\
    );
    // Declarations in the `else` block would join the outer scope; a
    // comment where the `else` goes would be lost: reported, not fixed.
    const kept =
        \\typedef int T;
        \\int f(int a) {
        \\    if (a) return 1; else { int b = a; a = b; }
        \\    if (a) return 2; else { T *p = &a; a = *p; }
        \\    if (a) return 3; else /* why */ a++;
        \\    return a;
        \\}
        \\
    ;
    try expectFixed("a.c", "readability-else-after-return", kept, kept);
    // Last in its block, the declarations may move out, unless a name they
    // declare is used earlier in the function (here the parameter `n`).
    try expectFixed("a.c", "readability-else-after-return",
        \\int f(int a, int n) {
        \\    if (a) {
        \\        return 1;
        \\    } else {
        \\        int b = a, c[2] = {1, 2};
        \\        return b + c[0];
        \\    }
        \\}
        \\int g(int a, int n) {
        \\    if (a) return 1; else { int n = 2; return n; }
        \\}
        \\
    ,
        \\int f(int a, int n) {
        \\    if (a) {
        \\        return 1;
        \\    }
        \\    int b = a, c[2] = {1, 2};
        \\    return b + c[0];
        \\}
        \\int g(int a, int n) {
        \\    if (a) return 1; else { int n = 2; return n; }
        \\}
        \\
    );
    try expect("a.c", "readability-else-after-return", kept, &.{
        .{ .line = 3, .col = 22, .check = "readability-else-after-return" },
        .{ .line = 4, .col = 22, .check = "readability-else-after-return" },
        .{ .line = 5, .col = 22, .check = "readability-else-after-return" },
    });
}

test "readability-duplicate-include fixes" {
    try expectFixed("a.c", "readability-duplicate-include",
        \\#include <stdio.h>
        \\#include <string.h>
        \\#include <stdio.h> // again
        \\int x;
    ,
        \\#include <stdio.h>
        \\#include <string.h>
        \\int x;
    );
    try expectFixed("a.c", "readability-duplicate-include", "#include <a.h>\r\n#include <a.h>", "#include <a.h>");
}
