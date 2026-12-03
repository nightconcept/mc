//! The line breaker: lays out one statement (an "unwrapped line") that does
//! not fit in ColumnLimit, or that has to break, choosing where to break and
//! how far to indent each continuation the way clang-format does.
//!
//! The model follows clang-format's: every token can go on the current line
//! or start a new one; each choice moves a state (the column, plus a stack
//! of indentation rules for the open brackets and the operator nesting) and
//! costs a penalty (for the break itself, which depends on where it is, and
//! for every character past the limit). A best-first search over the
//! choices finds the cheapest layout. The behaviour (the rules for where a
//! break is allowed or required, the penalties, the indentation of a
//! continuation) is clang-format's ContinuationIndenter, TokenAnnotator and
//! UnwrappedLineFormatter, used as the reference for what clang-format 22
//! does; this is a separate implementation for C, on mc's own tokens.

const std = @import("std");
const lex = @import("lex.zig");
const style_mod = @import("style.zig");
const comment = @import("comment.zig");
const Style = style_mod.Style;

const none: u32 = std.math.maxInt(u32);

/// Operator precedence, as clang-format ranks it.
const prec = struct {
    const unknown: u8 = 0;
    const comma: u8 = 1;
    const assignment: u8 = 2;
    const conditional: u8 = 3;
    const logical_or: u8 = 4;
    const logical_and: u8 = 5;
    const inclusive_or: u8 = 6;
    const exclusive_or: u8 = 7;
    const bit_and: u8 = 8;
    const equality: u8 = 9;
    const relational: u8 = 10;
    const spaceship: u8 = 11;
    const shift: u8 = 12;
    const additive: u8 = 13;
    const multiplicative: u8 = 14;
    const pointer_to_member: u8 = 15;
    const unary: u8 = 16;
    const arrow_and_period: u8 = 17;
};

/// What the engine knows about a token.
pub const Role = enum(u8) {
    none,
    unary,
    binary,
    assign,
    pointer,
    prefix_incdec,
    postfix_incdec,
    ternary,
    cast_rparen,
    block_lbrace,
    braced_lbrace,
    case_colon,
    label_colon,
    bitfield_colon,
    asm_colon,
    ctrl_lparen,
    call_lparen,
    decl_lparen,
};

const Type = enum(u8) {
    unknown,
    binary,
    unary,
    trailing_unary,
    pointer,
    conditional,
    cast_rparen,
    start_of_name,
    fn_decl_name,
    fn_decl_lparen,
    designated_period,
    designated_lsquare,
    subscript_lsquare,
    array_init_lsquare,
    bitfield_colon,
    case_colon,
    label_colon,
    asm_colon,
};

const BlockKind = enum(u8) { unknown, block, braced };

pub const Tok = struct {
    // ── filled in by the caller ──
    text: []const u8,
    kind: lex.Kind,
    role: Role = .none,
    /// Spaces before the token when it stays on the line.
    spaces: u32 = 0,
    /// Newlines before the token in the original.
    nl_before: u32 = 0,
    /// Column of the token in the original.
    orig_col: u32 = 0,
    /// A C keyword (not an identifier).
    keyword: bool = false,

    // ── computed ──
    width: u32 = 0,
    last_width: u32 = 0,
    multiline: bool = false,
    typ: Type = .unknown,
    block: BlockKind = .unknown,
    must: bool = false,
    can: bool = false,
    nesting: u32 = 0,
    binding: u32 = 0,
    match: u32 = none,
    params: u32 = 0,
    split: u32 = 0,
    total: u32 = 0,
    tail: u32 = 0,
    /// Fake parentheses opened before the token (innermost first) and the
    /// number closed after it.
    fake_l: [24]u8 = undefined,
    fake_l_len: u8 = 0,
    fake_r: u8 = 0,
    op_index: u32 = 0,
    next_op: u32 = none,
    starts_bin: bool = false,
    ends_bin: bool = false,
    /// Index into `Line.lists` for a `{` with a comma separated list.
    list: u32 = none,
    /// A line comment as printed (see comment.normalizeLine).
    norm: []const u8 = "",
    /// The line comments that continue this one on the next lines, as
    /// printed (a line comment section).
    section: []const []const u8 = &.{},

    fn isP(t: Tok, s: []const u8) bool {
        return t.kind == .punct and std.mem.eql(u8, t.text, s);
    }
    fn isW(t: Tok, s: []const u8) bool {
        return t.kind == .ident and std.mem.eql(u8, t.text, s);
    }
    fn isComment(t: Tok) bool {
        return t.kind == .line_comment or t.kind == .block_comment;
    }
    fn isIdent(t: Tok) bool {
        return t.kind == .ident and !t.keyword;
    }
    fn opens(t: Tok) bool {
        return t.isP("(") or t.isP("[") or t.isP("{");
    }
    fn closes(t: Tok) bool {
        return t.isP(")") or t.isP("]") or t.isP("}");
    }
    fn isString(t: Tok) bool {
        return t.kind == .string;
    }
    fn isMemberAccess(t: Tok) bool {
        return (t.isP("->") or t.isP(".")) and t.typ != .designated_period;
    }
    fn isPointerOrReference(t: Tok) bool {
        return t.isP("*") or t.isP("&") or t.isP("&&");
    }
    /// Precedence of the operator by its spelling (clang-format's
    /// getPrecedence, whatever the token's role).
    fn precedence(t: Tok) u8 {
        if (t.kind != .punct) return prec.unknown;
        const p = t.text;
        const tab = [_]struct { []const u8, u8 }{
            .{ ",", prec.comma },          .{ "=", prec.assignment },     .{ "*=", prec.assignment },    .{ "/=", prec.assignment },
            .{ "%=", prec.assignment },    .{ "+=", prec.assignment },    .{ "-=", prec.assignment },    .{ "<<=", prec.assignment },
            .{ ">>=", prec.assignment },   .{ "&=", prec.assignment },    .{ "^=", prec.assignment },    .{ "|=", prec.assignment },
            .{ "?", prec.conditional },    .{ "||", prec.logical_or },    .{ "&&", prec.logical_and },   .{ "|", prec.inclusive_or },
            .{ "^", prec.exclusive_or },   .{ "&", prec.bit_and },        .{ "==", prec.equality },      .{ "!=", prec.equality },
            .{ "<", prec.relational },     .{ ">", prec.relational },     .{ "<=", prec.relational },    .{ ">=", prec.relational },
            .{ "<<", prec.shift },         .{ ">>", prec.shift },         .{ "+", prec.additive },       .{ "-", prec.additive },
            .{ "*", prec.multiplicative }, .{ "/", prec.multiplicative }, .{ "%", prec.multiplicative }, .{ "->*", prec.pointer_to_member },
        };
        for (tab) |e| if (std.mem.eql(u8, p, e[0])) return e[1];
        return prec.unknown;
    }
    fn isBinaryOperator(t: Tok) bool {
        return t.precedence() > prec.comma;
    }
};

pub const LineInfo = struct {
    /// Indentation of the line.
    first_indent: u32,
    /// Column of the first token, when not `first_indent` (`#` of a
    /// directive indented after the hash).
    start_column: ?u32 = null,
    /// Nesting level of the line (0 = top level).
    level: u32 = 0,
    /// A declaration context (file scope, struct body): clang-format's
    /// MustBeDeclaration.
    must_be_decl: bool = false,
    /// Part of a preprocessor directive (two columns are kept for ` \`).
    in_pp: bool = false,
    multi_var: bool = false,
};

/// The layout chosen for each token: starts a new line (at `col`) or
/// follows the previous one after `spaces`.
pub const Decision = struct {
    newline: bool,
    /// Column when `newline`, else spaces before the token.
    col: u32,
    /// A string literal broken over several lines: the byte offsets in
    /// its text where each continuation starts (BreakStringLiterals).
    splits: []const u32 = &.{},
    /// A block comment as printed (ReflowComments), when it was laid out.
    rows: []const comment.Row = &.{},
};

const Format = struct {
    columns: u32,
    sizes: []u32,
    line_count: u32,
    total_width: u32,
};

const List = struct {
    lbrace: u32,
    commas: []u32,
    item_lengths: []u32,
    formats: []Format,
    has_nested_braced_list: bool,
};

pub const Error = error{OutOfMemory};

// ── annotation ──────────────────────────────────────────────────────────

const Line = struct {
    arena: std.mem.Allocator,
    style: *const Style,
    toks: []Tok,
    info: LineInfo,
    might_be_fn_decl: bool = false,
    starts_with_for: bool = false,
    /// The token after a leading macro clang-format would put on a line of
    /// its own were it followed by a line break (none if there is none).
    leading_macro_end: u32 = none,
    lists: std.ArrayList(List) = .empty,
    // Expression parser cursor.
    cur: u32 = 0,

    fn n(l: *const Line) u32 {
        return @intCast(l.toks.len);
    }

    fn prevNonComment(l: *const Line, k: u32) u32 {
        var i = k;
        while (i > 0) {
            i -= 1;
            if (!l.toks[i].isComment()) return i;
        }
        return none;
    }

    fn nextNonComment(l: *const Line, k: u32) u32 {
        var i = k + 1;
        while (i < l.n()) : (i += 1) if (!l.toks[i].isComment()) return i;
        return none;
    }

    fn isTrailingComment(l: *const Line, k: u32) bool {
        const t = l.toks[k];
        if (!t.isComment()) return false;
        return t.kind == .line_comment or k + 1 >= l.n() or l.toks[k + 1].nl_before > 0;
    }

    fn closesBlockOrBlockTypeList(l: *const Line, k: u32) bool {
        const m = l.toks[k].match;
        return m != none and l.toks[k].isP("}") and l.opensBlockOrBlockTypeList(m);
    }

    fn opensBlockOrBlockTypeList(l: *const Line, k: u32) bool {
        const t = l.toks[k];
        if (t.typ == .array_init_lsquare) return true;
        return t.isP("{") and (t.block == .block or (!l.style.cpp11_braced_list_style and t.nesting == 0));
    }
};

fn textWidth(s: []const u8) u32 {
    var w: u32 = 0;
    for (s) |b| {
        if (b & 0xC0 != 0x80) w += 1;
    }
    return w;
}

/// Simple type specifiers that are keywords in C (clang-format's
/// isTypeName for C).
fn isTypeName(t: Tok) bool {
    if (t.kind != .ident or !t.keyword) return false;
    const names = [_][]const u8{
        "void", "char", "short", "int", "long", "float", "double", "signed", "unsigned", "_Bool", "bool", "__int64", "typeof", "__typeof__", "__int128", "_BitInt",
    };
    for (names) |w| if (std.mem.eql(u8, t.text, w)) return true;
    return false;
}

/// `NTSYSAPI T f(...)` or `SHSTDAPI_(T) f(...)`: an all-caps word (five
/// characters or more) or macro call that starts the line and is followed
/// by a name (clang-format's FunctionLikeOrFreestandingMacro).
fn leadingMacroEnd(toks: []const Tok) u32 {
    if (toks.len < 3 or toks[0].kind != .ident or toks[0].keyword) return none;
    for (toks[0].text) |c| if (std.ascii.isLower(c)) return none;
    var end: u32 = 1;
    if (toks[1].isP("(") and toks[1].match != none) {
        end = toks[1].match + 1;
    } else if (toks[0].text.len < 5) return none;
    if (end >= toks.len or toks[end].kind != .ident) return none;
    return end;
}

fn annotate(l: *Line) Error!void {
    const toks = l.toks;
    const s = l.style;
    // Widths.
    for (toks) |*t| {
        if (t.kind == .line_comment) t.norm = try comment.normalizeLine(l.arena, t.text, s.spaces_in_line_comment_prefix_min);
        if (std.mem.indexOfScalar(u8, t.text, '\n')) |nl| {
            t.multiline = true;
            t.width = textWidth(std.mem.trimEnd(u8, t.text[0..nl], "\r"));
            const last = t.text[std.mem.lastIndexOfScalar(u8, t.text, '\n').? + 1 ..];
            t.last_width = @intCast(lex.columnAfter(last, 0, s.tab_width));
        } else {
            t.width = textWidth(t.text);
            t.last_width = t.width;
        }
    }
    // Brackets, nesting and binding strength.
    var stack: [256]u32 = undefined;
    var binding: [257]u32 = undefined;
    binding[0] = 1;
    var depth: usize = 0;
    for (toks, 0..) |*t, i| {
        if (t.closes() and depth > 0) {
            const o = stack[depth - 1];
            const match = (t.isP(")") and toks[o].isP("(")) or (t.isP("]") and toks[o].isP("[")) or (t.isP("}") and toks[o].isP("{"));
            if (match) {
                t.nesting = @intCast(depth);
                t.binding = binding[depth];
                toks[o].match = @intCast(i);
                t.match = o;
                depth -= 1;
                continue;
            }
        }
        t.nesting = @intCast(depth);
        t.binding = binding[depth];
        if (t.opens()) {
            if (depth == stack.len) return error.OutOfMemory;
            stack[depth] = @intCast(i);
            var inc: u32 = 1;
            if (t.isP("[")) {
                const pc = l.prevNonComment(@intCast(i));
                const in_braces = depth > 0 and toks[stack[depth - 1]].isP("{");
                if (pc != none and in_braces and (toks[pc].isP("{") or toks[pc].isP(","))) {
                    t.typ = .designated_lsquare;
                } else if (pc != none and (toks[pc].typ == .binary or toks[pc].isP(",") or toks[pc].isP("(") or toks[pc].isP("[") or
                    toks[pc].isP("?") or toks[pc].isP(":") or toks[pc].isW("return")))
                {
                    t.typ = .array_init_lsquare;
                } else {
                    t.typ = .subscript_lsquare;
                    inc = 10;
                }
            }
            depth += 1;
            binding[depth] = binding[depth - 1] + inc;
        }
    }
    // Types.
    for (toks, 0..) |*t, i| {
        if (t.typ != .unknown) continue;
        t.typ = switch (t.role) {
            .binary, .assign => if (t.isP(":")) .unknown else .binary,
            .unary, .prefix_incdec => .unary,
            .postfix_incdec => .trailing_unary,
            .pointer => .pointer,
            .ternary => .conditional,
            .cast_rparen => .cast_rparen,
            .case_colon => .case_colon,
            .label_colon => .label_colon,
            .bitfield_colon => .bitfield_colon,
            .asm_colon => .asm_colon,
            else => .unknown,
        };
        if (t.role == .block_lbrace) t.block = .block;
        if (t.role == .braced_lbrace) t.block = .braced;
        if (t.typ == .unknown and t.isP(".")) {
            const pc = l.prevNonComment(@intCast(i));
            if (pc != none and (toks[pc].isP(",") or toks[pc].isP("{"))) t.typ = .designated_period;
        }
        // Operators the engine has no role for (in `#if` conditions).
        if (t.typ == .unknown and t.role == .none and t.kind == .punct) {
            const pc = l.prevNonComment(@intCast(i));
            const operand_end = pc != none and (toks[pc].kind == .ident or toks[pc].kind == .number or
                toks[pc].kind == .char or toks[pc].kind == .string or toks[pc].isP(")") or toks[pc].isP("]"));
            if (t.isP("!") or t.isP("~")) {
                t.typ = .unary;
            } else if (t.isP("-") or t.isP("+") or t.isP("*") or t.isP("&")) {
                t.typ = if (operand_end) .binary else .unary;
            } else if (t.isBinaryOperator() and operand_end) {
                t.typ = .binary;
            }
        }
    }
    for (toks) |*t| {
        if (t.isP("{") and t.block == .unknown) t.block = if (t.match == none) .block else .braced;
    }
    for (toks, 0..) |*t, i| {
        if (t.isP("}") and t.match != none) t.block = toks[t.match].block;
        if (i > 0 and t.typ == .unknown and isStartOfName(l, @intCast(i))) t.typ = .start_of_name;
    }
    // Parameter counts.
    for (toks, 0..) |*t, i| {
        if (!t.opens() or t.match == none) continue;
        var k: u32 = @intCast(i + 1);
        var count: u32 = 0;
        while (k < t.match) : (k += 1) {
            const u = toks[k];
            if (u.isP(",")) count += 1 else if (count == 0 and !u.isComment()) count = 1;
            if (u.opens() and u.match != none) k = u.match;
        }
        t.params = count;
    }
    l.starts_with_for = toks.len > 0 and toks[0].isW("for");
    // MightBeFunctionDecl: a declaration line with a top-level `(` that is
    // not after an operator.
    if (l.info.must_be_decl and toks.len > 0 and !toks[0].isP("(")) {
        for (toks, 0..) |t, i| {
            if (t.nesting != 0) continue;
            if (t.isP("=")) break;
            if (t.isP("(")) {
                const pc = l.prevNonComment(@intCast(i));
                if (pc == none or (toks[pc].typ != .binary and !toks[pc].isW("__attribute__") and !toks[pc].isW("__declspec"))) {
                    l.might_be_fn_decl = true;
                    break;
                }
            }
        }
    }
    // The function name of a declaration.
    {
        var start: u32 = 0;
        while (start < toks.len and toks[start].isComment()) start += 1;
        var k = start + 1;
        while (k < toks.len) : (k += 1) {
            if (toks[k].isP("{") and toks[k].block == .braced) break;
            if (isFunctionDeclarationName(l, k)) {
                toks[k].typ = .fn_decl_name;
                const open = k + 1;
                if (toks[open].typ == .unknown) toks[open].typ = .fn_decl_lparen;
                break;
            }
        }
    }
    try expressionParse(l);
    try formattingInfo(l);
}

fn isStartOfName(l: *const Line, k: u32) bool {
    const t = l.toks[k];
    if (!t.isIdent()) return false;
    var p = l.prevNonComment(k);
    while (p != none and l.toks[p].isW("const")) p = l.prevNonComment(p);
    if (p == none) return false;
    const pt = l.toks[p];
    // `#define NAME`, `#if NAME`.
    if (pt.kind == .ident and p > 0 and l.toks[p - 1].kind == .hash) return false;
    if (pt.isIdent() or pt.isW("auto")) return true;
    if (pt.typ == .pointer) return true;
    return isTypeName(pt);
}

fn isFunctionDeclarationName(l: *const Line, k: u32) bool {
    const toks = l.toks;
    const t = toks[k];
    if (t.typ != .start_of_name or t.nesting != 0) return false;
    var next = k + 1;
    while (next + 1 < toks.len and toks[next].isP("##") and toks[next + 1].kind == .ident) next += 2;
    if (next >= toks.len or !toks[next].isP("(") or toks[next].match == none) return false;
    const close = toks[next].match;
    const last = toks[toks.len - 1];
    if (last.isP("{")) return true;
    if (next + 1 == close) return true;
    if (close + 1 < toks.len and toks[close + 1].typ == .pointer) return true;
    if (toks[next + 1].isIdent() and !last.isP(";")) return true;
    var i = next + 1;
    while (i < close) : (i += 1) {
        const u = toks[i];
        if (u.isP("(") and u.match != none) {
            i = u.match;
            continue;
        }
        if (u.isW("const") or isTypeName(u) or u.typ == .pointer or u.typ == .start_of_name or u.isP("...")) return true;
        if (u.isP("{") or u.kind == .number or u.kind == .string or u.kind == .char) return false;
    }
    return false;
}

// ── fake parentheses (clang-format's ExpressionParser) ──────────────────

fn addFake(l: *Line, start: u32, p: u8, end_opt: u32) void {
    const t = &l.toks[start];
    if (t.fake_l_len < t.fake_l.len) {
        t.fake_l[t.fake_l_len] = p;
        t.fake_l_len += 1;
    }
    if (p > prec.unknown) t.starts_bin = true;
    var end = end_opt;
    if (end == none and l.cur < l.n()) end = l.prevNonComment(l.cur);
    if (end != none) {
        l.toks[end].fake_r += 1;
        if (p > prec.unknown) l.toks[end].ends_bin = true;
    }
}

fn exprNext(l: *Line, skip_leading_comments: bool) void {
    if (l.cur < l.n()) l.cur += 1;
    while (l.cur < l.n() and (l.toks[l.cur].nl_before == 0 or skip_leading_comments) and l.isTrailingComment(l.cur)) l.cur += 1;
}

fn currentPrecedence(l: *const Line) i32 {
    if (l.cur >= l.n()) return -1;
    const t = l.toks[l.cur];
    if (t.typ == .conditional) return prec.conditional;
    if (t.isP(";") or t.typ == .asm_colon) return 0;
    if (t.typ == .binary or t.isP(",")) return t.precedence();
    if (t.isP(".") or t.isP("->")) return prec.arrow_and_period;
    return -1;
}

fn exprParse(l: *Line, precedence: u8, depth: u32) void {
    if (depth > 400) return;
    while (l.cur < l.n() and l.toks[l.cur].isW("return")) exprNext(l, true);
    if (l.cur >= l.n() or precedence > prec.arrow_and_period) return;
    if (precedence == prec.conditional) {
        while (l.cur < l.n() and l.isTrailingComment(l.cur)) exprNext(l, true);
        const start = l.cur;
        exprParse(l, prec.logical_or, depth + 1);
        if (l.cur >= l.n() or !l.toks[l.cur].isP("?")) return;
        exprNext(l, true);
        exprParse(l, prec.assignment, depth + 1);
        if (l.cur >= l.n() or l.toks[l.cur].typ != .conditional) return;
        exprNext(l, true);
        exprParse(l, prec.assignment, depth + 1);
        if (start < l.n()) addFake(l, start, prec.conditional, none);
        return;
    }
    if (precedence == prec.unary) {
        var ops: [64]u32 = undefined;
        var n_ops: usize = 0;
        while (l.cur < l.n() and l.toks[l.cur].typ == .unary) {
            if (n_ops < ops.len) {
                ops[n_ops] = l.cur;
                n_ops += 1;
            }
            exprNext(l, true);
        }
        exprParse(l, prec.arrow_and_period, depth + 1);
        var i = n_ops;
        while (i > 0) {
            i -= 1;
            addFake(l, ops[i], prec.unknown, none);
        }
        return;
    }
    const start = l.cur;
    var latest: u32 = none;
    var op_index: u32 = 0;
    while (l.cur < l.n()) {
        exprParse(l, precedence + 1, depth + 1);
        const cp = currentPrecedence(l);
        if (l.cur >= l.n()) break;
        const c = l.toks[l.cur];
        if ((c.closes() and c.match != none) or (cp != -1 and cp < precedence) or
            (cp == prec.conditional and precedence == prec.assignment and c.isP(":"))) break;
        if (c.opens()) {
            while (l.cur < l.n() and (!l.toks[l.cur].closes() or l.toks[l.cur].opens())) {
                exprNext(l, true);
                exprParse(l, 0, depth + 1);
            }
            exprNext(l, true);
        } else {
            if (cp == precedence) {
                if (latest != none) l.toks[latest].next_op = l.cur;
                latest = l.cur;
                l.toks[l.cur].op_index = op_index;
                op_index += 1;
            }
            exprNext(l, precedence > 0);
        }
    }
    if (latest != none and (l.cur < l.n() or precedence > 0) and start < l.n()) {
        addFake(l, start, if (precedence == prec.arrow_and_period) prec.unknown else precedence, none);
    }
}

fn expressionParse(l: *Line) Error!void {
    l.cur = 0;
    exprParse(l, 0, 0);
}

// ── formatting information (TokenAnnotator::calculateFormattingInformation)

fn formattingInfo(l: *Line) Error!void {
    const toks = l.toks;
    const s = l.style;
    const limit = s.column_limit;
    toks[0].total = if (toks[0].multiline) limit else (l.info.start_column orelse 0) + toks[0].width;
    const in_fn_decl = l.might_be_fn_decl;
    for (toks[1..], 1..) |*t, i| {
        const k: u32 = @intCast(i);
        if (t.kind == .line_comment and t.nl_before == 0) {
            // A parameter that started a line keeps its break when a line
            // comment follows it.
            var p = k;
            while (p > 0) {
                p -= 1;
                const u = toks[p];
                if (u.isComment() or u.isP("}")) break;
                if (p > 0 and toks[p - 1].isP(",")) {
                    if (u.nl_before > 0) toks[p].must = true;
                    break;
                }
            }
        }
        t.must = t.must or mustBreakBefore(l, k);
        if (!t.must and in_fn_decl and t.typ == .fn_decl_name) t.must = mustBreakForReturnType(l);
        t.can = t.must or canBreakBefore(l, k);
        t.total = if (t.must or t.multiline) toks[k - 1].total + limit else toks[k - 1].total + t.width + t.spaces;
        t.split = splitPenalty(l, k, in_fn_decl) + 20 * t.binding;
    }
    // Unbreakable tails.
    var tail: u32 = 0;
    var k = toks.len;
    while (k > 0) {
        k -= 1;
        const t = &toks[k];
        t.tail = tail;
        if (t.can or t.isComment() or t.isString()) tail = 0 else tail += t.width + t.spaces;
    }
    // Comma separated lists.
    for (toks, 0..) |t, i| {
        if (t.isP("{") and t.match != none and t.params > 1) try precomputeList(l, @intCast(i));
    }
}

fn mustBreakForReturnType(l: *const Line) bool {
    const s = l.style;
    switch (s.break_after_return_type) {
        .none => return false,
        .all => return true,
        .top_level => return l.info.level == 0,
        .all_definitions => return !l.toks[l.toks.len - 1].isP(";"),
        else => return false,
        .top_level_definitions => return l.info.level == 0 and !l.toks[l.toks.len - 1].isP(";"),
    }
}

fn mustBreakBefore(l: *const Line, k: u32) bool {
    const toks = l.toks;
    const s = l.style;
    const right = toks[k];
    const left = toks[k - 1];
    if (right.nl_before > 1 and s.max_empty_lines_to_keep > 0) return true;
    if (s.bin_pack_parameters == .always_one_per_line and l.might_be_fn_decl and !left.opens() and startsNextParameter(l, k)) return true;
    if (s.break_adjacent_string_literals and left.isString() and right.isString()) return true;
    // A trailing comma or comment before the closing brace of a list.
    {
        var before: u32 = none;
        if ((left.isP("{") or left.typ == .array_init_lsquare) and left.block != .block and left.match != none) {
            before = left.match - 1;
        } else if (right.match != none and right.closes() and (toks[right.match].isP("{") or toks[right.match].typ == .array_init_lsquare)) {
            before = k - 1;
        }
        if (before != none and (toks[before].isP(",") or l.isTrailingComment(before))) return true;
    }
    if (right.isComment()) return left.block != .braced and right.nl_before > 0;
    if (l.isTrailingComment(k - 1)) return true;
    if (right.multiline and right.isString() and right.nl_before > 0) return true;
    // Braces that wrap (Allman and friends).
    if (left.isP("{") and left.block == .block or right.isP("{") and right.block == .block) {
        const first = toks[0];
        if (s.brace_wrapping.after_enum and (first.isW("enum") or (first.isW("typedef") and toks.len > 1 and toks[1].isW("enum")))) return true;
        if (right.isP("{") and right.typ != .fn_decl_lparen) {
            if (first.isW("struct") and s.brace_wrapping.after_struct) return true;
        }
    }
    return false;
}

fn startsNextParameter(l: *const Line, k: u32) bool {
    return l.toks[k - 1].isP(",") and !l.isTrailingComment(k);
}

fn canBreakBefore(l: *const Line, k: u32) bool {
    const toks = l.toks;
    const s = l.style;
    const right = toks[k];
    const left = toks[k - 1];
    if (left.kind == .hash or right.kind == .hash) return false;
    if (right.isP("}")) return right.match != none and (toks[right.match].block == .block or blockIndentedInitRBrace(l, k));
    if (right.isP(")")) {
        if (right.match == none) return false;
        var nx = k + 1;
        if (nx < toks.len and toks[nx].isP(")")) nx += 1;
        if (nx < toks.len and toks[nx].isP("(")) return false;
        if (right.match == 0) return false;
        const p = toks[right.match - 1];
        if (p.isW("if")) return s.align_after_open_bracket == .block_indent;
        if (p.isW("for") or p.isW("while") or p.isW("switch")) return false;
        return s.align_after_open_bracket == .block_indent;
    }
    if (right.typ == .pointer) {
        return l.info.multi_var or (s.pointer_alignment == .right and
            !(k + 1 < toks.len and (toks[k + 1].typ == .fn_decl_name or toks[k + 1].isW("const"))));
    }
    if (right.typ == .start_of_name or right.typ == .fn_decl_name) return true;
    if (left.typ == .pointer) return false;
    if (l.isTrailingComment(k)) return left.block == .braced and left.isP("{");
    if (left.isP("?") and right.isP(":")) return false;
    if (right.typ == .conditional) return s.break_before_ternary_operators;
    if (left.typ == .conditional) return !s.break_before_ternary_operators;
    if (right.isP(":") and right.typ != .bitfield_colon and right.typ != .asm_colon) return false;
    if (left.isW("__attribute__") and right.isP("(")) return false;
    if (right.typ == .binary and s.break_before_binary_operators != .none and
        (s.break_before_binary_operators == .all or right.precedence() != prec.assignment)) return true;
    if (left.typ == .unary) return false;
    if (left.isP("=") and right.isP("{") and !s.cpp11_braced_list_style) return false;
    if (left.isP("(") and k >= 2 and (toks[k - 2].typ == .binary or toks[k - 2].typ == .cast_rparen)) return false;
    if (right.isW("__attribute__") or right.isW("__declspec")) return true;
    if (left.isIdent() and right.isString()) return true;
    if (left.typ == .array_init_lsquare) return true;
    if ((left.isBinaryOperator() or left.typ == .binary) and !left.isP("->*") and !left.isP("<<") and
        s.break_before_binary_operators != .all and
        (s.break_before_binary_operators == .none or left.precedence() == prec.assignment)) return true;
    return left.isP(",") or left.isP(";") or left.isP("{") or left.isComment() or left.isW("struct") or
        right.isMemberAccess() or right.isP("<<") or right.isP(":") or right.isP("[") or
        (left.isP(")") and (right.isIdent() or right.isW("const"))) or
        (left.isP("(") and !right.isP(")"));
}

fn blockIndentedInitRBrace(l: *const Line, k: u32) bool {
    const s = l.style;
    if (!s.cpp11_braced_list_style or s.align_after_open_bracket != .block_indent) return false;
    const lb = l.toks[k].match;
    if (l.toks[lb].block == .braced) return true;
    return lb > 0 and l.toks[lb - 1].isP("=");
}

fn isLabelString(t: Tok) bool {
    if (t.kind != .string) return false;
    var c = t.text;
    if (c.len > 0 and (c[0] == '"' or c[0] == '\'')) c = c[1..];
    if (c.len > 0 and (c[c.len - 1] == '"' or c[c.len - 1] == '\'')) c = c[0 .. c.len - 1];
    c = std.mem.trim(u8, c, " \t");
    return c.len > 1 and (c[c.len - 1] == ':' or c[c.len - 1] == '=');
}

fn splitPenalty(l: *const Line, k: u32, in_fn_decl: bool) u32 {
    const toks = l.toks;
    const s = l.style;
    const right = toks[k];
    const left = toks[k - 1];
    if (left.isP(";")) return 0;
    if (right.isP("[")) {
        if (left.isP("]")) return 200;
        if (right.typ != .array_init_lsquare and right.typ != .designated_lsquare) return 500;
    }
    if (right.typ == .start_of_name or right.typ == .fn_decl_name) {
        if (left.typ == .start_of_name) return 110;
        if (in_fn_decl and right.nesting == 0) return s.penalty_return_type_on_its_own_line;
        return 200;
    }
    if (right.typ == .pointer) return 190;
    if (left.isP("=") and right.isP("{")) return 160;
    if (left.typ == .cast_rparen) return 100;
    if (left.isW("struct") or left.isW("union")) return 5000;
    if (left.isComment()) return 1000;
    if (right.isMemberAccess()) {
        const p = s.penalty_break_before_member_access;
        const no = right.next_op;
        return if (no != none and no > 0 and toks[no - 1].closes()) @min(p, 35) else p;
    }
    if (l.starts_with_for and left.isP("=")) return 4;
    if (left.isP("(") and s.penalty_break_open_parenthesis != 0) return s.penalty_break_open_parenthesis;
    if (left.isP("(") and in_fn_decl and s.align_after_open_bracket != .dont_align) return 100;
    if (left.isP("(") and k >= 2 and (toks[k - 2].isW("for") or toks[k - 2].isW("_Generic") or toks[k - 2].isW("if"))) return 1000;
    if (left.isP("=") and in_fn_decl) return 110;
    if (right.isP("}")) return 1;
    if (left.opens()) {
        if (s.align_after_open_bracket == .dont_align and (left.params <= 1 or s.allow_all_arguments_on_next_line)) return 0;
        if (left.isP("{") and !s.cpp11_braced_list_style) return 19;
        return if (left.params > 1) s.penalty_break_before_first_call_parameter else 19;
    }
    if (left.typ == .unary) return 60;
    if ((left.isP("+") or left.isP(",")) and k >= 2 and isLabelString(toks[k - 2]) and (left.next_op != none or left.op_index != 0)) return 50;
    if (right.isP("+") and isLabelString(left) and (right.next_op != none or right.op_index != 0)) return 25;
    if (left.isP(",")) return 1;
    if (left.typ == .conditional) return prec.conditional;
    var level = left.precedence();
    if (level == prec.unknown) level = right.precedence();
    if (level == prec.assignment) return s.penalty_break_assignment;
    if (level != prec.unknown) return level;
    return 3;
}

fn precomputeList(l: *Line, lb: u32) Error!void {
    const toks = l.toks;
    const s = l.style;
    const rb = toks[lb].match;
    var commas: std.ArrayList(u32) = .empty;
    var k = lb + 1;
    while (k < rb) : (k += 1) {
        if (toks[k].isP(",")) try commas.append(l.arena, k);
        if (toks[k].opens() and toks[k].match != none) k = toks[k].match;
    }
    var list: List = .{ .lbrace = lb, .commas = commas.items, .item_lengths = &.{}, .formats = &.{}, .has_nested_braced_list = false };
    defer {
        l.toks[lb].list = @intCast(l.lists.items.len);
        l.lists.append(l.arena, list) catch {};
    }
    if (s.cpp11_braced_list_style and !s.bin_pack_arguments and commas.items.len < 19) return;
    if (s.align_after_open_bracket == .dont_align) return;
    var item = lb + 1;
    while (item < rb and l.isTrailingComment(item)) item += 1;
    const n_items = commas.items.len + 1;
    const must_before = try l.arena.alloc(bool, n_items);
    const eol_len = try l.arena.alloc(u32, n_items);
    const item_len = try l.arena.alloc(u32, n_items);
    var count: usize = 0;
    var separating_comment = false;
    var i: usize = 0;
    while (i < n_items) : (i += 1) {
        while (item < rb and toks[item].nl_before > 0 and l.isTrailingComment(item)) {
            item += 1;
            separating_comment = i > 0;
        }
        if (item >= rb) break;
        must_before[i] = toks[item].must;
        if (toks[item].isP("{")) list.has_nested_braced_list = true;
        var end: u32 = undefined;
        if (i == commas.items.len) {
            end = rb;
            const nc = l.prevNonComment(end);
            item_len[i] = between(toks, item, nc);
            if (s.cpp11_braced_list_style and !l.isTrailingComment(end - 1)) {
                while (end + 1 < toks.len and !toks[end + 1].can) end += 1;
            } else end = rb - 1;
        } else {
            end = commas.items[i];
            item_len[i] = between(toks, item, end);
            if (end + 1 < toks.len and toks[end + 1].nl_before == 0 and l.isTrailingComment(end + 1)) end += 1;
        }
        eol_len[i] = between(toks, item, end);
        count = i + 1;
        const nn = l.nextNonComment(end);
        if (nn == rb or nn == none) break;
        item = end + 1;
    }
    list.item_lengths = item_len[0..count];
    if (commas.items.len < 5 or separating_comment) return;
    if (toks[lb].nesting != 0 and commas.items.len < 19) return;
    const max_items = s.column_limit / 3;
    var formats: std.ArrayList(Format) = .empty;
    var min_size = try l.arena.alloc(u32, @max(1, max_items));
    var columns: u32 = 1;
    while (columns <= max_items) : (columns += 1) {
        const sizes = try l.arena.alloc(u32, columns);
        @memset(sizes, 0);
        @memset(min_size[0..columns], std.math.maxInt(u32));
        var line_count: u32 = 1;
        var sufficient = false;
        var column: u32 = 0;
        for (0..count) |j| {
            if (must_before[j] or column == columns) {
                line_count += 1;
                column = 0;
            }
            if (column == columns - 1) sufficient = true;
            const len = if (column == columns - 1) eol_len[j] else item_len[j];
            sizes[column] = @max(sizes[column], len);
            min_size[column] = @min(min_size[column], len);
            column += 1;
        }
        if (!sufficient) break;
        var total: u32 = columns - 1;
        for (sizes) |sz| total += sz;
        var spread = false;
        for (0..columns - 1) |c| {
            if (sizes[c] - min_size[c] > 10) spread = true;
        }
        if (spread) continue;
        if (total > s.column_limit and columns > 1) continue;
        try formats.append(l.arena, .{ .columns = columns, .sizes = sizes, .line_count = line_count, .total_width = total });
    }
    list.formats = formats.items;
}

fn between(toks: []const Tok, a: u32, b: u32) u32 {
    return toks[b].total - toks[a].total + toks[a].width;
}

fn getColumnFormat(list: *const List, remaining: u32) ?*const Format {
    var best: ?*const Format = null;
    var i = list.formats.len;
    while (i > 0) {
        i -= 1;
        const f = &list.formats[i];
        if (f.total_width <= remaining or f.columns == 1) {
            if (best != null and f.line_count > best.?.line_count) break;
            best = f;
        }
    }
    return best;
}

// ── the indenter ────────────────────────────────────────────────────────

const Paren = struct {
    tok: u32,
    indent: u32,
    last_space: u32,
    nested_block_indent: u32,
    question_column: u32 = 0,
    start_of_function_call: u32 = 0,
    start_of_array_subscripts: u32 = 0,
    call_continuation: u32 = 0,
    variable_pos: u32 = 0,
    is_aligned: bool = false,
    break_before_closing_brace: bool = false,
    break_before_closing_paren: bool = false,
    avoid_bin_packing: bool,
    break_before_parameter: bool = false,
    no_line_break: bool,
    no_line_break_in_operand: bool = false,
    last_operator_wrapped: bool = true,
    contains_line_break: bool = false,
    contains_unwrapped_builder: bool = false,
    nested_block_inlined: bool = false,
    is_chained_conditional: bool = false,
    is_wrapped_conditional: bool = false,
    unindent_operator: bool = false,

    fn init(tok: u32, indent: u32, last_space: u32, avoid: bool, no_break: bool) Paren {
        return .{ .tok = tok, .indent = indent, .last_space = last_space, .nested_block_indent = indent, .avoid_bin_packing = avoid, .no_line_break = no_break };
    }

    fn eql(a: Paren, b: Paren) bool {
        return a.indent == b.indent and a.last_space == b.last_space and a.nested_block_indent == b.nested_block_indent and
            a.is_aligned == b.is_aligned and a.break_before_closing_brace == b.break_before_closing_brace and
            a.break_before_closing_paren == b.break_before_closing_paren and a.question_column == b.question_column and
            a.avoid_bin_packing == b.avoid_bin_packing and a.break_before_parameter == b.break_before_parameter and
            a.no_line_break == b.no_line_break and a.last_operator_wrapped == b.last_operator_wrapped and
            a.start_of_function_call == b.start_of_function_call and a.start_of_array_subscripts == b.start_of_array_subscripts and
            a.call_continuation == b.call_continuation and a.variable_pos == b.variable_pos and
            a.contains_line_break == b.contains_line_break and a.contains_unwrapped_builder == b.contains_unwrapped_builder and
            a.nested_block_inlined == b.nested_block_inlined and a.is_chained_conditional == b.is_chained_conditional and
            a.is_wrapped_conditional == b.is_wrapped_conditional and a.unindent_operator == b.unindent_operator;
    }

    fn hash(a: Paren, h: *std.hash.Wyhash) void {
        const words = [_]u32{
            a.indent,                 a.last_space,                a.nested_block_indent, a.question_column,
            a.start_of_function_call, a.start_of_array_subscripts, a.call_continuation,   a.variable_pos,
            @as(u32, @intFromBool(a.is_aligned)) |
                @as(u32, @intFromBool(a.break_before_closing_brace)) << 1 |
                @as(u32, @intFromBool(a.break_before_closing_paren)) << 2 |
                @as(u32, @intFromBool(a.avoid_bin_packing)) << 3 |
                @as(u32, @intFromBool(a.break_before_parameter)) << 4 |
                @as(u32, @intFromBool(a.no_line_break)) << 5 |
                @as(u32, @intFromBool(a.last_operator_wrapped)) << 6 |
                @as(u32, @intFromBool(a.contains_line_break)) << 7 |
                @as(u32, @intFromBool(a.contains_unwrapped_builder)) << 8 |
                @as(u32, @intFromBool(a.nested_block_inlined)) << 9 |
                @as(u32, @intFromBool(a.is_chained_conditional)) << 10 |
                @as(u32, @intFromBool(a.is_wrapped_conditional)) << 11 |
                @as(u32, @intFromBool(a.unindent_operator)) << 12,
        };
        h.update(std.mem.sliceAsBytes(&words));
    }
};

const State = struct {
    next: u32,
    column: u32,
    first_indent: u32,
    stack: []Paren,
    no_continuation: bool = false,
    no_line_break: bool = false,
    start_of_line_level: u32 = 0,
    lowest_level_on_line: u32 = 0,
    start_of_string_literal: u32 = 0,
    ignore_stack: bool = false,

    fn top(st: *State) *Paren {
        return &st.stack[st.stack.len - 1];
    }
    fn topC(st: State) Paren {
        return st.stack[st.stack.len - 1];
    }
    fn parent(st: *State) *Paren {
        return &st.stack[st.stack.len - 2];
    }
};

const Indenter = struct {
    l: *Line,
    s: *const Style,
    /// Allocator for the stacks of the states.
    alloc: std.mem.Allocator,
    /// Decisions recorded while replaying the best path (null while
    /// searching).
    out: ?[]Decision = null,

    fn toks(ind: *const Indenter) []Tok {
        return ind.l.toks;
    }

    fn columnLimit(ind: *const Indenter) u32 {
        return ind.s.column_limit -| (if (ind.l.info.in_pp) @as(u32, 2) else 0);
    }

    fn push(ind: *Indenter, st: *State, p: Paren) Error!void {
        const ns = try ind.alloc.alloc(Paren, st.stack.len + 1);
        @memcpy(ns[0..st.stack.len], st.stack);
        ns[st.stack.len] = p;
        st.stack = ns;
    }

    fn pop(st: *State) void {
        st.stack = st.stack[0 .. st.stack.len - 1];
    }

    fn initialState(ind: *Indenter) Error!State {
        const info = ind.l.info;
        var st: State = .{ .next = 0, .column = info.start_column orelse info.first_indent, .first_indent = info.first_indent, .stack = &.{} };
        st.stack = try ind.alloc.alloc(Paren, 1);
        st.stack[0] = Paren.init(none, info.first_indent, info.first_indent, false, false);
        _ = try ind.moveToNext(&st, false);
        return st;
    }

    fn lengthToMatchingParen(ind: *const Indenter, k: u32, stack: []const Paren) u32 {
        const t = ind.toks();
        if (t[k].match == none) return 0;
        var end = t[k].match;
        var si: i64 = @as(i64, @intCast(stack.len)) - 1;
        while (end + 1 < t.len) : (end += 1) {
            const nx = t[end + 1];
            if (nx.can) break;
            if (!nx.closes()) continue;
            if (nx.match != none and t[nx.match].isP("{")) {
                while (si >= 0 and stack[@intCast(si)].tok != nx.match) si -= 1;
                if (si >= 0 and stack[@intCast(si)].break_before_closing_brace) break;
            }
        }
        return t[end].total - t[k].total + 1;
    }

    fn lengthToNextOperator(ind: *const Indenter, k: u32) u32 {
        const t = ind.toks();
        if (t[k].next_op == none) return 0;
        return t[t[k].next_op].total - t[k].total;
    }

    fn startsSegmentOfBuilderTypeCall(ind: *const Indenter, k: u32) bool {
        const t = ind.toks();
        return t[k].isMemberAccess() and k > 0 and t[k - 1].closes();
    }

    fn isAlignableBinaryOperator(t: Tok) bool {
        const two = t.op_index == 0 and t.next_op == none;
        const p = t.precedence();
        return t.typ == .binary and !two and p > prec.conditional and p < prec.pointer_to_member;
    }

    fn closesScopeAfterBlock(ind: *const Indenter, k: u32) bool {
        const t = ind.toks();
        var i = k;
        while (true) {
            if (t[i].block == .block) return true;
            if (t[i].closes() and i > 0) {
                i -= 1;
                continue;
            }
            return false;
        }
    }

    fn canBreak(ind: *Indenter, st: *State) bool {
        const t = ind.toks();
        const k = st.next;
        const cur = t[k];
        const prev = t[k - 1];
        const cs = st.topC();
        if (!cur.can and !(cs.break_before_closing_brace and ind.l.closesBlockOrBlockTypeList(k))) return false;
        if (!cur.must and prev.isP("{") and prev.block == .braced and k >= 2 and
            (t[k - 2].isP("{") or t[k - 2].isP("(") or t[k - 2].isP(","))) return false;
        if (prev.opens() and !prev.isP("{") and st.lowest_level_on_line < st.start_of_line_level and
            st.lowest_level_on_line < cur.nesting) return false;
        if (cur.isMemberAccess() and cs.contains_unwrapped_builder) return false;
        if (cur.typ == .fn_decl_name and ind.s.break_after_return_type == .none and st.column < 6) return false;
        if (cur.isP("}") and cur.match != none and blockIndentedInitRBrace(ind.l, k)) return cs.break_before_closing_brace;
        if (ind.s.align_after_open_bracket == .block_indent and cur.isP(")")) return cs.break_before_closing_paren;
        if (!(cur.typ == .binary or cur.isP(",")) and cs.no_line_break_in_operand) return false;
        return !st.no_line_break and !cs.no_line_break;
    }

    fn mustBreak(ind: *Indenter, st: *State) bool {
        const t = ind.toks();
        const s = ind.s;
        const k = st.next;
        const cur = t[k];
        const prev = t[k - 1];
        const cs = st.topC();
        if (cur.must) return true;
        // BreakBeforeInlineASMColon: OnlyMultiline.
        if (cur.typ == .asm_colon and s.column_limit > 0) return true;
        if (cs.break_before_closing_brace and (ind.l.closesBlockOrBlockTypeList(k) or (cur.isP("}") and cur.match != none and blockIndentedInitRBrace(ind.l, k)))) return true;
        if (cs.break_before_closing_paren and cur.isP(")")) return true;
        if ((startsNextParameter(ind.l, k) or prev.isP(";") or
            (s.break_before_ternary_operators and cur.typ == .conditional and !prev.isP("?")) or
            (!s.break_before_ternary_operators and prev.typ == .conditional)) and
            cs.break_before_parameter and !ind.l.isTrailingComment(k) and !cur.isP(")") and !cur.isP("}")) return true;
        if (cs.is_chained_conditional and ((s.break_before_ternary_operators and cur.typ == .conditional and cur.isP(":")) or
            (!s.break_before_ternary_operators and prev.typ == .conditional and prev.isP(":")))) return true;
        if (prev.typ == .array_init_lsquare and prev.params > 1 and s.column_limit > 0 and
            ind.lengthToMatchingParen(k - 1, st.stack) + st.column - 1 > ind.columnLimit()) return true;
        const new_col = ind.newLineColumn(st);
        if (cur.isMemberAccess() and s.column_limit != 0 and st.column + ind.lengthToNextOperator(k) > s.column_limit and
            (st.column > new_col or cur.nesting < st.start_of_line_level)) return true;
        if (ind.startsSegmentOfBuilderTypeCall(k) and (cs.call_continuation != 0 or cs.break_before_parameter) and
            !(ind.closesScopeAfterBlock(k - 1) and st.column <= new_col)) return true;
        if (!t[0].isW("enum") and st.column <= new_col) return false;
        if (s.always_break_before_multiline_strings and
            (new_col == st.first_indent + s.continuation_indent_width or prev.isP(",") or cur.nesting < 2) and
            !prev.isW("return") and !prev.isP("<<") and prev.typ != .conditional and ind.nextIsMultilineString(st)) return true;
        if (prev.typ == .binary and cur.can) {
            const pp = prev.precedence();
            if (pp != prec.assignment and cs.break_before_parameter and !ind.l.isTrailingComment(k)) {
                if (k >= 2 and t[k - 2].ends_bin) return true;
                const cmp = (pp == prec.relational or pp == prec.equality or pp == prec.spaceship) and k >= 2 and t[k - 2].typ != .binary;
                if (!cmp) return true;
            }
        } else if (cur.typ == .binary and cur.can and cur.precedence() != prec.assignment and cs.break_before_parameter) return true;
        if (cur.typ == .fn_decl_name and cs.break_before_parameter) {
            var i = k;
            while (i > 0) {
                i -= 1;
                if (t[i].kind == .line_comment) return false;
            }
            return true;
        }
        if (s.column_limit != 0 and prev.block == .block and prev.isP("{") and !cur.isP("}") and !cur.isComment()) return true;
        if (prev.kind == .block_comment and prev.multiline) return true;
        if (st.no_continuation) return true;
        return false;
    }

    fn nextIsMultilineString(ind: *const Indenter, st: *const State) bool {
        const t = ind.toks();
        const k = st.next;
        const cur = t[k];
        if (!cur.isString()) return false;
        if (cur.multiline) return true;
        const nn = ind.l.nextNonComment(k);
        if (nn != none and t[nn].isString()) return true;
        if (ind.s.column_limit != 0 and ind.s.break_string_literals and st.column + cur.width + cur.tail > ind.s.column_limit) return true;
        return false;
    }

    fn newLineColumn(ind: *const Indenter, st: *State) u32 {
        const t = ind.toks();
        const s = ind.s;
        const k = st.next;
        const cur = t[k];
        const prev = t[k - 1];
        const cs = st.topC();
        const cont = @max(cs.last_space, cs.indent) + s.continuation_indent_width;
        const pnc = ind.l.prevNonComment(k);
        var nnc = ind.l.nextNonComment(k - 1);
        if (nnc == none) nnc = k;
        const next = t[nnc];
        if (next.isP("{") and next.block == .block) {
            return if (cur.nesting == 0) st.first_indent else cs.indent;
        }
        // After a leading macro (`NTSYSAPI`, `SHSTDAPI_(T)`) the rest starts
        // where a new line would: clang-format splits such a macro off
        // when it ends its line, so this is what a second pass gives.
        if (k == ind.l.leading_macro_end) return st.first_indent;
        if ((cur.isP("}") or cur.isP("]")) and st.stack.len > 1) {
            if (ind.l.closesBlockOrBlockTypeList(k)) return st.stack[st.stack.len - 2].nested_block_indent;
            if (cur.match != none and t[cur.match].block == .braced) return st.stack[st.stack.len - 2].last_space;
            return st.first_indent;
        }
        if (cur.isP(")") and st.stack.len > 1 and
            (k + 1 >= t.len or t[k + 1].isP(";") or t[k + 1].isW("const") or t[k + 1].isP("{")))
            return st.stack[st.stack.len - 2].last_space;
        if (s.align_after_open_bracket == .block_indent and cur.isP("}") and cur.match != none and t[cur.match].block == .braced and st.stack.len > 1)
            return st.stack[st.stack.len - 2].last_space;
        if (s.align_after_open_bracket == .block_indent and cur.isP(")") and st.stack.len > 1)
            return st.stack[st.stack.len - 2].last_space;
        if (next.isString() and st.start_of_string_literal != 0) return st.start_of_string_literal;
        if (next.isMemberAccess()) return if (cs.call_continuation == 0) cont else cs.call_continuation;
        if (cs.question_column != 0 and ((next.isP(":") and next.typ == .conditional) or prev.typ == .conditional)) {
            const a = next.isP(":") and nnc + 1 < t.len and t[nnc + 1].fake_l_len > 0 and t[nnc + 1].fake_l[t[nnc + 1].fake_l_len - 1] == prec.conditional;
            const b = prev.isP(":") and cur.fake_l_len > 0 and cur.fake_l[cur.fake_l_len - 1] == prec.conditional;
            if ((a or b) and !cs.is_wrapped_conditional) {
                var indent = cs.indent;
                if (s.align_operands != .dont_align) indent -|= s.continuation_indent_width;
                if (s.break_before_ternary_operators and cs.unindent_operator) indent -|= 2;
                return indent;
            }
            return cs.question_column;
        }
        if (prev.isP(",") and cs.variable_pos != 0) return cs.variable_pos;
        if (!s.indent_wrapped_function_names and next.typ == .fn_decl_name) return @max(cs.last_space, cs.indent);
        if (next.typ == .subscript_lsquare) {
            if (cs.start_of_array_subscripts != 0) return cs.start_of_array_subscripts;
            return cont;
        }
        if (next.typ == .start_of_name or next.typ == .pointer or prev.isP("=")) return cont;
        if (prev.isP(")") and !cur.isBinaryOperator() and !cur.isP(":") and !cur.isComment()) return cont;
        if (cur.isBinaryOperator() and cs.unindent_operator) return cs.indent -| (cur.width + cur.spaces);
        if (cur.isComment() and next.isBinaryOperator() and cs.unindent_operator) return cs.indent -| (next.width + next.spaces);
        if (cs.indent == st.first_indent and pnc != none and !t[pnc].isP("}")) return cs.indent + s.continuation_indent_width;
        return cs.indent;
    }

    /// A string literal past the limit is split into adjacent literals.
    fn breakString(ind: *Indenter, st: *State, k: u32) Error!u32 {
        const cur = ind.toks()[k];
        const s = ind.s;
        const tail: u32 = if (st.next < ind.toks().len and ind.canBreak(st)) 0 else cur.tail;
        const limit = ind.columnLimit();
        if (tail >= limit) return 0;
        const start = st.column - cur.width;
        var splits: std.ArrayList(u32) = .empty;
        const b = try comment.breakString(cur.text, start, limit, tail, s.tab_width, s.penalty_break_string, if (ind.out != null) &splits else null, ind.l.arena);
        if (!b.broken) return 0;
        st.column = b.end_col;
        for (st.stack) |*p| p.break_before_parameter = true;
        st.top().last_space = start;
        if (ind.out) |o| o[k].splits = splits.items;
        return b.penalty;
    }

    /// A block comment is re-indented, broken past the limit and reflowed
    /// (see comment.breakBlockComment); returns its penalty.
    fn layoutBlockComment(ind: *Indenter, st: *State, k: u32) Error!u32 {
        const cur = ind.toks()[k];
        const s = ind.s;
        const start = st.column - cur.width;
        const b = try comment.breakBlockComment(if (ind.out != null) ind.l.arena else ind.alloc, cur.text, .{
            .start_col = start,
            .orig_col = cur.orig_col,
            .first_in_line = k == 0,
            .limit = if (s.column_limit == 0) 0 else ind.columnLimit(),
            .tail = cur.tail,
            .in_pp = ind.l.info.in_pp,
            .tab_width = s.tab_width,
            .penalty_break = s.penalty_break_comment,
            .penalty_excess = s.penalty_excess_character,
            .reflow = s.reflow_always,
        }, ind.out != null);
        st.column = b.end_col;
        if (b.broken) {
            for (st.stack) |*p| p.break_before_parameter = true;
            st.no_continuation = true;
            st.top().last_space = start;
        }
        if (ind.out) |o| o[k].rows = b.rows;
        return b.penalty;
    }

    fn addToken(ind: *Indenter, st: *State, newline: bool, extra_spaces: u32) Error!u32 {
        st.no_continuation = false;
        var penalty: u32 = 0;
        if (newline) penalty = try ind.addOnNewLine(st) else ind.addOnCurrentLine(st, extra_spaces);
        return (try ind.moveToNext(st, newline)) +| penalty;
    }

    fn startsSimpleOneArgList(ind: *const Indenter, after: u32) bool {
        const t = ind.toks();
        const k = if (t[after].isComment() and after + 1 < t.len) after + 1 else after;
        const tok = t[k];
        if (tok.fake_l_len > 0 and tok.fake_l[tok.fake_l_len - 1] > prec.unknown) return false;
        if (tok.typ == .unary) return true;
        const p = after - 1; // the `(`
        if (p > 0 and (t[p - 1].isW("if") or t[p - 1].isW("for") or t[p - 1].isW("while") or t[p - 1].isW("switch"))) return false;
        const is_call = t[p].isP("(") and t[p].params > 0 and p > 0 and t[p - 1].isIdent();
        if (t[p].typ != .fn_decl_lparen and !is_call) return true;
        if (ind.isOpeningBracket(k)) return true;
        if (k + 1 >= t.len) return true;
        const nx = t[k + 1];
        return nx.isMemberAccess() or nx.typ == .fn_decl_lparen or (nx.isP("(") and nx.params > 0 and tok.isIdent());
    }

    /// Whether the style breaks after this opening bracket (BreakAfterOpenBracket*).
    fn isOpeningBracket(ind: *const Indenter, k: u32) bool {
        const t = ind.toks();
        const s = ind.s;
        const always = s.align_after_open_bracket == .always_break or s.align_after_open_bracket == .block_indent;
        const tok = t[k];
        if (tok.isP("{") and tok.block != .block and s.cpp11_braced_list_style) return always;
        if (!tok.isP("(") and !tok.isP("[")) return false;
        if (k == 0) return true;
        const p = t[k - 1];
        if (p.isW("if")) return always;
        if (p.isW("for") or p.isW("while") or p.isW("switch")) return false;
        if (always) return p.typ != .cast_rparen;
        return false;
    }

    fn addOnCurrentLine(ind: *Indenter, st: *State, extra_spaces: u32) void {
        const t = ind.toks();
        const s = ind.s;
        const k = st.next;
        const cur = t[k];
        const prev = t[k - 1];
        var cs = st.top();
        if (cur.isP("=") and (ind.l.starts_with_for or cur.nesting == 0) and cs.variable_pos == 0 and
            !(k >= 2 and t[k - 2].typ == .designated_period))
        {
            cs.variable_pos = st.column;
            var i = k - 1;
            while (cs.variable_pos >= t[i].width) {
                cs.variable_pos -= t[i].width;
                if (t[i].spaces != 0 or i == 0) break;
                i -= 1;
            }
        }
        const spaces = cur.spaces + extra_spaces;
        if (ind.out) |o| o[k] = .{ .newline = false, .col = spaces };
        if (ind.isOpeningBracket(k - 1) and st.column > ind.newLineColumn(st) and !ind.startsSimpleOneArgList(k)) cs.no_line_break = true;
        if (s.align_after_open_bracket != .dont_align and prev.opens() and
            (cur.kind != .line_comment or (prev.block == .braced)))
        {
            cs.indent = st.column + spaces;
            cs.is_aligned = true;
        }
        if (cs.avoid_bin_packing and startsNextParameter(ind.l, k)) cs.no_line_break = true;
        if (ind.startsSegmentOfBuilderTypeCall(k) and st.column > ind.newLineColumn(st)) cs.contains_unwrapped_builder = true;
        if (cur.isMemberAccess() and prev.isP(")") and prev.match != none and prev.total - t[prev.match].total > 10) cs.no_line_break = true;
        const p = ind.l.prevNonComment(k);
        if (!cur.isComment() and p != none) {
            const pt = t[p];
            if ((pt.typ == .binary or pt.isP(",") or (pt.typ == .conditional and pt.isP(":"))) and
                pt.precedence() != prec.assignment and pt.precedence() != prec.relational and pt.precedence() != prec.spaceship)
            {
                const before_op = pt.must or (pt.typ == .binary and s.break_before_binary_operators != .none) or
                    (pt.typ == .conditional and s.break_before_ternary_operators);
                const two = pt.op_index == 0 and pt.next_op == none and pt.typ != .conditional;
                if ((!before_op and !(two and s.align_operands != .dont_align)) or (!cs.last_operator_wrapped and before_op))
                    cs.no_line_break_in_operand = true;
            }
        }
        st.column += spaces;
        if (!cur.isComment() and prev.isP("(") and k >= 2 and (t[k - 2].isW("for") or t[k - 2].isW("if"))) {
            cs.last_space = st.column;
            cs.nested_block_indent = st.column;
        } else if (!cur.isComment() and prev.isP(",")) {
            cs.last_space = st.column;
        } else if (prev.typ == .conditional) {
            cs.last_space = st.column;
        } else if (prev.typ == .binary and ((prev.precedence() != prec.assignment and
            (!prev.isP("<<") or prev.op_index != 0 or prev.next_op != none)) or cur.starts_bin))
        {
            if (s.break_before_binary_operators == .none) cs.last_space = st.column;
        } else if (prev.opens()) {
            if (prev.match != none) {
                const nx = ind.l.nextNonComment(prev.match);
                if (nx != none and t[nx].isMemberAccess() and st.stack.len > 1 and st.stack[st.stack.len - 2].call_continuation == 0)
                    cs.last_space = st.column;
            }
        }
    }

    fn addOnNewLine(ind: *Indenter, st: *State) Error!u32 {
        const t = ind.toks();
        const s = ind.s;
        const k = st.next;
        const cur = t[k];
        const prev = t[k - 1];
        const cs = st.top();
        var penalty: u32 = 0;
        const pnc = ind.l.prevNonComment(k);
        var nnc = ind.l.nextNonComment(k - 1);
        if (nnc == none) nnc = k;
        if (!cs.contains_line_break) penalty += 15;
        cs.contains_line_break = true;
        penalty += cur.split;
        st.column = ind.newLineColumn(st);
        if (st.column > st.first_indent) penalty +|= s.penalty_indented_whitespace * (st.column - st.first_indent);
        cs.nested_block_indent = st.column;
        if (t[nnc].isMemberAccess()) {
            if (cs.call_continuation == 0) cs.call_continuation = st.column;
        }
        if ((pnc != none and (t[pnc].isP(",") or t[pnc].isP(";")) and !cs.avoid_bin_packing) or prev.typ == .binary)
            cs.break_before_parameter = false;
        if (t[nnc].isP("?") or (pnc != none and t[pnc].isP("?"))) cs.break_before_parameter = true;
        if (cur.typ == .binary and cur.can) cs.break_before_parameter = false;
        if (ind.out) |o| o[k] = .{ .newline = true, .col = st.column };
        if (!ind.l.isTrailingComment(k)) cs.last_space = st.column;
        st.start_of_line_level = cur.nesting;
        st.lowest_level_on_line = cur.nesting;
        for (st.stack[0 .. st.stack.len - 1]) |*p| p.break_before_parameter = true;
        if (pnc != none) {
            const pt = t[pnc];
            if (!pt.isP(",") and !pt.isP(":") and !pt.isP(";") and pt.typ != .binary and cur.typ != .binary and !pt.opens())
                cs.break_before_parameter = true;
            if (pt.isP("{") or pt.typ == .array_init_lsquare) cs.break_before_closing_brace = true;
            if (pt.isP("(") and s.align_after_open_bracket == .block_indent) {
                const pp = if (pnc > 0) t[pnc - 1] else pt;
                cs.break_before_closing_paren = !(pp.isW("for") or pp.isW("while") or pp.isW("switch"));
            }
        }
        if (cs.avoid_bin_packing) {
            if ((!prev.isP("(") and !prev.isP("{") and prev.typ != .binary) or
                (!s.allow_all_parameters_of_declaration_on_next_line and ind.l.info.must_be_decl) or
                (!s.allow_all_arguments_on_next_line and !ind.l.info.must_be_decl))
                cs.break_before_parameter = true;
        }
        return penalty;
    }

    fn moveToNext(ind: *Indenter, st: *State, newline: bool) Error!u32 {
        const t = ind.toks();
        const s = ind.s;
        const k = st.next;
        const cur = t[k];
        {
            const cs = st.top();
            if (cur.isP(",") or cur.typ == .binary) cs.no_line_break_in_operand = false;
            if (cur.typ == .binary and !cur.isP("<<")) cs.last_operator_wrapped = newline;
            if (cur.typ == .conditional and k > 0 and t[k - 1].typ != .conditional) cs.last_operator_wrapped = newline;
            if (cur.typ == .subscript_lsquare and cs.start_of_array_subscripts == 0) cs.start_of_array_subscripts = st.column;
            if (cur.typ == .conditional and cur.isP("?")) {
                const nn = ind.l.nextNonComment(k);
                if (cur.must or (nn != none and t[nn].must)) cs.is_wrapped_conditional = true;
            }
            if (s.break_before_ternary_operators and cur.isP("?")) cs.question_column = st.column;
            if (!s.break_before_ternary_operators and !cur.isP(":")) {
                var p = k;
                while (p > 0 and ind.l.isTrailingComment(p - 1)) p -= 1;
                if (p > 0 and t[p - 1].isP("?")) cs.question_column = st.column;
            }
            if (!cur.opens() and !cur.closes() and cur.typ != .pointer) st.lowest_level_on_line = @min(st.lowest_level_on_line, cur.nesting);
            if (cur.isMemberAccess()) cs.start_of_function_call = if (cur.next_op == none) 0 else st.column;
            if ((cur.typ == .binary or cur.typ == .conditional) and newline) cs.nested_block_indent = st.column + cur.width + 1;
        }
        const pnc = ind.l.prevNonComment(k);
        if (!cur.isComment() and pnc != none and (t[pnc].isP("{") or t[pnc].typ == .array_init_lsquare) and st.stack.len > 1) {
            if (st.stack[st.stack.len - 2].nested_block_inlined and newline) {
                for (st.stack[0 .. st.stack.len - 1]) |*p| p.no_line_break = true;
            }
            st.stack[st.stack.len - 2].nested_block_inlined = false;
        }
        if (pnc != none and (t[pnc].typ == .binary or t[pnc].typ == .conditional or
            ((t[pnc].isP("(") or t[pnc].isP(",") or t[pnc].isP(":")) and t[pnc].typ != .conditional)))
        {
            st.top().nested_block_inlined = !newline and (!t[pnc].isP("(") or t[pnc].params > 1);
        }
        try ind.movePastFakeLParens(st, newline);
        ind.movePastScopeCloser(st);
        const allow_break = !st.topC().no_line_break and !st.topC().no_line_break_in_operand;
        try ind.movePastScopeOpener(st, newline);
        ind.movePastFakeRParens(st);
        if (cur.isString() and st.start_of_string_literal == 0) {
            st.start_of_string_literal = st.column;
        } else if (!cur.isComment() and !(cur.kind == .ident and !cur.keyword) and cur.kind != .hash and !cur.isString()) {
            st.start_of_string_literal = 0;
        }
        st.column += cur.width;
        st.next = k + 1;
        var penalty: u32 = 0;
        // End of line: multi-line tokens and the excess over the limit.
        const limit = ind.columnLimit();
        if (cur.kind == .block_comment and s.reflow_comments) {
            penalty +|= try ind.layoutBlockComment(st, k);
        } else if (cur.multiline) {
            if (cur.kind == .block_comment) {
                const shift: i64 = @as(i64, st.column - cur.width) - @as(i64, cur.orig_col);
                st.column = @intCast(@max(0, @as(i64, cur.last_width) + shift));
            } else {
                for (st.stack) |*p| p.break_before_parameter = true;
                const used = st.column;
                st.column = cur.last_width;
                if (used > limit) penalty +|= s.penalty_excess_character *| (used - limit);
            }
        }
        if (cur.kind == .line_comment and s.reflow_always and s.column_limit > 0) {
            // A line comment past the limit is broken (see comment.zig).
            const start = st.column - cur.width;
            const b = try comment.breakLineComment(null, cur.norm, start, s.column_limit, s.tab_width, s.penalty_break_comment, s.penalty_excess_character);
            penalty +|= b.penalty;
            st.column = b.end_col;
            for (cur.section) |more| {
                penalty +|= (try comment.breakLineComment(null, more, start, s.column_limit, s.tab_width, s.penalty_break_comment, s.penalty_excess_character)).penalty;
            }
        } else {
            if (cur.isString() and !cur.multiline and allow_break and s.break_string_literals and
                s.column_limit > 0 and !ind.l.info.in_pp)
            {
                penalty +|= try ind.breakString(st, k);
            }
            if (st.column > limit and s.column_limit > 0) penalty +|= s.penalty_excess_character *| (st.column - limit);
        }
        // Comma separated lists in columns.
        if (cur.list != none) {
            const list = &ind.l.lists.items[cur.list];
            if (list.formats.len == 1 or list.has_nested_braced_list) st.top().avoid_bin_packing = true;
        }
        if (pnc != none and t[pnc].list != none and st.next < t.len) {
            penalty +|= try ind.formatAfterList(st, pnc);
        }
        return penalty;
    }

    fn formatAfterList(ind: *Indenter, st: *State, lb: u32) Error!u32 {
        const t = ind.toks();
        const list = &ind.l.lists.items[t[lb].list];
        if (list.formats.len <= 1) return 0;
        if (t[lb].block == .block) return 0;
        const after = ind.l.nextNonComment(lb);
        if (after != none and t[after].typ == .designated_period) return 0;
        const prev_tok = t[st.next - 1];
        const remaining = ind.s.column_limit -| st.column + prev_tok.width;
        const format = getColumnFormat(list, remaining) orelse return 10_000;
        var penalty: u32 = 0;
        var column: u32 = 0;
        var item: usize = 0;
        while (st.next < t.len and st.next != t[lb].match) {
            var newline = false;
            var extra: u32 = 0;
            if (item < list.commas.len and st.next - 1 == list.commas[item]) {
                if (!ind.l.isTrailingComment(st.next)) {
                    if (item < list.item_lengths.len and column < format.sizes.len)
                        extra += format.sizes[column] -| list.item_lengths[item];
                    column += 1;
                }
                item += 1;
            }
            if (column == format.columns or t[st.next].must) {
                column = 0;
                newline = true;
            }
            penalty +|= try ind.addToken(st, newline, extra);
        }
        return penalty;
    }

    fn movePastFakeLParens(ind: *Indenter, st: *State, newline: bool) Error!void {
        const t = ind.toks();
        const s = ind.s;
        const k = st.next;
        const cur = t[k];
        if (cur.fake_l_len == 0) return;
        const p = ind.l.prevNonComment(k);
        const pt: ?Tok = if (p != none) t[p] else null;
        var skip_first = pt != null and (pt.?.opens() or pt.?.isP(";") or pt.?.isW("return") or
            (pt.?.precedence() == prec.assignment and s.align_operands != .dont_align));
        var i: usize = cur.fake_l_len;
        while (i > 0) {
            i -= 1;
            const level = cur.fake_l[i];
            const cs = st.topC();
            var np = cs;
            np.tok = none;
            np.contains_line_break = false;
            np.last_operator_wrapped = true;
            np.is_chained_conditional = false;
            np.is_wrapped_conditional = false;
            np.unindent_operator = false;
            np.no_line_break = np.no_line_break or cs.no_line_break_in_operand;
            if (level > prec.comma) np.avoid_bin_packing = false;
            if (!ind.l.isTrailingComment(k) and (s.align_operands != .dont_align or level < prec.assignment) and
                (pt == null or !pt.?.isW("return") or level > 0) and
                (s.align_after_open_bracket != .dont_align or level > prec.comma or cur.nesting == 0))
            {
                np.indent = @max(@max(st.column, np.indent), cs.last_space);
            }
            if (pt != null and p > 0 and pt.?.isP("(") and t[p - 1].isW("_Generic") and st.stack.len > 1)
                np.indent = st.stack[st.stack.len - 2].indent + s.continuation_indent_width;
            const unindent_next = pt != null and (pt.?.precedence() == prec.assignment or pt.?.isW("return"));
            if ((unindent_next or (pt != null and level == prec.conditional and pt.?.isP("?") and pt.?.typ == .conditional)) and !newline) {
                if (s.align_operands == .align_after_operator) np.unindent_operator = true;
                if (s.align_operands != .dont_align) np.is_aligned = true;
            }
            if (level > prec.unknown) np.last_space = @max(np.last_space, st.column);
            if (level != prec.conditional and cur.typ != .unary and s.align_after_open_bracket != .dont_align) np.start_of_function_call = st.column;
            if (level == prec.conditional and pt != null and pt.?.isP(":") and pt.?.typ == .conditional and i == cur.fake_l_len - 1 and !cs.is_wrapped_conditional) {
                np.is_chained_conditional = true;
                np.unindent_operator = cs.unindent_operator;
            } else if (level == prec.conditional or (!skip_first and level > prec.assignment and !ind.l.isTrailingComment(k))) {
                np.indent += s.continuation_indent_width;
            }
            if ((pt != null and !pt.?.opens()) or level != prec.comma) np.break_before_parameter = false;
            try ind.push(st, np);
            skip_first = false;
        }
    }

    fn movePastFakeRParens(ind: *Indenter, st: *State) void {
        const t = ind.toks();
        var n = t[st.next].fake_r;
        while (n > 0) : (n -= 1) {
            const vp = st.topC().variable_pos;
            if (st.stack.len == 1) break;
            pop(st);
            st.top().variable_pos = vp;
        }
    }

    fn movePastScopeOpener(ind: *Indenter, st: *State, newline: bool) Error!void {
        const t = ind.toks();
        const s = ind.s;
        const k = st.next;
        const cur = t[k];
        if (!cur.opens()) return;
        const cs = st.topC();
        if (cur.match != none and cur.block == .block) {
            const nbi = cs.nested_block_indent;
            var np = Paren.init(k, nbi + s.indent_width, cs.last_space, true, false);
            np.nested_block_indent = nbi;
            np.break_before_parameter = true;
            try ind.push(st, np);
            return;
        }
        const ends_in_comma = blk: {
            if (cur.match == none) break :blk false;
            const p = ind.l.prevNonComment(cur.match);
            break :blk p != none and t[p].isP(",");
        };
        var new_indent: u32 = 0;
        const last_space = cs.last_space;
        var avoid = false;
        var bbp = false;
        var nbi = @max(cs.start_of_function_call, cs.nested_block_indent);
        if (cur.isP("{") or cur.typ == .array_init_lsquare) {
            if (ind.l.opensBlockOrBlockTypeList(k)) {
                new_indent = s.indent_width + @min(st.column, cs.nested_block_indent);
            } else if (cur.isP("{")) {
                const w = s.braced_initializer_indent_width;
                new_indent = cs.last_space + (if (w < 0) s.continuation_indent_width else @as(u32, @intCast(w)));
            } else {
                new_indent = cs.last_space + s.continuation_indent_width;
            }
            const nn = ind.l.nextNonComment(k);
            avoid = ends_in_comma or (nn != none and (t[nn].typ == .designated_period or t[nn].typ == .designated_lsquare));
            bbp = ends_in_comma;
            if (cur.params > 1) nbi = @max(nbi, st.column + 1);
        } else {
            new_indent = @max(cs.last_space, cs.start_of_function_call) + s.continuation_indent_width;
            const pnc = ind.l.prevNonComment(k);
            const generic = pnc != none and t[pnc].isW("_Generic");
            const decl = ind.l.info.must_be_decl;
            avoid = generic or (decl and s.bin_pack_parameters != .bin_pack) or (!decl and !s.bin_pack_arguments);
        }
        const no_break = cur.typ != .array_init_lsquare and (cs.no_line_break or cs.no_line_break_in_operand);
        var np = Paren.init(k, new_indent, last_space, avoid, no_break);
        np.nested_block_indent = nbi;
        np.break_before_parameter = bbp;
        try ind.push(st, np);
        _ = newline;
    }

    fn movePastScopeCloser(ind: *Indenter, st: *State) void {
        const t = ind.toks();
        const k = st.next;
        const cur = t[k];
        if (!cur.closes()) return;
        if (st.stack.len > 1 and (cur.isP(")") or cur.isP("]") or (cur.isP("}") and k != 0))) pop(st);
        if (cur.isP("]")) {
            const nn = ind.l.nextNonComment(k);
            if (nn != none and !t[nn].isP("[")) st.top().start_of_array_subscripts = 0;
        }
    }
};

// ── the search ──────────────────────────────────────────────────────────

const Node = struct {
    state: State,
    parent: u32,
    newline: bool,
    hash: u64 = 0,
};

fn stateHash(st: *const State) u64 {
    var h = std.hash.Wyhash.init(0);
    const words = [_]u32{ st.next, st.column, @intFromBool(st.no_continuation), st.start_of_line_level, st.lowest_level_on_line, st.start_of_string_literal };
    h.update(std.mem.sliceAsBytes(&words));
    if (!st.ignore_stack) {
        for (st.stack) |p| p.hash(&h);
    }
    return h.final();
}

fn stateEql(a: *const State, b: *const State) bool {
    if (a.next != b.next or a.column != b.column or a.no_continuation != b.no_continuation or
        a.start_of_line_level != b.start_of_line_level or a.lowest_level_on_line != b.lowest_level_on_line or
        a.start_of_string_literal != b.start_of_string_literal) return false;
    if (a.ignore_stack or b.ignore_stack) return true;
    if (a.stack.len != b.stack.len) return false;
    for (a.stack, b.stack) |x, y| if (!x.eql(y)) return false;
    return true;
}

const SeenCtx = struct {
    nodes: *const std.ArrayList(Node),
    pub fn hash(c: SeenCtx, k: u32) u64 {
        return c.nodes.items[k].hash;
    }
    pub fn eql(c: SeenCtx, a: u32, b: u32) bool {
        const x = &c.nodes.items[a];
        const y = &c.nodes.items[b];
        return x.hash == y.hash and stateEql(&x.state, &y.state);
    }
};

const QItem = struct { penalty: u32, count: u32, node: u32 };

fn qLess(_: void, a: QItem, b: QItem) std.math.Order {
    if (a.penalty != b.penalty) return std.math.order(a.penalty, b.penalty);
    return std.math.order(a.count, b.count);
}

/// Lays out `toks` (one statement; the first token starts the line). The
/// result has a decision for every token but the first, or is null when the
/// line is beyond the breaker (the caller keeps its own layout).
pub fn layout(arena: std.mem.Allocator, scratch: std.mem.Allocator, style: *const Style, toks: []Tok, info: LineInfo) Error!?[]Decision {
    if (toks.len < 2) return null;
    var line: Line = .{ .arena = arena, .style = style, .toks = toks, .info = info };
    // Very deep nesting is probably generated code: leave it.
    for (toks) |t| if (t.nesting > 50) return null;
    annotate(&line) catch return null;
    line.leading_macro_end = leadingMacroEnd(toks);
    for (toks) |t| if (t.nesting > 50) return null;
    var ind: Indenter = .{ .l = &line, .s = style, .alloc = scratch };
    const out = try arena.alloc(Decision, toks.len);
    for (out, toks) |*d, t| d.* = .{ .newline = false, .col = t.spaces };

    const initial = try ind.initialState();
    if (style.column_limit == 0) {
        // Keep the author's breaks where a break is allowed.
        var st = initial;
        ind.out = out;
        while (st.next < toks.len) {
            const nl = ind.mustBreak(&st) or (ind.canBreak(&st) and toks[st.next].nl_before > 0);
            _ = try ind.addToken(&st, nl, 0);
        }
        return out;
    }

    var nodes: std.ArrayList(Node) = .empty;
    var seen: std.HashMapUnmanaged(u32, void, SeenCtx, 80) = .empty;
    var queue: std.PriorityQueue(QItem, void, qLess) = .empty;
    try nodes.append(scratch, .{ .state = initial, .parent = none, .newline = false });
    try queue.push(scratch, .{ .penalty = 0, .count = 0, .node = 0 });
    var count: u32 = 1;
    var best: u32 = none;
    while (queue.count() > 0) {
        if (count > 2_000_000) return null;
        const top = queue.peek().?;
        const node_i = top.node;
        if (nodes.items[node_i].state.next >= toks.len) {
            best = node_i;
            break;
        }
        _ = queue.pop();
        if (count > 50_000) nodes.items[node_i].state.ignore_stack = true;
        nodes.items[node_i].hash = stateHash(&nodes.items[node_i].state);
        const gop = try seen.getOrPutContext(scratch, node_i, .{ .nodes = &nodes });
        if (gop.found_existing) continue;
        inline for (.{ false, true }) |newline| {
            var st = nodes.items[node_i].state;
            const ok = if (newline) ind.canBreak(&st) else !ind.mustBreak(&st);
            if (ok) {
                st.stack = try scratch.dupe(Paren, st.stack);
                const p = try ind.addToken(&st, newline, 0);
                try nodes.append(scratch, .{ .state = st, .parent = node_i, .newline = newline });
                try queue.push(scratch, .{ .penalty = top.penalty +| p, .count = count, .node = @intCast(nodes.items.len - 1) });
                count += 1;
            }
        }
    }
    if (best == none) return null;
    // Replay the best path, recording the decisions.
    var path: std.ArrayList(bool) = .empty;
    var n = best;
    while (nodes.items[n].parent != none) : (n = nodes.items[n].parent) try path.append(scratch, nodes.items[n].newline);
    var st = try ind.initialState();
    ind.out = out;
    var i = path.items.len;
    while (i > 0) {
        i -= 1;
        _ = try ind.addToken(&st, path.items[i], 0);
    }
    return out;
}
