//! Declaration recognizer for the `mc lsp` indexer. TinyCC keeps no
//! source-level AST, so navigation (documentSymbol, workspace/symbol,
//! definition, hover) runs on this instead: a tolerant scan over the tokens
//! from ctoken.zig that finds top-level declarations and macros.
//!
//! It is not a C parser. It recognizes:
//! - functions (prototypes and definitions) with their signature text,
//! - global variables (`extern` ones are declarations, others definitions),
//! - struct/union/enum tags with bodies, their members (recursively) and
//!   enum constants,
//! - typedefs, including function-pointer typedefs; an anonymous aggregate
//!   in a typedef (`typedef struct { ... } Point;`) is named after the typedef,
//! - `#define` macros (object- and function-like) and `#include` lines.
//!
//! Preprocessor conditionals are not evaluated: declarations in every
//! `#if`/`#else` branch are indexed, so both variants of a conditionally
//! declared function show up. The exception is brace matching: inside a
//! `{...}` group only the first branch is counted, so a function whose
//! header differs per branch (`#if A int f(a) { #else int f(b) { #endif`)
//! still balances, and only its first variant is indexed.
//! Unknown syntax is skipped to the next `;` or balanced `{...}` at the
//! current depth. `extern "C" {` wrappers are transparent, and stray `}`
//! (from `#if` branches that each open a brace) are ignored.

const std = @import("std");
const ctoken = @import("ctoken.zig");
const Token = ctoken.Token;

pub const Kind = enum { function, variable, field, @"struct", @"union", @"enum", enum_member, typedef, macro };

pub const Symbol = struct {
    name: []const u8,
    kind: Kind,
    /// A definition (function body, non-extern variable, aggregate with a
    /// body, typedef, macro, enum constant) rather than a declaration.
    definition: bool,
    /// Lives in the tag namespace (`struct name`), not the ordinary one.
    tag: bool = false,
    /// Byte range of the name (LSP selectionRange).
    name_start: u32,
    name_end: u32,
    /// Byte range of the whole declaration (LSP range).
    start: u32,
    end: u32,
    /// One-line declaration text: whitespace collapsed, comments dropped,
    /// function bodies and initializers left out.
    signature: []const u8,
    /// The declaration as written (aggregates with their bodies, macros
    /// with their continuations), shown on hover instead of `signature`.
    source_text: ?[]const u8 = null,
    /// Index of the enclosing aggregate (members, enum constants).
    parent: ?u32 = null,
    /// Function definitions: token indices of the parameter list's `(`/`)`
    /// and of the body's `{`/`}` (for the local-scope lookup).
    params: ?[2]u32 = null,
    body: ?[2]u32 = null,
    /// A doc comment must end right above this offset (the statement start).
    doc_anchor: u32,
};

pub const Include = struct {
    path: []const u8,
    angled: bool,
    /// Byte range of the whole `#include` line.
    start: u32,
    end: u32,
};

/// A declaration found by the local-scope scan (parameter or local variable).
pub const Local = struct {
    name_start: u32,
    name_end: u32,
    signature: []const u8,

    pub fn text(self: Local, src: []const u8) []const u8 {
        return src[self.name_start..self.name_end];
    }
};

/// An identifier under a cursor.
pub const Ident = struct {
    start: u32,
    end: u32,
    /// Its token, or null inside a preprocessor line.
    token: ?u32,

    pub fn text(self: Ident, src: []const u8) []const u8 {
        return src[self.start..self.end];
    }
};

/// The parsed form of one file. Everything lives in its own arena.
pub const File = struct {
    arena: std.heap.ArenaAllocator,
    text: []const u8,
    tokens: []Token,
    comments: []Token,
    lines: ctoken.LineMap,
    symbols: []Symbol,
    includes: []Include,

    /// Parse `text` (copied). Free with `destroy`.
    pub fn parse(gpa: std.mem.Allocator, text: []const u8) !*File {
        const self = try gpa.create(File);
        errdefer gpa.destroy(self);
        self.arena = .init(gpa);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        self.text = try a.dupe(u8, text);
        const lexed = try ctoken.tokenize(a, self.text);
        self.tokens = lexed.tokens;
        self.comments = lexed.comments;
        self.lines = try .init(a, self.text);

        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var p: Parser = .{ .a = a, .scratch = scratch.allocator(), .src = self.text, .toks = self.tokens };
        try p.block(0, @intCast(self.tokens.len), null, .top);
        self.symbols = try p.symbols.toOwnedSlice(a);
        self.includes = try p.includes.toOwnedSlice(a);
        return self;
    }

    pub fn destroy(self: *File) void {
        const gpa = self.arena.child_allocator;
        self.arena.deinit();
        gpa.destroy(self);
    }

    pub fn position(self: *const File, off: u32) ctoken.Position {
        return self.lines.position(self.text, off);
    }

    pub fn offset(self: *const File, pos: ctoken.Position) u32 {
        return self.lines.offset(self.text, pos);
    }

    /// Index of the token that starts exactly at `off`.
    pub fn tokenStartingAt(self: *const File, off: u32) ?u32 {
        const i = self.lastTokenAtOrBefore(off) orelse return null;
        return if (self.tokens[i].start == off) i else null;
    }

    /// Index of the last token that starts before `off`.
    pub fn lastTokenBefore(self: *const File, off: u32) ?u32 {
        if (off == 0) return null;
        return self.lastTokenAtOrBefore(off - 1);
    }

    fn lastTokenAtOrBefore(self: *const File, off: u32) ?u32 {
        var lo: usize = 0;
        var hi: usize = self.tokens.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (self.tokens[mid].start <= off) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) null else @intCast(lo - 1);
    }

    /// The identifier at (or ending at) `off`, unless it sits in a comment
    /// or literal.
    pub fn identifierAt(self: *const File, off: u32) ?Ident {
        for (self.comments) |c| {
            if (c.start < off and off < c.end) return null;
            if (c.start >= off) break;
        }
        if (self.lastTokenAtOrBefore(off)) |i| {
            const t = self.tokens[i];
            if (off < t.end and off > t.start and (t.kind == .string or t.kind == .char or t.kind == .number)) return null;
        }
        const src = self.text;
        var s = @min(off, @as(u32, @intCast(src.len)));
        while (s > 0 and ctoken.isIdentChar(src[s - 1])) s -= 1;
        var e = @min(off, @as(u32, @intCast(src.len)));
        while (e < src.len and ctoken.isIdentChar(src[e])) e += 1;
        if (s == e or !ctoken.isIdentStart(src[s])) return null;
        const tok = self.tokenStartingAt(s);
        if (tok) |t| if (self.tokens[t].kind != .identifier) return null;
        return .{ .start = s, .end = e, .token = tok };
    }

    /// The `#include` line containing `off`, if any.
    pub fn includeAt(self: *const File, off: u32) ?Include {
        for (self.includes) |inc| if (inc.start <= off and off <= inc.end) return inc;
        return null;
    }

    /// The token before `tok`, skipping preprocessor lines.
    pub fn previousToken(self: *const File, tok: u32) ?Token {
        var i = tok;
        while (i > 0) {
            i -= 1;
            if (self.tokens[i].kind != .directive) return self.tokens[i];
        }
        return null;
    }

    /// Text shown on hover: the declaration as written for aggregates and
    /// macros, the one-line signature otherwise.
    pub fn hoverText(sym: Symbol) []const u8 {
        return sym.source_text orelse sym.signature;
    }

    /// The doc comment of `sym`: the comment block directly above its
    /// declaration (consecutive `//` lines, or one `/* */` block, with at
    /// most a line break in between), or else a comment trailing it on the
    /// same line. Comment markers and leading `*` are stripped.
    pub fn docComment(self: *const File, arena: std.mem.Allocator, sym: Symbol) !?[]const u8 {
        const src = self.text;
        // Last comment ending at or before the anchor.
        var idx: ?usize = null;
        for (self.comments, 0..) |c, i| {
            if (c.end > sym.doc_anchor) break;
            idx = i;
        }
        var first: usize = 0;
        var last: usize = 0;
        var found = false;
        if (idx) |i| {
            const c = self.comments[i];
            const gap = src[c.end..sym.doc_anchor];
            if (isBlank(gap) and std.mem.count(u8, gap, "\n") <= 1 and self.startsLine(c.start)) {
                found = true;
                first = i;
                last = i;
                if (isLineComment(src, c)) {
                    while (first > 0) {
                        const prev = self.comments[first - 1];
                        const between = src[prev.end..self.comments[first].start];
                        if (!isLineComment(src, prev) or !isBlank(between) or std.mem.count(u8, between, "\n") != 1 or !self.startsLine(prev.start)) break;
                        first -= 1;
                    }
                }
            }
        }
        if (!found) {
            for (self.comments, 0..) |c, i| {
                if (c.start < sym.end) continue;
                const gap = src[sym.end..c.start];
                for (gap) |ch| if (!(ch == ' ' or ch == '\t' or ch == ',' or ch == ';')) return null;
                first = i;
                last = i;
                found = true;
                break;
            }
            if (!found) return null;
        }
        var out: std.ArrayList(u8) = .empty;
        for (self.comments[first .. last + 1]) |c| try appendCommentText(arena, &out, c.text(src));
        const trimmed = std.mem.trim(u8, out.items, " \t\r\n");
        if (trimmed.len == 0) return null;
        return trimmed;
    }

    fn startsLine(self: *const File, off: u32) bool {
        var i = off;
        while (i > 0) {
            i -= 1;
            const c = self.text[i];
            if (c == '\n') return true;
            if (c != ' ' and c != '\t') return false;
        }
        return true;
    }

    /// The function definition whose parameter list or body contains `tok`.
    pub fn enclosingFunction(self: *const File, tok: u32) ?*const Symbol {
        for (self.symbols) |*s| {
            const body = s.body orelse continue;
            const params = s.params orelse continue;
            if (params[0] < tok and tok < body[1]) return s;
        }
        return null;
    }

    /// Simple scope scan for the identifier at token `tok` inside a function
    /// definition: the nearest preceding local declaration in the body
    /// (ignoring block nesting), else a parameter. Heuristic: a local is an
    /// identifier preceded by type-like words or `*` back to a statement
    /// boundary and followed by `=`, `;`, `,` or `[`.
    pub fn findLocal(self: *const File, arena: std.mem.Allocator, tok: u32) !?Local {
        const func = self.enclosingFunction(tok) orelse return null;
        const params = func.params.?;
        const body = func.body.?;
        const src = self.text;
        const name = self.tokens[tok].text(src);
        if (tok > body[0]) {
            var i = tok + 1;
            while (i > body[0] + 1) {
                i -= 1;
                const t = self.tokens[i];
                if (t.kind != .identifier or !std.mem.eql(u8, t.text(src), name)) continue;
                if (self.localDeclStart(i, body[0])) |decl_start| {
                    return .{ .name_start = t.start, .name_end = t.end, .signature = try self.localSignature(arena, decl_start, i) };
                }
            }
        }
        for (try self.parameters(arena, params)) |param| {
            if (std.mem.eql(u8, param.text(src), name)) return param;
        }
        return null;
    }

    /// The named parameters of the list between the tokens `params`.
    pub fn parameters(self: *const File, arena: std.mem.Allocator, params: [2]u32) ![]Local {
        const src = self.text;
        var out: std.ArrayList(Local) = .empty;
        var p: Parser = .{ .a = arena, .scratch = arena, .src = src, .toks = self.tokens };
        var seg: std.ArrayList(u32) = .empty;
        var depth: u32 = 0;
        var k = params[0] + 1;
        while (k <= params[1]) : (k += 1) {
            const t = self.tokens[k];
            if (t.kind == .directive) continue;
            const at_end = k == params[1];
            if (!at_end and (t.isPunct(src, '(') or t.isPunct(src, '['))) depth += 1;
            if (!at_end and (t.isPunct(src, ')') or t.isPunct(src, ']'))) depth -|= 1;
            if (at_end or (depth == 0 and t.isPunct(src, ','))) {
                if (p.declarator(seg.items, false)) |d| {
                    const nt = self.tokens[seg.items[d.name]];
                    try out.append(arena, .{ .name_start = nt.start, .name_end = nt.end, .signature = try joinTokens(arena, src, self.tokens, seg.items, "") });
                }
                seg.clearRetainingCapacity();
                continue;
            }
            try seg.append(arena, k);
        }
        return out.items;
    }

    /// Locals declared before byte offset `off` in the function around it
    /// (nearest first), then its parameters. Same heuristics as
    /// `findLocal`: block nesting is ignored. Empty outside a function.
    pub fn localsBefore(self: *const File, arena: std.mem.Allocator, off: u32) ![]Local {
        const tok = self.lastTokenBefore(off) orelse return &.{};
        const func = self.enclosingFunction(tok) orelse return &.{};
        const body = func.body.?;
        var out: std.ArrayList(Local) = .empty;
        if (tok > body[0]) {
            var i = @min(tok, body[1]) + 1;
            while (i > body[0] + 1) {
                i -= 1;
                const t = self.tokens[i];
                // The word being typed is not a declaration yet.
                if (t.kind != .identifier or t.end >= off) continue;
                const decl_start = self.localDeclStart(i, body[0]) orelse continue;
                try out.append(arena, .{ .name_start = t.start, .name_end = t.end, .signature = try self.localSignature(arena, decl_start, i) });
            }
        }
        try out.appendSlice(arena, try self.parameters(arena, func.params.?));
        return out.items;
    }

    /// The declaration text of the local named by token `name`, from the
    /// token `decl_start`: through the name, plus the rest of a `(*name)`
    /// declarator (`int (*fp)(int a, int b)`, `char (*rows)[8]`).
    fn localSignature(self: *const File, arena: std.mem.Allocator, decl_start: u32, name: u32) ![]const u8 {
        const src = self.text;
        const toks = self.tokens;
        var last = name;
        if (name + 2 < toks.len and toks[name + 1].isPunct(src, ')') and (toks[name + 2].isPunct(src, '(') or toks[name + 2].isPunct(src, '['))) {
            var depth: u32 = 0;
            var k = name + 2;
            while (k < toks.len) : (k += 1) {
                const t = toks[k];
                if (t.isPunct(src, '(') or t.isPunct(src, '[')) depth += 1;
                if (t.isPunct(src, ')') or t.isPunct(src, ']')) {
                    depth -= 1;
                    if (depth == 0) break;
                }
                if (t.isPunct(src, ';') or t.isPunct(src, '{')) break;
            }
            if (k < toks.len and depth == 0) last = k;
        }
        var list: std.ArrayList(u32) = .empty;
        var k = decl_start;
        while (k <= last) : (k += 1) if (toks[k].kind != .directive) try list.append(arena, k);
        return joinTokens(arena, src, toks, list.items, "");
    }

    /// If the identifier at token `i` is declared there, return the token
    /// index where its declaration statement starts.
    pub fn localDeclStart(self: *const File, i: u32, lower: u32) ?u32 {
        const src = self.text;
        const toks = self.tokens;
        if (i + 1 >= toks.len) return null;
        const next = toks[i + 1];
        // `T (*name)(params)` or `T (*name)[N]`: a pointer to a function
        // or an array, after type words at a statement start.
        if (next.isPunct(src, ')') and i >= lower + 3 and toks[i - 1].isPunct(src, '*') and toks[i - 2].isPunct(src, '(') and
            i + 2 < toks.len and (toks[i + 2].isPunct(src, '(') or toks[i + 2].isPunct(src, '[')))
        {
            var j = i - 2;
            var saw_type = false;
            while (j > lower + 1) {
                const t = toks[j - 1];
                if (t.kind == .directive) {
                    j -= 1;
                } else if (t.kind == .identifier) {
                    if (isStatementWord(t.text(src))) return null;
                    saw_type = true;
                    j -= 1;
                } else if (self.specifierGroup(j - 1, lower)) |w| {
                    saw_type = saw_type or groupIsType(toks[w].text(src));
                    j = w;
                } else break;
            }
            const boundary = toks[j - 1];
            if (saw_type and (boundary.isPunct(src, ';') or boundary.isPunct(src, '{') or boundary.isPunct(src, '}'))) return j;
            return null;
        }
        if (!(next.isPunct(src, '=') or next.isPunct(src, ';') or next.isPunct(src, ',') or next.isPunct(src, '[') or next.isPunct(src, ')'))) return null;
        var j = i;
        var saw_type = false;
        while (j > lower + 1) {
            const t = toks[j - 1];
            if (t.kind == .directive or t.isPunct(src, '*')) {
                j -= 1;
            } else if (t.kind == .identifier) {
                if (isStatementWord(t.text(src))) return null;
                saw_type = true;
                j -= 1;
            } else if (self.specifierGroup(j - 1, lower)) |w| {
                // `typeof_unqual(x) name`, `_Atomic(int) name`.
                saw_type = saw_type or groupIsType(toks[w].text(src));
                j = w;
            } else break;
        }
        // toks[j - 1] is the boundary.
        const boundary = toks[j - 1];
        if (saw_type) {
            if (next.isPunct(src, ')')) {
                // Only `(T x)` after `for (` ... is a declaration; a cast or
                // call is not. Accept only right after a `for (`.
                return null;
            }
            if (boundary.isPunct(src, ';') or boundary.isPunct(src, '{') or boundary.isPunct(src, '}')) return j;
            // `for (T x = ...`; not `f(a * b, ...)` or `cast(unsigned short, x)`.
            if (boundary.isPunct(src, '(') and j >= 2 and toks[j - 2].kind == .identifier and std.mem.eql(u8, toks[j - 2].text(src), "for")) return j;
            return null;
        }
        // `T a = 1, b;`: walk back to the statement start at this depth.
        if (!boundary.isPunct(src, ',')) return null;
        var depth: i32 = 0;
        var k = j - 1;
        while (k > lower + 1) {
            const t = toks[k - 1];
            if (t.isPunct(src, ')') or t.isPunct(src, ']') or t.isPunct(src, '}')) {
                if (t.isPunct(src, '}') and depth == 0) break;
                depth += 1;
            } else if (t.isPunct(src, '(') or t.isPunct(src, '[') or t.isPunct(src, '{')) {
                if (depth == 0) {
                    // Inside `f(a, b)` or `x[a, b]` the commas separate
                    // arguments, not declarators; only `for (` starts one.
                    if (t.isPunct(src, '[')) return null;
                    if (t.isPunct(src, '(') and !(k >= 2 and toks[k - 2].kind == .identifier and std.mem.eql(u8, toks[k - 2].text(src), "for"))) return null;
                    break;
                }
                depth -= 1;
            } else if (t.isPunct(src, ';') and depth == 0) break;
            k -= 1;
        }
        // toks[k] starts the statement: `type name` or `type *name`.
        if (k + 1 >= i) return null;
        const t0 = toks[k];
        const t1 = toks[k + 1];
        if (t0.kind != .identifier or isStatementWord(t0.text(src))) return null;
        if (t1.kind == .identifier or t1.isPunct(src, '*')) return k;
        if (t1.isPunct(src, '(') and groupIsType(t0.text(src))) return k; // `typeof(x) a = 1, b;`
        return null;
    }

    /// If token `close` is the `)` of a `specifier_groups` word's group
    /// after token `lower` (`typeof_unqual(x)`, `__attribute__((unused))`),
    /// the index of the word.
    fn specifierGroup(self: *const File, close: u32, lower: u32) ?u32 {
        const src = self.text;
        const toks = self.tokens;
        if (!toks[close].isPunct(src, ')')) return null;
        var depth: u32 = 0;
        var k = close + 1;
        while (k > lower + 1) {
            k -= 1;
            const t = toks[k];
            if (t.isPunct(src, ')')) depth += 1;
            if (t.isPunct(src, '(')) {
                depth -= 1;
                if (depth == 0) break;
            }
            if (t.isPunct(src, ';') or t.isPunct(src, '{') or t.isPunct(src, '}')) return null;
        } else return null;
        if (k <= lower + 1) return null;
        const w = toks[k - 1];
        if (w.kind != .identifier or !specifier_groups.has(w.text(src))) return null;
        return k - 1;
    }
};

fn isBlank(s: []const u8) bool {
    for (s) |c| if (!(c == ' ' or c == '\t' or c == '\r' or c == '\n')) return false;
    return true;
}

fn isLineComment(src: []const u8, c: Token) bool {
    return std.mem.startsWith(u8, c.text(src), "//");
}

/// Append a comment's text without its markers.
fn appendCommentText(arena: std.mem.Allocator, out: *std.ArrayList(u8), raw: []const u8) !void {
    if (std.mem.startsWith(u8, raw, "//")) {
        var s = raw[2..];
        while (s.len > 0 and (s[0] == '/' or s[0] == '!')) s = s[1..];
        if (s.len > 0 and s[0] == ' ') s = s[1..];
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, std.mem.trimEnd(u8, s, " \t\r"));
        return;
    }
    var body = raw[2..];
    if (std.mem.endsWith(u8, body, "*/")) body = body[0 .. body.len - 2];
    while (body.len > 0 and (body[0] == '*' or body[0] == '!')) body = body[1..];
    var lines = std.mem.splitScalar(u8, body, '\n');
    var first = true;
    while (lines.next()) |line_raw| {
        var line = std.mem.trim(u8, line_raw, " \t\r");
        if (std.mem.startsWith(u8, line, "*")) {
            line = line[1..];
            if (line.len > 0 and line[0] == ' ') line = line[1..];
        }
        if (first and line.len == 0) {
            first = false;
            continue;
        }
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, line);
        first = false;
    }
}

/// Join token texts into one line: a single space where the source had any
/// gap, except inside brackets and before `,`/`;`. `hole` marks an
/// aggregate body left out of the list (`{ ... }`).
pub fn joinTokens(arena: std.mem.Allocator, src: []const u8, toks: []const Token, list: []const u32, prefix: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, prefix);
    var prev: ?Token = null;
    for (list) |ti| {
        if (ti == hole) {
            if (out.items.len > 0) try out.append(arena, ' ');
            try out.appendSlice(arena, "{ ... }");
            prev = null;
            continue;
        }
        const t = toks[ti];
        const s = t.text(src);
        if (out.items.len > 0) {
            const last = out.items[out.items.len - 1];
            const gap = if (prev) |p| p.end != t.start else true;
            const glue = last == '(' or last == '[' or last == ' ' or last == '*' or
                (t.kind == .punct and (s[0] == ')' or s[0] == ']' or s[0] == ',' or s[0] == ';'));
            if ((gap or last == ',') and !glue) try out.append(arena, ' ');
        }
        try out.appendSlice(arena, s);
        prev = t;
    }
    return out.items;
}

const hole = std.math.maxInt(u32);

const Ctx = enum { top, member };

/// Type specifiers, qualifiers and storage classes.
pub const keywords = std.StaticStringMap(void).initComptime(.{
    .{"void"},          .{"char"},       .{"short"},        .{"int"},       .{"long"},
    .{"float"},         .{"double"},     .{"signed"},       .{"unsigned"},  .{"_Bool"},
    .{"bool"},          .{"_Complex"},   .{"_Imaginary"},   .{"const"},     .{"volatile"},
    .{"restrict"},      .{"__restrict"}, .{"__restrict__"}, .{"_Atomic"},   .{"static"},
    .{"extern"},        .{"auto"},       .{"register"},     .{"typedef"},   .{"inline"},
    .{"__inline"},      .{"__inline__"}, .{"_Noreturn"},    .{"noreturn"},  .{"_Thread_local"},
    .{"thread_local"},  .{"__thread"},   .{"struct"},       .{"union"},     .{"enum"},
    .{"__extension__"}, .{"__int64"},    .{"__int128"},     .{"__cdecl"},   .{"__stdcall"},
    .{"__fastcall"},    .{"constexpr"},  .{"__const"},      .{"__const__"}, .{"__volatile"},
    .{"__volatile__"},  .{"__signed"},   .{"__signed__"},
});

/// tcc's keywords: the keyword section of tcctok.h, every spelling, plus
/// `_Noreturn` (listed with the attributes there, parsed as a specifier).
/// The C99/C11 words first, in the order completion lists them. `restrict`
/// is still a keyword (tcc parses and ignores it); `_Optional` is not.
/// tests/test_toolchain.py checks this list against the pinned tcctok.h.
pub const tcc_keywords = [_][]const u8{
    "auto",              "break",         "case",          "char",           "const",         "continue",
    "default",           "do",            "double",        "else",           "enum",          "extern",
    "float",             "for",           "goto",          "if",             "inline",        "int",
    "long",              "register",      "restrict",      "return",         "short",         "signed",
    "sizeof",            "static",        "struct",        "switch",         "typedef",       "union",
    "unsigned",          "void",          "volatile",      "while",          "_Bool",         "_Alignas",
    "_Alignof",          "_Generic",      "_Noreturn",     "_Static_assert", "_Atomic",       "_Complex",
    "_Thread_local",     "typeof",        "typeof_unqual", "asm",            "__asm",         "__asm__",
    "__const",           "__const__",     "__volatile",    "__volatile__",   "__signed",      "__signed__",
    "__inline",          "__inline__",    "__restrict",    "__restrict__",   "__extension__", "__thread",
    "__attribute",       "__attribute__", "__alignof",     "__alignof__",    "__typeof",      "__typeof__",
    "__typeof_unqual__", "__label__",
};

pub fn isTccKeyword(w: []const u8) bool {
    for (tcc_keywords) |k| if (std.mem.eql(u8, k, w)) return true;
    return false;
}

/// Words followed by a parenthesized group that is not a declarator.
const attribute_words = std.StaticStringMap(void).initComptime(.{
    .{"__attribute__"},     .{"__attribute"}, .{"__declspec"}, .{"_Alignas"},      .{"alignas"},
    .{"__asm__"},           .{"__asm"},       .{"asm"},        .{"__typeof__"},    .{"__typeof"},
    .{"typeof"},            .{"_Atomic"},     .{"_Pragma"},    .{"typeof_unqual"}, .{"__pragma"},
    .{"__typeof_unqual__"},
});

/// tcc's `typeof` operators, every spelling (tcctok.h). The `_unqual`
/// ones drop the qualifiers of the type they name.
pub const typeof_words = std.StaticStringMap(void).initComptime(.{
    .{"typeof"}, .{"__typeof"}, .{"__typeof__"}, .{"typeof_unqual"}, .{"__typeof_unqual__"},
});

/// `typeof_unqual` in either spelling.
pub fn isUnqualTypeof(w: []const u8) bool {
    return std.mem.eql(u8, w, "typeof_unqual") or std.mem.eql(u8, w, "__typeof_unqual__");
}

/// Words whose parenthesized group is part of the declaration specifiers
/// of a local (`typeof_unqual(x) y;`, `_Atomic(int) n;`,
/// `__attribute__((unused)) int z;`). Unlike `attribute_words`, no
/// `asm`/`_Pragma`, which may come before a statement that declares
/// nothing.
pub const specifier_groups = std.StaticStringMap(void).initComptime(.{
    .{"typeof"},  .{"__typeof"},      .{"__typeof__"},  .{"typeof_unqual"}, .{"__typeof_unqual__"},
    .{"_Atomic"}, .{"__attribute__"}, .{"__attribute"}, .{"__declspec"},    .{"_Alignas"},
    .{"alignas"},
});

/// Whether a `specifier_groups` word names a type (`typeof(x)`,
/// `_Atomic(int)`) rather than an attribute or alignment.
pub fn groupIsType(w: []const u8) bool {
    return typeof_words.has(w) or std.mem.eql(u8, w, "_Atomic");
}

/// Statements at file scope that declare nothing.
const skip_words = std.StaticStringMap(void).initComptime(.{
    .{"_Static_assert"}, .{"static_assert"}, .{"asm"}, .{"__asm__"}, .{"__asm"}, .{"_Pragma"}, .{"__pragma"},
});

/// Words that cannot start a local declaration.
fn isStatementWord(w: []const u8) bool {
    const words = [_][]const u8{ "return", "goto", "case", "default", "sizeof", "else", "do", "break", "continue", "if", "while", "for", "switch", "_Alignof", "alignof" };
    for (words) |s| if (std.mem.eql(u8, s, w)) return true;
    return false;
}

fn isAggregateWord(w: []const u8) bool {
    return std.mem.eql(u8, w, "struct") or std.mem.eql(u8, w, "union") or std.mem.eql(u8, w, "enum");
}

/// ALL_CAPS or `__reserved`: likely a macro, e.g. `API_EXPORT(x) int f();`.
fn looksLikeMacro(w: []const u8) bool {
    if (std.mem.startsWith(u8, w, "__")) return true;
    var letter = false;
    for (w) |c| {
        if (std.ascii.isLower(c)) return false;
        if (std.ascii.isUpper(c)) letter = true;
    }
    return letter;
}

const Declarator = struct {
    /// Positions in the token list passed to `declarator`.
    name: usize,
    /// Where the declarator starts (after the specifiers).
    start: usize,
    function: bool,
    /// List positions of the parameter list's `(` and `)`.
    params: ?[2]usize,
};

const Parser = struct {
    /// Allocator for results (the file arena).
    a: std.mem.Allocator,
    /// Allocator for per-statement token lists.
    scratch: std.mem.Allocator,
    src: []const u8,
    toks: []const Token,
    symbols: std.ArrayList(Symbol) = .empty,
    includes: std.ArrayList(Include) = .empty,

    fn isP(p: *const Parser, i: usize, c: u8) bool {
        return i < p.toks.len and p.toks[i].isPunct(p.src, c);
    }

    fn word(p: *const Parser, i: usize) ?[]const u8 {
        if (i >= p.toks.len or p.toks[i].kind != .identifier) return null;
        return p.toks[i].text(p.src);
    }

    /// Index of the bracket closing the one at `i`, or `limit - 1` if the
    /// group is unterminated. Brackets are only counted in the first branch
    /// of a preprocessor conditional: `#else`/`#elif` branches are skipped
    /// to their `#endif`, so `#if A / f(a) { / #else / f(b) { / #endif`
    /// still balances.
    fn matching(p: *const Parser, i: u32, limit: u32) u32 {
        var depth: u32 = 0;
        var j = i;
        while (j < limit) : (j += 1) {
            const t = p.toks[j];
            if (t.kind == .directive) {
                const name = directiveName(t.text(p.src));
                if (std.mem.startsWith(u8, name, "el")) j = p.skipToEndif(j, limit);
                continue;
            }
            if (t.kind != .punct or t.end - t.start != 1) continue;
            switch (p.src[t.start]) {
                '(', '[', '{' => depth += 1,
                ')', ']', '}' => {
                    depth -= 1;
                    if (depth == 0) return j;
                },
                else => {},
            }
        }
        return limit - 1;
    }

    /// From a directive at `i`, the index of the `#endif` closing its
    /// conditional (nested conditionals are skipped whole).
    fn skipToEndif(p: *const Parser, i: u32, limit: u32) u32 {
        var nest: u32 = 0;
        var j = i + 1;
        while (j < limit) : (j += 1) {
            const t = p.toks[j];
            if (t.kind != .directive) continue;
            const name = directiveName(t.text(p.src));
            if (std.mem.startsWith(u8, name, "if")) {
                nest += 1;
            } else if (std.mem.eql(u8, name, "endif")) {
                if (nest == 0) return j;
                nest -= 1;
            }
        }
        return limit - 1;
    }

    /// `matching` over a token list (which may contain `hole`s).
    fn listMatching(p: *const Parser, list: []const u32, k: usize) usize {
        var depth: u32 = 0;
        var j = k;
        while (j < list.len) : (j += 1) {
            if (list[j] == hole) continue;
            const t = p.toks[list[j]];
            if (t.kind != .punct or t.end - t.start != 1) continue;
            switch (p.src[t.start]) {
                '(', '[', '{' => depth += 1,
                ')', ']', '}' => {
                    depth -= 1;
                    if (depth == 0) return j;
                },
                else => {},
            }
        }
        return list.len - 1;
    }

    fn listIsP(p: *const Parser, list: []const u32, k: usize, c: u8) bool {
        return k < list.len and list[k] != hole and p.toks[list[k]].isPunct(p.src, c);
    }

    fn listWord(p: *const Parser, list: []const u32, k: usize) ?[]const u8 {
        if (k >= list.len or list[k] == hole) return null;
        return p.word(list[k]);
    }

    /// Parse declarations in tokens `[begin, end)`.
    fn block(p: *Parser, begin: u32, end: u32, parent: ?u32, ctx: Ctx) error{OutOfMemory}!void {
        var i = begin;
        while (i < end) {
            const t = p.toks[i];
            if (t.kind == .directive) {
                try p.directive(t);
                i += 1;
                continue;
            }
            if (p.isP(i, ';') or p.isP(i, '}')) {
                i += 1;
                continue;
            }
            if (p.word(i)) |w| {
                if (std.mem.eql(u8, w, "extern") and i + 1 < end and p.toks[i + 1].kind == .string) {
                    if (i + 2 < end and p.isP(i + 2, '{')) {
                        i += 3;
                        continue;
                    }
                } else if (skip_words.has(w)) {
                    i = p.skipStatement(i, end);
                    continue;
                }
            }
            i = try p.declaration(i, end, parent, ctx);
        }
    }

    fn skipStatement(p: *const Parser, begin: u32, end: u32) u32 {
        var i = begin;
        while (i < end) {
            if (p.isP(i, ';')) return i + 1;
            if (p.isP(i, '(') or p.isP(i, '[')) {
                i = p.matching(i, end) + 1;
            } else if (p.isP(i, '{')) {
                return p.matching(i, end) + 1;
            } else i += 1;
        }
        return end;
    }

    /// Parse one declaration statement starting at `begin`; returns the
    /// index after it.
    fn declaration(p: *Parser, begin: u32, end: u32, parent: ?u32, ctx: Ctx) !u32 {
        var segments: std.ArrayList([]const u32) = .empty;
        var cur: std.ArrayList(u32) = .empty;
        // Anonymous aggregates defined in this statement (for typedef naming).
        var anonymous: std.ArrayList(u32) = .empty;
        var in_init = false;
        var body: ?[2]u32 = null;
        var stmt_end: u32 = begin;
        var j = begin;
        while (true) {
            if (j >= end) {
                stmt_end = end - 1;
                try segments.append(p.scratch, cur.items);
                break;
            }
            const t = p.toks[j];
            if (t.kind == .directive) {
                try p.directive(t);
                j += 1;
                continue;
            }
            if (p.isP(j, '(') or p.isP(j, '[')) {
                const close = p.matching(j, end);
                if (!in_init) {
                    var k = j;
                    while (k <= close) : (k += 1) if (p.toks[k].kind != .directive) try cur.append(p.scratch, k);
                }
                j = close + 1;
                continue;
            }
            if (p.isP(j, ';')) {
                stmt_end = j;
                try segments.append(p.scratch, cur.items);
                j += 1;
                break;
            }
            if (p.isP(j, ',')) {
                try segments.append(p.scratch, cur.items);
                cur = .empty;
                in_init = false;
                j += 1;
                continue;
            }
            if (p.isP(j, '}')) {
                // Stray close brace (unbalanced `#if` branches or the end of
                // an enclosing block): end the statement before it.
                stmt_end = if (j > begin) j - 1 else j;
                try segments.append(p.scratch, cur.items);
                if (j == begin) j += 1;
                break;
            }
            if (in_init) {
                j = if (p.isP(j, '{')) p.matching(j, end) + 1 else j + 1;
                continue;
            }
            if (p.isP(j, '=') or (ctx == .member and p.isP(j, ':'))) {
                in_init = true;
                j += 1;
                continue;
            }
            if (p.isP(j, '{')) {
                const close = p.matching(j, end);
                if (p.aggregateHead(cur.items)) |head| {
                    const idx = try p.aggregate(head, begin, j, close, parent);
                    if (head.tag == null) try anonymous.append(p.scratch, idx);
                    try cur.append(p.scratch, hole);
                    j = close + 1;
                    continue;
                }
                const d = p.declarator(cur.items, false);
                if (d != null and d.?.function) body = .{ j, close };
                // A function body, or an unknown `{...}` construct: either
                // way the statement ends with the block.
                stmt_end = close;
                if (body != null) try segments.append(p.scratch, cur.items);
                j = close + 1;
                break;
            }
            try cur.append(p.scratch, j);
            j += 1;
        }
        try p.emit(segments.items, anonymous.items, begin, stmt_end, body, parent, ctx);
        return j;
    }

    const Head = struct { kind: Kind, keyword: u32, tag: ?u32 };

    /// If `list` ends with `struct|union|enum [attributes] [tag]`, describe it.
    fn aggregateHead(p: *const Parser, list: []const u32) ?Head {
        if (list.len == 0) return null;
        var k: usize = list.len - 1;
        var tag: ?u32 = null;
        if (p.listWord(list, k)) |w| {
            if (!isAggregateWord(w)) {
                tag = list[k];
                if (k == 0) return null;
                k -= 1;
            }
        }
        // Skip `__attribute__((...))` groups between keyword and tag.
        while (p.listIsP(list, k, ')')) {
            var depth: u32 = 0;
            while (true) {
                if (p.listIsP(list, k, ')')) depth += 1;
                if (p.listIsP(list, k, '(')) depth -= 1;
                if (depth == 0 or k == 0) break;
                k -= 1;
            }
            if (k == 0) return null;
            k -= 1;
            const w = p.listWord(list, k) orelse return null;
            if (!attribute_words.has(w)) return null;
            if (k == 0) return null;
            k -= 1;
        }
        const w = p.listWord(list, k) orelse return null;
        const kind: Kind = if (std.mem.eql(u8, w, "struct")) .@"struct" else if (std.mem.eql(u8, w, "union")) .@"union" else if (std.mem.eql(u8, w, "enum")) .@"enum" else return null;
        return .{ .kind = kind, .keyword = list[k], .tag = tag };
    }

    /// Record an aggregate with a body and parse its members.
    fn aggregate(p: *Parser, head: Head, stmt_begin: u32, open: u32, close: u32, parent: ?u32) !u32 {
        const kw = p.toks[head.keyword];
        const kind_word = kw.text(p.src);
        const name_tok = if (head.tag) |t| p.toks[t] else kw;
        const name = if (head.tag) |t| p.toks[t].text(p.src) else try std.fmt.allocPrint(p.a, "(anonymous {s})", .{kind_word});
        const signature = if (head.tag) |t| try std.fmt.allocPrint(p.a, "{s} {s}", .{ kind_word, p.toks[t].text(p.src) }) else kind_word;
        const start = p.toks[stmt_begin].start;
        const idx: u32 = @intCast(p.symbols.items.len);
        try p.symbols.append(p.a, .{
            .name = name,
            .kind = head.kind,
            .definition = true,
            .tag = head.tag != null,
            .name_start = name_tok.start,
            .name_end = name_tok.end,
            .start = kw.start,
            .end = p.toks[close].end,
            .signature = signature,
            .source_text = p.src[start..p.toks[close].end],
            .parent = parent,
            .doc_anchor = start,
        });
        if (head.kind == .@"enum") {
            try p.enumerators(open + 1, close, idx);
        } else {
            try p.block(open + 1, close, idx, .member);
        }
        return idx;
    }

    fn enumerators(p: *Parser, begin: u32, end: u32, parent: u32) !void {
        var i = begin;
        while (i < end) {
            const t = p.toks[i];
            if (t.kind == .directive) {
                try p.directive(t);
                i += 1;
                continue;
            }
            if (t.kind != .identifier) {
                i += 1;
                continue;
            }
            // One enumerator: `NAME [attributes] [= expr]` up to a top-level `,`.
            var list: std.ArrayList(u32) = .empty;
            var j = i;
            while (j < end and !p.isP(j, ',')) {
                if (p.isP(j, '(') or p.isP(j, '[') or p.isP(j, '{')) {
                    const close = p.matching(j, end);
                    var k = j;
                    while (k <= close) : (k += 1) if (p.toks[k].kind != .directive) try list.append(p.scratch, k);
                    j = close + 1;
                    continue;
                }
                if (p.toks[j].kind == .directive) {
                    try p.directive(p.toks[j]);
                } else try list.append(p.scratch, j);
                j += 1;
            }
            const last = p.toks[list.items[list.items.len - 1]];
            try p.symbols.append(p.a, .{
                .name = t.text(p.src),
                .kind = .enum_member,
                .definition = true,
                .name_start = t.start,
                .name_end = t.end,
                .start = t.start,
                .end = last.end,
                .signature = try joinTokens(p.a, p.src, p.toks, list.items, ""),
                .parent = parent,
                .doc_anchor = t.start,
            });
            i = j + 1;
        }
    }

    /// Find the declared name in a declarator list (specifiers included).
    /// `bare`: a lone identifier is a name (later declarators of a
    /// statement, `int a, b;`); otherwise a type must come first.
    fn declarator(p: *const Parser, list: []const u32, bare: bool) ?Declarator {
        var candidate: ?usize = null;
        var k: usize = 0;
        while (k < list.len) {
            if (list[k] == hole) {
                k += 1;
                continue;
            }
            if (p.listIsP(list, k, '[')) {
                k = p.listMatching(list, k) + 1;
                continue;
            }
            if (p.listWord(list, k)) |w| {
                const grouping = p.listIsP(list, k + 2, '*') or p.listIsP(list, k + 2, '^');
                if (p.listIsP(list, k + 1, '(') and !grouping) {
                    const close = p.listMatching(list, k + 1);
                    if (attribute_words.has(w) or keywords.has(w)) {
                        k = close + 1;
                        continue;
                    }
                    // `MACRO(args) int f(void)`: a macro used as a specifier.
                    if (p.listWord(list, close + 1)) |after| {
                        if (looksLikeMacro(w) and !attribute_words.has(after)) {
                            k = close + 1;
                            continue;
                        }
                    }
                    return .{ .name = k, .start = p.declStart(list, k), .function = true, .params = .{ k + 1, close } };
                }
                if (!keywords.has(w) and !attribute_words.has(w) and (k > 0 or bare)) {
                    const prev = if (k > 0) p.listWord(list, k - 1) else null;
                    if (prev == null or !isAggregateWord(prev.?)) candidate = k;
                }
                k += 1;
                continue;
            }
            if (p.listIsP(list, k, '(')) {
                // A grouping paren: `(*name)(args)`, `(*name)[4]`.
                const close = p.listMatching(list, k);
                if (close > k) {
                    if (p.declarator(list[k + 1 .. close], true)) |inner| {
                        var d = inner;
                        d.name += k + 1;
                        if (d.params) |pr| d.params = .{ pr[0] + k + 1, pr[1] + k + 1 };
                        d.start = p.declStart(list, k);
                        if (!inner.function) {
                            var star = false;
                            for (list[k + 1 .. close]) |ti| {
                                if (ti != hole and p.toks[ti].isPunct(p.src, '*')) star = true;
                            }
                            if (!star and p.listIsP(list, close + 1, '(')) {
                                d.function = true;
                                d.params = .{ close + 1, p.listMatching(list, close + 1) };
                            }
                        }
                        return d;
                    }
                }
                k = close + 1;
                continue;
            }
            k += 1;
        }
        if (candidate) |c| return .{ .name = c, .start = p.declStart(list, c), .function = false, .params = null };
        return null;
    }

    /// Walk back from list position `k` over `*` and pointer qualifiers.
    fn declStart(p: *const Parser, list: []const u32, k: usize) usize {
        var s = k;
        while (s > 0) {
            if (p.listIsP(list, s - 1, '*') or p.listIsP(list, s - 1, '^')) {
                s -= 1;
                continue;
            }
            if (p.listWord(list, s - 1)) |w| {
                const qualifier = std.mem.eql(u8, w, "const") or std.mem.eql(u8, w, "volatile") or
                    std.mem.eql(u8, w, "restrict") or std.mem.eql(u8, w, "__restrict");
                if (qualifier and s >= 2 and p.listIsP(list, s - 2, '*')) {
                    s -= 1;
                    continue;
                }
            }
            break;
        }
        return s;
    }

    /// Turn a statement's declarator segments into symbols.
    fn emit(p: *Parser, segments: []const []const u32, anonymous: []const u32, begin: u32, stmt_end: u32, body: ?[2]u32, parent: ?u32, ctx: Ctx) !void {
        if (segments.len == 0) return;
        const first = segments[0];
        const d0 = p.declarator(first, false);
        const specs = if (d0) |d| first[0..d.start] else first;
        var is_typedef = false;
        var is_extern = false;
        for (specs) |ti| {
            const w = if (ti == hole) continue else p.word(ti) orelse continue;
            if (std.mem.eql(u8, w, "typedef")) is_typedef = true;
            if (std.mem.eql(u8, w, "extern")) is_extern = true;
        }
        const stmt_start = p.toks[begin].start;
        const stmt_stop = p.toks[stmt_end].end;
        var named_anonymous = false;
        const spec_text = try joinTokens(p.a, p.src, p.toks, specs, "");
        for (segments, 0..) |seg, si| {
            const d = (if (si == 0) d0 else p.declarator(seg, true)) orelse continue;
            const name_tok = p.toks[seg[d.name]];
            const name = name_tok.text(p.src);
            // `typedef struct { ... } Name;` names the anonymous aggregate.
            if (is_typedef and si == 0 and anonymous.len > 0 and !named_anonymous and d.start == d.name and !d.function) {
                const agg = &p.symbols.items[anonymous[0]];
                agg.name = name;
                agg.tag = false;
                agg.name_start = name_tok.start;
                agg.name_end = name_tok.end;
                agg.start = stmt_start;
                agg.end = stmt_stop;
                agg.signature = try std.fmt.allocPrint(p.a, "typedef {s} {s}", .{ @tagName(agg.kind), name });
                agg.source_text = p.src[stmt_start..stmt_stop];
                named_anonymous = true;
                continue;
            }
            const kind: Kind = if (is_typedef) .typedef else if (ctx == .member) .field else if (d.function) .function else .variable;
            const signature = if (si == 0)
                try joinTokens(p.a, p.src, p.toks, seg, "")
            else
                try joinTokens(p.a, p.src, p.toks, seg[d.start..], try std.fmt.allocPrint(p.a, "{s} ", .{spec_text}));
            const has_body = body != null and si == segments.len - 1;
            const definition = switch (kind) {
                .function => has_body,
                .variable => !is_extern,
                else => true,
            };
            try p.symbols.append(p.a, .{
                .name = name,
                .kind = kind,
                .definition = definition,
                .name_start = name_tok.start,
                .name_end = name_tok.end,
                .start = stmt_start,
                .end = stmt_stop,
                .signature = signature,
                .parent = parent,
                .params = if (has_body and d.params != null) .{ seg[d.params.?[0]], seg[d.params.?[1]] } else null,
                .body = if (has_body and d.params != null) body else null,
                .doc_anchor = stmt_start,
            });
        }
    }

    fn directive(p: *Parser, t: Token) !void {
        const text = t.text(p.src);
        var i: usize = 1;
        i = skipSpace(text, i);
        const name_start = i;
        while (i < text.len and ctoken.isIdentChar(text[i])) i += 1;
        const name = text[name_start..i];
        i = skipSpace(text, i);
        if (std.mem.eql(u8, name, "define")) {
            const ms = i;
            while (i < text.len and ctoken.isIdentChar(text[i])) i += 1;
            if (i == ms) return;
            const sig = try collapseDirective(p.a, text);
            try p.symbols.append(p.a, .{
                .name = text[ms..i],
                .kind = .macro,
                .definition = true,
                .name_start = t.start + @as(u32, @intCast(ms)),
                .name_end = t.start + @as(u32, @intCast(i)),
                .start = t.start,
                .end = t.end,
                .signature = sig,
                .source_text = if (std.mem.indexOfScalar(u8, text, '\n') != null) text else null,
                .doc_anchor = t.start,
            });
        } else if (std.mem.eql(u8, name, "include") or std.mem.eql(u8, name, "include_next") or std.mem.eql(u8, name, "import")) {
            if (i >= text.len) return;
            const close: u8 = switch (text[i]) {
                '"' => '"',
                '<' => '>',
                else => return,
            };
            const end = std.mem.indexOfScalarPos(u8, text, i + 1, close) orelse return;
            try p.includes.append(p.a, .{ .path = text[i + 1 .. end], .angled = close == '>', .start = t.start, .end = t.end });
        }
    }
};

/// The name of a directive (`if`, `define`, ...), from its full text.
pub fn directiveName(text: []const u8) []const u8 {
    const s = skipSpace(text, 1);
    var e = s;
    while (e < text.len and ctoken.isIdentChar(text[e])) e += 1;
    return text[s..e];
}

fn skipSpace(text: []const u8, start: usize) usize {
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

/// A directive on one line: continuations and whitespace runs collapsed,
/// comments dropped, capped at 160 bytes.
fn collapseDirective(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var space = false;
    while (i < text.len) {
        const c = text[i];
        if (c == '"' or c == '\'') {
            var j = i + 1;
            while (j < text.len and text[j] != c and text[j] != '\n') : (j += 1) {
                if (text[j] == '\\') j += 1;
            }
            j = @min(j + 1, text.len);
            if (space and out.items.len > 0) try out.append(arena, ' ');
            space = false;
            try out.appendSlice(arena, text[i..j]);
            i = j;
            continue;
        }
        if (std.mem.startsWith(u8, text[i..], "//")) break;
        if (std.mem.startsWith(u8, text[i..], "/*")) {
            i = if (std.mem.indexOfPos(u8, text, i + 2, "*/")) |e| e + 2 else text.len;
            space = true;
            continue;
        }
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == '\\') {
            space = true;
            i += 1;
            continue;
        }
        // `# define` -> `#define`
        if (space and out.items.len > 0 and !(out.items.len == 1 and out.items[0] == '#')) try out.append(arena, ' ');
        space = false;
        try out.append(arena, c);
        i += 1;
    }
    if (out.items.len > 160) {
        out.shrinkRetainingCapacity(157);
        try out.appendSlice(arena, "...");
    }
    return out.items;
}

// ── tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

fn findSym(file: *const File, name: []const u8, kind: Kind) ?Symbol {
    for (file.symbols) |s| if (s.kind == kind and std.mem.eql(u8, s.name, name)) return s;
    return null;
}

fn expectSym(file: *const File, name: []const u8, kind: Kind, signature: []const u8) !Symbol {
    const s = findSym(file, name, kind) orelse {
        for (file.symbols) |x| std.debug.print("  {s} {s}: {s}\n", .{ @tagName(x.kind), x.name, x.signature });
        std.debug.print("missing {s} {s}\n", .{ @tagName(kind), name });
        return error.TestExpectedEqual;
    };
    try testing.expectEqualStrings(signature, s.signature);
    return s;
}

test "functions: prototypes, definitions, attributes and macro specifiers" {
    const f = try File.parse(testing.allocator,
        \\#include "lib.h"
        \\#include <stdio.h>
        \\int add(int a, int b);
        \\static inline const char *
        \\name_of(int id) { if (id) { return "}"; } return "{"; }
        \\API_EXPORT(1) void exported(void) __attribute__((noreturn));
        \\void (*signal(int sig, void (*func)(int)))(int);
        \\int main(int argc, char **argv) {
        \\    return add(1, 2);
        \\}
    );
    defer f.destroy();
    const add = try expectSym(f, "add", .function, "int add(int a, int b)");
    try testing.expect(!add.definition);
    const n = try expectSym(f, "name_of", .function, "static inline const char *name_of(int id)");
    try testing.expect(n.definition);
    try testing.expect(n.body != null);
    _ = try expectSym(f, "exported", .function, "API_EXPORT(1) void exported(void) __attribute__((noreturn))");
    _ = try expectSym(f, "signal", .function, "void (*signal(int sig, void (*func)(int)))(int)");
    const m = try expectSym(f, "main", .function, "int main(int argc, char **argv)");
    try testing.expect(m.definition);
    try testing.expectEqual(@as(usize, 5), f.symbols.len);
    try testing.expectEqual(@as(usize, 2), f.includes.len);
    try testing.expectEqualStrings("lib.h", f.includes[0].path);
    try testing.expect(!f.includes[0].angled);
    try testing.expect(f.includes[1].angled);
}

test "variables, typedefs and function-pointer typedefs" {
    const f = try File.parse(testing.allocator,
        \\extern int counter;
        \\static const char *names[4] = { "a", "b" }, *other;
        \\typedef int (*callback_t)(void *ctx, int n);
        \\typedef void handler_fn(int);
        \\typedef unsigned long size_type, *size_ptr;
        \\int (*table[3])(void);
    );
    defer f.destroy();
    try testing.expect(!(try expectSym(f, "counter", .variable, "extern int counter")).definition);
    try testing.expect((try expectSym(f, "names", .variable, "static const char *names[4]")).definition);
    _ = try expectSym(f, "other", .variable, "static const char *other");
    _ = try expectSym(f, "callback_t", .typedef, "typedef int (*callback_t)(void *ctx, int n)");
    _ = try expectSym(f, "handler_fn", .typedef, "typedef void handler_fn(int)");
    _ = try expectSym(f, "size_type", .typedef, "typedef unsigned long size_type");
    _ = try expectSym(f, "size_ptr", .typedef, "typedef unsigned long *size_ptr");
    _ = try expectSym(f, "table", .variable, "int (*table[3])(void)");
    try testing.expectEqual(@as(usize, 8), f.symbols.len);
}

test "nested aggregates, members and enum constants" {
    const f = try File.parse(testing.allocator,
        \\struct Outer {
        \\    int x, y; // the coordinates
        \\    struct Inner { char c; } inner;
        \\    union { int i; float fl; };
        \\    void (*cb)(int);
        \\    unsigned flag : 1;
        \\};
        \\typedef struct { int w; } Size;
        \\typedef struct Node { struct Node *next; } Node;
        \\enum Color { RED, GREEN = 2, BLUE = (1 << 2), };
    );
    defer f.destroy();
    const outer = try expectSym(f, "Outer", .@"struct", "struct Outer");
    try testing.expect(outer.tag and outer.definition);
    try testing.expect(std.mem.startsWith(u8, outer.source_text.?, "struct Outer {"));
    const outer_idx: u32 = 0;
    const x = try expectSym(f, "x", .field, "int x");
    try testing.expectEqual(@as(?u32, outer_idx), x.parent);
    _ = try expectSym(f, "y", .field, "int y");
    const inner = try expectSym(f, "Inner", .@"struct", "struct Inner");
    try testing.expectEqual(@as(?u32, outer_idx), inner.parent);
    _ = try expectSym(f, "c", .field, "char c");
    _ = try expectSym(f, "inner", .field, "struct Inner { ... } inner");
    const anon = try expectSym(f, "(anonymous union)", .@"union", "union");
    _ = anon;
    _ = try expectSym(f, "fl", .field, "float fl");
    _ = try expectSym(f, "cb", .field, "void (*cb)(int)");
    _ = try expectSym(f, "flag", .field, "unsigned flag");
    const size = try expectSym(f, "Size", .@"struct", "typedef struct Size");
    try testing.expect(!size.tag);
    try testing.expect(findSym(f, "Size", .typedef) == null);
    _ = try expectSym(f, "w", .field, "int w");
    try testing.expect((try expectSym(f, "Node", .@"struct", "struct Node")).tag);
    _ = try expectSym(f, "Node", .typedef, "typedef struct Node { ... } Node");
    _ = try expectSym(f, "next", .field, "struct Node *next");
    _ = try expectSym(f, "Color", .@"enum", "enum Color");
    _ = try expectSym(f, "RED", .enum_member, "RED");
    _ = try expectSym(f, "GREEN", .enum_member, "GREEN = 2");
    _ = try expectSym(f, "BLUE", .enum_member, "BLUE = (1 << 2)");
}

test "macros with continuations, comments containing braces, strings with //" {
    const f = try File.parse(testing.allocator,
        \\/* a { brace in a comment */
        \\#define MAX(a, b) \
        \\    ((a) > (b) ? (a) : (b))
        \\#define URL "http://example.com" // not part of it
        \\#  define EMPTY
        \\// } another
        \\const char *url = "http://x"; int after;
    );
    defer f.destroy();
    const max = try expectSym(f, "MAX", .macro, "#define MAX(a, b) ((a) > (b) ? (a) : (b))");
    try testing.expectEqualStrings("#define MAX(a, b) \\\n    ((a) > (b) ? (a) : (b))", max.source_text.?);
    _ = try expectSym(f, "URL", .macro, "#define URL \"http://example.com\"");
    _ = try expectSym(f, "EMPTY", .macro, "#define EMPTY");
    _ = try expectSym(f, "url", .variable, "const char *url");
    _ = try expectSym(f, "after", .variable, "int after");
}

test "preprocessor branches are all indexed; extern C and junk are skipped" {
    const f = try File.parse(testing.allocator,
        \\#ifdef __cplusplus
        \\extern "C" {
        \\#endif
        \\#if defined(_WIN32)
        \\int platform(void) {
        \\#else
        \\int platform(int flags) {
        \\#endif
        \\    return 0;
        \\}
        \\_Static_assert(sizeof(int) == 4, "int");
        \\DECLARE_LIST(int)
        \\int listed;
        \\#ifdef __cplusplus
        \\}
        \\#endif
        \\int last;
    );
    defer f.destroy();
    // Brace matching follows the first branch: one `platform`, and the
    // declarations after its body are still found.
    _ = try expectSym(f, "platform", .function, "int platform(void)");
    var platforms: usize = 0;
    for (f.symbols) |s| if (std.mem.eql(u8, s.name, "platform")) {
        platforms += 1;
    };
    try testing.expectEqual(@as(usize, 1), platforms);
    _ = try expectSym(f, "listed", .variable, "DECLARE_LIST(int) int listed");
    _ = try expectSym(f, "last", .variable, "int last");
}

test "doc comments: leading blocks, line runs and trailing comments" {
    const a = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const f = try File.parse(a,
        \\int unrelated; // not a doc for add
        \\/**
        \\ * Add two numbers.
        \\ * Returns the sum.
        \\ */
        \\int add(int a, int b);
        \\
        \\// First line.
        \\// Second line.
        \\int sub(int a, int b);
        \\
        \\// Detached.
        \\
        \\int mul(int a, int b);
        \\struct P { int x; /* the x */ };
    );
    defer f.destroy();
    const aa = arena.allocator();
    try testing.expectEqualStrings("Add two numbers.\nReturns the sum.", (try f.docComment(aa, findSym(f, "add", .function).?)).?);
    try testing.expectEqualStrings("First line.\nSecond line.", (try f.docComment(aa, findSym(f, "sub", .function).?)).?);
    try testing.expectEqual(@as(?[]const u8, null), try f.docComment(aa, findSym(f, "mul", .function).?));
    try testing.expectEqualStrings("not a doc for add", (try f.docComment(aa, findSym(f, "unrelated", .variable).?)).?);
    try testing.expectEqualStrings("the x", (try f.docComment(aa, findSym(f, "x", .field).?)).?);
}

test "local scope: parameters and locals" {
    const a = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const src =
        \\int total;
        \\int sum(const int *items, int count) {
        \\    int total = 0, i;
        \\    for (i = 0; i < count; i++) total += items[i];
        \\    return total;
        \\}
    ;
    const f = try File.parse(a, src);
    defer f.destroy();
    const ret = std.mem.lastIndexOf(u8, src, "total").?;
    const id = f.identifierAt(@intCast(ret + 2)).?;
    try testing.expectEqualStrings("total", id.text(src));
    const local = (try f.findLocal(arena.allocator(), id.token.?)).?;
    try testing.expectEqual(@as(u32, @intCast(std.mem.indexOf(u8, src, "total = 0").?)), local.name_start);
    try testing.expectEqualStrings("int total", local.signature);

    const i_use = f.identifierAt(@intCast(std.mem.indexOf(u8, src, "i < count").?)).?;
    const i_decl = (try f.findLocal(arena.allocator(), i_use.token.?)).?;
    try testing.expectEqual(@as(u32, @intCast(std.mem.indexOf(u8, src, "i;").?)), i_decl.name_start);

    const count_use = f.identifierAt(@intCast(std.mem.indexOf(u8, src, "count;").?)).?;
    const param = (try f.findLocal(arena.allocator(), count_use.token.?)).?;
    try testing.expectEqualStrings("int count", param.signature);
    const items_use = f.identifierAt(@intCast(std.mem.indexOf(u8, src, "items[i]").?)).?;
    try testing.expectEqualStrings("const int *items", (try f.findLocal(arena.allocator(), items_use.token.?)).?.signature);

    // A pointer-to-function local keeps its whole declarator.
    const fp_src = "int f(void) { int (*fp)(int a, int b) = 0; return fp(1, 2); }";
    const fp_file = try File.parse(a, fp_src);
    defer fp_file.destroy();
    const fp_use = fp_file.identifierAt(@intCast(std.mem.lastIndexOf(u8, fp_src, "fp").?)).?;
    const fp = (try fp_file.findLocal(arena.allocator(), fp_use.token.?)).?;
    try testing.expectEqualStrings("int (*fp)(int a, int b)", fp.signature);
    // A call through a dereferenced pointer is not a declaration.
    const call_src = "int f(int (*g)(int)) { (*g)(1); return 0; }";
    const call_file = try File.parse(a, call_src);
    defer call_file.destroy();
    const g_use = call_file.identifierAt(@intCast(std.mem.lastIndexOf(u8, call_src, "g)").?)).?;
    try testing.expectEqualStrings("int (*g)(int)", (try call_file.findLocal(arena.allocator(), g_use.token.?)).?.signature);

    // Globals are not locals.
    const g = f.identifierAt(1).?;
    try testing.expectEqual(@as(?Local, null), try f.findLocal(arena.allocator(), g.token.?));
    // Inside a string or comment there is no identifier.
    try testing.expect(f.identifierAt(@intCast(std.mem.indexOf(u8, src, "sum").?)) != null);
}

test "typeof, typeof_unqual and _Atomic specifiers: globals, parameters and locals" {
    const a = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const src =
        \\const int limit = 10;
        \\typeof_unqual(limit) counter;
        \\__typeof_unqual__(limit) other = 3;
        \\__typeof__(limit) third;
        \\_Atomic(int) atom;
        \\int f(typeof_unqual(limit) pb, __typeof_unqual__(pb) *pc) {
        \\    typeof_unqual(limit) local = 1;
        \\    __typeof_unqual__(local) second = local, third_l;
        \\    _Atomic(long) an = 0;
        \\    typeof(int (*)(void)) fp = 0;
        \\    __attribute__((unused)) int quiet = 0;
        \\    _Pragma("once") stray = 1;
        \\    return local + second + third_l + pb + *pc + an + quiet + stray;
        \\}
    ;
    const f = try File.parse(a, src);
    defer f.destroy();
    _ = try expectSym(f, "counter", .variable, "typeof_unqual(limit) counter");
    _ = try expectSym(f, "other", .variable, "__typeof_unqual__(limit) other");
    _ = try expectSym(f, "third", .variable, "__typeof__(limit) third");
    _ = try expectSym(f, "atom", .variable, "_Atomic(int) atom");
    _ = try expectSym(f, "f", .function, "int f(typeof_unqual(limit) pb, __typeof_unqual__(pb) *pc)");

    const ret = std.mem.indexOf(u8, src, "return").?;
    const Case = struct { []const u8, ?[]const u8 };
    const cases = [_]Case{
        .{ "local", "typeof_unqual(limit) local" },
        .{ "second", "__typeof_unqual__(local) second" },
        .{ "third_l", "__typeof_unqual__(local) second = local, third_l" },
        .{ "an", "_Atomic(long) an" },
        .{ "quiet", "__attribute__((unused)) int quiet" },
        .{ "pb", "typeof_unqual(limit) pb" },
        .{ "pc", "__typeof_unqual__(pb) *pc" },
        // `_Pragma(...)` before an assignment declares nothing.
        .{ "stray", null },
    };
    for (cases) |c| {
        const use = std.mem.indexOfPos(u8, src, ret, c[0]).?;
        const id = f.identifierAt(@intCast(use)).?;
        const local = try f.findLocal(arena.allocator(), id.token.?);
        if (c[1]) |sig| {
            try testing.expectEqualStrings(sig, local.?.signature);
        } else try testing.expectEqual(@as(?Local, null), local);
    }
    const fp_use = std.mem.indexOf(u8, src, "fp = 0").?;
    const fp_tok = f.identifierAt(@intCast(fp_use)).?.token.?;
    try testing.expect(f.localDeclStart(fp_tok, f.tokenStartingAt(@intCast(std.mem.indexOf(u8, src, "{").?)).?) != null);
}

test "localDeclStart: call arguments are not declarators" {
    const src = "void f(int w) { short *d; d = (short *) g(w * H, K, 0); c(unsigned short, w); for (int i = 0, j; ; ) {} }";
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const f = try File.parse(arena.allocator(), src);
    const lower = f.tokenStartingAt(@intCast(std.mem.indexOf(u8, src, "{").?)).?;
    const k = f.identifierAt(@intCast(std.mem.indexOf(u8, src, "K,").?)).?.token.?;
    try testing.expectEqual(@as(?u32, null), f.localDeclStart(k, lower));
    const h = f.identifierAt(@intCast(std.mem.indexOf(u8, src, "H,").?)).?.token.?;
    try testing.expectEqual(@as(?u32, null), f.localDeclStart(h, lower));
    const sh = f.identifierAt(@intCast(std.mem.indexOf(u8, src, "short,").?)).?.token.?;
    try testing.expectEqual(@as(?u32, null), f.localDeclStart(sh, lower));
    const i = f.identifierAt(@intCast(std.mem.indexOf(u8, src, "i =").?)).?.token.?;
    try testing.expect(f.localDeclStart(i, lower) != null);
    const j = f.identifierAt(@intCast(std.mem.indexOf(u8, src, "j;").?)).?.token.?;
    try testing.expect(f.localDeclStart(j, lower) != null);
}

test "identifierAt rejects comments and literals" {
    const src = "int a; // b c\nchar *s = \"d e\";";
    const f = try File.parse(testing.allocator, src);
    defer f.destroy();
    try testing.expect(f.identifierAt(@intCast(std.mem.indexOf(u8, src, "b c").?)) == null);
    try testing.expect(f.identifierAt(@intCast(std.mem.indexOf(u8, src, "d e").?)) == null);
    // Cursor just past an identifier still finds it.
    const after_a = f.identifierAt(5).?;
    try testing.expectEqualStrings("a", after_a.text(src));
}
