//! The native C formatter: a clang-format work-alike for a subset of its
//! options (see style.zig and docs/fmt.md).
//!
//! The pipeline follows clang-format's:
//!
//! 1. `lex.zig` splits the source into tokens, keeping the whitespace
//!    before each one.
//! 2. The parser here groups tokens into *unwrapped lines* (a statement, a
//!    declaration, a block header, a directive, an own-line comment) with
//!    an indentation level, and records blocks for the line joiner.
//! 3. The joiner merges short functions, blocks, ifs, loops and enums onto
//!    one line where the style allows it and the result fits.
//! 4. Each line's tokens get their spacing from the annotator
//!    (`spaceBefore`), then a layout: everything on one line when it fits;
//!    otherwise (no line breaking yet) the author's own line breaks,
//!    re-indented with the line.
//! 5. Alignment passes (macros, trailing comments) adjust the spaces.
//! 6. The text is printed, and `verify.zig` checks it still has the same
//!    tokens before anyone writes it.
//!
//! Anything the parser cannot make sense of (a statement interrupted by a
//! directive, a multi-line macro, `// clang-format off`) keeps its original
//! whitespace: the formatter never guesses.

const std = @import("std");
const lex = @import("lex.zig");
const style_mod = @import("style.zig");
const Style = style_mod.Style;

pub const Options = struct {
    /// Only lines (1-based, inclusive) that touch this range are formatted;
    /// the rest keep their original whitespace. null = the whole file.
    lines: ?[2]u32 = null,
};

pub const Result = struct {
    text: []const u8,
    /// Output lines longer than ColumnLimit: clang-format would break them
    /// and the native formatter does not yet (they keep the author's breaks).
    overflow_lines: u32 = 0,
};

const Role = enum(u8) {
    none,
    unary,
    binary,
    assign,
    /// `*` in a declarator or a cast (`int *p`, `(char *)`).
    pointer,
    prefix_incdec,
    postfix_incdec,
    ctrl_lparen,
    call_lparen,
    decl_lparen,
    cast_lparen,
    cast_rparen,
    macro_lparen,
    macro_rparen,
    braced_lbrace,
    braced_rbrace,
    block_lbrace,
    block_rbrace,
    ternary_q,
    ternary_colon,
    case_colon,
    label_colon,
    bitfield_colon,
};

const Tok = struct {
    t: lex.Token,
    role: Role = .none,
    /// Output newlines before the token (0 = same line as the previous).
    nl: u32 = 0,
    /// Spaces before the token, or its column when `nl > 0`.
    sp: u32 = 0,
    /// Output the original whitespace before this token.
    verbatim: bool = false,
    /// Indentation level of the line (for UseTab: ForIndentation).
    level: u32 = 0,
    /// Output column, filled in by `computeColumns`.
    col: u32 = 0,
    /// Formatting is disabled (`// clang-format off`) from here.
    off: bool = false,
    /// The line this token belongs to.
    line: u32 = 0,
    /// The `)` of a control statement's condition.
    ctrl_rparen: bool = false,
};

const LineKind = enum { code, pp, comment };
const Ctx = enum { top, body, record, enum_body, switch_body };

const Line = struct {
    first: u32,
    end: u32,
    level: u32,
    kind: LineKind = .code,
    ctx: Ctx = .top,
    verbatim: bool = false,
    /// Merged into the previous line by the joiner.
    joined: bool = false,
    /// pp nesting depth (for IndentPPDirectives).
    pp_depth: u32 = 0,
    /// A declaration of several variables (`int *a, *b;`): clang-format
    /// keeps right-aligned pointers there whatever PointerAlignment says.
    multi_var: bool = false,
};

const BlockKind = enum { function, control, plain, record, enum_body, extern_c, case_block };

const Block = struct {
    kind: BlockKind,
    /// The line holding the `{`.
    open_line: u32,
    /// The line starting with the `}`, if found.
    close_line: ?u32 = null,
    /// For control blocks: the header line when the `{` is wrapped onto
    /// its own line (else the same as open_line).
    header_line: u32,
};

/// A control statement without braces whose body might be joined onto it.
const ShortStmt = struct {
    header_line: u32,
    body_line: u32,
    kind: enum { @"if", loop },
    /// Followed by an `else`.
    has_else: bool,
};

pub const Error = error{OutOfMemory};

pub fn format(arena: std.mem.Allocator, src: []const u8, style: Style, opts: Options) Error!Result {
    const ltoks = try lex.tokenize(arena, src, style.tab_width);
    const toks = try arena.alloc(Tok, ltoks.len);
    for (ltoks, toks) |l, *t| t.* = .{ .t = l };
    var e: Engine = .{ .arena = arena, .src = src, .style = style, .toks = toks };
    if (style.disable_format) return .{ .text = src };
    e.markOffRegions();
    try e.parse();
    e.resolveVerbatim();
    if (opts.lines) |r| e.restrictToLines(r);
    try e.join();
    for (e.lines.items, 0..) |*l, k| {
        if (l.joined) continue;
        e.layoutLine(@intCast(k));
    }
    e.lineGaps();
    e.computeColumns();
    if (e.style.align_consecutive_macros.enabled) e.alignMacros();
    if (e.style.align_trailing_comments != .never) e.alignTrailingComments();
    return e.print();
}

const Engine = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    style: Style,
    toks: []Tok,
    lines: std.ArrayList(Line) = .empty,
    blocks: std.ArrayList(Block) = .empty,
    shorts: std.ArrayList(ShortStmt) = .empty,
    /// Comment lines waiting for the level of the next code line.
    pending: std.ArrayList(u32) = .empty,
    /// Parser cursor.
    i: u32 = 0,
    pp_depth: u32 = 0,
    overflow: u32 = 0,
    pointer_alignment: style_mod.PointerAlign = .right,

    // ── token helpers ───────────────────────────────────────────────────────

    fn kind(e: *const Engine, k: u32) lex.Kind {
        return e.toks[k].t.kind;
    }

    fn text(e: *const Engine, k: u32) []const u8 {
        return e.toks[k].t.text(e.src);
    }

    fn isP(e: *const Engine, k: u32, s: []const u8) bool {
        return e.toks[k].t.kind == .punct and std.mem.eql(u8, e.text(k), s);
    }

    fn isW(e: *const Engine, k: u32, s: []const u8) bool {
        return e.toks[k].t.kind == .ident and std.mem.eql(u8, e.text(k), s);
    }

    fn isComment(e: *const Engine, k: u32) bool {
        return e.toks[k].t.isComment();
    }

    fn atEnd(e: *const Engine) bool {
        return e.kind(e.i) == .eof;
    }

    /// The next token at or after `k` that is not a comment.
    fn nextCode(e: *const Engine, k: u32) u32 {
        var j = k;
        while (e.isComment(j)) j += 1;
        return j;
    }

    /// The token before `k` in the same line range `[first, k)` that is not
    /// a comment, or null.
    fn prevCode(e: *const Engine, first: u32, k: u32) ?u32 {
        var j = k;
        while (j > first) {
            j -= 1;
            if (!e.isComment(j)) return j;
        }
        return null;
    }

    fn nextIn(e: *const Engine, k: u32, end: u32) ?u32 {
        var j = k + 1;
        while (j < end) : (j += 1) if (!e.isComment(j)) return j;
        return null;
    }

    // ── clang-format off/on ─────────────────────────────────────────────────

    fn commentDirective(e: *const Engine, k: u32) enum { none, off, on } {
        if (!e.isComment(k)) return .none;
        var s = e.text(k);
        s = if (std.mem.startsWith(u8, s, "//")) s[2..] else if (s.len >= 4) s[2 .. s.len - 2] else return .none;
        s = std.mem.trim(u8, s, " \t");
        inline for (.{ "clang-format", "mc-fmt" }) |name| {
            if (std.mem.startsWith(u8, s, name)) {
                const rest = s[name.len..];
                if (std.mem.startsWith(u8, rest, " off") and (rest.len == 4 or rest[4] == ':' or rest[4] == ' ')) return .off;
                if (std.mem.startsWith(u8, rest, " on") and (rest.len == 3 or rest[3] == ':' or rest[3] == ' ')) return .on;
            }
        }
        return .none;
    }

    /// Tokens after a `clang-format off` comment, through the matching `on`
    /// comment, keep their original whitespace.
    fn markOffRegions(e: *Engine) void {
        var off = false;
        for (e.toks, 0..) |*t, k| {
            switch (e.commentDirective(@intCast(k))) {
                .off => {
                    if (off) t.off = true;
                    off = true;
                    continue;
                },
                .on => {
                    if (off) t.off = true;
                    off = false;
                    continue;
                },
                .none => {},
            }
            if (off and t.t.kind != .eof) t.off = true;
        }
    }

    // ── parser: tokens → unwrapped lines ────────────────────────────────────

    fn addLine(e: *Engine, first: u32, end: u32, level: u32, ctx: Ctx) Error!u32 {
        return e.addLineKind(first, end, level, ctx, .code);
    }

    fn addLineKind(e: *Engine, first: u32, end: u32, level: u32, ctx: Ctx, k: LineKind) Error!u32 {
        std.debug.assert(end > first);
        const idx: u32 = @intCast(e.lines.items.len);
        if (k == .code) {
            for (e.pending.items) |p| e.lines.items[p].level = level;
            e.pending.clearRetainingCapacity();
        }
        try e.lines.append(e.arena, .{ .first = first, .end = end, .level = level, .kind = k, .ctx = ctx, .pp_depth = e.pp_depth });
        for (first..end) |t| e.toks[t].line = idx;
        return idx;
    }

    /// Give waiting comment lines `level` (the inner level before a `}`).
    fn flushPending(e: *Engine, level: u32) void {
        for (e.pending.items) |p| e.lines.items[p].level = level;
        e.pending.clearRetainingCapacity();
    }

    /// Extend the line ending at `e.i` over comments on the same line.
    fn absorbTrailing(e: *Engine) void {
        while (e.isComment(e.i) and e.toks[e.i].t.nl_before == 0) e.i += 1;
    }

    /// End the current line `[start, e.i)` after absorbing trailing comments.
    fn finishLine(e: *Engine, start: u32, level: u32, ctx: Ctx) Error!u32 {
        e.absorbTrailing();
        return e.addLine(start, e.i, level, ctx);
    }

    fn parse(e: *Engine) Error!void {
        while (!e.atEnd()) {
            if (e.isP(e.i, "}")) {
                // A `}` without a `{` (e.g. closing an `extern "C" {` that
                // was opened in an `#ifdef`): a line of its own.
                const start = e.i;
                e.i += 1;
                e.flushPending(0);
                if (e.isP(e.i, ";")) e.i += 1;
                _ = try e.finishLine(start, 0, .top);
                continue;
            }
            try e.statement(0, .top);
        }
        e.flushPending(0);
    }

    /// Parse block contents up to (not including) the closing `}` or eof.
    fn blockBody(e: *Engine, level: u32, ctx: Ctx) Error!void {
        var stmt_level = level;
        const case_level: u32 = if (e.style.indent_case_labels) level else level -| 1;
        while (!e.atEnd() and !e.isP(e.i, "}")) {
            if (ctx == .switch_body) {
                const k = e.nextCode(e.i);
                if (e.kind(e.i) != .hash and e.isComment(e.i) == false and (e.isW(k, "case") or (e.isW(k, "default") and e.isP(e.nextCode(k + 1), ":")))) {
                    // Comments before a case label take its level unless
                    // they were indented deeper than it.
                    const case_col = e.toks[k].t.col;
                    for (e.pending.items) |p| {
                        const c = e.toks[e.lines.items[p].first].t.col;
                        e.lines.items[p].level = if (c > case_col) stmt_level else case_level;
                    }
                    e.pending.clearRetainingCapacity();
                    try e.caseLabel(case_level);
                    stmt_level = case_level + 1;
                    continue;
                }
                if (e.isComment(e.i) and e.toks[e.i].t.nl_before > 0) {
                    const j = e.nextCode(e.i);
                    if (e.isW(j, "case") or (e.isW(j, "default") and e.isP(e.nextCode(j + 1), ":"))) {
                        // Buffer comment lines before a case label.
                        try e.commentLine();
                        continue;
                    }
                }
            }
            try e.statement(stmt_level, ctx);
        }
    }

    fn commentLine(e: *Engine) Error!void {
        const start = e.i;
        e.i += 1;
        const idx = try e.addLineKind(start, e.i, 0, .top, .comment);
        try e.pending.append(e.arena, idx);
    }

    /// `case X:` / `default:` and whatever follows it on the line.
    fn caseLabel(e: *Engine, level: u32) Error!void {
        const start = e.i;
        var ternary: u32 = 0;
        var depth: u32 = 0;
        while (!e.atEnd()) : (e.i += 1) {
            if (e.isP(e.i, "(") or e.isP(e.i, "[")) depth += 1;
            if ((e.isP(e.i, ")") or e.isP(e.i, "]")) and depth > 0) depth -= 1;
            if (e.isP(e.i, "?")) ternary += 1;
            if (e.isP(e.i, ":") and depth == 0) {
                if (ternary > 0) {
                    ternary -= 1;
                    continue;
                }
                e.toks[e.i].role = .case_colon;
                e.i += 1;
                break;
            }
            if (e.isP(e.i, ";") or e.isP(e.i, "{") or e.isP(e.i, "}") or e.kind(e.i) == .hash) break;
        }
        if (e.isP(e.i, "{") and !e.style.brace_wrapping.after_case_label) {
            const open = e.i;
            e.toks[open].role = .block_lbrace;
            e.i += 1;
            const line = try e.finishLine(start, level, .switch_body);
            try e.blockAfterOpen(.case_block, line, line, level, .body, open);
            if (e.isP(e.i, "}")) {
                const close = e.i;
                e.i += 1;
                try e.closeBlockLine(close, level, .switch_body);
            }
            return;
        }
        _ = try e.finishLine(start, level, .switch_body);
    }

    /// After a `{` that ends line `open_line`: the block body and its `}`.
    /// Leaves the cursor after the `}` with the closing line still open
    /// (returns its first token), or null at eof.
    fn blockAfterOpen(e: *Engine, bk: BlockKind, header_line: u32, open_line: u32, level: u32, ctx: Ctx, open_tok: u32) Error!void {
        _ = open_tok;
        const inner: u32 = if (bk == .extern_c and !e.style.indent_extern_block) level else level + 1;
        const bidx = e.blocks.items.len;
        try e.blocks.append(e.arena, .{ .kind = bk, .open_line = open_line, .header_line = header_line });
        try e.blockBody(inner, ctx);
        e.flushPending(inner);
        if (e.isP(e.i, "}")) {
            e.toks[e.i].role = .block_rbrace;
            e.blocks.items[bidx].close_line = @intCast(e.lines.items.len);
        }
    }

    /// Closes the line started by a block's `}` (cursor after it).
    fn closeBlockLine(e: *Engine, close: u32, level: u32, ctx: Ctx) Error!void {
        if (e.isP(e.i, ";")) e.i += 1;
        _ = try e.finishLine(close, level, ctx);
    }

    fn statement(e: *Engine, level: u32, ctx: Ctx) Error!void {
        const t = e.i;
        if (e.kind(t) == .hash) return e.directive(level);
        if (e.isComment(t)) {
            const next = e.nextCode(t);
            const same_line = e.toks[t].t.kind == .block_comment and e.toks[t + 1].t.nl_before == 0 and
                !e.isComment(t + 1) and e.kind(next) != .hash and e.kind(next) != .eof and !e.isP(next, "}");
            if (!same_line) return e.commentLine();
        }
        const k = e.nextCode(t);
        if (e.kind(k) == .eof) {
            e.i = k;
            if (k > t) _ = try e.addLine(t, k, level, ctx);
            return;
        }
        if (e.isP(k, "{")) {
            e.i = k + 1;
            e.toks[k].role = .block_lbrace;
            const line = try e.finishLine(t, level, ctx);
            try e.blockAfterOpen(.plain, line, line, level, if (ctx == .top) .body else ctx, k);
            if (e.isP(e.i, "}")) {
                const close = e.i;
                e.i += 1;
                return e.closeBlockLine(close, level, ctx);
            }
            return;
        }
        if (e.kind(k) == .ident and ctx != .record and ctx != .enum_body) {
            const w = e.text(k);
            if (std.mem.eql(u8, w, "if")) return e.ifStatement(t, k, level, ctx);
            if (std.mem.eql(u8, w, "for") or std.mem.eql(u8, w, "while") or std.mem.eql(u8, w, "switch")) {
                return e.loopStatement(t, k, level, ctx);
            }
            if (std.mem.eql(u8, w, "do")) return e.doStatement(t, k, level, ctx);
            // A label: `name:` at the start of a statement in a body.
            if (ctx == .body or ctx == .switch_body) {
                const c = e.nextCode(k + 1);
                if (e.isP(c, ":") and !isKeyword(w)) {
                    e.toks[c].role = .label_colon;
                    e.i = c + 1;
                    const lvl: u32 = if (e.style.indent_goto_labels) level -| 1 else 0;
                    _ = try e.finishLine(t, lvl, ctx);
                    return;
                }
            }
        }
        if (ctx == .enum_body) return e.enumerator(level);
        return e.simple(t, level, ctx);
    }

    /// One enumerator, through its `,` (or up to the `}`).
    fn enumerator(e: *Engine, level: u32) Error!void {
        const start = e.i;
        var depth: u32 = 0;
        while (!e.atEnd()) {
            if (e.kind(e.i) == .hash) break;
            if (e.isP(e.i, "(") or e.isP(e.i, "[") or e.isP(e.i, "{")) depth += 1;
            if (e.isP(e.i, ")") or e.isP(e.i, "]") or e.isP(e.i, "}")) {
                if (depth == 0) break;
                depth -= 1;
            }
            e.i += 1;
            if (depth == 0 and e.isP(e.i - 1, ",")) break;
            // A line comment ends the enumerator line.
            if (e.kind(e.i - 1) == .line_comment) break;
        }
        if (e.i == start) {
            // A directive or `}` right away is handled by the caller; make
            // progress on anything else.
            e.i += 1;
        }
        _ = try e.finishLine(start, level, .enum_body);
    }

    fn directive(e: *Engine, level: u32) Error!void {
        _ = level;
        const start = e.i;
        const word = if (e.kind(start + 1) == .ident) e.text(start + 1) else "";
        const is_if = std.mem.startsWith(u8, word, "if");
        const is_else = std.mem.eql(u8, word, "else") or std.mem.startsWith(u8, word, "elif");
        const is_end = std.mem.eql(u8, word, "endif");
        if (is_end or is_else) e.pp_depth -|= 1;
        while (e.kind(e.i) != .eod and e.kind(e.i) != .eof) e.i += 1;
        if (e.kind(e.i) == .eod) e.i += 1;
        const idx = try e.addLineKind(start, e.i, 0, .top, .pp);
        // A multi-line directive keeps its layout (no macro reformatting yet).
        for (start + 1..e.i) |k| if (e.toks[k].t.esc_nl_before or e.toks[k].t.nl_before > 0) {
            e.lines.items[idx].verbatim = true;
        };
        if (is_if or is_else) e.pp_depth += 1;
    }

    fn skipParens(e: *Engine) void {
        if (!e.isP(e.i, "(")) return;
        var depth: u32 = 0;
        while (!e.atEnd()) : (e.i += 1) {
            if (e.kind(e.i) == .hash) return;
            if (e.isP(e.i, "(")) depth += 1;
            if (e.isP(e.i, ")")) {
                depth -= 1;
                if (depth == 0) {
                    e.i += 1;
                    return;
                }
            }
        }
    }

    const BodyKind = union(enum) { block: u32, stmt, none };

    /// The body of a control statement whose header is `[line_start, e.i)`.
    fn controlBody(e: *Engine, line_start: u32, level: u32, ctx: Ctx, is_switch: bool) Error!BodyKind {
        const k = e.nextCode(e.i);
        if (e.isP(k, "{") and (k == e.i or e.toks[k].t.nl_before == 0 or true)) {
            if (k != e.i and e.kind(e.i) == .line_comment) {
                // `if (x) // c` then `{`: the comment ends the header line.
            }
            var start = line_start;
            var header_line: ?u32 = null;
            const wrap = e.style.brace_wrapping.after_control_statement == .always;
            if (wrap or k != e.i) {
                e.absorbTrailing();
                header_line = try e.addLine(line_start, e.i, level, ctx);
                // Own-line comments between the header and the brace.
                while (e.i < k) try e.commentLine();
                start = k;
            }
            e.i = k + 1;
            e.toks[k].role = .block_lbrace;
            const open_line = try e.finishLine(start, level, ctx);
            try e.blockAfterOpen(.control, header_line orelse open_line, open_line, level, if (is_switch) .switch_body else .body, k);
            if (e.isP(e.i, "}")) {
                const close = e.i;
                e.i += 1;
                return .{ .block = close };
            }
            return .none;
        }
        const header = try e.finishLine(line_start, level, ctx);
        if (e.atEnd() or e.isP(e.i, "}")) return .none;
        const body_first: u32 = @intCast(e.lines.items.len);
        try e.statement(level + 1, ctx);
        // A directive or comment first means the body is not simple.
        if (body_first < e.lines.items.len and e.lines.items[body_first].kind == .code) {
            try e.shorts.append(e.arena, .{ .header_line = header, .body_line = body_first, .kind = .loop, .has_else = false });
        }
        return .stmt;
    }

    fn ifStatement(e: *Engine, line_start: u32, kw: u32, level: u32, ctx: Ctx) Error!void {
        e.i = kw + 1;
        if (e.isW(e.i, "constexpr")) e.i += 1;
        e.markCtrlParen();
        e.skipParens();
        const shorts_before = e.shorts.items.len;
        const body = try e.controlBody(line_start, level, ctx, false);
        if (e.shorts.items.len > shorts_before and body == .stmt) e.shorts.items[shorts_before].kind = .@"if";
        const els = e.nextCode(e.i);
        if (body == .none) return;
        if (!e.isW(els, "else")) {
            if (body == .block) try e.closeBlockLine(body.block, level, ctx);
            return;
        }
        if (body == .stmt and e.shorts.items.len > shorts_before) e.shorts.items[shorts_before].has_else = true;
        var start: u32 = undefined;
        if (body == .block and !e.style.brace_wrapping.before_else and els == e.i) {
            start = body.block;
        } else {
            if (body == .block) _ = try e.finishLine(body.block, level, ctx);
            while (e.i < els) try e.commentLine();
            start = els;
        }
        e.i = els + 1;
        if (e.isW(e.nextCode(e.i), "if") and e.nextCode(e.i) == e.i) return e.ifStatement(start, e.i, level, ctx);
        const body2 = try e.controlBody(start, level, ctx, false);
        if (body2 == .block) try e.closeBlockLine(body2.block, level, ctx);
    }

    fn markCtrlParen(e: *Engine) void {
        if (e.isP(e.i, "(")) e.toks[e.i].role = .ctrl_lparen;
    }

    fn loopStatement(e: *Engine, line_start: u32, kw: u32, level: u32, ctx: Ctx) Error!void {
        const is_switch = e.isW(kw, "switch");
        e.i = kw + 1;
        e.markCtrlParen();
        e.skipParens();
        if (!is_switch and e.isP(e.i, ";")) {
            // `while (x);` closing a do-while is handled in doStatement; a
            // bare `for (...);` keeps its `;` on the next line, as in clang-format.
        }
        const body = try e.controlBody(line_start, level, ctx, is_switch);
        if (body == .block) try e.closeBlockLine(body.block, level, ctx);
    }

    fn doStatement(e: *Engine, line_start: u32, kw: u32, level: u32, ctx: Ctx) Error!void {
        e.i = kw + 1;
        const body = try e.controlBody(line_start, level, ctx, false);
        const w = e.nextCode(e.i);
        var start: u32 = undefined;
        if (body == .block and !e.style.brace_wrapping.before_while and w == e.i and e.isW(w, "while")) {
            start = body.block;
        } else {
            if (body == .block) _ = try e.finishLine(body.block, level, ctx);
            if (!e.isW(w, "while")) return;
            while (e.i < w) try e.commentLine();
            start = w;
        }
        e.i = w + 1;
        e.markCtrlParen();
        e.skipParens();
        if (e.isP(e.i, ";")) e.i += 1;
        _ = try e.finishLine(start, level, ctx);
    }

    /// Whether the `{` at `k` (statement `[start, k)`) opens a struct, union
    /// or enum body; returns which.
    fn recordBrace(e: *const Engine, start: u32, k: u32) ?BlockKind {
        var j = k;
        var depth: u32 = 0;
        while (j > start) {
            j -= 1;
            if (e.isComment(j)) continue;
            if (e.isP(j, ")")) {
                depth += 1;
                continue;
            }
            if (e.isP(j, "(")) {
                if (depth == 0) return null;
                depth -= 1;
                continue;
            }
            if (depth > 0) continue;
            if (e.isW(j, "struct") or e.isW(j, "union")) return .record;
            if (e.isW(j, "enum")) return .enum_body;
            if (e.kind(j) != .ident and !e.isP(j, ":")) return null;
            if (e.isP(j, ":")) continue; // enum X : int {
        }
        return null;
    }

    /// A declaration, expression statement, function definition or record.
    fn simple(e: *Engine, start: u32, level: u32, ctx: Ctx) Error!void {
        var depth: u32 = 0;
        var saw_eq = false;
        var saw_return = false;
        if (e.isP(e.i, "}")) e.i += 1; // the `}` of a record continuing its line
        // A lone all-caps macro call ends the line at a newline (as in
        // clang-format: `FOO(x)` followed by a statement on the next line).
        const first_code = e.nextCode(start);
        if (e.kind(first_code) == .ident and first_code == e.i) {
            const w = e.text(first_code);
            var j = first_code + 1;
            const fn_like = e.isP(j, "(");
            if (fn_like) {
                const save = e.i;
                e.i = j;
                e.skipParens();
                j = e.i;
                e.i = save;
            }
            var after = j;
            while (e.isComment(after) and e.toks[after].t.nl_before == 0) after += 1;
            if ((w.len >= 5 or fn_like) and isAllUpper(w) and !isKeyword(w) and e.toks[after].t.nl_before > 0 and
                e.canStartLine(e.nextCode(after)) and after > first_code)
            {
                e.i = j;
                _ = try e.finishLine(start, level, ctx);
                return;
            }
        }
        while (true) {
            const k = e.i;
            const tk = e.kind(k);
            if (tk == .eof) break;
            if (tk == .hash) {
                // A directive inside a statement: the statement keeps its
                // original layout (marked verbatim), the directive is a line.
                if (k > start) {
                    const idx = try e.addLine(start, k, level, ctx);
                    e.lines.items[idx].verbatim = true;
                }
                try e.directive(level);
                const rest = e.i;
                if (e.atEnd()) return;
                if (e.isP(rest, "}") and depth == 0) return;
                // Continue the statement as a new verbatim line.
                return e.continueVerbatim(rest, level, ctx, depth);
            }
            if (tk == .punct) {
                const p = e.text(k);
                if (p.len == 1) switch (p[0]) {
                    '(', '[' => depth += 1,
                    ')', ']' => depth -|= 1,
                    ';' => if (depth == 0) {
                        e.i += 1;
                        _ = try e.finishLine(start, level, ctx);
                        return;
                    },
                    '=' => if (depth == 0) {
                        saw_eq = true;
                    },
                    '}' => if (depth == 0) break,
                    '{' => {
                        const prev = e.prevCode(start, k);
                        const braced = depth > 0 or saw_eq or saw_return or prev == null or
                            (prev != null and (e.isP(prev.?, "=") or e.isP(prev.?, ",") or e.isP(prev.?, "(") or
                                e.isP(prev.?, "{") or e.isP(prev.?, "?") or e.isP(prev.?, ":") or e.isP(prev.?, "return")));
                        if (!braced) {
                            if (e.recordBrace(start, k)) |rk| return e.record(start, k, rk, level, ctx);
                            return e.functionOrBlock(start, k, level, ctx);
                        }
                        e.skipBraced();
                        continue;
                    },
                    else => {},
                };
            } else if (tk == .ident and k == first_code and std.mem.eql(u8, e.text(k), "return")) {
                saw_return = true;
            }
            e.i += 1;
        }
        if (e.i > start) _ = try e.finishLine(start, level, ctx);
    }

    fn continueVerbatim(e: *Engine, start: u32, level: u32, ctx: Ctx, depth0: u32) Error!void {
        var depth = depth0;
        while (!e.atEnd()) {
            const k = e.i;
            if (e.kind(k) == .hash) {
                if (k > start) {
                    const idx = try e.addLine(start, k, level, ctx);
                    e.lines.items[idx].verbatim = true;
                }
                try e.directive(level);
                return e.continueVerbatim(e.i, level, ctx, depth);
            }
            if (e.isP(k, "(") or e.isP(k, "[") or e.isP(k, "{")) depth += 1;
            if (e.isP(k, ")") or e.isP(k, "]") or e.isP(k, "}")) {
                if (depth == 0) break;
                depth -= 1;
            }
            e.i += 1;
            if (depth == 0 and e.isP(k, ";")) break;
        }
        if (e.i > start) {
            e.absorbTrailing();
            const idx = try e.addLine(start, e.i, level, ctx);
            e.lines.items[idx].verbatim = true;
        }
    }

    /// Skip a braced list starting at `{` (cursor on it).
    fn skipBraced(e: *Engine) void {
        var depth: u32 = 0;
        while (!e.atEnd()) {
            if (e.kind(e.i) == .hash) return;
            if (e.isP(e.i, "{")) {
                e.toks[e.i].role = .braced_lbrace;
                depth += 1;
            } else if (e.isP(e.i, "}")) {
                e.toks[e.i].role = .braced_rbrace;
                depth -= 1;
                if (depth == 0) {
                    e.i += 1;
                    return;
                }
            }
            e.i += 1;
        }
    }

    fn canStartLine(e: *const Engine, k: u32) bool {
        const tk = e.kind(k);
        if (tk == .eof) return false;
        if (tk != .punct) return true;
        const p = e.text(k);
        return !(std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "->") or std.mem.eql(u8, p, "=") or
            std.mem.eql(u8, p, ",") or std.mem.eql(u8, p, ")") or std.mem.eql(u8, p, "]") or
            std.mem.eql(u8, p, "?") or std.mem.eql(u8, p, ":") or std.mem.eql(u8, p, ";") or
            std.mem.eql(u8, p, "&&") or std.mem.eql(u8, p, "||") or std.mem.eql(u8, p, "<") or
            std.mem.eql(u8, p, ">") or std.mem.eql(u8, p, "+") or std.mem.eql(u8, p, "{"));
    }

    fn record(e: *Engine, start: u32, open: u32, rk: BlockKind, level: u32, ctx: Ctx) Error!void {
        const is_enum = rk == .enum_body;
        const is_union = blk: {
            var j = open;
            while (j > start) {
                j -= 1;
                if (e.isW(j, "union")) break :blk true;
                if (e.isW(j, "struct") or e.isW(j, "enum")) break :blk false;
            }
            break :blk false;
        };
        const wrap = if (is_enum) e.style.brace_wrapping.after_enum else if (is_union) e.style.brace_wrapping.after_union else e.style.brace_wrapping.after_struct;
        e.toks[open].role = .block_lbrace;
        var line_start = start;
        var header_line: ?u32 = null;
        if (wrap) {
            e.i = open;
            header_line = try e.addLine(start, open, level, ctx);
            line_start = open;
        }
        e.i = open + 1;
        const open_line = try e.finishLine(line_start, level, ctx);
        try e.blockAfterOpen(rk, header_line orelse open_line, open_line, level, if (is_enum) .enum_body else .record, open);
        if (!e.isP(e.i, "}")) return;
        // `} name, *p;` continues as a statement starting at the `}`.
        return e.simple(e.i, level, ctx);
    }

    fn functionOrBlock(e: *Engine, start: u32, open: u32, level: u32, ctx: Ctx) Error!void {
        // `extern "C" {`
        const prev = e.prevCode(start, open);
        const is_extern = prev != null and e.kind(prev.?) == .string and e.prevCode(start, prev.?) != null and
            e.isW(e.prevCode(start, prev.?).?, "extern");
        const is_function = !is_extern and (ctx == .top or ctx == .record) and prev != null and
            (e.isP(prev.?, ")") or e.kind(prev.?) == .ident);
        const bk: BlockKind = if (is_extern) .extern_c else if (is_function) .function else .plain;
        const wrap = switch (bk) {
            .function => e.style.brace_wrapping.after_function,
            .extern_c => e.style.brace_wrapping.after_extern_block,
            else => false,
        };
        e.toks[open].role = .block_lbrace;
        var line_start = start;
        var header_line: ?u32 = null;
        if (wrap) {
            e.i = open;
            header_line = try e.addLine(start, open, level, ctx);
            line_start = open;
        }
        e.i = open + 1;
        const open_line = try e.finishLine(line_start, level, ctx);
        try e.blockAfterOpen(bk, header_line orelse open_line, open_line, level, if (bk == .extern_c) .top else .body, open);
        if (e.isP(e.i, "}")) {
            const close = e.i;
            e.i += 1;
            try e.closeBlockLine(close, level, ctx);
        }
    }

    /// Lines in `clang-format off` regions keep their original whitespace.
    fn resolveVerbatim(e: *Engine) void {
        for (e.lines.items) |*l| {
            for (l.first..l.end) |k| if (e.toks[k].off) {
                l.verbatim = true;
            };
            // A backslash-newline outside a directive may split a token
            // (`..\<newline>.` is `...`): keep such lines as written.
            if (l.kind != .pp) for (l.first..l.end) |k| if (e.toks[k].t.esc_nl_before) {
                l.verbatim = true;
            };
        }
    }

    fn restrictToLines(e: *Engine, r: [2]u32) void {
        // 1-based line number of each token start.
        var line: u32 = 1;
        var pos: u32 = 0;
        for (e.lines.items) |*l| {
            const first = e.toks[l.first].t.start;
            const last = e.toks[l.end - 1].t.end;
            while (pos < first) : (pos += 1) {
                if (e.src[pos] == '\n') line += 1;
            }
            const first_line = line;
            var last_line = line;
            var p = pos;
            while (p < last) : (p += 1) {
                if (e.src[p] == '\n') last_line += 1;
            }
            if (last_line < r[0] or first_line > r[1]) l.verbatim = true;
        }
    }

    // ── annotation: token roles ─────────────────────────────────────────────

    fn isOperandEnd(e: *const Engine, k: u32) bool {
        const t = e.toks[k];
        switch (t.t.kind) {
            .ident => return !isKeyword(e.text(k)) or e.isW(k, "true") or e.isW(k, "false") or e.isW(k, "nullptr"),
            .number, .string, .char => return true,
            .punct => {
                if (e.isP(k, ")")) return t.role != .cast_rparen and !e.ctrlClose(k);
                if (e.isP(k, "]")) return true;
                if (t.role == .postfix_incdec) return true;
                if (e.isP(k, "}")) return t.role == .braced_rbrace;
                return false;
            },
            else => return false,
        }
    }

    fn ctrlClose(e: *const Engine, k: u32) bool {
        return e.toks[k].ctrl_rparen;
    }

    const Open = struct { tok: u32, role: Role };

    /// Assign roles to the tokens of `[first, end)`.
    fn annotate(e: *Engine, first: u32, end: u32, ctx: Ctx) void {
        var stack: [128]Open = undefined;
        var depth: usize = 0;
        var ternary: u32 = 0;
        var k = first;
        while (k < end) : (k += 1) {
            const t = &e.toks[k];
            if (t.t.isComment() or t.t.kind != .punct) continue;
            const p = e.text(k);
            const prev = e.prevCode(first, k);
            if (std.mem.eql(u8, p, "(")) {
                if (t.role != .ctrl_lparen) t.role = e.parenRole(first, end, k, prev, ctx, stack[0..depth]);
                if (depth < stack.len) {
                    stack[depth] = .{ .tok = k, .role = t.role };
                    depth += 1;
                }
            } else if (std.mem.eql(u8, p, ")")) {
                if (depth > 0) {
                    depth -= 1;
                    const open = stack[depth];
                    if (open.role == .cast_lparen) t.role = .cast_rparen;
                    // Mark the `)` of `if (...)` so a following `-x` or `*p`
                    // starts an operand.
                    if (open.role == .ctrl_lparen) t.ctrl_rparen = true;
                }
            } else if (std.mem.eql(u8, p, "[")) {
                if (depth < stack.len) {
                    stack[depth] = .{ .tok = k, .role = .none };
                    depth += 1;
                }
            } else if (std.mem.eql(u8, p, "]")) {
                depth -|= 1;
            } else if (std.mem.eql(u8, p, "*")) {
                t.role = e.starRole(first, k, prev, ctx, stack[0..depth]);
            } else if (std.mem.eql(u8, p, "&") or std.mem.eql(u8, p, "-") or std.mem.eql(u8, p, "+")) {
                t.role = if (prev != null and e.isOperandEnd(prev.?)) .binary else .unary;
            } else if (std.mem.eql(u8, p, "!") or std.mem.eql(u8, p, "~")) {
                t.role = .unary;
            } else if (std.mem.eql(u8, p, "++") or std.mem.eql(u8, p, "--")) {
                t.role = if (prev != null and e.isOperandEnd(prev.?)) .postfix_incdec else .prefix_incdec;
            } else if (std.mem.eql(u8, p, "?")) {
                t.role = .ternary_q;
                ternary += 1;
            } else if (std.mem.eql(u8, p, ":")) {
                if (t.role == .case_colon or t.role == .label_colon) continue;
                if (ternary > 0) {
                    ternary -= 1;
                    t.role = .ternary_colon;
                } else if (ctx == .record) {
                    t.role = .bitfield_colon;
                } else t.role = .binary;
            } else if (isAssignOp(p)) {
                t.role = .assign;
            } else if (isBinaryOp(p)) {
                t.role = .binary;
            }
        }
    }

    fn parenRole(e: *Engine, first: u32, end: u32, k: u32, prev: ?u32, ctx: Ctx, stack: []const Open) Role {
        if (prev) |pv| {
            const pk = e.kind(pv);
            if (pk == .ident) {
                const w = e.text(pv);
                // `#define NAME(` without a space is a function-like macro.
                if (e.toks[k].t.in_pp and pv >= 2 and e.isW(pv - 1, "define") and e.kind(pv - 2) == .hash) {
                    return if (e.toks[k].t.ws_before) .none else .macro_lparen;
                }
                if (isCallLikeKeyword(w)) return .call_lparen;
                if (isTypeWord(w)) return .none;
                if (isKeyword(w)) return e.castOrGroup(k, end);
                if ((ctx == .top or ctx == .record) and stack.len == 0 and e.looksLikeDeclaration(first, pv)) return .decl_lparen;
                return .call_lparen;
            }
            if (e.isP(pv, ")")) {
                if (e.toks[pv].role == .cast_rparen) return e.castOrGroup(k, end);
                // `(*fp)(int)`: a function pointer declarator's parameters.
                const open = e.matchingOpen(first, pv);
                if (open != null and e.isP(open.? + 1, "*") and (ctx == .top or ctx == .record or e.looksLikeDeclaration(first, open.?))) {
                    return .decl_lparen;
                }
                if (e.ctrlClose(pv)) return e.castOrGroup(k, end);
                return .call_lparen;
            }
            if (e.isP(pv, "]")) return .call_lparen;
        }
        return e.castOrGroup(k, end);
    }

    fn matchingOpen(e: *const Engine, first: u32, close: u32) ?u32 {
        var depth: u32 = 0;
        var j = close + 1;
        while (j > first) {
            j -= 1;
            if (e.isP(j, ")")) depth += 1;
            if (e.isP(j, "(")) {
                depth -= 1;
                if (depth == 0) return j;
            }
        }
        return null;
    }

    fn matchingClose(e: *const Engine, open: u32, end: u32) ?u32 {
        var depth: u32 = 0;
        var j = open;
        while (j < end) : (j += 1) {
            if (e.isP(j, "(")) depth += 1;
            if (e.isP(j, ")")) {
                depth -= 1;
                if (depth == 0) return j;
            }
        }
        return null;
    }

    /// `(` at `k` is a C cast (`(int)x`, `(char *)p`) or a grouping paren.
    fn castOrGroup(e: *Engine, k: u32, end: u32) Role {
        const close = e.matchingClose(k, end) orelse return .none;
        if (close == k + 1) return .none;
        var has_type = false;
        var idents: u32 = 0;
        var j = k + 1;
        while (j < close) : (j += 1) {
            if (e.isComment(j)) continue;
            if (e.kind(j) == .ident) {
                const w = e.text(j);
                if (isTypeWord(w)) has_type = true else if (isKeyword(w)) return .none else idents += 1;
            } else if (!e.isP(j, "*")) return .none;
        }
        const ends_star = e.isP(e.prevCode(k, close).?, "*");
        const next = e.nextIn(close, end) orelse return .none;
        const nk = e.kind(next);
        const operand = nk == .ident or nk == .number or nk == .string or nk == .char;
        if (has_type or ends_star) {
            if (idents > 1 and !ends_star) return .none;
            if (operand or e.isP(next, "(") or e.isP(next, "!") or e.isP(next, "~") or e.isP(next, "-") or
                e.isP(next, "+") or e.isP(next, "*") or e.isP(next, "&") or e.isP(next, "++") or
                e.isP(next, "--") or e.isP(next, "{"))
            {
                if (nk == .ident and isKeyword(e.text(next)) and !e.isW(next, "sizeof")) return .none;
                return .cast_lparen;
            }
            return .none;
        }
        if (idents == 1 and (operand or e.isP(next, "!") or e.isP(next, "~"))) {
            if (nk == .ident and isKeyword(e.text(next)) and !e.isW(next, "sizeof")) return .none;
            return .cast_lparen;
        }
        return .none;
    }

    /// Tokens `[first, name)` are a declaration's type: specifiers, a type
    /// name and `*`s, e.g. `static const struct foo **` before `name`.
    fn looksLikeDeclaration(e: *const Engine, first: u32, name: u32) bool {
        var j = first;
        var words: u32 = 0;
        while (j < name) : (j += 1) {
            if (e.isComment(j)) continue;
            switch (e.kind(j)) {
                .ident => {
                    const w = e.text(j);
                    if (isKeyword(w) and !isTypeWord(w) and !std.mem.eql(u8, w, "__attribute__") and
                        !std.mem.eql(u8, w, "__declspec") and !std.mem.eql(u8, w, "__extension__")) return false;
                    words += 1;
                },
                .punct => {
                    if (e.isP(j, "*")) continue;
                    if (e.isP(j, "(")) {
                        // __attribute__((...)) in the specifiers.
                        var depth: u32 = 0;
                        while (j < name) : (j += 1) {
                            if (e.isP(j, "(")) depth += 1;
                            if (e.isP(j, ")")) {
                                depth -= 1;
                                if (depth == 0) break;
                            }
                        }
                        continue;
                    }
                    return false;
                },
                else => return false,
            }
        }
        return words > 0;
    }

    fn starRole(e: *Engine, first: u32, k: u32, prev: ?u32, ctx: Ctx, stack: []const Open) Role {
        const pv = prev orelse return .unary;
        const top: Role = if (stack.len > 0) stack[stack.len - 1].role else .none;
        const after = e.nextCode(k + 1);
        switch (e.kind(pv)) {
            .ident => {
                const w = e.text(pv);
                if (isTypeWord(w)) return .pointer;
                if (isKeyword(w)) return .unary;
                if (top == .cast_lparen) return .pointer;
                const pp = e.prevCode(first, pv);
                const pp_starts = pp == null or (e.kind(pp.?) == .ident and isTypeWord(e.text(pp.?))) or
                    (e.kind(pp.?) == .ident and (e.isW(pp.?, "struct") or e.isW(pp.?, "union") or e.isW(pp.?, "enum")));
                if (top == .decl_lparen) {
                    if (pp_starts or e.isP(pp.?, "(") or e.isP(pp.?, ",")) return .pointer;
                    return .binary;
                }
                if (stack.len == 0 and pp_starts) {
                    if (e.toks[k].t.in_pp) return .binary;
                    _ = ctx;
                    return .pointer;
                }
                // `sizeof(T *)`, `f(T *, int)`: a type in a parameter list.
                if ((e.isP(after, ")") or e.isP(after, ",")) and pp != null and (e.isP(pp.?, "(") or e.isP(pp.?, ","))) return .pointer;
                return .binary;
            },
            .punct => {
                if (e.isP(pv, "*")) return if (e.toks[pv].role == .pointer) .pointer else .unary;
                if (e.isP(pv, ")")) return if (e.toks[pv].role == .cast_rparen or e.ctrlClose(pv)) .unary else .binary;
                if (e.isP(pv, "]") or e.toks[pv].role == .postfix_incdec) return .binary;
                if (e.isP(pv, "}") and e.toks[pv].role != .braced_rbrace) return .pointer; // `} *p;`
                return .unary;
            },
            .number, .string, .char => return .binary,
            else => return .unary,
        }
    }

    fn isMultiVarDecl(e: *const Engine, l: Line) bool {
        const first = e.nextCode(l.first);
        if (first >= l.end or e.kind(first) != .ident) return false;
        if (isKeyword(e.text(first)) and !isTypeWord(e.text(first))) return false;
        var depth: u32 = 0;
        var k = first;
        while (k < l.end) : (k += 1) {
            if (e.isP(k, "(") or e.isP(k, "[") or e.isP(k, "{")) depth += 1;
            if (e.isP(k, ")") or e.isP(k, "]") or e.isP(k, "}")) depth -|= 1;
            if (depth == 0 and e.isP(k, ",")) return true;
            if (depth == 0 and e.isP(k, "=")) {
                // Skip the initializer up to the next declarator.
                continue;
            }
        }
        return false;
    }

    fn derivePointerAlignment(e: *Engine) void {
        e.pointer_alignment = e.style.pointer_alignment;
        if (!e.style.derive_pointer_alignment) return;
        var left: u32 = 0;
        var right: u32 = 0;
        for (e.toks, 0..) |t, k| {
            if (t.role != .pointer or k + 1 >= e.toks.len) continue;
            const before = t.t.ws_before;
            const after_ws = e.toks[k + 1].t.ws_before;
            if (e.isP(@intCast(k + 1), "*") or e.isP(@intCast(k + 1), ")")) continue;
            if (before and !after_ws) right += 1;
            if (!before and after_ws) left += 1;
        }
        if (left > right) e.pointer_alignment = .left else if (right > left) e.pointer_alignment = .right;
    }

    // ── spacing ─────────────────────────────────────────────────────────────

    fn origSpace(e: *const Engine, k: u32) u32 {
        return if (e.toks[k].t.ws_before) 1 else 0;
    }

    /// Spaces between token `k - 1` and token `k` on the same line.
    fn spaceBefore(e: *Engine, k: u32) u32 {
        const s = &e.style;
        const C = e.toks[k];
        const P = e.toks[k - 1];
        const ck = C.t.kind;
        const pk = P.t.kind;
        const c = e.text(k);
        const p = e.text(k - 1);
        if (ck == .eod or ck == .eof) return 0;
        if (ck == .line_comment) return s.spaces_before_trailing_comments;
        if (ck == .block_comment) {
            const nk = e.kind(k + 1);
            const trailing = nk == .eod or nk == .eof or e.toks[k + 1].t.nl_before > 0;
            if (trailing) return s.spaces_before_trailing_comments;
            return e.origSpace(k);
        }
        if (pk == .block_comment) return e.origSpace(k);
        // Preprocessor directives.
        if (pk == .hash) return 0;
        if (P.t.in_pp and k >= 2 and e.kind(k - 2) == .hash and pk == .ident) return 1;
        if (C.t.in_pp and (std.mem.eql(u8, c, "#") or std.mem.eql(u8, c, "##") or
            std.mem.eql(u8, p, "#") or std.mem.eql(u8, p, "##"))) return e.origSpace(k);
        if (C.role == .macro_lparen) return 0;
        if (P.role == .macro_rparen) return 1;
        // `#define NAME (x)`: an object-like macro whose body starts with `(`.
        if (C.t.in_pp and k >= 3 and e.kind(k - 3) == .hash and e.isW(k - 2, "define")) return 1;

        if (ck == .punct) {
            if (eql(c, ",") or eql(c, ";")) return 0;
        }
        if (pk == .punct) {
            if (eql(p, ",")) return 1;
            if (eql(p, ";")) return if (eql(c, ";") or eql(c, ")")) 0 else 1;
        }
        // Parentheses.
        if (ck == .punct and eql(c, ")")) {
            if (pk == .punct and eql(p, "(")) return if (s.spaces_in_empty_parens) 1 else 0;
            if (C.role == .cast_rparen) return if (s.spaces_in_cstyle_cast_parens) 1 else 0;
            return if (e.parenSpaces(k)) 1 else 0;
        }
        if (pk == .punct and eql(p, "(")) {
            if (P.role == .cast_lparen) return if (s.spaces_in_cstyle_cast_parens) 1 else 0;
            return if (e.parenSpaces(k - 1)) 1 else 0;
        }
        if (ck == .punct and eql(c, "]")) return if (s.spaces_in_square_brackets and !(pk == .punct and eql(p, "["))) 1 else 0;
        if (pk == .punct and eql(p, "[")) return if (s.spaces_in_square_brackets) 1 else 0;
        if (ck == .punct and eql(c, "[")) {
            if (e.isOperandEnd(k - 1) or (pk == .ident and !isKeyword(p))) return if (s.space_before_square_brackets) 1 else 0;
        }
        if (ck == .punct and eql(c, "(")) {
            switch (C.role) {
                .ctrl_lparen => return if (s.space_before_parens == .never or
                    (s.space_before_parens == .custom and !s.sbp_after_control_statements)) 0 else 1,
                .call_lparen, .decl_lparen => {
                    if (pk == .ident or (pk == .punct and (eql(p, ")") or eql(p, "]")))) {
                        return switch (s.space_before_parens) {
                            .always => 1,
                            .non_empty_parentheses => if (e.isP(k + 1, ")")) 0 else 1,
                            .custom => if (s.sbp_before_non_empty_parentheses and !e.isP(k + 1, ")")) 1 else if (C.role == .decl_lparen and (s.sbp_after_function_declaration_name or s.sbp_after_function_definition_name)) 1 else 0,
                            else => 0,
                        };
                    }
                },
                else => {},
            }
            if (P.role == .cast_rparen) return if (s.space_after_cstyle_cast) 1 else 0;
            if (pk == .punct and (eql(p, ")") or eql(p, "]"))) return 0;
            if (pk == .ident) {
                if (isTypeWord(p) or isKeyword(p)) {
                    if (isCallLikeKeyword(p)) return if (s.space_before_parens == .always) 1 else 0;
                    return 1;
                }
                return if (s.space_before_parens == .always) 1 else 0;
            }
        }
        // Braces.
        if (ck == .punct and eql(c, "{")) {
            if (C.role == .braced_lbrace) {
                if (pk == .punct and eql(p, "(")) return 0;
                if (pk == .punct and eql(p, "{")) return if (s.cpp11_braced_list_style) 0 else 1;
                if (P.role == .cast_rparen or pk == .ident) return if (s.space_before_cpp11_braced_list) 1 else 0;
                return 1;
            }
            return 1;
        }
        if (ck == .punct and eql(c, "}")) {
            if (pk == .punct and eql(p, "{")) return if (s.space_in_empty_braces) 1 else 0;
            if (C.role == .braced_rbrace) return if (s.cpp11_braced_list_style) 0 else 1;
            return 1;
        }
        if (pk == .punct and eql(p, "{")) {
            if (P.role == .braced_lbrace) return if (s.cpp11_braced_list_style) 0 else 1;
            return 1;
        }
        if (pk == .punct and eql(p, "}")) return 1;
        // Member access.
        if (ck == .punct and (eql(c, ".") or eql(c, "->"))) {
            if (pk == .punct and (eql(p, ",") or eql(p, "{") or eql(p, "="))) return 1;
            return 0;
        }
        if (pk == .punct and (eql(p, ".") or eql(p, "->"))) return 0;
        if (ck == .punct and eql(c, "...")) return if (pk == .punct and eql(p, "(")) 0 else 1;
        // Operators.
        if (C.role == .postfix_incdec) return 0;
        if (P.role == .prefix_incdec) return 0;
        if (P.role == .unary) {
            if (eql(p, "!") and s.space_after_logical_not) return 1;
            return 0;
        }
        const pa: style_mod.PointerAlign = if (e.lines.items[C.line].multi_var) .right else e.pointer_alignment;
        if (C.role == .pointer) {
            return switch (pa) {
                .right => if (pk == .punct and (eql(p, "*") or eql(p, "("))) 0 else 1,
                .left => 0,
                .middle => if (pk == .punct and (eql(p, "*") or eql(p, "("))) 0 else 1,
            };
        }
        if (P.role == .pointer) {
            if (ck == .punct and (eql(c, "*") or eql(c, ")") or eql(c, ",") or eql(c, "["))) return 0;
            return switch (pa) {
                .right => 0,
                .left, .middle => 1,
            };
        }
        if (C.role == .ternary_colon and P.role == .ternary_q) return 0;
        if (C.role == .assign) return if (s.space_before_assignment_operators) 1 else 0;
        if (C.role == .binary or C.role == .ternary_q or C.role == .ternary_colon) return 1;
        if (P.role == .binary or P.role == .assign or P.role == .ternary_q or P.role == .ternary_colon) return 1;
        if (C.role == .case_colon) return if (s.space_before_case_colon) 1 else 0;
        if (C.role == .label_colon) return 0;
        if (C.role == .bitfield_colon) return if (s.bitfield_colon_spacing == .both or s.bitfield_colon_spacing == .before) 1 else 0;
        if (P.role == .bitfield_colon) return if (s.bitfield_colon_spacing == .both or s.bitfield_colon_spacing == .after) 1 else 0;
        if (P.role == .case_colon or P.role == .label_colon) return 1;
        if (P.role == .cast_rparen) return if (s.space_after_cstyle_cast) 1 else 0;
        if (C.role == .unary or C.role == .prefix_incdec) {
            if (pk == .ident or (pk == .punct and eql(p, ")"))) return 1;
        }
        // Words, literals and the rest.
        const word_like_c = ck == .ident or ck == .number or ck == .string or ck == .char or ck == .header or ck == .pp_text;
        const word_like_p = pk == .ident or pk == .number or pk == .string or pk == .char or pk == .header;
        if (word_like_c and word_like_p) return 1;
        if (word_like_c and pk == .punct and eql(p, ")")) return 1;
        if (word_like_c and pk == .punct and eql(p, "]")) return 1;
        if (C.role == .unary or C.role == .prefix_incdec) return e.origSpace(k);
        return e.origSpace(k);
    }

    /// Whether `(` at `open` (or the paren closed at `k`) has inner spaces.
    fn parenSpaces(e: *const Engine, k: u32) bool {
        if (e.style.spaces_in_parens) return true;
        if (!e.style.spaces_in_conditional_statement) return false;
        // Find the opening paren of `k` and check for a control statement.
        var open = k;
        if (e.isP(k, ")")) {
            var depth: u32 = 0;
            var j = k + 1;
            while (j > 0) {
                j -= 1;
                if (e.isP(j, ")")) depth += 1;
                if (e.isP(j, "(")) {
                    depth -= 1;
                    if (depth == 0) {
                        open = j;
                        break;
                    }
                }
            }
        }
        return e.toks[open].role == .ctrl_lparen;
    }

    // ── joining short constructs ────────────────────────────────────────────

    /// Width of the tokens of lines `[a, b]` laid out on one line (no indent),
    /// or null when a token spans lines or a line comment is not last.
    fn joinedWidth(e: *const Engine, a: u32, b: u32) ?u32 {
        const first = e.lines.items[a].first;
        const end = e.lines.items[b].end;
        var w: u32 = 0;
        var k = first;
        while (k < end) : (k += 1) {
            const t = e.toks[k];
            if (t.t.kind == .eod or t.t.kind == .eof) continue;
            const s = e.text(k);
            if (std.mem.indexOfScalar(u8, s, '\n') != null) return null;
            if (t.t.kind == .line_comment and k + 1 < end) return null;
            if (k > first) w += t.sp;
            w += textWidth(s);
        }
        return w;
    }

    fn indentOf(e: *const Engine, l: Line) u32 {
        if (l.kind == .pp) {
            return if (e.style.indent_pp_directives == .before_hash) l.pp_depth * e.style.ppIndentWidth() else 0;
        }
        return l.level * e.style.indent_width;
    }

    fn fitsJoined(e: *const Engine, a: u32, b: u32) bool {
        for (a..b + 1) |li| {
            const l = e.lines.items[li];
            if (l.verbatim or l.kind != .code or l.joined) return false;
        }
        const w = e.joinedWidth(a, b) orelse return false;
        const limit = e.style.column_limit;
        return limit == 0 or e.indentOf(e.lines.items[a]) + w <= limit;
    }

    fn joinRange(e: *Engine, a: u32, b: u32) void {
        for (a + 1..b + 1) |li| e.lines.items[li].joined = true;
    }

    fn lastCode(e: *const Engine, l: Line) ?u32 {
        var k = l.end;
        while (k > l.first) {
            k -= 1;
            if (!e.isComment(k)) return k;
        }
        return null;
    }

    fn join(e: *Engine) Error!void {
        // Spacing first: joining needs widths.
        for (e.lines.items) |*l| {
            switch (l.kind) {
                .code => {
                    e.annotate(l.first, l.end, l.ctx);
                    l.multi_var = e.isMultiVarDecl(l.*);
                },
                .pp => {
                    // Annotate a #define body or an #if condition on its own.
                    var body = l.first + 1;
                    if (e.isW(body, "define")) {
                        body += 2;
                        if (body < l.end and e.isP(body, "(") and !e.toks[body].t.ws_before) {
                            e.toks[body].role = .macro_lparen;
                            while (body < l.end and !e.isP(body, ")")) body += 1;
                            if (body < l.end) e.toks[body].role = .macro_rparen;
                            body += 1;
                        }
                    } else body += 1;
                    for (body..l.end) |bk| {
                        if (e.isP(@intCast(bk), "{")) e.toks[bk].role = .braced_lbrace;
                        if (e.isP(@intCast(bk), "}")) e.toks[bk].role = .braced_rbrace;
                    }
                    if (body < l.end) e.annotate(body, l.end, .body);
                },
                .comment => {},
            }
        }
        e.derivePointerAlignment();
        for (1..e.toks.len) |k| e.toks[k].sp = e.spaceBefore(@intCast(k));

        const s = e.style;
        for (e.blocks.items) |b| {
            const close = b.close_line orelse continue;
            const open = b.open_line;
            const empty = close == open + 1;
            const single = close == open + 2 and e.lines.items[open + 1].kind == .code;
            const close_line = e.lines.items[close];
            // The closing line must be just `}` (plus `;` or a comment).
            const close_simple = blk: {
                const lc = e.lastCode(close_line) orelse break :blk false;
                break :blk lc == close_line.first or (lc == close_line.first + 1 and e.isP(lc, ";"));
            };
            const wrapped = b.header_line != open;
            switch (b.kind) {
                .function => {
                    if (wrapped) {
                        if (empty and !s.brace_wrapping.split_empty_function and close_simple and e.fitsJoined(open, close)) e.joinRange(open, close);
                        continue;
                    }
                    const allow_empty = s.allow_short_functions == .empty or s.allow_short_functions == .@"inline" or s.allow_short_functions == .all;
                    if (empty and allow_empty and close_simple and e.fitsJoined(open, close)) {
                        e.joinRange(open, close);
                    } else if (single and s.allow_short_functions == .all and close_simple and e.fitsJoined(open, close) and
                        !e.startsBlockish(e.lines.items[open + 1]))
                    {
                        e.joinRange(open, close);
                    }
                },
                .record => {
                    if (empty and !wrapped and e.fitsJoined(open, close)) e.joinRange(open, close);
                    if (empty and wrapped and !s.brace_wrapping.split_empty_record and e.fitsJoined(open, close)) e.joinRange(open, close);
                },
                .enum_body => {
                    if (!s.allow_short_enums or wrapped) continue;
                    // A trailing comma keeps one enumerator per line.
                    if (close > open + 1) {
                        const last = e.lines.items[close - 1];
                        const lc = e.lastCode(last) orelse continue;
                        if (e.isP(lc, ",")) continue;
                    }
                    if (e.fitsJoined(open, close)) e.joinRange(open, close);
                },
                .control, .plain, .case_block => {
                    if (empty and s.allow_short_blocks != .never and !wrapped and e.fitsJoined(open, close)) e.joinRange(open, close);
                },
                .extern_c => {},
            }
        }
        for (e.shorts.items) |st| {
            const header = e.lines.items[st.header_line];
            const first = e.nextCode(header.first);
            const ok = switch (st.kind) {
                .@"if" => e.isW(first, "if") and switch (s.allow_short_if) {
                    .never => false,
                    .without_else => !st.has_else,
                    .only_first_if, .all_ifs_and_else => !st.has_else,
                },
                .loop => s.allow_short_loops and (e.isW(first, "for") or e.isW(first, "while")),
            };
            if (!ok) continue;
            if (st.body_line != st.header_line + 1) continue;
            const body = e.lines.items[st.body_line];
            if (e.startsBlockish(body)) continue;
            const lc = e.lastCode(body) orelse continue;
            if (!e.isP(lc, ";")) continue;
            if (e.fitsJoined(st.header_line, st.body_line)) e.joinRange(st.header_line, st.body_line);
        }
    }

    fn startsBlockish(e: *const Engine, l: Line) bool {
        const k = e.nextCode(l.first);
        for ([_][]const u8{ "if", "for", "while", "do", "switch", "else", "case", "default", "return" }) |w| {
            if (e.isW(k, w)) return !std.mem.eql(u8, w, "return");
        }
        return e.isP(k, "{") or e.isP(k, "}");
    }

    // ── layout ──────────────────────────────────────────────────────────────

    fn layoutLine(e: *Engine, li: u32) void {
        const l = e.lines.items[li];
        var last = li;
        while (last + 1 < e.lines.items.len and e.lines.items[last + 1].joined) last += 1;
        const end = e.lines.items[last].end;
        for (l.first..end) |k| e.toks[k].level = l.level;
        if (l.verbatim) {
            for (l.first..end) |k| e.toks[k].verbatim = true;
            return;
        }
        const indent = e.indentOf(l);
        const first = l.first;
        e.toks[first].sp = indent;
        if (l.kind == .pp and e.style.indent_pp_directives == .after_hash and first + 1 < end) {
            e.toks[first + 1].sp = l.pp_depth * e.style.ppIndentWidth();
        }
        // One line when it fits and nothing forces a break.
        var must_break = false;
        var multi_line = false;
        var k = first + 1;
        while (k < end) : (k += 1) {
            const t = e.toks[k];
            const prev = e.toks[k - 1];
            if (prev.t.kind == .line_comment and t.t.kind != .eod) must_break = true;
            if (t.t.nl_before > 0 and !e.lines.items[t.line].joined) {
                if (prev.t.kind == .string and t.t.kind == .string and e.style.break_adjacent_string_literals) must_break = true;
                if (prev.t.kind == .block_comment and t.t.kind != .eod) must_break = true;
            }
            if (t.t.isComment() and std.mem.indexOfScalar(u8, e.text(k), '\n') != null) multi_line = true;
        }
        if (e.kind(first) == .block_comment and end > first + 1 and std.mem.indexOfScalar(u8, e.text(first), '\n') != null) multi_line = true;
        const width = e.joinedWidth(li, last);
        const fits = width != null and (e.style.column_limit == 0 or indent + width.? <= e.style.column_limit);
        if (!must_break and !multi_line and fits) return;
        if (last != li) return; // joined lines always fit
        // Keep the author's line breaks, moved with the line's indentation.
        const delta: i64 = @as(i64, indent) - @as(i64, e.toks[first].t.col);
        var over = false;
        var row_start = first;
        k = first + 1;
        while (k <= end) : (k += 1) {
            const breaks = k < end and e.toks[k].t.kind != .eod and
                ((e.toks[k].t.nl_before > 0 or e.toks[k].t.esc_nl_before) and e.keepsBreak(first, k) or
                    e.toks[k - 1].t.kind == .line_comment);
            if (k == end or breaks) {
                if (e.rowWidth(row_start, k) > e.style.column_limit and e.style.column_limit > 0) over = true;
                if (k == end) break;
                const t = &e.toks[k];
                t.nl = @min(t.t.nl_before, e.style.max_empty_lines_to_keep + 1);
                if (t.nl == 0) t.nl = 1;
                t.sp = @intCast(@max(0, @as(i64, t.t.col) + delta));
                row_start = k;
            }
        }
        if (over) e.overflow += 1;
    }

    /// In the fallback layout, whether the author's line break before `k`
    /// stays: not before a block's `{`, nor before the `}` of a braced list
    /// without a trailing comma (clang-format attaches both).
    fn keepsBreak(e: *const Engine, first: u32, k: u32) bool {
        switch (e.toks[k].role) {
            .block_lbrace => return false,
            .braced_rbrace => {
                const pc = e.prevCode(first, k) orelse return true;
                return e.isP(pc, ",");
            },
            else => return true,
        }
    }

    fn rowWidth(e: *const Engine, first: u32, end: u32) u32 {
        var w: u32 = e.toks[first].sp;
        var k = first;
        while (k < end) : (k += 1) {
            if (k > first) w += e.toks[k].sp;
            const s = e.text(k);
            const nl = std.mem.lastIndexOfScalar(u8, s, '\n');
            if (nl) |n| {
                w = @intCast(lex.columnAfter(s[n + 1 ..], 0, e.style.tab_width));
            } else w += textWidth(s);
        }
        return w;
    }

    /// Newlines before the first token of every line (and the end of file).
    fn lineGaps(e: *Engine) void {
        const s = e.style;
        var prev: ?Line = null;
        for (e.lines.items, 0..) |l, li| {
            if (l.joined) continue;
            const t = &e.toks[l.first];
            if (l.verbatim) {
                prev = e.lineGroupEnd(@intCast(li));
                continue;
            }
            const orig = t.t.nl_before;
            if (prev == null) {
                t.nl = if (s.keep_empty_lines_at_start_of_file) @min(orig, s.max_empty_lines_to_keep + 1) else 0;
                // `nl` counts line breaks; for the first line it is the
                // number of empty lines before it.
            } else {
                var n = @max(1, @min(orig, s.max_empty_lines_to_keep + 1));
                const pl = prev.?;
                if (e.lastCode(pl)) |lc| {
                    if (e.toks[lc].role == .block_lbrace and !s.keep_empty_lines_at_start_of_block) n = 1;
                }
                if (e.toks[l.first].role == .block_rbrace) {
                    const lc = e.lastCode(e.lineGroupEnd(@intCast(li))).?;
                    if (lc == l.first or (lc == l.first + 1 and e.isP(lc, ";"))) n = 1;
                }
                t.nl = n;
            }
            prev = e.lineGroupEnd(@intCast(li));
        }
        // End of file.
        const eof = &e.toks[e.toks.len - 1];
        if (e.toks.len == 1) {
            eof.nl = 0;
            return;
        }
        if (s.keep_empty_lines_at_eof) {
            eof.nl = @min(eof.t.nl_before, s.max_empty_lines_to_keep + 1);
        } else eof.nl = @min(eof.t.nl_before, 1);
        if (s.insert_newline_at_eof and eof.nl == 0) eof.nl = 1;
        eof.sp = 0;
    }

    /// Line `li` extended over the lines joined to it.
    fn lineGroupEnd(e: *const Engine, li: u32) Line {
        var l = e.lines.items[li];
        var j = li + 1;
        while (j < e.lines.items.len and e.lines.items[j].joined) : (j += 1) l.end = e.lines.items[j].end;
        return l;
    }

    // ── columns and alignment ───────────────────────────────────────────────

    fn tokenWidth(e: *const Engine, k: u32) u32 {
        const s = e.text(k);
        return textWidth(s);
    }

    /// Output column of every formatted token (verbatim ones get their
    /// original column).
    fn computeColumns(e: *Engine) void {
        var col: u32 = 0;
        for (e.toks, 0..) |*t, k| {
            if (t.verbatim) {
                t.col = t.t.col;
            } else if (t.nl > 0 or k == 0 or e.isFirstOfLine(@intCast(k))) {
                t.col = t.sp;
            } else {
                t.col = col + t.sp;
            }
            const s = t.t.text(e.src);
            if (std.mem.lastIndexOfScalar(u8, s, '\n')) |n| {
                col = lex.columnAfter(s[n + 1 ..], 0, e.style.tab_width);
            } else col = t.col + textWidth(s);
        }
    }

    fn isFirstOfLine(e: *const Engine, k: u32) bool {
        const l = e.lines.items[e.toks[k].line];
        return l.first == k and !l.joined;
    }

    /// Shift token `k` right by `n` (and the rest of its row).
    fn shift(e: *Engine, k: u32, n: u32) void {
        e.toks[k].sp += n;
        var j = k;
        while (j < e.toks.len) : (j += 1) {
            if (j > k and (e.toks[j].nl > 0 or e.isFirstOfLine(j) or e.toks[j].verbatim)) break;
            e.toks[j].col += n;
        }
    }

    /// AlignConsecutiveMacros: line up the bodies of consecutive `#define`s.
    fn alignMacros(e: *Engine) void {
        const a = e.style.align_consecutive_macros;
        var seq: std.ArrayList(u32) = .empty; // body tokens
        defer seq.deinit(e.arena);
        var max_left: u32 = 0;
        var max_right: u32 = 0;
        for (e.lines.items, 0..) |l, li| {
            if (l.joined) continue;
            const first_nl = e.toks[l.first].nl;
            if (li > 0 and first_nl > 1 and !a.across_empty_lines) e.alignSeq(&seq, &max_left, &max_right);
            if (l.kind == .comment and a.across_comments) continue;
            const m = e.macroBody(l);
            if (m == null) {
                e.alignSeq(&seq, &max_left, &max_right);
                continue;
            }
            const left = e.toks[m.?].col;
            var right: u32 = 0;
            var k = m.?;
            const end = e.lineGroupEnd(@intCast(li)).end;
            while (k < end) : (k += 1) {
                if (k > m.? and e.toks[k].nl > 0) break;
                right += e.toks[k].sp + e.tokenWidth(k);
            }
            const new_left = @max(left, max_left);
            const new_right = @max(right, max_right);
            if (e.style.column_limit != 0 and e.style.column_limit < new_left + new_right) {
                e.alignSeq(&seq, &max_left, &max_right);
                max_left = left;
                max_right = right;
            } else {
                max_left = new_left;
                max_right = new_right;
            }
            seq.append(e.arena, m.?) catch return;
        }
        e.alignSeq(&seq, &max_left, &max_right);
    }

    fn alignSeq(e: *Engine, seq: *std.ArrayList(u32), max_left: *u32, max_right: *u32) void {
        if (seq.items.len > 1) {
            var col: u32 = 0;
            for (seq.items) |m| col = @max(col, e.toks[m].col);
            for (seq.items) |m| if (e.toks[m].col < col) e.shift(m, col - e.toks[m].col);
        }
        seq.clearRetainingCapacity();
        max_left.* = 0;
        max_right.* = 0;
    }

    /// The first body token of a one-line `#define NAME body` line.
    fn macroBody(e: *const Engine, l: Line) ?u32 {
        if (l.kind != .pp or l.verbatim) return null;
        if (!e.isW(l.first + 1, "define")) return null;
        var k = l.first + 3;
        if (k >= l.end) return null;
        if (e.toks[k].role == .macro_lparen) {
            while (k < l.end and !e.isP(k, ")")) k += 1;
            k += 1;
        }
        if (k >= l.end or e.kind(k) == .eod or e.isComment(k)) return null;
        if (e.toks[k].sp == 0) return null;
        return k;
    }

    fn isTrailingComment(e: *const Engine, k: u32) bool {
        if (!e.isComment(k)) return false;
        var j = k + 1;
        while (j < e.toks.len and e.kind(j) == .eod) j += 1;
        if (j >= e.toks.len) return true;
        return e.toks[j].nl > 0 or e.kind(j) == .eof or e.isFirstOfLine(j) or (e.toks[j].verbatim and e.toks[j].t.nl_before > 0);
    }

    fn outNewlines(e: *const Engine, k: u32) u32 {
        const t = e.toks[k];
        if (t.verbatim) return t.t.nl_before;
        return t.nl;
    }

    /// AlignTrailingComments, ported from clang-format's WhitespaceManager.
    fn alignTrailingComments(e: *Engine) void {
        const s = e.style;
        const threshold = s.align_trailing_comments_over_empty_lines + 1;
        var min_col: u32 = 0;
        var max_col: u32 = std.math.maxInt(u32);
        var start: usize = 0;
        var break_before_next = false;
        var newlines: u32 = 0;
        var first_change = true;
        var prev_trailing = false;
        var k: u32 = 0;
        while (k < e.toks.len) : (k += 1) {
            if (e.kind(k) == .eod) continue;
            const nl = e.outNewlines(k);
            newlines += nl;
            const trailing = e.isTrailingComment(k);
            defer {
                prev_trailing = trailing;
                first_change = false;
            }
            if (!trailing) continue;
            if (s.align_trailing_comments == .leave) {
                if (nl == 0 and !e.toks[k].verbatim) {
                    const ws = e.toks[k].t.start - e.toks[k - 1].t.end;
                    e.toks[k].sp = ws;
                }
                newlines = 0;
                continue;
            }
            const len = e.firstLineWidth(k);
            const change_min = e.toks[k].col;
            var change_max: u32 = if (s.column_limit == 0) std.math.maxInt(u32) else if (s.column_limit >= len) s.column_limit - len else change_min;
            if (e.toks[k].verbatim) change_max = change_min;
            const pk = e.prevNonEod(k);
            const follows_rbrace_col0 = nl == 0 and pk != null and e.isP(pk.?, "}") and e.toks[pk.?].col == 0;
            var was_aligned = false;
            if (nl >= 1) {
                var j = k + 1;
                while (j < e.toks.len and (e.isComment(j) or e.kind(j) == .eod)) j += 1;
                if (j < e.toks.len) {
                    const cc = e.toks[k].t.col;
                    const nc = e.toks[j].t.col;
                    was_aligned = cc == nc or cc == nc + s.indent_width;
                }
            }
            if (follows_rbrace_col0) {
                e.alignCommentRange(start, k, min_col);
                min_col = change_min;
                max_col = change_min;
                start = k;
            } else if (break_before_next or newlines > threshold or change_min > max_col or change_max < min_col or
                (nl == 1 and !first_change and !prev_trailing) or was_aligned)
            {
                e.alignCommentRange(start, k, min_col);
                min_col = change_min;
                max_col = change_max;
                start = k;
            } else {
                min_col = @max(min_col, change_min);
                max_col = @min(max_col, change_max);
            }
            break_before_next = first_change or nl > 1 or (nl == 1 and start == k);
            newlines = 0;
        }
        e.alignCommentRange(start, e.toks.len, min_col);
    }

    fn prevNonEod(e: *const Engine, k: u32) ?u32 {
        var j = k;
        while (j > 0) {
            j -= 1;
            if (e.kind(j) != .eod) return j;
        }
        return null;
    }

    fn firstLineWidth(e: *const Engine, k: u32) u32 {
        const s = e.text(k);
        const line = if (std.mem.indexOfScalar(u8, s, '\n')) |n| s[0..n] else s;
        return textWidth(line);
    }

    fn alignCommentRange(e: *Engine, start: usize, end: usize, column: u32) void {
        var k = start;
        while (k < end) : (k += 1) {
            if (e.toks[k].verbatim or !e.isTrailingComment(@intCast(k))) continue;
            const col = e.toks[k].col;
            if (column > col) e.shift(@intCast(k), column - col);
        }
    }

    // ── printing ────────────────────────────────────────────────────────────

    fn appendIndent(e: *Engine, out: *std.ArrayList(u8), level: u32, spaces: u32, start_col: u32) Error!void {
        const s = e.style;
        var n = spaces;
        switch (s.use_tab) {
            .never => {},
            .always => if (s.tab_width > 0) {
                const first_tab = s.tab_width - start_col % s.tab_width;
                if (n >= first_tab and n != 1) {
                    try out.append(e.arena, '\t');
                    n -= first_tab;
                    try out.appendNTimes(e.arena, '\t', n / s.tab_width);
                    n %= s.tab_width;
                }
            },
            .for_indentation => if (start_col == 0) {
                n = try e.tabIndent(out, n, level * s.indent_width);
            },
            .for_continuation_and_indentation => if (start_col == 0) {
                n = try e.tabIndent(out, n, n);
            },
            .align_with_spaces => if (start_col == 0) {
                n = try e.tabIndent(out, n, @min(n, level * s.indent_width));
            },
        }
        try out.appendNTimes(e.arena, ' ', n);
    }

    fn tabIndent(e: *Engine, out: *std.ArrayList(u8), spaces: u32, indentation: u32) Error!u32 {
        const tw = e.style.tab_width;
        if (tw == 0) return spaces;
        const ind = @min(indentation, spaces);
        const tabs = ind / tw;
        try out.appendNTimes(e.arena, '\t', tabs);
        return spaces - tabs * tw;
    }

    fn print(e: *Engine) Error!Result {
        var out: std.ArrayList(u8) = .empty;
        try out.ensureTotalCapacity(e.arena, e.src.len + e.src.len / 8 + 16);
        var col: u32 = 0;
        for (e.toks, 0..) |t, k| {
            const s = e.text(@intCast(k));
            if (t.verbatim and t.t.kind != .eof) {
                const gap_start = if (k == 0) 0 else e.toks[k - 1].t.end;
                var gap = e.src[gap_start..t.t.start];
                if (k > 0 and !e.toks[k - 1].verbatim) {
                    // Drop trailing blanks of the formatted line before.
                    if (std.mem.indexOfScalar(u8, gap, '\n')) |n| {
                        while (out.items.len > 0 and (out.items[out.items.len - 1] == ' ' or out.items[out.items.len - 1] == '\t')) out.items.len -= 1;
                        gap = gap[n..];
                    }
                }
                try appendNoCr(e.arena, &out, gap);
                try appendNoCr(e.arena, &out, s);
                col = lex.columnAfter(gap, col, e.style.tab_width);
                col = lex.columnAfter(s, col, e.style.tab_width);
                continue;
            }
            if (t.t.kind == .eof) {
                if (t.verbatim or (k > 0 and e.toks[k - 1].verbatim and t.nl == 0)) {
                    const gap = e.src[if (k == 0) 0 else e.toks[k - 1].t.end..];
                    try appendNoCr(e.arena, &out, if (t.verbatim) gap else "");
                }
                try out.appendNTimes(e.arena, '\n', t.nl);
                break;
            }
            if (t.t.kind == .eod) continue;
            const first_of_line = k == 0 or t.nl > 0 or e.isFirstOfLine(@intCast(k));
            if (first_of_line) {
                if (k == 0) {
                    try out.appendNTimes(e.arena, '\n', t.nl);
                } else {
                    // Trailing blanks never survive a line break.
                    while (out.items.len > 0 and (out.items[out.items.len - 1] == ' ' or out.items[out.items.len - 1] == '\t')) out.items.len -= 1;
                    try out.appendNTimes(e.arena, '\n', @max(t.nl, 1));
                }
                try e.appendIndent(&out, t.level, t.sp, 0);
                col = t.sp;
            } else {
                try e.appendIndent(&out, t.level, t.sp, col);
                col += t.sp;
            }
            switch (t.t.kind) {
                .line_comment => try e.printLineComment(&out, s),
                .block_comment => try e.printBlockComment(&out, s, t.t.col, col),
                // Tokens can span lines (`\` continuations in #pragma text,
                // strings): line endings are restored below.
                else => try appendNoCr(e.arena, &out, s),
            }
            if (std.mem.lastIndexOfScalar(u8, out.items, '\n')) |n| {
                if (std.mem.indexOfScalar(u8, s, '\n') != null) {
                    col = lex.columnAfter(out.items[n + 1 ..], 0, e.style.tab_width);
                } else col += textWidth(s);
            } else col += textWidth(s);
        }
        const crlf = e.useCrlf();
        if (!crlf) return .{ .text = out.items, .overflow_lines = e.overflow };
        var crlf_out: std.ArrayList(u8) = .empty;
        try crlf_out.ensureTotalCapacity(e.arena, out.items.len + out.items.len / 16);
        for (out.items) |b| {
            if (b == '\n') try crlf_out.append(e.arena, '\r');
            try crlf_out.append(e.arena, b);
        }
        return .{ .text = crlf_out.items, .overflow_lines = e.overflow };
    }

    fn useCrlf(e: *const Engine) bool {
        switch (e.style.line_ending) {
            .lf => return false,
            .crlf => return true,
            .derive_lf, .derive_crlf => {
                var crlf: usize = 0;
                var lf: usize = 0;
                for (e.src, 0..) |b, k| {
                    if (b != '\n') continue;
                    if (k > 0 and e.src[k - 1] == '\r') crlf += 1 else lf += 1;
                }
                if (crlf == lf) return e.style.line_ending == .derive_crlf and crlf > 0;
                return crlf > lf;
            },
        }
    }

    fn printLineComment(e: *Engine, out: *std.ArrayList(u8), s0: []const u8) Error!void {
        const s = std.mem.trimEnd(u8, s0, " \t\r");
        const min = e.style.spaces_in_line_comment_prefix_min;
        const prefixes = [_][]const u8{ "///<", "//!<", "///", "//!", "//:", "//" };
        var prefix: []const u8 = "//";
        if (!std.mem.startsWith(u8, s, "////")) {
            for (prefixes) |p| if (std.mem.startsWith(u8, s, p)) {
                prefix = p;
                break;
            };
        }
        const rest = s[prefix.len..];
        if (min > 0 and rest.len > 0 and (std.ascii.isAlphanumeric(rest[0]) or rest[0] == '#')) {
            try out.appendSlice(e.arena, prefix);
            try out.appendNTimes(e.arena, ' ', min);
            try out.appendSlice(e.arena, rest);
            return;
        }
        try out.appendSlice(e.arena, s);
    }

    fn printBlockComment(e: *Engine, out: *std.ArrayList(u8), s: []const u8, orig_col: u32, new_col: u32) Error!void {
        if (std.mem.indexOfScalar(u8, s, '\n') == null) return out.appendSlice(e.arena, s);
        const tw = e.style.tab_width;
        var it = std.mem.splitScalar(u8, s, '\n');
        const first = it.next().?;
        try out.appendSlice(e.arena, std.mem.trimEnd(u8, first, " \t\r"));
        // Do all continuation lines start with `*` (decoration)?
        var decorated = true;
        var it2 = it;
        while (it2.next()) |line| {
            const body = std.mem.trimStart(u8, std.mem.trimEnd(u8, line, " \t\r"), " \t");
            if (body.len == 0) continue;
            if (body[0] != '*') decorated = false;
        }
        const delta: i64 = @as(i64, new_col) - @as(i64, orig_col);
        while (it.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, " \t\r");
            try out.append(e.arena, '\n');
            const body = std.mem.trimStart(u8, line, " \t");
            if (body.len == 0) continue;
            const ws = line[0 .. line.len - body.len];
            const old_indent = lex.columnAfter(ws, 0, tw);
            const indent: u32 = if (decorated and body[0] == '*' and delta != 0)
                new_col + 1
            else
                @intCast(@max(0, @as(i64, old_indent) + delta));
            if (delta == 0) {
                try out.appendSlice(e.arena, ws);
            } else try e.appendIndent(out, e.toks[0].level, indent, 0);
            try out.appendSlice(e.arena, body);
        }
    }
};

pub fn isKeyword(w: []const u8) bool {
    const kws = [_][]const u8{
        "auto",       "break",         "case",       "char",       "const",          "continue",      "default",      "do",        "double",
        "else",       "enum",          "extern",     "float",      "for",            "goto",          "if",           "inline",    "int",
        "long",       "register",      "restrict",   "return",     "short",          "signed",        "sizeof",       "static",    "struct",
        "switch",     "typedef",       "union",      "unsigned",   "void",           "volatile",      "while",        "_Bool",     "_Complex",
        "_Atomic",    "_Alignas",      "_Alignof",   "_Noreturn",  "_Static_assert", "_Thread_local", "_Generic",     "bool",      "typeof",
        "__typeof__", "__attribute__", "__inline",   "__inline__", "__restrict",     "__restrict__",  "__volatile__", "__const",   "__extension__",
        "asm",        "__asm__",       "__asm",      "alignof",    "alignas",        "static_assert", "thread_local", "constexpr", "nullptr",
        "true",       "false",         "__declspec", "__cdecl",    "__stdcall",      "__int64",       "__signed__",
    };
    for (kws) |k| if (std.mem.eql(u8, w, k)) return true;
    return false;
}

fn isAllUpper(w: []const u8) bool {
    for (w) |c| if (std.ascii.isLower(c)) return false;
    return true;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn appendNoCr(arena: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) Error!void {
    for (s, 0..) |b, k| {
        if (b == 13 and k + 1 < s.len and s[k + 1] == 10) continue;
        try out.append(arena, b);
    }
}

fn isAssignOp(p: []const u8) bool {
    const ops = [_][]const u8{ "=", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>=" };
    for (ops) |o| if (std.mem.eql(u8, p, o)) return true;
    return false;
}

fn isBinaryOp(p: []const u8) bool {
    const ops = [_][]const u8{ "==", "!=", "<", ">", "<=", ">=", "&&", "||", "<<", ">>", "/", "%", "^", "|" };
    for (ops) |o| if (std.mem.eql(u8, p, o)) return true;
    return false;
}

/// Keywords followed by `(` like a function call (`sizeof(x)`).
fn isCallLikeKeyword(w: []const u8) bool {
    const kws = [_][]const u8{
        "sizeof",        "_Alignof",     "alignof",  "__alignof__", "typeof", "__typeof__", "__typeof", "_Generic", "_Static_assert",     "static_assert",
        "__attribute__", "__declspec",   "asm",      "__asm__",     "__asm",  "defined",    "_Alignas", "alignas",  "__builtin_offsetof", "__extension__",
        "_Atomic",       "__volatile__", "volatile",
    };
    for (kws) |k| if (std.mem.eql(u8, w, k)) return true;
    return false;
}

/// Words that name or qualify a type.
fn isTypeWord(w: []const u8) bool {
    const kws = [_][]const u8{
        "void",    "char",    "short",     "int",        "long",      "float",     "double",        "signed",       "unsigned",
        "_Bool",   "bool",    "_Complex",  "const",      "volatile",  "restrict",  "__restrict",    "__restrict__", "struct",
        "union",   "enum",    "_Atomic",   "static",     "extern",    "register",  "inline",        "__inline",     "__inline__",
        "typedef", "auto",    "__const",   "__signed__", "__int64",   "_Noreturn", "_Thread_local", "thread_local", "__volatile__",
        "size_t",  "ssize_t", "ptrdiff_t", "intptr_t",   "uintptr_t", "wchar_t",   "FILE",          "va_list",      "int8_t",
        "int16_t", "int32_t", "int64_t",   "uint8_t",    "uint16_t",  "uint32_t",  "uint64_t",
    };
    for (kws) |k| if (std.mem.eql(u8, w, k)) return true;
    return false;
}

/// Columns taken by `s` (one per code point; no tabs or newlines expected).
fn textWidth(s: []const u8) u32 {
    var n: u32 = 0;
    for (s) |b| {
        if (b & 0xC0 != 0x80) n += 1;
    }
    return n;
}
