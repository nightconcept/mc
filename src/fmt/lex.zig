//! The formatter's C lexer. Unlike the language server's tokenizer it keeps
//! everything a formatter needs: full punctuators, comments as tokens, the
//! whitespace before each token (newlines, original column), and the inside
//! of preprocessor directives as ordinary tokens between a `hash` and an
//! `eod` token. It never fails; anything odd becomes a one-byte `punct`.

const std = @import("std");

pub const Kind = enum {
    ident,
    number,
    string,
    char,
    punct,
    line_comment,
    block_comment,
    /// The `#` that starts a directive.
    hash,
    /// Zero-width end of a directive (at its newline).
    eod,
    /// `<stdio.h>` after `#include`.
    header,
    /// The raw rest of a `#error`/`#warning`/`#pragma` line.
    pp_text,
    eof,
};

pub const Token = struct {
    kind: Kind,
    start: u32,
    end: u32,
    /// Newlines in the whitespace before this token (escaped ones excluded).
    nl_before: u32 = 0,
    /// Any whitespace (or escaped newline) right before this token.
    ws_before: bool = false,
    /// A backslash-newline in the whitespace before this token.
    esc_nl_before: bool = false,
    /// How many backslash-newlines.
    esc_nls: u16 = 0,
    /// Column of the token start (tabs expanded) in the original.
    col: u32 = 0,
    /// Inside a preprocessor directive (`hash` and `eod` included).
    in_pp: bool = false,

    pub fn text(self: Token, src: []const u8) []const u8 {
        return src[self.start..self.end];
    }

    pub fn isComment(self: Token) bool {
        return self.kind == .line_comment or self.kind == .block_comment;
    }
};

const puncts3 = [_][]const u8{ "<<=", ">>=", "..." };
const puncts2 = [_][]const u8{ "->", "++", "--", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||", "+=", "-=", "*=", "/=", "%=", "&=", "^=", "|=", "##" };

pub fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$' or c >= 0x80;
}

pub fn isIdentChar(c: u8) bool {
    return isIdentStart(c) or std.ascii.isDigit(c);
}

/// Width of `s` in columns, starting at column `col` (tabs to `tab_width`
/// stops; UTF-8 continuation bytes take no column).
pub fn columnAfter(s: []const u8, col: u32, tab_width: u32) u32 {
    var c = col;
    for (s) |b| {
        if (b == '\t') {
            c = if (tab_width == 0) c else c + tab_width - c % tab_width;
        } else if (b == '\n') {
            c = 0;
        } else if (b & 0xC0 != 0x80) {
            c += 1;
        }
    }
    return c;
}

pub fn tokenize(arena: std.mem.Allocator, src: []const u8, tab_width: u32) ![]Token {
    var toks: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    var line_start: usize = 0;
    var nl: u32 = 0;
    var ws = false;
    var esc = false;
    var esc_n: u16 = 0;
    // At the first token of a physical line (a `#` there starts a directive).
    var at_line_start = true;
    var in_pp = false;
    // The directive's keyword was just read (for `<header>` and raw text).
    var pp_word: ?[]const u8 = null;
    var pp_tokens: u32 = 0;

    while (true) {
        // Whitespace.
        while (i < src.len) {
            const c = src[i];
            if (c == '\n') {
                if (in_pp) break;
                nl += 1;
                ws = true;
                i += 1;
                line_start = i;
                at_line_start = true;
            } else if (c == ' ' or c == '\t' or c == '\r' or c == 0x0b or c == 0x0c) {
                ws = true;
                i += 1;
            } else if (c == '\\' and continuation(src, i) != null) {
                i = continuation(src, i).?;
                line_start = i;
                ws = true;
                esc = true;
                esc_n +|= 1;
            } else break;
        }
        const col = columnAfter(src[line_start..i], 0, tab_width);
        if (in_pp and (i >= src.len or src[i] == '\n')) {
            try toks.append(arena, .{ .kind = .eod, .start = @intCast(i), .end = @intCast(i), .ws_before = ws, .esc_nl_before = esc, .esc_nls = esc_n, .col = col, .in_pp = true });
            in_pp = false;
            pp_word = null;
            ws = false;
            esc = false;
            esc_n = 0;
            continue;
        }
        if (i >= src.len) {
            try toks.append(arena, .{ .kind = .eof, .start = @intCast(i), .end = @intCast(i), .nl_before = nl, .ws_before = ws, .col = col });
            break;
        }
        const start = i;
        const c = src[i];
        var kind: Kind = .punct;
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            kind = .line_comment;
            i = lineCommentEnd(src, i);
        } else if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            kind = .block_comment;
            i = if (std.mem.indexOfPos(u8, src, i + 2, "*/")) |e| e + 2 else src.len;
        } else if (c == '#' and at_line_start and !in_pp) {
            kind = .hash;
            in_pp = true;
            pp_tokens = 0;
            i += 1;
        } else if (in_pp and c == '<' and ((pp_tokens == 1 and pp_word != null and isIncludeWord(pp_word.?)) or hasIncludeParen(src, toks.items))) {
            kind = .header;
            i = std.mem.indexOfScalarPos(u8, src, i, '>') orelse i;
            const eol = std.mem.indexOfScalarPos(u8, src, start, '\n') orelse src.len;
            if (i >= eol or i == start) i = start + 1 else i += 1;
            if (i == start + 1) kind = .punct;
        } else if (in_pp and pp_tokens == 1 and pp_word != null and isRawWord(pp_word.?)) {
            kind = .pp_text;
            i = rawEnd(src, i);
        } else if (isIdentStart(c)) {
            while (i < src.len and isIdentChar(src[i])) i += 1;
            const word = src[start..i];
            const prefix = std.mem.eql(u8, word, "L") or std.mem.eql(u8, word, "u") or
                std.mem.eql(u8, word, "U") or std.mem.eql(u8, word, "u8");
            if (prefix and i < src.len and (src[i] == '"' or src[i] == '\'')) {
                kind = if (src[i] == '"') .string else .char;
                i = quotedEnd(src, i);
            } else kind = .ident;
        } else if (std.ascii.isDigit(c) or (c == '.' and i + 1 < src.len and std.ascii.isDigit(src[i + 1]))) {
            kind = .number;
            i += 1;
            while (i < src.len) {
                const d = src[i];
                if ((d == '+' or d == '-') and std.mem.indexOfScalar(u8, "eEpP", src[i - 1]) != null) {
                    i += 1;
                } else if (std.ascii.isAlphanumeric(d) or d == '.' or d == '_' or d == '\'') {
                    i += 1;
                } else break;
            }
        } else if (c == '"' or c == '\'') {
            kind = if (c == '"') .string else .char;
            i = quotedEnd(src, i);
        } else {
            i += for (puncts3) |p| {
                if (std.mem.startsWith(u8, src[i..], p)) break 3;
            } else for (puncts2) |p| {
                if (std.mem.startsWith(u8, src[i..], p)) break 2;
            } else 1;
        }
        if (in_pp and kind != .hash) {
            if (pp_tokens == 0 and kind == .ident) pp_word = src[start..i];
            pp_tokens += 1;
        }
        try toks.append(arena, .{
            .kind = kind,
            .start = @intCast(start),
            .end = @intCast(i),
            .nl_before = nl,
            .ws_before = ws,
            .esc_nl_before = esc,
            .esc_nls = esc_n,
            .col = col,
            .in_pp = in_pp,
        });
        nl = 0;
        ws = false;
        esc = false;
        esc_n = 0;
        if (kind != .line_comment and kind != .block_comment) at_line_start = false;
        // A block comment can end on a later line.
        if (kind == .block_comment) {
            if (std.mem.lastIndexOfScalar(u8, src[start..i], '\n')) |k| line_start = start + k + 1;
        }
    }
    return toks.items;
}

/// `__has_include(` just before: a `<header>` follows.
fn hasIncludeParen(src: []const u8, toks: []const Token) bool {
    if (toks.len < 2) return false;
    const p = toks[toks.len - 1];
    const w = toks[toks.len - 2];
    if (p.kind != .punct or !std.mem.eql(u8, p.text(src), "(") or w.kind != .ident) return false;
    const t = w.text(src);
    return std.mem.eql(u8, t, "__has_include") or std.mem.eql(u8, t, "__has_include_next");
}

fn isIncludeWord(w: []const u8) bool {
    return std.mem.eql(u8, w, "include") or std.mem.eql(u8, w, "include_next") or std.mem.eql(u8, w, "import");
}

fn isRawWord(w: []const u8) bool {
    return std.mem.eql(u8, w, "error") or std.mem.eql(u8, w, "warning") or
        std.mem.eql(u8, w, "ident") or std.mem.eql(u8, w, "sccs") or std.mem.eql(u8, w, "line");
}

/// If `src[i]` is a backslash before a newline (optionally `\r\n`), the
/// offset after the newline.
fn continuation(src: []const u8, i: usize) ?usize {
    var j = i + 1;
    while (j < src.len and (src[j] == ' ' or src[j] == '\t')) j += 1;
    if (j < src.len and src[j] == '\r') j += 1;
    if (j < src.len and src[j] == '\n') return j + 1;
    return null;
}

fn lineCommentEnd(src: []const u8, i: usize) usize {
    var j = i + 2;
    while (j < src.len) : (j += 1) {
        if (src[j] == '\n') {
            var k = j;
            if (k > 0 and src[k - 1] == '\r') k -= 1;
            if (k > 0 and src[k - 1] == '\\') continue;
            break;
        }
    }
    var end = j;
    while (end > i + 2 and (src[end - 1] == '\r')) end -= 1;
    return end;
}

/// End of the raw text of a `#error`-like line: the newline that is not
/// escaped, without trailing whitespace; a trailing comment is not part of
/// it.
fn rawEnd(src: []const u8, i: usize) usize {
    var j = i;
    while (j < src.len and src[j] != '\n') {
        if (src[j] == '\\' and continuation(src, j) != null) {
            j = continuation(src, j).?;
            continue;
        }
        if (src[j] == '/' and j + 1 < src.len and (src[j + 1] == '/' or src[j + 1] == '*')) break;
        if (src[j] == '"' or src[j] == '\'') {
            j = quotedEnd(src, j);
            continue;
        }
        j += 1;
    }
    while (j > i and (src[j - 1] == ' ' or src[j - 1] == '\t' or src[j - 1] == '\r')) j -= 1;
    return j;
}

fn quotedEnd(src: []const u8, i: usize) usize {
    const q = src[i];
    var j = i + 1;
    while (j < src.len) {
        const c = src[j];
        if (c == '\\') {
            // A backslash-newline continues the literal on the next line.
            j = continuation(src, j) orelse j + 2;
            continue;
        }
        if (c == q) return j + 1;
        if (c == '\n') return j;
        j += 1;
    }
    return src.len;
}

// ── tests ───────────────────────────────────────────────────────────────────

test "punctuators, comments and whitespace info" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const src = "a <<= b->c; // x\n\n\tx/*y*/...";
    const toks = try tokenize(arena_state.allocator(), src, 8);
    const want = [_][]const u8{ "a", "<<=", "b", "->", "c", ";", "// x", "x", "/*y*/", "...", "" };
    try std.testing.expectEqual(want.len, toks.len);
    for (want, toks) |w, t| try std.testing.expectEqualStrings(w, t.text(src));
    try std.testing.expectEqual(@as(u32, 2), toks[7].nl_before);
    try std.testing.expectEqual(@as(u32, 8), toks[7].col);
    try std.testing.expect(!toks[8].ws_before);
}

test "directives: hash, header, raw text, eod, continuations" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const src = "#include <a/b.h> // c\n# error  bad  thing\n#define X(a) \\\n  (a)\nint";
    const toks = try tokenize(arena_state.allocator(), src, 8);
    const want = [_]struct { Kind, []const u8 }{
        .{ .hash, "#" },       .{ .ident, "include" }, .{ .header, "<a/b.h>" },     .{ .line_comment, "// c" }, .{ .eod, "" },
        .{ .hash, "#" },       .{ .ident, "error" },   .{ .pp_text, "bad  thing" }, .{ .eod, "" },              .{ .hash, "#" },
        .{ .ident, "define" }, .{ .ident, "X" },       .{ .punct, "(" },            .{ .ident, "a" },           .{ .punct, ")" },
        .{ .punct, "(" },      .{ .ident, "a" },       .{ .punct, ")" },            .{ .eod, "" },              .{ .ident, "int" },
        .{ .eof, "" },
    };
    try std.testing.expectEqual(want.len, toks.len);
    for (want, toks) |w, t| {
        try std.testing.expectEqual(w[0], t.kind);
        try std.testing.expectEqualStrings(w[1], t.text(src));
    }
    try std.testing.expect(toks[15].esc_nl_before);
    try std.testing.expect(!toks[12].ws_before);
    try std.testing.expectEqual(@as(u32, 1), toks[19].nl_before);
}
