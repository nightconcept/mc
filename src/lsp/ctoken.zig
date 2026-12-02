//! A small C tokenizer for the `mc lsp` indexer (see csyntax.zig). It is
//! not a preprocessor: it only splits text into the token classes the
//! declaration recognizer needs, and it never fails. It understands
//! `//` and `/* */` comments, string and character literals (with escapes
//! and `L`/`u`/`U`/`u8` prefixes), preprocessor lines (a `#` that starts a
//! line, through the end of the line including `\`-newline continuations),
//! and line continuations between tokens.
//!
//! Offsets are byte offsets into the source. `LineMap` converts them to LSP
//! positions, whose `character` counts UTF-16 code units.

const std = @import("std");

pub const Kind = enum {
    identifier,
    number,
    string,
    char,
    /// One punctuator. Only `...` and `->` are multi-character; everything
    /// else (including `==`, `<<=`) is split into single characters, which
    /// is all the recognizer needs.
    punct,
    /// A whole preprocessor line, from `#` to the end of the logical line.
    directive,
    comment,
};

pub const Token = struct {
    kind: Kind,
    start: u32,
    end: u32,

    pub fn text(self: Token, src: []const u8) []const u8 {
        return src[self.start..self.end];
    }

    pub fn is(self: Token, src: []const u8, kind: Kind, s: []const u8) bool {
        return self.kind == kind and std.mem.eql(u8, self.text(src), s);
    }

    pub fn isPunct(self: Token, src: []const u8, c: u8) bool {
        return self.kind == .punct and self.end - self.start == 1 and src[self.start] == c;
    }
};

pub const Result = struct {
    /// Everything except comments, in source order.
    tokens: []Token,
    /// Comments, in source order.
    comments: []Token,
};

pub fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$' or c >= 0x80;
}

pub fn isIdentChar(c: u8) bool {
    return isIdentStart(c) or std.ascii.isDigit(c);
}

/// Tokenize `src`. Sources larger than 4 GiB are not supported (offsets are
/// u32); callers cap file sizes well below that.
pub fn tokenize(allocator: std.mem.Allocator, src: []const u8) !Result {
    var tokens: std.ArrayList(Token) = .empty;
    errdefer tokens.deinit(allocator);
    var comments: std.ArrayList(Token) = .empty;
    errdefer comments.deinit(allocator);

    var i: usize = 0;
    // True until the first token on a physical line: a `#` there starts a
    // directive. Comments and whitespace don't clear it.
    var line_start = true;
    while (i < src.len) {
        const c = src[i];
        if (c == '\n') {
            line_start = true;
            i += 1;
            continue;
        }
        if (c == ' ' or c == '\t' or c == '\r' or c == '\x0b' or c == '\x0c') {
            i += 1;
            continue;
        }
        if (c == '\\') {
            if (continuationEnd(src, i)) |next| {
                i = next;
                continue;
            }
        }
        const start = i;
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i = lineCommentEnd(src, i);
            try comments.append(allocator, .{ .kind = .comment, .start = @intCast(start), .end = @intCast(i) });
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i = blockCommentEnd(src, i);
            try comments.append(allocator, .{ .kind = .comment, .start = @intCast(start), .end = @intCast(i) });
            continue;
        }
        if (c == '#' and line_start) {
            i = directiveEnd(src, i);
            try tokens.append(allocator, .{ .kind = .directive, .start = @intCast(start), .end = @intCast(i) });
            continue;
        }
        line_start = false;
        var kind: Kind = .punct;
        if (isIdentStart(c)) {
            while (i < src.len and isIdentChar(src[i])) i += 1;
            const word = src[start..i];
            const prefix = std.mem.eql(u8, word, "L") or std.mem.eql(u8, word, "u") or
                std.mem.eql(u8, word, "U") or std.mem.eql(u8, word, "u8");
            if (prefix and i < src.len and (src[i] == '"' or src[i] == '\'')) {
                kind = if (src[i] == '"') .string else .char;
                i = quotedEnd(src, i);
            } else {
                kind = .identifier;
            }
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
        } else if (std.mem.startsWith(u8, src[i..], "...")) {
            i += 3;
        } else if (std.mem.startsWith(u8, src[i..], "->")) {
            i += 2;
        } else {
            i += 1;
        }
        try tokens.append(allocator, .{ .kind = kind, .start = @intCast(start), .end = @intCast(i) });
    }
    return .{
        .tokens = try tokens.toOwnedSlice(allocator),
        .comments = try comments.toOwnedSlice(allocator),
    };
}

/// If `src[i]` is a backslash followed by a newline (optionally `\r\n`),
/// return the offset just past the newline.
fn continuationEnd(src: []const u8, i: usize) ?usize {
    var j = i + 1;
    if (j < src.len and src[j] == '\r') j += 1;
    if (j < src.len and src[j] == '\n') return j + 1;
    return null;
}

/// End of a `//` comment: the newline (excluded), unless it is continued.
fn lineCommentEnd(src: []const u8, i: usize) usize {
    var j = i + 2;
    while (j < src.len) : (j += 1) {
        if (src[j] == '\n') {
            if (j > 0 and src[j - 1] == '\\') continue;
            if (j > 1 and src[j - 1] == '\r' and src[j - 2] == '\\') continue;
            break;
        }
    }
    var end = j;
    if (end > i and src[end - 1] == '\r') end -= 1;
    return end;
}

fn blockCommentEnd(src: []const u8, i: usize) usize {
    const close = std.mem.indexOfPos(u8, src, i + 2, "*/") orelse return src.len;
    return close + 2;
}

/// End of a string or character literal starting at the quote `src[i]`. An
/// unterminated literal ends at the end of its line.
fn quotedEnd(src: []const u8, i: usize) usize {
    const quote = src[i];
    var j = i + 1;
    while (j < src.len) {
        const c = src[j];
        if (c == '\\') {
            j += 2;
            continue;
        }
        if (c == quote) return j + 1;
        if (c == '\n') return j;
        j += 1;
    }
    return src.len;
}

/// End of a preprocessor line starting at `#`: the first newline that is not
/// escaped and not inside a block comment. Excludes the newline (and `\r`).
fn directiveEnd(src: []const u8, i: usize) usize {
    var j = i + 1;
    while (j < src.len) {
        const c = src[j];
        if (c == '\n') break;
        if (c == '\\') {
            if (continuationEnd(src, j)) |next| {
                j = next;
                continue;
            }
            j += 1;
        } else if (c == '/' and j + 1 < src.len and src[j + 1] == '*') {
            j = blockCommentEnd(src, j);
        } else if (c == '/' and j + 1 < src.len and src[j + 1] == '/') {
            return lineCommentEnd(src, j);
        } else if (c == '"' or c == '\'') {
            j = quotedEnd(src, j);
        } else {
            j += 1;
        }
    }
    var end = j;
    if (end > i and src[end - 1] == '\r') end -= 1;
    return end;
}

pub const Position = struct { line: u32, character: u32 };

/// Byte offset <-> LSP position conversion. LSP counts `character` in UTF-16
/// code units: ASCII bytes and 2-3 byte UTF-8 sequences are one unit, 4-byte
/// sequences (astral planes) are two. Lines are split at `\n`; a `\r` before
/// it belongs to the line.
pub const LineMap = struct {
    starts: []u32,

    pub fn init(allocator: std.mem.Allocator, src: []const u8) !LineMap {
        var starts: std.ArrayList(u32) = .empty;
        errdefer starts.deinit(allocator);
        try starts.append(allocator, 0);
        for (src, 0..) |c, i| {
            if (c == '\n') try starts.append(allocator, @intCast(i + 1));
        }
        return .{ .starts = try starts.toOwnedSlice(allocator) };
    }

    pub fn deinit(self: LineMap, allocator: std.mem.Allocator) void {
        allocator.free(self.starts);
    }

    pub fn lineOf(self: LineMap, off: u32) u32 {
        // Last line start <= offset.
        var lo: usize = 0;
        var hi: usize = self.starts.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (self.starts[mid] <= off) lo = mid else hi = mid;
        }
        return @intCast(lo);
    }

    pub fn position(self: LineMap, src: []const u8, off: u32) Position {
        const line = self.lineOf(off);
        const start = self.starts[line];
        var units: u32 = 0;
        for (src[start..@min(off, src.len)]) |b| {
            if (b < 0x80) {
                units += 1;
            } else if (b >= 0xF0) {
                units += 2;
            } else if (b >= 0xC0) {
                units += 1;
            } // continuation bytes add nothing
        }
        return .{ .line = line, .character = units };
    }

    /// The byte offset of an LSP position, clamped to the end of its line
    /// (and to the end of the text for lines past the last one).
    pub fn offset(self: LineMap, src: []const u8, pos: Position) u32 {
        if (pos.line >= self.starts.len) return @intCast(src.len);
        const start = self.starts[pos.line];
        const end: u32 = if (pos.line + 1 < self.starts.len) self.starts[pos.line + 1] - 1 else @intCast(src.len);
        var i = start;
        var units: u32 = 0;
        while (i < end and units < pos.character) {
            const b = src[i];
            const len: u32 = if (b < 0x80) 1 else if (b >= 0xF0) 4 else if (b >= 0xE0) 3 else if (b >= 0xC0) 2 else 1;
            units += if (len == 4) 2 else 1;
            i = @min(i + len, end);
        }
        return i;
    }
};

// ── tests ───────────────────────────────────────────────────────────────────

fn expectTokens(src: []const u8, expected: []const struct { Kind, []const u8 }) !void {
    const a = std.testing.allocator;
    const r = try tokenize(a, src);
    defer a.free(r.tokens);
    defer a.free(r.comments);
    errdefer for (r.tokens) |t| std.debug.print("{s} '{s}'\n", .{ @tagName(t.kind), t.text(src) });
    try std.testing.expectEqual(expected.len, r.tokens.len);
    for (expected, r.tokens) |e, t| {
        try std.testing.expectEqual(e[0], t.kind);
        try std.testing.expectEqualStrings(e[1], t.text(src));
    }
}

test "comments, strings and chars hide their contents" {
    try expectTokens(
        \\int a = 1; // { not a brace
        \\/* } nor this { */ char *s = "http://x /* y */";
        \\char c = '"'; char d = '\'';
    , &.{
        .{ .identifier, "int" },  .{ .identifier, "a" },    .{ .punct, "=" },      .{ .number, "1" }, .{ .punct, ";" },
        .{ .identifier, "char" }, .{ .punct, "*" },         .{ .identifier, "s" }, .{ .punct, "=" },  .{ .string, "\"http://x /* y */\"" },
        .{ .punct, ";" },         .{ .identifier, "char" }, .{ .identifier, "c" }, .{ .punct, "=" },  .{ .char, "'\"'" },
        .{ .punct, ";" },         .{ .identifier, "char" }, .{ .identifier, "d" }, .{ .punct, "=" },  .{ .char, "'\\''" },
        .{ .punct, ";" },
    });
}

test "directives span continuations and only start a line" {
    try expectTokens("#define M(a, b) \\\n  ((a) + \\\r\n   (b))\nint x = a # b;\n  # include <x.h> // c\nM(1,2)", &.{
        .{ .directive, "#define M(a, b) \\\n  ((a) + \\\r\n   (b))" },
        .{ .identifier, "int" },
        .{ .identifier, "x" },
        .{ .punct, "=" },
        .{ .identifier, "a" },
        .{ .punct, "#" },
        .{ .identifier, "b" },
        .{ .punct, ";" },
        .{ .directive, "# include <x.h> // c" },
        .{ .identifier, "M" },
        .{ .punct, "(" },
        .{ .number, "1" },
        .{ .punct, "," },
        .{ .number, "2" },
        .{ .punct, ")" },
    });
}

test "directive with a multi-line block comment and a quoted //" {
    try expectTokens("#define S \"//\" /* a\nb */ x\ny", &.{
        .{ .directive, "#define S \"//\" /* a\nb */ x" },
        .{ .identifier, "y" },
    });
}

test "prefixed literals, numbers, multi-char punctuators" {
    try expectTokens("L\"w\" u8\"s\" U'c' 1.5e-3f 0x1p+4 p->f(...)", &.{
        .{ .string, "L\"w\"" }, .{ .string, "u8\"s\"" }, .{ .char, "U'c'" }, .{ .number, "1.5e-3f" },
        .{ .number, "0x1p+4" }, .{ .identifier, "p" },   .{ .punct, "->" },  .{ .identifier, "f" },
        .{ .punct, "(" },       .{ .punct, "..." },      .{ .punct, ")" },
    });
}

test "comments are collected separately" {
    const a = std.testing.allocator;
    const src = "/** doc */\nint f(void); // trailing\n";
    const r = try tokenize(a, src);
    defer a.free(r.tokens);
    defer a.free(r.comments);
    try std.testing.expectEqual(@as(usize, 2), r.comments.len);
    try std.testing.expectEqualStrings("/** doc */", r.comments[0].text(src));
    try std.testing.expectEqualStrings("// trailing", r.comments[1].text(src));
}

test "LineMap counts UTF-16 code units" {
    const a = std.testing.allocator;
    // "é" is 2 bytes / 1 unit, "😀" is 4 bytes / 2 units.
    const src = "ab\nxé😀y\r\nz";
    const map = try LineMap.init(a, src);
    defer map.deinit(a);
    const y: u32 = @intCast(std.mem.indexOfScalar(u8, src, 'y').?);
    try std.testing.expectEqual(Position{ .line = 1, .character = 4 }, map.position(src, y));
    try std.testing.expectEqual(y, map.offset(src, .{ .line = 1, .character = 4 }));
    try std.testing.expectEqual(@as(u32, 1), map.offset(src, .{ .line = 0, .character = 1 }));
    // Past the end of a line clamps to the newline.
    try std.testing.expectEqual(@as(u32, 2), map.offset(src, .{ .line = 0, .character = 99 }));
    try std.testing.expectEqual(@as(u32, @intCast(src.len)), map.offset(src, .{ .line = 9, .character = 0 }));
    try std.testing.expectEqual(Position{ .line = 2, .character = 1 }, map.position(src, @intCast(src.len)));
}
