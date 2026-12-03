//! What the native rules look at: one file's tokens (src/cparse), its
//! declarations, matched brackets, joined operators, and a statement tree
//! for every function body. Like the rest of cparse this is tolerant, not a
//! parser: macros are not expanded, every `#if` branch is tokenized, and
//! bracket matching follows only the first branch of a conditional (the
//! language server's rule), so `#if A { #else { #endif` still balances.

const std = @import("std");
const cparse = @import("cparse");
const ctoken = cparse.ctoken;
const csyntax = cparse.csyntax;

pub const Token = ctoken.Token;
pub const Symbol = csyntax.Symbol;

/// No token / no statement.
pub const none: u32 = std.math.maxInt(u32);

pub const StmtKind = enum {
    compound,
    @"if",
    @"for",
    @"while",
    do,
    @"switch",
    case,
    default,
    label,
    @"return",
    @"break",
    @"continue",
    goto,
    null,
    /// Expression statements, declarations, anything else.
    other,
};

/// One statement of a function body. Token indices are into
/// `Source.toks`; statement indices into the function's `stmts`.
pub const Stmt = struct {
    kind: StmtKind,
    first: u32,
    last: u32,
    /// `(` and `)` of the condition (if, while, switch, do-while) or the
    /// `for` header.
    cond_open: u32 = none,
    cond_close: u32 = none,
    /// The then-branch, loop or switch body, or a label's statement.
    body: u32 = none,
    else_tok: u32 = none,
    else_body: u32 = none,
    parent: u32 = none,
    /// A direct child of a compound statement (not a label's statement or
    /// a control statement's unbraced body), as clang's AST has it.
    direct: bool = false,
};

pub const Function = struct {
    sym: *const Symbol,
    /// `stmts[0]` is the body.
    stmts: []Stmt,
};

/// 0-based, inclusive lines the preprocessor skips (`#if 0`, a false
/// `#ifdef`), as the compiler saw them.
pub const LineRange = struct { first: u32, last: u32 };

pub const Source = struct {
    arena: std.mem.Allocator,
    path: []const u8,
    text: []const u8,
    file: *csyntax.File,
    toks: []const Token,
    /// For each bracket token, the index of its partner; `none` otherwise.
    match: []u32,
    /// For each punctuator token, the index of the first token of the
    /// operator it belongs to (`=` `=` -> `==`), and its length in tokens.
    op_start: []u32,
    op_len: []u8,
    functions: []Function,
    is_header: bool,
    /// Per token: on a line the compiler skipped (see `markInactive`).
    /// Null when nothing is known to be inactive.
    dead: ?[]bool = null,

    /// Record which tokens lie in `ranges` (from the compiler), so uses
    /// there don't count (`isDead`).
    pub fn markInactive(self: *Source, ranges: []const LineRange) !void {
        if (ranges.len == 0) return;
        const dead = try self.arena.alloc(bool, self.toks.len);
        for (self.toks, dead) |t, *d| {
            const line = self.file.lines.lineOf(t.start);
            d.* = for (ranges) |r| {
                if (line >= r.first and line <= r.last) break true;
            } else false;
        }
        self.dead = dead;
    }

    pub fn isDead(self: *const Source, i: u32) bool {
        const d = self.dead orelse return false;
        return d[i];
    }

    /// Analyse `text`; everything lives in `arena`.
    pub fn init(arena: std.mem.Allocator, path: []const u8, text: []const u8) !Source {
        const file = try csyntax.File.parse(arena, text);
        const toks = file.tokens;
        var self: Source = .{
            .arena = arena,
            .path = path,
            .text = file.text,
            .file = file,
            .toks = toks,
            .match = try arena.alloc(u32, toks.len),
            .op_start = try arena.alloc(u32, toks.len),
            .op_len = try arena.alloc(u8, toks.len),
            .functions = &.{},
            .is_header = isHeaderPath(path),
        };
        try self.matchBrackets();
        self.joinOperators();
        var funcs: std.ArrayList(Function) = .empty;
        for (file.symbols) |*sym| {
            if (sym.kind != .function) continue;
            const body = sym.body orelse continue;
            if (self.match[body[0]] != body[1]) continue;
            var b: Builder = .{ .src = &self, .stmts = .empty };
            _ = try b.stmt(body[0], body[1] + 1, none, false);
            try funcs.append(arena, .{ .sym = sym, .stmts = b.stmts.items });
        }
        self.functions = funcs.items;
        return self;
    }

    pub fn tokText(self: *const Source, i: u32) []const u8 {
        return self.toks[i].text(self.text);
    }

    pub fn isWord(self: *const Source, i: u32, w: []const u8) bool {
        return i < self.toks.len and self.toks[i].kind == .identifier and std.mem.eql(u8, self.tokText(i), w);
    }

    pub fn isPunct(self: *const Source, i: u32, c: u8) bool {
        return i < self.toks.len and self.toks[i].isPunct(self.text, c) and self.op_len[i] == 1;
    }

    pub fn isIdent(self: *const Source, i: u32) bool {
        return i < self.toks.len and self.toks[i].kind == .identifier;
    }

    /// The next token that is not a preprocessor line, or `none`.
    pub fn next(self: *const Source, i: u32) u32 {
        if (i == none) return none;
        var j = i + 1;
        while (j < self.toks.len) : (j += 1) if (self.toks[j].kind != .directive) return j;
        return none;
    }

    pub fn prev(self: *const Source, i: u32) u32 {
        if (i == none) return none;
        var j = i;
        while (j > 0) {
            j -= 1;
            if (self.toks[j].kind != .directive) return j;
        }
        return none;
    }

    /// The operator starting at token `i` (`==`, `<<=`, `&&`, `->`, ...),
    /// or the token's own text.
    pub fn op(self: *const Source, i: u32) []const u8 {
        if (i == none or i >= self.toks.len) return "";
        if (self.toks[i].kind != .punct) return self.tokText(i);
        const s = self.op_start[i];
        const last = s + self.op_len[s] - 1;
        return self.text[self.toks[s].start..self.toks[last].end];
    }

    /// The last token of the operator starting at `i`.
    pub fn opLast(self: *const Source, i: u32) u32 {
        if (self.toks[i].kind != .punct) return i;
        return self.op_start[i] + self.op_len[self.op_start[i]] - 1;
    }

    /// The first token of the operator that ends at `i`.
    pub fn opFirst(self: *const Source, i: u32) u32 {
        if (i == none or self.toks[i].kind != .punct) return i;
        return self.op_start[i];
    }

    pub fn isOp(self: *const Source, i: u32, o: []const u8) bool {
        return i != none and i < self.toks.len and self.toks[i].kind == .punct and
            self.op_start[i] == i and std.mem.eql(u8, self.op(i), o);
    }

    /// The token after the operator starting at `i`.
    pub fn nextAfterOp(self: *const Source, i: u32) u32 {
        return self.next(self.opLast(i));
    }

    /// The token before the operator ending at `i`.
    pub fn prevBeforeOp(self: *const Source, i: u32) u32 {
        return self.prev(self.opFirst(i));
    }

    /// 1-based line and byte column of `off`.
    pub fn lineCol(self: *const Source, off: u32) struct { line: u32, col: u32 } {
        const line = self.file.lines.lineOf(off);
        return .{ .line = line + 1, .col = off - self.file.lines.starts[line] + 1 };
    }

    pub fn lineOfTok(self: *const Source, i: u32) u32 {
        return self.file.lines.lineOf(self.toks[i].start);
    }

    /// 1-based column of the token's first byte.
    pub fn colOfTok(self: *const Source, i: u32) u32 {
        return self.lineCol(self.toks[i].start).col;
    }

    /// Is there any preprocessor line among the tokens strictly between
    /// `a` and `b`?
    pub fn anyDirectiveBetween(self: *const Source, a: u32, b: u32) bool {
        var j = a + 1;
        while (j < b and j < self.toks.len) : (j += 1) if (self.toks[j].kind == .directive) return true;
        return false;
    }

    /// Is there a preprocessor line among the tokens strictly between `a`
    /// and `b`, whose directive name is one of `names`?
    pub fn directiveBetween(self: *const Source, a: u32, b: u32, names: []const []const u8) bool {
        var j = a + 1;
        while (j < b and j < self.toks.len) : (j += 1) {
            if (self.toks[j].kind != .directive) continue;
            const name = csyntax.directiveName(self.tokText(j));
            for (names) |n| if (std.mem.eql(u8, n, name)) return true;
        }
        return false;
    }

    fn matchBrackets(self: *Source) !void {
        @memset(self.match, none);
        const arena = self.arena;
        var stack: std.ArrayList(u32) = .empty;
        // Per open `#if`: the stack when it started, and after its first
        // branch (once an `#else`/`#elif` was seen).
        const Cond = struct { at_if: []u32, after_first: ?[]u32 = null };
        var conds: std.ArrayList(Cond) = .empty;
        for (self.toks, 0..) |t, idx| {
            const i: u32 = @intCast(idx);
            switch (t.kind) {
                .directive => {
                    const name = csyntax.directiveName(t.text(self.text));
                    if (std.mem.startsWith(u8, name, "if")) {
                        try conds.append(arena, .{ .at_if = try arena.dupe(u32, stack.items) });
                    } else if (std.mem.eql(u8, name, "else") or std.mem.startsWith(u8, name, "elif")) {
                        if (conds.items.len == 0) continue;
                        const c = &conds.items[conds.items.len - 1];
                        if (c.after_first == null) c.after_first = try arena.dupe(u32, stack.items);
                        stack.clearRetainingCapacity();
                        try stack.appendSlice(arena, c.at_if);
                    } else if (std.mem.eql(u8, name, "endif")) {
                        const c = conds.pop() orelse continue;
                        if (c.after_first) |after| {
                            stack.clearRetainingCapacity();
                            try stack.appendSlice(arena, after);
                        }
                    }
                },
                .punct => {
                    if (t.end - t.start != 1) continue;
                    const c = self.text[t.start];
                    switch (c) {
                        '(', '[', '{' => try stack.append(arena, i),
                        ')', ']', '}' => {
                            const open: u8 = switch (c) {
                                ')' => '(',
                                ']' => '[',
                                else => '{',
                            };
                            // Pop to the nearest opener of the same kind; a
                            // `}` closes any unclosed `(`/`[` inside it.
                            var k = stack.items.len;
                            while (k > 0) {
                                k -= 1;
                                const o = stack.items[k];
                                if (self.text[self.toks[o].start] == open) {
                                    // A later `#if` branch closing the same
                                    // opener keeps the first branch's partner.
                                    if (self.match[o] == none) self.match[o] = i;
                                    self.match[i] = o;
                                    stack.items.len = k;
                                    break;
                                }
                                if (c != '}') break;
                            }
                        },
                        else => {},
                    }
                },
                else => {},
            }
        }
    }

    fn joinOperators(self: *Source) void {
        const ops3 = [_][]const u8{ "<<=", ">>=" };
        const ops2 = [_][]const u8{ "++", "--", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||", "+=", "-=", "*=", "/=", "%=", "&=", "^=", "|=", "##" };
        var i: u32 = 0;
        const n: u32 = @intCast(self.toks.len);
        while (i < n) {
            self.op_start[i] = i;
            self.op_len[i] = 1;
            if (self.toks[i].kind != .punct or self.toks[i].end - self.toks[i].start != 1) {
                i += 1;
                continue;
            }
            var len: u32 = 1;
            const adj = struct {
                fn f(s: *const Source, a: u32, count: u32) bool {
                    var k: u32 = 0;
                    while (k + 1 < count) : (k += 1) {
                        if (a + k + 1 >= s.toks.len) return false;
                        const x = s.toks[a + k];
                        const y = s.toks[a + k + 1];
                        if (y.kind != .punct or y.end - y.start != 1 or x.end != y.start) return false;
                    }
                    return true;
                }
            }.f;
            if (adj(self, i, 3)) {
                const s = self.text[self.toks[i].start .. self.toks[i].start + 3];
                for (ops3) |o| if (std.mem.eql(u8, s, o)) {
                    len = 3;
                };
            }
            if (len == 1 and adj(self, i, 2)) {
                const s = self.text[self.toks[i].start .. self.toks[i].start + 2];
                for (ops2) |o| if (std.mem.eql(u8, s, o)) {
                    len = 2;
                };
            }
            var k: u32 = 0;
            while (k < len) : (k += 1) {
                self.op_start[i + k] = i;
                self.op_len[i + k] = @intCast(len);
            }
            i += len;
        }
    }
};

pub fn isHeaderPath(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    return std.ascii.eqlIgnoreCase(ext, ".h") or std.ascii.eqlIgnoreCase(ext, ".hh") or
        std.ascii.eqlIgnoreCase(ext, ".hpp") or std.ascii.eqlIgnoreCase(ext, ".inc");
}

/// tcc's keywords (C99, the C11 words and the GNU spellings): words that
/// are not names. `bool` is a name in C99 (a `<stdbool.h>` macro).
pub fn isKeyword(w: []const u8) bool {
    return csyntax.isTccKeyword(w);
}

/// Builds the statement tree of one function body.
const Builder = struct {
    src: *const Source,
    stmts: std.ArrayList(Stmt),

    fn add(self: *Builder, s: Stmt) !u32 {
        try self.stmts.append(self.src.arena, s);
        return @intCast(self.stmts.items.len - 1);
    }

    /// Parse the statement starting at token `i` (before `limit`). Returns
    /// its index, or `none` when there is no statement before `limit`.
    fn stmt(self: *Builder, i_in: u32, limit: u32, parent: u32, direct: bool) error{OutOfMemory}!u32 {
        const src = self.src;
        var i = i_in;
        if (i < src.toks.len and src.toks[i].kind == .directive) i = src.next(i);
        if (i == none or i >= limit) return none;
        const idx = try self.add(.{ .kind = .other, .first = i, .last = i, .parent = parent, .direct = direct });
        const t = src.toks[i];
        if (src.isPunct(i, '{')) {
            const close = src.match[i];
            if (close == none or close >= limit) {
                // Unbalanced (an `#if` branch opened it): a one-token
                // statement, so the rest still parses.
                return idx;
            }
            self.stmts.items[idx].kind = .compound;
            self.stmts.items[idx].last = close;
            var j = src.next(i);
            while (j != none and j < close) {
                const c = try self.stmt(j, close, idx, true);
                if (c == none) break;
                j = src.next(self.stmts.items[c].last);
            }
            return idx;
        }
        if (src.isPunct(i, ';')) {
            self.stmts.items[idx].kind = .null;
            return idx;
        }
        if (t.kind == .identifier) {
            const w = src.tokText(i);
            const n = src.next(i);
            if (std.mem.eql(u8, w, "if") or std.mem.eql(u8, w, "while") or std.mem.eql(u8, w, "for") or std.mem.eql(u8, w, "switch")) {
                if (src.isPunct(n, '(') and src.match[n] != none and src.match[n] < limit) {
                    const close = src.match[n];
                    const kind: StmtKind = if (w[0] == 'i') .@"if" else if (w[0] == 'w') .@"while" else if (w[0] == 'f') .@"for" else .@"switch";
                    self.stmts.items[idx].kind = kind;
                    self.stmts.items[idx].cond_open = n;
                    self.stmts.items[idx].cond_close = close;
                    self.stmts.items[idx].last = close;
                    const body = try self.stmt(src.next(close), limit, idx, false);
                    self.stmts.items[idx].body = body;
                    if (body == none) return idx;
                    self.stmts.items[idx].last = self.stmts.items[body].last;
                    if (kind == .@"if") {
                        const e = src.next(self.stmts.items[body].last);
                        if (e != none and e < limit and src.isWord(e, "else")) {
                            self.stmts.items[idx].else_tok = e;
                            self.stmts.items[idx].last = e;
                            const eb = try self.stmt(src.next(e), limit, idx, false);
                            self.stmts.items[idx].else_body = eb;
                            if (eb != none) self.stmts.items[idx].last = self.stmts.items[eb].last;
                        }
                    }
                    return idx;
                }
            } else if (std.mem.eql(u8, w, "do")) {
                self.stmts.items[idx].kind = .do;
                const body = try self.stmt(n, limit, idx, false);
                self.stmts.items[idx].body = body;
                if (body == none) return idx;
                self.stmts.items[idx].last = self.stmts.items[body].last;
                const wh = src.next(self.stmts.items[body].last);
                if (wh != none and wh < limit and src.isWord(wh, "while")) {
                    const open = src.next(wh);
                    if (src.isPunct(open, '(') and src.match[open] != none and src.match[open] < limit) {
                        self.stmts.items[idx].cond_open = open;
                        self.stmts.items[idx].cond_close = src.match[open];
                        self.stmts.items[idx].last = src.match[open];
                        const semi = src.next(src.match[open]);
                        if (semi != none and semi < limit and src.isPunct(semi, ';')) self.stmts.items[idx].last = semi;
                    }
                }
                return idx;
            } else if (std.mem.eql(u8, w, "case") or (std.mem.eql(u8, w, "default") and src.isPunct(n, ':')) or
                (!isKeyword(w) and src.isPunct(n, ':') and !src.isOp(src.next(n), ":")))
            {
                const kind: StmtKind = if (w[0] == 'c' and std.mem.eql(u8, w, "case")) .case else if (std.mem.eql(u8, w, "default")) .default else .label;
                const colon = labelColon(src, i, limit);
                if (colon == none) return self.finishOther(idx, i, limit);
                self.stmts.items[idx].kind = kind;
                self.stmts.items[idx].last = colon;
                const after = src.next(colon);
                // `case X: }` ends the block without a statement.
                if (after == none or after >= limit or src.isPunct(after, '}')) return idx;
                const body = try self.stmt(after, limit, idx, false);
                self.stmts.items[idx].body = body;
                if (body != none) self.stmts.items[idx].last = self.stmts.items[body].last;
                return idx;
            } else if (std.mem.eql(u8, w, "return") or std.mem.eql(u8, w, "break") or std.mem.eql(u8, w, "continue") or std.mem.eql(u8, w, "goto")) {
                self.stmts.items[idx].kind = if (w[0] == 'r') .@"return" else if (w[0] == 'b') .@"break" else if (w[0] == 'c') .@"continue" else .goto;
                return self.finishOther(idx, i, limit);
            } else if (std.mem.eql(u8, w, "else")) {
                // A stray `else` (its `if` is in another `#if` branch).
                const body = try self.stmt(n, limit, idx, false);
                self.stmts.items[idx].body = body;
                if (body != none) self.stmts.items[idx].last = self.stmts.items[body].last;
                return idx;
            }
        }
        return self.finishOther(idx, i, limit);
    }

    fn finishOther(self: *Builder, idx: u32, i: u32, limit: u32) u32 {
        self.stmts.items[idx].last = statementEnd(self.src, i, limit);
        return idx;
    }
};

/// The `:` ending the label or `case` that starts at `i`, or `none`.
fn labelColon(src: *const Source, i: u32, limit: u32) u32 {
    var j = src.next(i);
    var ternary: u32 = 0;
    while (j != none and j < limit) : (j = src.next(j)) {
        if (src.isPunct(j, '(') or src.isPunct(j, '[')) {
            j = src.match[j];
            if (j == none) return none;
            continue;
        }
        if (src.isPunct(j, '?')) ternary += 1;
        if (src.isPunct(j, ':')) {
            if (ternary == 0) return j;
            ternary -= 1;
        }
        if (src.isPunct(j, ';') or src.isPunct(j, '{') or src.isPunct(j, '}')) return none;
    }
    return none;
}

/// The last token of the expression statement or declaration starting at
/// `i`: its `;`, or the `}` of a macro block (`FOREACH(x) { ... }`), or
/// the token before the enclosing block's `}`.
pub fn statementEnd(src: *const Source, i: u32, limit: u32) u32 {
    var j = i;
    var last = i;
    while (j != none and j < limit) {
        if (src.isPunct(j, ';')) return j;
        if (src.isPunct(j, '(') or src.isPunct(j, '[')) {
            const m = src.match[j];
            if (m == none or m >= limit) return last;
            last = m;
            j = src.next(m);
            continue;
        }
        if (src.isPunct(j, '{')) {
            const m = src.match[j];
            if (m == none or m >= limit) return last;
            const p = src.prev(j);
            if (p != none and src.isPunct(p, ')') and src.match[p] != none) {
                const before = src.prev(src.match[p]);
                if (before != none and src.isIdent(before) and !isKeyword(src.tokText(before))) return m;
            }
            last = m;
            j = src.next(m);
            continue;
        }
        if (src.isPunct(j, '}')) return last;
        last = j;
        j = src.next(j);
    }
    return last;
}

// ── tests ───────────────────────────────────────────────────────────────────

test "operators, brackets across #if, statement tree" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\int f(int a) {
        \\#if X
        \\    if (a == 1) {
        \\#else
        \\    if (a <<= 2) {
        \\#endif
        \\        a++;
        \\    } else if (a) return 1; else { a--; }
        \\    do { a--; } while (a > 0);
        \\    switch (a) { case 1: x: break; default: ; }
        \\    FOREACH(a) { a = 2; }
        \\    return a;
        \\}
    ;
    const src = try Source.init(arena, "t.c", text);
    try std.testing.expectEqual(@as(usize, 1), src.functions.len);
    const stmts = src.functions[0].stmts;
    try std.testing.expectEqual(StmtKind.compound, stmts[0].kind);
    var kinds: std.ArrayList(StmtKind) = .empty;
    for (stmts) |s| if (s.parent == 0) try kinds.append(arena, s.kind);
    try std.testing.expectEqualSlices(StmtKind, &.{ .@"if", .do, .@"switch", .other, .@"return" }, kinds.items);
    // `==` and `<<=` are joined.
    var saw: u32 = 0;
    for (0..src.toks.len) |k| {
        if (src.isOp(@intCast(k), "==")) saw += 1;
        if (src.isOp(@intCast(k), "<<=")) saw += 1;
    }
    try std.testing.expectEqual(@as(u32, 2), saw);
    const if_stmt = stmts[1];
    try std.testing.expect(if_stmt.else_tok != none);
    try std.testing.expectEqual(StmtKind.@"if", stmts[if_stmt.else_body].kind);
}
