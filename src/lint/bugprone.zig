//! `bugprone-*` checks.

const std = @import("std");
const cparse = @import("cparse");
const ctoken = cparse.ctoken;
const csyntax = cparse.csyntax;
const source = @import("source.zig");
const rules = @import("rules.zig");
const engine = @import("engine.zig");
const fix = @import("fix.zig");

const Ctx = rules.Ctx;
const Source = source.Source;
const none = source.none;
const Fix = fix.Fix;
const Edit = fix.Edit;

/// A fix of zero-length insertions and removals, for `reportFix`.
fn oneFix(ctx: *Ctx, title: []const u8, edits: []const Edit) ![]const Fix {
    return ctx.oneFix(.{ .title = title, .edits = try ctx.arena.dupe(Edit, edits) });
}

const assignment_ops = [_][]const u8{ "=", "+=", "-=", "*=", "/=", "%=", "<<=", ">>=", "&=", "^=", "|=" };

fn isAssignmentOp(src: *const Source, i: u32) bool {
    if (src.toks[i].kind != .punct or src.op_start[i] != i) return false;
    const o = src.op(i);
    for (assignment_ops) |a| if (std.mem.eql(u8, o, a)) return true;
    return false;
}

/// Every assignment (`=` and compound) inside an `if` condition, at any
/// depth, as clang-tidy reports them.
pub fn assignmentInIfCondition(ctx: *Ctx) !void {
    const src = ctx.src;
    for (src.functions) |f| for (f.stmts) |s| {
        if (s.kind != .@"if") continue;
        var i = s.cond_open + 1;
        while (i < s.cond_close) : (i += 1) {
            // `enum { a = 1 }` in a `sizeof` declares, it doesn't assign.
            if (src.isPunct(i, '{') and src.match[i] != none) {
                i = src.match[i];
                continue;
            }
            if (isAssignmentOp(src, i)) try ctx.reportTok(i, "an assignment within an 'if' condition is bug-prone", .{});
        }
    };
}

/// `if (x);` (always), and `for`/`while` whose `;` sits on the line of the
/// header and is followed by something indented deeper, a `{`, or more code
/// on the same line (clang-tidy's SuspiciousSemicolonCheck).
pub fn suspiciousSemicolon(ctx: *Ctx) !void {
    const src = ctx.src;
    for (src.functions) |f| for (f.stmts) |s| {
        if (s.body == none) continue;
        const body = f.stmts[s.body];
        if (body.kind != .null) continue;
        const semi = body.first;
        switch (s.kind) {
            .@"if" => {
                if (s.else_tok != none) continue;
            },
            .@"for", .@"while" => {
                const before = semi - 1;
                if (src.lineOfTok(before) != src.lineOfTok(semi)) continue;
                const after = semi + 1;
                if (after >= src.toks.len) continue;
                const same_line = src.lineOfTok(after) == src.lineOfTok(semi);
                if (src.colOfTok(after) <= src.colOfTok(s.first) and !src.isPunct(after, '{') and !same_line) continue;
            },
            else => continue,
        }
        // clang-tidy removes the `;`, making the next statement the body.
        // That is a guess at the intent (not the preferred fix), and none
        // when no statement follows to become the body.
        const n = src.next(semi);
        const fx: []const Fix = if (n == none or src.isPunct(n, '}') or src.isWord(n, "case") or src.isWord(n, "default") or src.anyDirectiveBetween(semi, n))
            &.{}
        else
            try ctx.oneFix(.{ .title = "Remove the semicolon", .preferred = false, .edits = try ctx.arena.dupe(Edit, &.{
                .{ .start = src.toks[semi].start, .end = src.toks[semi].end },
            }) });
        try ctx.reportFix(src.toks[semi].start, fx, "potentially unintended semicolon", .{});
    };
}

/// `switch` without `default:` whose case labels are integer or character
/// literals (clang-tidy only checks non-enum conditions; without types, a
/// switch whose labels are all names is left alone unless the names are
/// macros of this file).
pub fn switchMissingDefaultCase(ctx: *Ctx) !void {
    const src = ctx.src;
    for (src.functions) |f| for (f.stmts, 0..) |s, si| {
        if (s.kind != .@"switch" or s.body == none) continue;
        // A cast to an enum type in the condition.
        if (src.isPunct(s.cond_open + 1, '(') and src.isWord(s.cond_open + 2, "enum")) continue;
        var has_default = false;
        var literal = false;
        var named_enum = false;
        for (f.stmts) |c| {
            if (c.kind != .case and c.kind != .default) continue;
            if (enclosingSwitch(f.stmts, c) != si) continue;
            if (c.kind == .default) {
                has_default = true;
                break;
            }
            var t = c.first + 1;
            if (src.isPunct(t, '(')) t += 1;
            if (src.isPunct(t, '-') or src.isPunct(t, '+')) t += 1;
            const k = src.toks[t].kind;
            if (k == .number or k == .char) {
                literal = true;
            } else if (k == .identifier and isEnumConstant(src, src.tokText(t))) {
                named_enum = true;
            } else if (k == .identifier and isObjectMacro(src, src.tokText(t))) {
                literal = true;
            }
        }
        if (has_default or !literal or named_enum) continue;
        try ctx.reportTok(s.first, "switching on non-enum value without default case may not cover all cases", .{});
    };
}

fn enclosingSwitch(stmts: []const source.Stmt, s: source.Stmt) u32 {
    var p = s.parent;
    while (p != none) : (p = stmts[p].parent) {
        if (stmts[p].kind == .@"switch") return p;
    }
    return none;
}

fn isEnumConstant(src: *const Source, name: []const u8) bool {
    for (src.file.symbols) |sym| if (sym.kind == .enum_member and std.mem.eql(u8, sym.name, name)) return true;
    return false;
}

fn isObjectMacro(src: *const Source, name: []const u8) bool {
    for (src.file.symbols) |sym| {
        if (sym.kind != .macro or !std.mem.eql(u8, sym.name, name)) continue;
        // Object-like: no `(` right after the name.
        return !(sym.name_end < src.text.len and src.text[sym.name_end] == '(');
    }
    return false;
}

const UnsafeFn = struct { name: []const u8, message: []const u8, more: bool };

/// clang-tidy's list without Annex K (`__STDC_LIB_EXT1__`), which tcc's C
/// library does not provide. `more` ones are ReportMoreUnsafeFunctions.
const unsafe_functions = [_]UnsafeFn{
    .{ .name = "gets", .message = "is insecure, was deprecated and removed in C11 and C++14; 'fgets' should be used instead", .more = false },
    .{ .name = "asctime", .message = "is not bounds-checking and non-reentrant; 'strftime' should be used instead", .more = false },
    .{ .name = "asctime_r", .message = "is not bounds-checking and non-reentrant; 'strftime' should be used instead", .more = false },
    .{ .name = "setbuf", .message = "has no error detection; 'setvbuf' should be used instead", .more = false },
    .{ .name = "rewind", .message = "has no error detection; 'fseek' should be used instead", .more = false },
    .{ .name = "bcmp", .message = "is deprecated; 'memcmp' should be used instead", .more = true },
    .{ .name = "bcopy", .message = "is deprecated; 'memcpy' should be used instead", .more = true },
    .{ .name = "bzero", .message = "is deprecated; 'memset' should be used instead", .more = true },
    .{ .name = "getpw", .message = "is dangerous as it may overflow the provided buffer; 'getpwuid' should be used instead", .more = true },
    .{ .name = "vfork", .message = "is insecure as it can lead to denial of service situations in the parent process; 'posix_spawn' should be used instead", .more = true },
};

/// Calls of the functions in `unsafe_functions` inside function bodies.
pub fn unsafeFunctions(ctx: *Ctx) !void {
    const src = ctx.src;
    const default_fns = ctx.optionBool("ReportDefaultFunctions", true);
    const more_fns = ctx.optionBool("ReportMoreUnsafeFunctions", true);
    for (src.functions) |f| {
        const body = f.sym.body.?;
        var i = body[0] + 1;
        while (i < body[1]) : (i += 1) {
            if (src.toks[i].kind != .identifier) continue;
            const name = src.tokText(i);
            const u = for (unsafe_functions) |u| {
                if (std.mem.eql(u8, u.name, name)) break u;
            } else continue;
            if (!(if (u.more) more_fns and default_fns else default_fns)) continue;
            if (!src.isPunct(src.next(i), '(')) continue;
            const p = src.prev(i);
            if (p != none and (src.isPunct(p, '.') or src.isOp(p, "->"))) continue;
            try ctx.reportTok(i, "function '{s}' {s}", .{ name, u.message });
        }
    }
}

/// clang-tidy's default StringCompareLikeFunctions.
const string_compare_functions = [_][]const u8{
    "__builtin_memcmp", "__builtin_strcasecmp", "__builtin_strcmp", "__builtin_strncasecmp", "__builtin_strncmp",
    "_mbscmp",          "_mbscmp_l",            "_mbsicmp",         "_mbsicmp_l",            "_mbsnbcmp",
    "_mbsnbcmp_l",      "_mbsnbicmp",           "_mbsnbicmp_l",     "_mbsncmp",              "_mbsncmp_l",
    "_mbsnicmp",        "_mbsnicmp_l",          "_memicmp",         "_memicmp_l",            "_stricmp",
    "_stricmp_l",       "_strnicmp",            "_strnicmp_l",      "_wcsicmp",              "_wcsicmp_l",
    "_wcsnicmp",        "_wcsnicmp_l",          "lstrcmp",          "lstrcmpi",              "memcmp",
    "memicmp",          "strcasecmp",           "strcmp",           "strcmpi",               "stricmp",
    "strncasecmp",      "strncmp",              "strnicmp",         "wcscasecmp",            "wcscmp",
    "wcsicmp",          "wcsncmp",              "wcsnicmp",         "wmemcmp",
};

fn isStringCompare(ctx: *const Ctx, name: []const u8) bool {
    for (string_compare_functions) |n| if (std.mem.eql(u8, n, name)) return true;
    if (ctx.cfg.option(ctx.check, "StringCompareLikeFunctions")) |extra| {
        var it = std.mem.tokenizeAny(u8, extra, ";, ");
        while (it.next()) |n| if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

const comparison_ops = [_][]const u8{ "==", "!=", "<", ">", "<=", ">=" };
const suspicious_ops = [_][]const u8{ "+", "-", "*", "/", "%", "&", "|", "^", "<<", ">>", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>=" };

fn opIn(o: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, o)) return true;
    return false;
}

/// Is the token before `i` the end of an operand (so a following
/// operator is binary)?
fn endsOperand(src: *const Source, i: u32) bool {
    if (i == none) return false;
    const t = src.toks[i];
    return switch (t.kind) {
        .identifier => !source.isKeyword(src.tokText(i)) or src.isWord(i, "sizeof"),
        .number, .string, .char => true,
        .punct => src.isPunct(i, ')') or src.isPunct(i, ']') or src.isOp(src.opFirst(i), "++") or src.isOp(src.opFirst(i), "--"),
        else => false,
    };
}

/// `strcmp`-family calls used as a condition or `&&`/`||` operand, compared
/// to a constant other than 0, or used by an arithmetic operator.
pub fn suspiciousStringCompare(ctx: *Ctx) !void {
    const src = ctx.src;
    const implicit = ctx.optionBool("WarnOnImplicitComparison", true);
    const logical_not = ctx.optionBool("WarnOnLogicalNotComparison", false);
    for (src.functions) |f| {
        const body = f.sym.body.?;
        var i = body[0] + 1;
        while (i < body[1]) : (i += 1) {
            if (src.toks[i].kind != .identifier) continue;
            const name = src.tokText(i);
            if (!isStringCompare(ctx, name)) continue;
            const open = src.next(i);
            if (!src.isPunct(open, '(') or src.match[open] == none) continue;
            const p0 = src.prev(i);
            if (p0 != none and (src.isPunct(p0, '.') or src.isOp(p0, "->"))) continue;
            const call_end = src.toks[src.match[open]].end;
            // Strip grouping parentheses around the call.
            var l = p0;
            var r = src.next(src.match[open]);
            while (l != none and r != none and src.isPunct(l, '(') and src.isPunct(r, ')') and src.match[l] == r) {
                const before = src.prev(l);
                if (before != none and (src.isIdent(before) and !source.isKeyword(src.tokText(before)))) break;
                if (before != none and (src.isWord(before, "if") or src.isWord(before, "while") or src.isWord(before, "switch"))) break;
                l = before;
                r = src.next(r);
            }
            const lo = if (l == none) "" else src.op(src.opFirst(l));
            const ro = if (r == none) "" else src.op(r);
            // As a whole condition.
            if (implicit and l != none and r != none and src.isPunct(l, '(') and src.isPunct(r, ')') and src.match[l] == r) {
                const kw = src.prev(l);
                if (kw != none and (src.isWord(kw, "if") or src.isWord(kw, "while"))) {
                    try ctx.reportFix(src.toks[i].start, try compareFix(ctx, call_end, " != 0", none), "function '{s}' is called without explicitly comparing result", .{name});
                    continue;
                }
            }
            if (implicit and l != none and r != none and isForCondition(src, l, r)) {
                try ctx.reportFix(src.toks[i].start, try compareFix(ctx, call_end, " != 0", none), "function '{s}' is called without explicitly comparing result", .{name});
                continue;
            }
            const l_logic = std.mem.eql(u8, lo, "&&") or std.mem.eql(u8, lo, "||");
            const r_logic = std.mem.eql(u8, ro, "&&") or std.mem.eql(u8, ro, "||");
            if (implicit and (l_logic or r_logic)) {
                const l_ok = l_logic or (l != none and (src.isPunct(l, '(') or src.isPunct(l, ',') or src.isPunct(l, '?') or src.isPunct(l, ':') or src.isOp(src.opFirst(l), "=") or src.isWord(l, "return") or src.isPunct(l, ';')));
                const r_ok = r_logic or (r != none and (src.isPunct(r, ')') or src.isPunct(r, ',') or src.isPunct(r, '?') or src.isPunct(r, ':') or src.isPunct(r, ';')));
                if (l_ok and r_ok) {
                    try ctx.reportFix(src.toks[i].start, try compareFix(ctx, call_end, " != 0", none), "function '{s}' is called without explicitly comparing result", .{name});
                    continue;
                }
            }
            if (logical_not and std.mem.eql(u8, lo, "!")) {
                try ctx.reportFix(src.toks[i].start, try compareFix(ctx, call_end, " == 0", l), "function '{s}' is compared using logical not operator", .{name});
                continue;
            }
            // Compared to a suspicious constant.
            if (opIn(ro, &comparison_ops) and suspiciousConstantAfter(src, src.nextAfterOp(r))) {
                try ctx.reportTok(i, "function '{s}' is compared to a suspicious constant", .{name});
                continue;
            }
            if (l != none and opIn(lo, &comparison_ops) and suspiciousConstantBefore(src, src.prevBeforeOp(l))) {
                try ctx.reportTok(i, "function '{s}' is compared to a suspicious constant", .{name});
                continue;
            }
            // Used by a non-comparison binary operator.
            if (r != none and opIn(ro, &suspicious_ops)) {
                try ctx.reportTok(i, "results of function '{s}' used by operator '{s}'", .{ name, ro });
                continue;
            }
            if (l != none and opIn(lo, &suspicious_ops) and endsOperand(src, src.prevBeforeOp(l))) {
                try ctx.reportTok(i, "results of function '{s}' used by operator '{s}'", .{ name, lo });
                continue;
            }
        }
    }
}

/// clang-tidy's fix: `op` (` != 0`, ` == 0`) after the call, and the `!`
/// at token `not` removed.
fn compareFix(ctx: *Ctx, call_end: u32, op: []const u8, not: u32) ![]const Fix {
    const src = ctx.src;
    const title = if (not == none) "Compare the result with != 0" else "Compare the result with == 0";
    if (not == none) return oneFix(ctx, title, &.{.{ .start = call_end, .end = call_end, .text = op }});
    return oneFix(ctx, title, &.{
        .{ .start = src.toks[not].start, .end = src.toks[not].end },
        .{ .start = call_end, .end = call_end, .text = op },
    });
}

/// `l`/`r` are the `;`s around the condition clause of a `for` header.
fn isForCondition(src: *const Source, l: u32, r: u32) bool {
    if (!src.isPunct(l, ';') or !src.isPunct(r, ';')) return false;
    // Walk back from `l` to the header's `(` at depth 0.
    var j = src.prev(l);
    while (j != none) : (j = src.prev(j)) {
        if (src.isPunct(j, ')') or src.isPunct(j, ']')) {
            j = src.match[j];
            if (j == none) return false;
            continue;
        }
        if (src.isPunct(j, '(')) return src.isWord(src.prev(j), "for");
        if (src.isPunct(j, ';') or src.isPunct(j, '{') or src.isPunct(j, '}')) return false;
    }
    return false;
}

/// A nonzero integer literal, a negated one, or a character literal,
/// ending the operand.
fn suspiciousConstantAfter(src: *const Source, i_in: u32) bool {
    var i = i_in;
    if (i == none) return false;
    if (src.isPunct(i, '-')) i = src.next(i);
    if (i == none) return false;
    const t = src.toks[i];
    const lit = (t.kind == .number and !isZero(src.tokText(i)) and isInteger(src.tokText(i))) or t.kind == .char;
    if (!lit) return false;
    const after = src.next(i);
    if (after == none) return true;
    const o = src.op(after);
    return src.isPunct(after, ')') or src.isPunct(after, ';') or src.isPunct(after, ',') or
        std.mem.eql(u8, o, "&&") or std.mem.eql(u8, o, "||") or src.isPunct(after, '?') or src.isPunct(after, ':');
}

fn suspiciousConstantBefore(src: *const Source, i: u32) bool {
    if (i == none) return false;
    const t = src.toks[i];
    const lit = (t.kind == .number and !isZero(src.tokText(i)) and isInteger(src.tokText(i))) or t.kind == .char;
    if (!lit) return false;
    var b = src.prev(i);
    if (b != none and src.isPunct(b, '-') and !endsOperand(src, src.prev(b))) b = src.prev(b);
    if (b == none) return true;
    const o = src.op(src.opFirst(b));
    return src.isPunct(b, '(') or src.isPunct(b, ';') or src.isPunct(b, ',') or src.isWord(b, "return") or
        std.mem.eql(u8, o, "&&") or std.mem.eql(u8, o, "||") or std.mem.eql(u8, o, "=") or src.isPunct(b, '?') or src.isPunct(b, ':');
}

fn isZero(text: []const u8) bool {
    var t = text;
    while (t.len > 0 and (t[t.len - 1] == 'u' or t[t.len - 1] == 'U' or t[t.len - 1] == 'l' or t[t.len - 1] == 'L')) t = t[0 .. t.len - 1];
    if (std.mem.startsWith(u8, t, "0x") or std.mem.startsWith(u8, t, "0X") or std.mem.startsWith(u8, t, "0b")) t = t[2..];
    if (t.len == 0) return false;
    for (t) |c| if (c != '0') return false;
    return true;
}

fn isInteger(text: []const u8) bool {
    if (std.mem.startsWith(u8, text, "0x") or std.mem.startsWith(u8, text, "0X")) {
        return std.mem.indexOfAny(u8, text, ".pP") == null;
    }
    return std.mem.indexOfAny(u8, text, ".eE") == null;
}

/// `sizeof(sizeof(...))` and `sizeof(<integer literal>)`, the subset of
/// clang-tidy's sizeof-expression that needs no types.
pub fn sizeofExpression(ctx: *Ctx) !void {
    const src = ctx.src;
    const warn_constant = ctx.optionBool("WarnOnSizeOfConstant", true);
    var i: u32 = 0;
    while (i < src.toks.len) : (i += 1) {
        if (!src.isWord(i, "sizeof")) continue;
        // `sizeof` of a macro body is not code of this file.
        var a = src.next(i);
        var depth: u32 = 0;
        while (a != none and src.isPunct(a, '(')) : (a = src.next(a)) depth += 1;
        if (a == none) continue;
        if (src.isWord(a, "sizeof")) {
            try ctx.reportTok(i, "suspicious usage of 'sizeof(sizeof(...))'", .{});
            continue;
        }
        if (!warn_constant or depth == 0) continue;
        if (src.toks[a].kind != .number or !isInteger(src.tokText(a))) continue;
        // The literal must be the whole operand: `sizeof(10)`.
        var b = src.next(a);
        var closes: u32 = 0;
        while (b != none and src.isPunct(b, ')') and closes < depth) : (b = src.next(b)) closes += 1;
        if (closes != depth) continue;
        try ctx.reportTok(i, "suspicious usage of 'sizeof(K)'; did you mean 'K'?", .{});
    }
}

// ── bugprone-macro-parentheses (a port of MacroParenthesesCheck.cpp) ────────

const MacroTok = struct {
    kind: ctoken.Kind,
    text: []const u8,
    /// Offset in the file.
    offset: u32,
};

const Macro = struct {
    params: []const []const u8,
    variadic: bool,
    function_like: bool,
    body: []const MacroTok,
};

/// Split a `#define` directive (the whole token text, at file offset
/// `base`) into its parameters and body tokens, with `##` joined.
fn parseDefine(arena: std.mem.Allocator, text: []const u8, base: u32) !?Macro {
    var i: usize = 1;
    i = skipBlank(text, i);
    if (!std.mem.startsWith(u8, text[i..], "define")) return null;
    i += "define".len;
    if (i < text.len and ctoken.isIdentChar(text[i])) return null;
    i = skipBlank(text, i);
    const name_start = i;
    while (i < text.len and ctoken.isIdentChar(text[i])) i += 1;
    if (i == name_start) return null;
    var params: std.ArrayList([]const u8) = .empty;
    var variadic = false;
    var function_like = false;
    if (i < text.len and text[i] == '(') {
        function_like = true;
        const close = std.mem.indexOfScalarPos(u8, text, i, ')') orelse return null;
        var it = std.mem.tokenizeAny(u8, text[i + 1 .. close], ", \t\\\r\n");
        while (it.next()) |p| {
            if (std.mem.eql(u8, p, "...")) {
                variadic = true;
                try params.append(arena, "__VA_ARGS__");
            } else if (std.mem.endsWith(u8, p, "...")) {
                variadic = true;
                try params.append(arena, p[0 .. p.len - 3]);
            } else try params.append(arena, p);
        }
        i = close + 1;
    }
    // Tokenize the body behind a dummy word, so a leading `#` is not taken
    // for a directive.
    const body_text = text[i..];
    const padded = try std.fmt.allocPrint(arena, "_ {s}", .{body_text});
    const lexed = try ctoken.tokenize(arena, padded);
    var toks: std.ArrayList(MacroTok) = .empty;
    for (lexed.tokens[1..], 1..) |t, k| {
        const off: u32 = base + @as(u32, @intCast(i)) + t.start - 2;
        const s = t.text(padded);
        if (t.kind == .punct and s.len == 1 and s[0] == '#' and toks.items.len > 0) {
            const prev_tok = lexed.tokens[k - 1];
            const last = &toks.items[toks.items.len - 1];
            if (std.mem.eql(u8, last.text, "#") and prev_tok.end == t.start) {
                last.text = "##";
                continue;
            }
        }
        try toks.append(arena, .{ .kind = t.kind, .text = s, .offset = off });
    }
    return .{ .params = params.items, .variadic = variadic, .function_like = function_like, .body = toks.items };
}

fn skipBlank(text: []const u8, start: usize) usize {
    var i = start;
    while (i < text.len) {
        if (text[i] == ' ' or text[i] == '\t') {
            i += 1;
        } else if (text[i] == '\\' and i + 1 < text.len and (text[i + 1] == '\n' or text[i + 1] == '\r')) {
            i += 1;
            while (i < text.len and (text[i] == '\r' or text[i] == '\n')) i += 1;
        } else if (std.mem.startsWith(u8, text[i..], "/*")) {
            i = if (std.mem.indexOfPos(u8, text, i + 2, "*/")) |e| e + 2 else text.len;
        } else break;
    }
    return i;
}

fn mIs(t: MacroTok, s: []const u8) bool {
    return std.mem.eql(u8, t.text, s);
}

fn mIsAnyOf(t: MacroTok, list: []const []const u8) bool {
    for (list) |s| if (std.mem.eql(u8, t.text, s)) return true;
    return false;
}

fn mIsIdentifier(t: MacroTok) bool {
    return t.kind == .identifier and !source.isKeyword(t.text);
}

/// `if`, `case`, `const`, `struct`: clang-tidy's "language construct" words.
fn mIsKeyword(t: MacroTok) bool {
    return t.kind == .identifier and mIsAnyOf(t, &.{ "if", "case", "const", "struct" });
}

fn mIsVarDeclKeyword(t: MacroTok) bool {
    return t.kind == .identifier and mIsAnyOf(t, &.{ "char", "short", "int", "long", "float", "double", "const", "enum", "inline", "static", "struct", "signed", "unsigned" });
}

fn mIsWarnOp(t: MacroTok) bool {
    return t.kind == .punct and mIsAnyOf(t, &.{ "+", "-", "*", "/", "%", "&", "|", "^" });
}

fn possibleVarDecl(body: []const MacroTok, start: usize) bool {
    if (start >= body.len) return false;
    if (mIsVarDeclKeyword(body[start])) return true;
    if (!mIsIdentifier(body[start])) return false;
    var k = start;
    while (k < body.len and (mIsIdentifier(body[k]) or mIsAnyOf(body[k], &.{ "*", "&", "<", ">" }))) k += 1;
    return k == body.len or mIsAnyOf(body[k], &.{ "=", ";", "[", "(" }) or mIsVarDeclKeyword(body[k]);
}

fn paramIndex(m: Macro, t: MacroTok) ?usize {
    if (t.kind != .identifier) return null;
    for (m.params, 0..) |p, k| if (std.mem.eql(u8, p, t.text)) return k;
    return null;
}

pub fn macroParentheses(ctx: *Ctx) !void {
    const src = ctx.src;
    for (src.toks) |t| {
        if (t.kind != .directive) continue;
        const m = try parseDefine(ctx.arena, t.text(src.text), t.start) orelse continue;
        try macroReplacementList(ctx, m);
        try macroArguments(ctx, m);
    }
}

fn macroReplacementList(ctx: *Ctx, m: Macro) !void {
    const body = m.body;
    if (body.len == 0) return;
    if (possibleVarDecl(body, 0)) return;
    var count: i32 = 0;
    var loc: ?u32 = null;
    for (body, 0..) |t, k| {
        if (mIsKeyword(t)) return;
        if (count == 0 and (mIs(t, ",") or mIs(t, ";"))) return;
        if (t.kind == .punct and mIsAnyOf(t, &.{ "(", "{", "[" })) {
            count += 1;
        } else if (t.kind == .punct and mIsAnyOf(t, &.{ ")", "}", "]" })) {
            count -= 1;
            if (count < 0) return;
        } else if (count <= 0 and mIsWarnOp(t)) {
            if (k == 0 and k + 1 != body.len and !mIsAnyOf(t, &.{ "+", "-" })) return;
            if (mIs(body[body.len - 1], "*")) return;
            loc = t.offset;
        }
    }
    if (loc) |l| {
        const a = body[0].offset;
        const last = body[body.len - 1];
        const b: u32 = last.offset + @as(u32, @intCast(last.text.len));
        // A body with a block or a `;` is code, not an expression (a
        // function the macro defines): parentheses would break it.
        const code = for (body) |t| {
            if (t.kind == .punct and mIsAnyOf(t, &.{ "{", "}", ";" })) break true;
        } else false;
        const fx: []const Fix = if (code) &.{} else try oneFix(ctx, "Enclose the replacement list in parentheses", &.{
            .{ .start = a, .end = a, .text = "(" },
            .{ .start = b, .end = b, .text = ")" },
        });
        try ctx.reportFix(l, fx, "macro replacement list should be enclosed in parentheses", .{});
    }
}

fn macroArguments(ctx: *Ctx, m: Macro) !void {
    const body = m.body;
    if (body.len < 3) return;
    var var_decl = possibleVarDecl(body, 0);
    var found_goto = false;
    var k: usize = 1;
    while (k + 1 < body.len) : (k += 1) {
        const prev_t = body[k - 1];
        const next_t = body[k + 1];
        const t = body[k];
        if (var_decl) {
            if (mIsAnyOf(t, &.{ "=", ";", "[", "(" })) var_decl = false;
            continue;
        }
        if (t.kind == .identifier and mIs(t, "goto")) {
            found_goto = true;
            continue;
        }
        if (found_goto) {
            found_goto = mIs(t, "*");
            continue;
        }
        if (paramIndex(m, t) == null) continue;
        if (mIsAnyOf(prev_t, &.{ "(", "{", "[", ",", ";" }) and mIsAnyOf(next_t, &.{ ")", "}", "]", ",", ";" })) continue;
        if (mIsAnyOf(prev_t, &.{ "#", "##" }) or mIs(next_t, "##")) continue;
        if (mIsAnyOf(prev_t, &.{ ".", "->" })) continue;
        if (prev_t.kind == .string or next_t.kind == .string) continue;
        if (mIsIdentifier(prev_t) or mIsKeyword(prev_t) or mIsIdentifier(next_t) or mIsKeyword(next_t)) continue;
        if (mIs(next_t, "(")) continue;
        if (mIs(prev_t, "(") and mIs(next_t, "*") and k + 2 < body.len and mIs(body[k + 2], ")")) continue;
        if ((mIs(prev_t, "=") or (prev_t.kind == .identifier and mIs(prev_t, "return"))) and mIs(next_t, ";")) continue;
        if (m.variadic) continue;
        const end: u32 = t.offset + @as(u32, @intCast(t.text.len));
        try ctx.reportFix(t.offset, try oneFix(ctx, "Enclose the macro argument in parentheses", &.{
            .{ .start = t.offset, .end = t.offset, .text = "(" },
            .{ .start = end, .end = end, .text = ")" },
        }), "macro argument should be enclosed in parentheses", .{});
    }
}

// ── tests ───────────────────────────────────────────────────────────────────

const expect = engine.expectFindings;

test "bugprone-assignment-in-if-condition" {
    try expect("a.c", "bugprone-assignment-in-if-condition",
        \\int f(int a, int b) {
        \\    if (a = b) a++;
        \\    if ((a = b) != 0 && (b += 1)) a++;
        \\    if (a == b) a++;
        \\    while (a = b) a--;
        \\    if (a = b) a++; // NOLINT(bugprone-assignment-in-if-condition)
        \\    if (sizeof(enum { K = 1 })) a++;
        \\    return a;
        \\}
    , &.{
        .{ .line = 2, .col = 11, .check = "bugprone-assignment-in-if-condition" },
        .{ .line = 3, .col = 12, .check = "bugprone-assignment-in-if-condition" },
        .{ .line = 3, .col = 28, .check = "bugprone-assignment-in-if-condition" },
    });
}

test "bugprone-suspicious-semicolon" {
    try expect("a.c", "bugprone-suspicious-semicolon",
        \\int f(int a) {
        \\    if (a);
        \\        a++;
        \\    if (a); else a--;
        \\    for (;a;);
        \\        a++;
        \\    while (a--);
        \\    a++;
        \\    while (a--)
        \\        ;
        \\    do ; while (a);
        \\    if (a); // NOLINT
        \\    return a;
        \\}
    , &.{
        .{ .line = 2, .col = 11, .check = "bugprone-suspicious-semicolon" },
        .{ .line = 5, .col = 14, .check = "bugprone-suspicious-semicolon" },
    });
}

test "bugprone-switch-missing-default-case" {
    try expect("a.c", "bugprone-switch-missing-default-case",
        \\enum E { A, B };
        \\#define K 3
        \\int f(int a, enum E e) {
        \\    switch (a) { case 1: return 1; case 'x': break; }
        \\    switch (a) { case 1: break; default: break; }
        \\    switch (e) { case A: break; }
        \\    switch (a) { case K: break; }
        \\    switch (a) { case 1: switch (e) { default: break; } }
        \\    switch (a) { case 1: break; } // NOLINT
        \\    return 0;
        \\}
    , &.{
        .{ .line = 4, .col = 5, .check = "bugprone-switch-missing-default-case" },
        .{ .line = 7, .col = 5, .check = "bugprone-switch-missing-default-case" },
        .{ .line = 8, .col = 5, .check = "bugprone-switch-missing-default-case" },
    });
    // Not oracle-comparable: a label named by a header's constant could be
    // an enumerator; without types mc stays silent.
    try expect("a.c", "bugprone-switch-missing-default-case",
        \\#include "other.h"
        \\int f(int a) {
        \\    switch (a) { case OTHER: break; }
        \\    return 0;
        \\}
    , &.{});
}

test "bugprone-unsafe-functions" {
    try expect("a.c", "bugprone-unsafe-functions",
        \\char *gets(char *);
        \\void bzero(void *, unsigned long);
        \\char *strcpy(char *, const char *);
        \\struct s { char *(*gets)(char *); };
        \\void f(char *b, struct s *p) {
        \\    gets(b);
        \\    bzero(b, 3);
        \\    p->gets(b);
        \\    strcpy(b, "x");
        \\    setbuf(0, b); // NOLINT
        \\}
    , &.{
        .{ .line = 6, .col = 5, .check = "bugprone-unsafe-functions" },
        .{ .line = 7, .col = 5, .check = "bugprone-unsafe-functions" },
    });
}

test "bugprone-suspicious-string-compare" {
    try expect("a.c", "bugprone-suspicious-string-compare",
        \\int x;
        \\int f(const char *a, const char *b) {
        \\    if (strcmp(a, b)) return 1;
        \\    if (!strcmp(a, b)) return 2;
        \\    if (strcmp(a, b) == 0) return 3;
        \\    if (strcmp(a, b) == -1) return 4;
        \\    if (x && strncmp(a, b, 2)) return 5;
        \\    while ((memcmp(a, b, 1))) return 6;
        \\    int n = strcmp(a, b) + 1;
        \\    int m = strcmp(a, b) < 0 && x;
        \\    for (; strcmp(a, b); ) {}
        \\    return strcmp(a, b); // NOLINT
        \\}
    , &.{
        .{ .line = 3, .col = 9, .check = "bugprone-suspicious-string-compare" },
        .{ .line = 6, .col = 9, .check = "bugprone-suspicious-string-compare" },
        .{ .line = 7, .col = 14, .check = "bugprone-suspicious-string-compare" },
        .{ .line = 8, .col = 13, .check = "bugprone-suspicious-string-compare" },
        .{ .line = 9, .col = 13, .check = "bugprone-suspicious-string-compare" },
        .{ .line = 11, .col = 12, .check = "bugprone-suspicious-string-compare" },
    });
}

test "bugprone-sizeof-expression" {
    try expect("a.c", "bugprone-sizeof-expression",
        \\int f(int x) {
        \\    return sizeof(sizeof(x)) + sizeof(10) + sizeof(x) + sizeof(int) + sizeof (1.5);
        \\}
        \\int g(void) { return sizeof(4); } // NOLINT
    , &.{
        .{ .line = 2, .col = 12, .check = "bugprone-sizeof-expression" },
        .{ .line = 2, .col = 32, .check = "bugprone-sizeof-expression" },
    });
}

test "bugprone-macro-parentheses" {
    try expect("a.c", "bugprone-macro-parentheses",
        \\#define NEG -1
        \\#define ADD(a,b) a+b
        \\#define SQ(x) x*x
        \\#define MUL(a,b) ((a)*b)
        \\#define SUM3(a,b,c) (a+b+c)
        \\#define CALL(f, x) f(x + 1)
        \\#define OK(a, b) ((a) + (b))
        \\#define STR(x) #x
        \\#define CAT(a, b) a##b
        \\#define PTR void *
        \\#define DECL(t, n) t n = 0
        \\#define V(...) f(1 + __VA_ARGS__)
        \\#define FIELD(p) p->x + 1
        \\#define BAD(a) a+1 // NOLINT
    , &.{
        .{ .line = 1, .col = 13, .check = "bugprone-macro-parentheses" },
        .{ .line = 2, .col = 19, .check = "bugprone-macro-parentheses" },
        .{ .line = 4, .col = 23, .check = "bugprone-macro-parentheses" },
        .{ .line = 5, .col = 22, .check = "bugprone-macro-parentheses" },
        .{ .line = 5, .col = 24, .check = "bugprone-macro-parentheses" },
        .{ .line = 5, .col = 26, .check = "bugprone-macro-parentheses" },
        .{ .line = 6, .col = 22, .check = "bugprone-macro-parentheses" },
        .{ .line = 13, .col = 23, .check = "bugprone-macro-parentheses" },
    });
}

test "bugprone fixes: macro parentheses, semicolons, string compares" {
    // clang-tidy's edits: parentheses around the argument or the list.
    try engine.expectFixed("a.c", "bugprone-macro-parentheses",
        \\#define NEG -1
        \\#define ADD(a,b) a+b
        \\#define SUM3(a,b,c) (a+b+c)
        \\#define LONG(a) (a + \
        \\    1) * 2
    ,
        \\#define NEG (-1)
        \\#define ADD(a,b) (a+b)
        \\#define SUM3(a,b,c) ((a)+(b)+(c))
        \\#define LONG(a) (((a) + \
        \\    1) * 2)
    );
    // A macro whose body is code (it defines a function): reported, as by
    // clang-tidy, but parentheses would break it.
    const code = "#define DEF(n) API void *get##n(void) { return 0; }\n";
    try expect("a.c", "bugprone-macro-parentheses", code, &.{.{ .line = 1, .col = 25, .check = "bugprone-macro-parentheses" }});
    try engine.expectFixed("a.c", "bugprone-macro-parentheses", code, code);
    // The `;` goes, so the next statement becomes the body (a guess at the
    // intent, so not the preferred fix); none when no statement follows.
    try engine.expectFixed("a.c", "bugprone-suspicious-semicolon",
        \\int f(int a) {
        \\    if (a);
        \\        a++;
        \\    for (;a;);
        \\        a++;
        \\    if (a);
        \\}
    ,
        \\int f(int a) {
        \\    if (a)
        \\        a++;
        \\    for (;a;)
        \\        a++;
        \\    if (a);
        \\}
    );
    try engine.expectFixed("a.c", "bugprone-suspicious-string-compare",
        \\int f(const char *a, const char *b) {
        \\    if (strcmp(a, b)) return 1;
        \\    while ((memcmp(a, b, 1)) && a) return 2;
        \\    return strcmp(a, b) == -1;
        \\}
    ,
        \\int f(const char *a, const char *b) {
        \\    if (strcmp(a, b) != 0) return 1;
        \\    while ((memcmp(a, b, 1) != 0) && a) return 2;
        \\    return strcmp(a, b) == -1;
        \\}
    );
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cfg = try @import("config.zig").merge(arena, "-*", &.{}, .{
        .checks = "bugprone-suspicious-string-compare",
        .options = &.{.{ .key = "bugprone-suspicious-string-compare.WarnOnLogicalNotComparison", .value = "true" }},
    });
    const text = "int f(const char *a) { return !strcmp(a, \"x\"); }";
    const r = try engine.lintText(arena, "a.c", text, &cfg, .{});
    try std.testing.expectEqual(@as(usize, 1), r.findings.len);
    try std.testing.expectEqualStrings("int f(const char *a) { return strcmp(a, \"x\") == 0; }", try fix.applyEdits(arena, text, r.findings[0].fixes[0].edits));
}

test {
    _ = csyntax;
}
