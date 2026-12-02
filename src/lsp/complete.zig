//! textDocument/completion for the native `mc lsp`. Runs on the cached
//! parses of index.zig (an open buffer is reparsed at most once per
//! version) and never compiles anything, so it can answer every keystroke.
//!
//! What is offered depends on the text before the cursor (`site`):
//! - identifiers: locals and parameters of the enclosing function, then the
//!   file's own symbols, the headers it includes, the rest of the project,
//!   and keywords, deduplicated by name (the nearest tier wins, and a
//!   definition beats a declaration);
//! - after `struct`/`union`/`enum`: tag names of that kind;
//! - after `.`/`->`: the members of the receiver's struct or union. The
//!   receiver's type comes from its declaration (local, parameter, global
//!   or function return type), following typedefs, pointers, array
//!   subscripts and member chains. When it can't be resolved, every member
//!   name is offered with a lower rank instead;
//! - inside `#include "..."`/`<...>`: headers and directories from the
//!   include search path;
//! - after a `#` that starts a line: directive names. `#if`/`#ifdef`-style
//!   lines get macro names only.
//!
//! Candidates are filtered by `index.fuzzyScore` against the word typed so
//! far and capped at `max_items` (`isIncomplete` is set when cut).

const std = @import("std");
const ctoken = @import("ctoken.zig");
const csyntax = @import("csyntax.zig");
const index_mod = @import("index.zig");
const documents = @import("documents.zig");

const View = index_mod.View;
const Index = index_mod.Index;

pub const max_items = 200;

/// LSP CompletionItemKind values used here.
const ItemKind = struct {
    const function = 3;
    const field = 5;
    const variable = 6;
    const keyword = 14;
    const enumeration = 13;
    const file = 17;
    const folder = 19;
    const enum_member = 20;
    const constant = 21;
    const @"struct" = 22;
    const type_parameter = 25;
};

pub const Context = union(enum) {
    /// Nothing to offer: inside a comment, string or number.
    none,
    /// Ordinary identifiers.
    ident,
    /// Macro names only (`#ifdef`, `#if`, ...).
    macro,
    /// Tag names after `struct`/`union`/`enum` (the keyword).
    tag: []const u8,
    /// Members after `.`/`->`; the operator's token index.
    member: u32,
    /// Header names in an `#include`.
    include: Include,
    /// Directive names after a `#` that starts a line.
    directive,

    pub const Include = struct {
        angled: bool,
        /// What was typed up to the last `/` (e.g. `sys/`).
        typed_dir: []const u8,
        /// The closing `"`/`>` is already on the line after the cursor.
        closed: bool,
    };
};

/// What to complete at a cursor, and the word it replaces.
pub const Site = struct {
    ctx: Context,
    /// Byte offset where the word typed so far starts; the cursor ends it.
    start: u32,
};

/// Classify the cursor at byte offset `off` of `file`.
pub fn site(file: *const csyntax.File, off_in: u32) Site {
    const src = file.text;
    const off = @min(off_in, @as(u32, @intCast(src.len)));
    var start = off;
    while (start > 0 and ctoken.isIdentChar(src[start - 1])) start -= 1;
    const none: Site = .{ .ctx = .none, .start = off };

    for (file.comments) |c| {
        if (c.start >= off) break;
        const text = c.text(src);
        const closed = !std.mem.startsWith(u8, text, "//") and text.len >= 4 and std.mem.endsWith(u8, text, "*/");
        if (off < c.end or (off == c.end and !closed)) return none;
    }

    const before = file.lastTokenBefore(off) orelse return .{ .ctx = .ident, .start = start };
    const t = file.tokens[before];
    if (t.kind == .directive and off <= t.end) return directiveSite(file, t, off, start);
    if ((t.kind == .string or t.kind == .char) and (off < t.end or (off == t.end and !terminated(t.text(src))))) return none;
    if (start < off and std.ascii.isDigit(src[start])) return none;
    if (t.kind == .number and off <= t.end and t.start < start) return none;

    const prev_index = file.lastTokenBefore(start) orelse return .{ .ctx = .ident, .start = start };
    const prev = file.tokens[prev_index];
    if (prev.kind == .directive) return .{ .ctx = .ident, .start = start };
    if (prev.end > start) return none; // inside some other token
    const word = prev.text(src);
    if (prev.kind == .punct and (std.mem.eql(u8, word, ".") or std.mem.eql(u8, word, "->"))) {
        return .{ .ctx = .{ .member = prev_index }, .start = start };
    }
    if (prev.kind == .identifier and (std.mem.eql(u8, word, "struct") or std.mem.eql(u8, word, "union") or std.mem.eql(u8, word, "enum"))) {
        return .{ .ctx = .{ .tag = word }, .start = start };
    }
    return .{ .ctx = .ident, .start = start };
}

/// A string or character literal token that has its closing quote.
fn terminated(lit: []const u8) bool {
    const q = std.mem.indexOfAny(u8, lit, "\"'") orelse return false;
    var i = q + 1;
    while (i < lit.len) : (i += 1) {
        if (lit[i] == '\\') {
            i += 1;
        } else if (lit[i] == lit[q]) return i == lit.len - 1;
    }
    return false;
}

fn directiveSite(file: *const csyntax.File, d: ctoken.Token, off: u32, word_start: u32) Site {
    const src = file.text;
    const none: Site = .{ .ctx = .none, .start = off };
    var i: u32 = d.start + 1;
    while (i < off and (src[i] == ' ' or src[i] == '\t')) i += 1;
    const name_start = i;
    while (i < d.end and ctoken.isIdentChar(src[i])) i += 1;
    if (off <= i) return if (word_start == name_start) .{ .ctx = .directive, .start = name_start } else none;
    const name = src[name_start..i];
    if (std.mem.eql(u8, name, "include") or std.mem.eql(u8, name, "include_next") or std.mem.eql(u8, name, "import")) {
        while (i < off and (src[i] == ' ' or src[i] == '\t')) i += 1;
        if (i >= off) return none;
        const close: u8 = switch (src[i]) {
            '"' => '"',
            '<' => '>',
            else => return none,
        };
        const typed = src[i + 1 .. off];
        if (std.mem.indexOfScalar(u8, typed, close) != null) return none;
        const dir_len = if (std.mem.lastIndexOfAny(u8, typed, "/\\")) |slash| slash + 1 else 0;
        return .{
            .ctx = .{ .include = .{
                .angled = close == '>',
                .typed_dir = typed[0..dir_len],
                .closed = std.mem.indexOfScalar(u8, src[off..d.end], close) != null,
            } },
            .start = i + 1 + @as(u32, @intCast(dir_len)),
        };
    }
    // Comments inside the directive.
    if (std.mem.indexOf(u8, src[d.start..off], "//") != null) return none;
    if (std.mem.lastIndexOf(u8, src[d.start..off], "/*")) |open| {
        if (std.mem.indexOf(u8, src[d.start + open .. off], "*/") == null) return none;
    }
    const macro_lines = [_][]const u8{ "if", "elif", "ifdef", "ifndef", "elifdef", "elifndef", "undef" };
    for (macro_lines) |m| if (std.mem.eql(u8, name, m)) return .{ .ctx = .macro, .start = word_start };
    return .{ .ctx = .ident, .start = word_start };
}

// ── results ────────────────────────────────────────────────────────────────

pub const Range = struct { start: ctoken.Position, end: ctoken.Position };

pub const Item = struct {
    label: []const u8,
    kind: u8,
    detail: ?[]const u8 = null,
    documentation: ?struct { kind: []const u8 = "markdown", value: []const u8 } = null,
    sortText: []const u8,
    /// 2 (Snippet) when `textEdit.newText` is a snippet.
    insertTextFormat: ?u8 = null,
    textEdit: struct { range: Range, newText: []const u8 },
};

pub const List = struct {
    isIncomplete: bool,
    items: []const Item,
};

pub const Options = struct {
    /// The client renders snippets (`name($1)` for calls).
    snippets: bool = false,
    /// The character that triggered the request (CompletionTriggerKind 2).
    trigger: ?u8 = null,
};

const Candidate = struct {
    name: []const u8,
    kind: u8,
    /// 0 locals, 1 this file, 2 included headers, 3 project, 4 keywords; 9
    /// for the member fallback.
    tier: u8,
    score: u8 = 0,
    detail: ?[]const u8 = null,
    view: ?View = null,
    symbol: ?csyntax.Symbol = null,
    /// Insert `name(...)` with snippets.
    call: ?enum { args, empty } = null,
};

const Collector = struct {
    arena: std.mem.Allocator,
    query: []const u8,
    /// Best candidate per name, in insertion order.
    best: std.StringArrayHashMapUnmanaged(Candidate) = .empty,
    /// Other symbols with a collected name (for the doc-comment fallback).
    others: std.ArrayList(Candidate) = .empty,

    fn add(c: *Collector, cand_in: Candidate) !void {
        var cand = cand_in;
        cand.score = index_mod.fuzzyScore(c.query, cand.name) orelse return;
        const gop = try c.best.getOrPut(c.arena, cand.name);
        if (!gop.found_existing) {
            gop.value_ptr.* = cand;
            return;
        }
        const old = gop.value_ptr.*;
        const old_def = if (old.symbol) |s| s.definition else true;
        const new_def = if (cand.symbol) |s| s.definition else true;
        if (cand.tier < old.tier or (cand.tier == old.tier and new_def and !old_def)) {
            if (old.symbol != null) try c.others.append(c.arena, old);
            gop.value_ptr.* = cand;
        } else if (cand.symbol != null) {
            try c.others.append(c.arena, cand);
        }
    }

    fn symbol(c: *Collector, view: View, s: csyntax.Symbol, tier: u8) !void {
        if (s.name.len == 0 or s.name[0] == '(') return;
        try c.add(.{
            .name = s.name,
            .kind = itemKind(s),
            .tier = tier,
            .detail = s.signature,
            .view = view,
            .symbol = s,
            .call = callShape(s),
        });
    }
};

fn itemKind(s: csyntax.Symbol) u8 {
    return switch (s.kind) {
        .function => ItemKind.function,
        .variable => ItemKind.variable,
        .field => ItemKind.field,
        .@"struct", .@"union" => ItemKind.@"struct",
        .@"enum" => ItemKind.enumeration,
        .enum_member => ItemKind.enum_member,
        .typedef => ItemKind.type_parameter,
        .macro => if (callShape(s) != null) ItemKind.function else ItemKind.constant,
    };
}

/// For functions and function-like macros: whether the call takes
/// arguments (from the signature).
fn callShape(s: csyntax.Symbol) @FieldType(Candidate, "call") {
    if (s.kind != .function and s.kind != .macro) return null;
    const sig = s.signature;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, sig, from, s.name)) |at| : (from = at + 1) {
        const after = sig[at + s.name.len ..];
        if (after.len == 0 or after[0] != '(') continue;
        const inner = std.mem.trim(u8, after[1 .. std.mem.indexOfScalar(u8, after, ')') orelse after.len], " \t");
        return if (inner.len == 0 or std.mem.eql(u8, inner, "void")) .empty else .args;
    }
    return null;
}

pub const c_keywords = [_][]const u8{
    "auto",     "break",  "case",   "char",     "const",    "continue", "default",   "do",
    "double",   "else",   "enum",   "extern",   "float",    "for",      "goto",      "if",
    "inline",   "int",    "long",   "register", "restrict", "return",   "short",     "signed",
    "sizeof",   "static", "struct", "switch",   "typedef",  "union",    "unsigned",  "void",
    "volatile", "while",  "_Bool",  "_Alignas", "_Alignof", "_Generic", "_Noreturn", "_Static_assert",
};

const directives = [_][]const u8{ "define", "undef", "include", "if", "ifdef", "ifndef", "elif", "else", "endif", "error", "warning", "pragma", "line" };

/// Answer a completion request at byte offset `off` of `cur`.
pub fn complete(arena: std.mem.Allocator, index: *Index, docs: *documents.Store, cur: View, off_in: u32, opts: Options) !List {
    const off = @min(off_in, @as(u32, @intCast(cur.file.text.len)));
    const at = site(cur.file, off);
    const empty: List = .{ .isIncomplete = false, .items = &.{} };
    // A trigger character only means something in its own context: `.` and
    // `->` for members, `"`, `<` and `/` in an #include.
    if (opts.trigger) |ch| switch (ch) {
        '.', '>' => if (at.ctx != .member) return empty,
        '"', '<', '/' => if (at.ctx != .include) return empty,
        else => {},
    };
    var c: Collector = .{ .arena = arena, .query = cur.file.text[at.start..off] };
    switch (at.ctx) {
        .none => return empty,
        .directive => for (directives) |d| try c.add(.{ .name = d, .kind = ItemKind.keyword, .tier = 4 }),
        .include => |inc| {
            const entries = try index.listIncludes(arena, cur.path, inc.typed_dir, inc.angled, 2000);
            for (entries) |e| try c.add(.{
                .name = if (e.directory) try std.fmt.allocPrint(arena, "{s}/", .{e.name}) else e.name,
                .kind = if (e.directory) ItemKind.folder else ItemKind.file,
                .tier = 0,
            });
        },
        .member => |op| {
            const s = try index.includeClosure(arena, docs, cur);
            var types: Types = .{ .arena = arena, .index = index, .docs = docs, .scope = s };
            if (try types.receiver(cur, op)) |agg| {
                try types.members(&c, agg, 0);
            } else {
                // Unknown receiver type: every member name, ranked low.
                for (s.views) |v| for (v.file.symbols) |sym| if (sym.kind == .field) try c.symbol(v, sym, 9);
                for (try types.rest()) |v| for (v.file.symbols) |sym| if (sym.kind == .field) try c.symbol(v, sym, 9);
            }
        },
        .tag => |kw| {
            const s = try index.includeClosure(arena, docs, cur);
            const rest = try index.restOfProject(arena, docs, s);
            for ([_][]const View{ s.views, rest }, 0..) |views, group| {
                for (views, 0..) |v, vi| for (v.file.symbols) |sym| {
                    if (!sym.tag or !std.mem.eql(u8, @tagName(sym.kind), kw)) continue;
                    if (sym.name_start == at.start and vi == 0 and group == 0) continue;
                    try c.symbol(v, sym, tierOf(group, vi));
                };
            }
        },
        .ident, .macro => {
            if (at.ctx == .ident) {
                for (try cur.file.localsBefore(arena, off)) |local| {
                    try c.add(.{ .name = local.text(cur.file.text), .kind = ItemKind.variable, .tier = 0, .detail = local.signature });
                }
            }
            const s = try index.includeClosure(arena, docs, cur);
            const rest = try index.restOfProject(arena, docs, s);
            for ([_][]const View{ s.views, rest }, 0..) |views, group| {
                for (views, 0..) |v, vi| for (v.file.symbols) |sym| {
                    if (sym.tag or sym.kind == .field) continue;
                    if (at.ctx == .macro and sym.kind != .macro) continue;
                    // The word being typed is not a candidate for itself.
                    if (group == 0 and vi == 0 and sym.name_start == at.start) continue;
                    try c.symbol(v, sym, tierOf(group, vi));
                };
            }
            if (at.ctx == .ident) {
                for (c_keywords) |k| try c.add(.{ .name = k, .kind = ItemKind.keyword, .tier = 4 });
            } else {
                try c.add(.{ .name = "defined", .kind = ItemKind.keyword, .tier = 4 });
            }
        },
    }
    return finish(arena, &c, cur, at, off, opts);
}

fn tierOf(group: usize, view_index: usize) u8 {
    if (group == 1) return 3;
    return if (view_index == 0) 1 else 2;
}

/// Rank, cap and turn the collected candidates into CompletionItems.
fn finish(arena: std.mem.Allocator, c: *Collector, cur: View, at: Site, off: u32, opts: Options) !List {
    const cands = try arena.dupe(Candidate, c.best.values());
    std.mem.sort(Candidate, cands, {}, struct {
        fn lessThan(_: void, a: Candidate, b: Candidate) bool {
            const ca = scoreClass(a.score);
            const cb = scoreClass(b.score);
            if (ca != cb) return ca < cb;
            if (a.tier != b.tier) return a.tier < b.tier;
            if (!std.ascii.eqlIgnoreCase(a.name, b.name)) return std.ascii.lessThanIgnoreCase(a.name, b.name);
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    const kept = cands[0..@min(cands.len, max_items)];
    const range: Range = .{ .start = cur.file.position(at.start), .end = cur.file.position(off) };
    const src = cur.file.text;
    var word_end = off;
    while (word_end < src.len and ctoken.isIdentChar(src[word_end])) word_end += 1;
    const paren_follows = word_end < src.len and src[word_end] == '(';

    const items = try arena.alloc(Item, kept.len);
    for (kept, items, 0..) |cand, *item, rank| {
        var new_text = cand.name;
        var format: ?u8 = null;
        switch (at.ctx) {
            .include => |inc| if (cand.kind == ItemKind.file and !inc.closed) {
                new_text = try std.fmt.allocPrint(arena, "{s}{c}", .{ cand.name, @as(u8, if (inc.angled) '>' else '"') });
            },
            else => if (opts.snippets and !paren_follows) if (cand.call) |shape| {
                var escaped: std.ArrayList(u8) = .empty;
                for (cand.name) |ch| {
                    if (ch == '$' or ch == '\\' or ch == '}') try escaped.append(arena, '\\');
                    try escaped.append(arena, ch);
                }
                try escaped.appendSlice(arena, if (shape == .args) "($1)" else "()");
                new_text = escaped.items;
                format = 2;
            },
        }
        item.* = .{
            .label = cand.name,
            .kind = cand.kind,
            .detail = cand.detail,
            .sortText = try std.fmt.allocPrint(arena, "{d:0>4}", .{rank}),
            .insertTextFormat = format,
            .textEdit = .{ .range = range, .newText = new_text },
        };
        if (try docFor(arena, c, cand)) |doc| item.documentation = .{ .value = doc };
    }
    return .{ .isIncomplete = cands.len > kept.len, .items = items };
}

fn scoreClass(score: u8) u8 {
    return if (score <= 1) 0 else 1;
}

/// A candidate's doc comment, else one from another declaration of the
/// same name and kind (a definition's docs usually sit on the prototype).
fn docFor(arena: std.mem.Allocator, c: *const Collector, cand: Candidate) !?[]const u8 {
    const sym = cand.symbol orelse return null;
    if (try cand.view.?.file.docComment(arena, sym)) |d| return d;
    for (c.others.items) |o| {
        const os = o.symbol.?;
        if (os.kind != sym.kind or !std.mem.eql(u8, os.name, sym.name)) continue;
        if (try o.view.?.file.docComment(arena, os)) |d| return d;
    }
    return null;
}

// ── receiver types ─────────────────────────────────────────────────────────

/// A struct or union with a body: a symbol index in a view.
pub const Aggregate = struct { view: View, index: u32 };

/// The base type named by a declaration: `struct X` / `union X` (`tag`
/// set) or a typedef name.
pub const TypeName = struct { tag: bool, name: []const u8 };

/// The type a declaration gives `name`, from its one-line text (`struct
/// Point *p`, `Node *next`, `int add(int a, int b)`). Pointers, arrays and
/// qualifiers are dropped. Null for builtin types and anonymous aggregates.
pub fn declaredType(arena: std.mem.Allocator, decl: []const u8, name: []const u8) !?TypeName {
    const lexed = try ctoken.tokenize(arena, decl);
    const toks = lexed.tokens;
    var name_at: ?usize = null;
    for (toks, 0..) |t, i| {
        if (t.kind != .identifier or !std.mem.eql(u8, t.text(decl), name)) continue;
        if (i > 0 and isAggregateWord(toks[i - 1].text(decl))) continue;
        name_at = i;
        break;
    }
    const end = name_at orelse return null;
    var tag: ?[]const u8 = null;
    var anonymous = false;
    var typedef_name: ?[]const u8 = null;
    var i: usize = 0;
    while (i < end) : (i += 1) {
        const t = toks[i];
        const w = t.text(decl);
        if (t.kind == .identifier and isAggregateWord(w)) {
            if (i + 1 < end and toks[i + 1].kind == .identifier) {
                tag = if (std.mem.eql(u8, w, "enum")) null else toks[i + 1].text(decl);
                anonymous = false;
                i += 1;
            } else anonymous = true;
            continue;
        }
        if (t.isPunct(decl, '(') or t.isPunct(decl, '{') or t.isPunct(decl, '[')) {
            // Skip a group that closes before the name (macro arguments,
            // attributes, `{ ... }`); a group around the name is entered.
            if (closing(decl, toks, i)) |close| if (close < end) {
                i = close;
            };
            continue;
        }
        if (t.kind != .identifier) continue;
        if (csyntax.keywords.has(w) or std.mem.eql(u8, w, "typedef")) continue;
        if (i + 1 < toks.len and toks[i + 1].isPunct(decl, '(')) continue; // MACRO(...) or __attribute__
        typedef_name = w;
    }
    if (tag) |t| return .{ .tag = true, .name = t };
    if (anonymous) return null;
    if (typedef_name) |t| return .{ .tag = false, .name = t };
    return null;
}

fn isAggregateWord(w: []const u8) bool {
    return std.mem.eql(u8, w, "struct") or std.mem.eql(u8, w, "union") or std.mem.eql(u8, w, "enum");
}

/// Index of the bracket closing the one at `open`.
fn closing(src: []const u8, toks: []const ctoken.Token, open: usize) ?usize {
    var depth: usize = 0;
    for (toks[open..], open..) |t, i| {
        if (t.kind != .punct or t.end - t.start != 1) continue;
        switch (src[t.start]) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
    }
    return null;
}

/// Type lookups for member completion over the current file, its headers
/// and (lazily) the rest of the project.
pub const Types = struct {
    arena: std.mem.Allocator,
    index: *Index,
    docs: *documents.Store,
    scope: Index.Scope,
    rest_views: ?[]const View = null,

    const max_depth = 8;

    fn rest(t: *Types) ![]const View {
        if (t.rest_views == null) t.rest_views = try t.index.restOfProject(t.arena, t.docs, t.scope);
        return t.rest_views.?;
    }

    /// The aggregate type of the expression before the `.`/`->` at token
    /// `op` of `cur`: an identifier, optionally called or subscripted, and
    /// a chain of member accesses on it.
    pub fn receiver(t: *Types, cur: View, op: u32) !?Aggregate {
        const f = cur.file;
        var chain: std.ArrayList([]const u8) = .empty;
        var j = prevToken(f, op) orelse return null;
        var base: u32 = undefined;
        var steps: usize = 0;
        while (true) : (steps += 1) {
            if (steps > 16) return null;
            const tok = f.tokens[j];
            if (tok.isPunct(f.text, ']')) {
                j = prevToken(f, openingBack(f, j) orelse return null) orelse return null;
                continue;
            }
            if (tok.isPunct(f.text, ')')) {
                // A call: the function's return type.
                const callee = prevToken(f, openingBack(f, j) orelse return null) orelse return null;
                if (f.tokens[callee].kind != .identifier) return null;
                j = callee;
                continue;
            }
            if (tok.kind != .identifier) return null;
            const p = prevToken(f, j);
            if (p) |pi| {
                const pt = f.tokens[pi];
                if (pt.is(f.text, .punct, ".") or pt.is(f.text, .punct, "->")) {
                    try chain.append(t.arena, tok.text(f.text));
                    j = prevToken(f, pi) orelse return null;
                    continue;
                }
            }
            base = j;
            break;
        }
        const base_name = f.tokens[base].text(f.text);
        var agg = (try t.aggregateOf(try t.baseType(cur, base, base_name), 0)) orelse return null;
        var k = chain.items.len;
        while (k > 0) {
            k -= 1;
            const field = try t.member(agg, chain.items[k], 0) orelse return null;
            const ty = try declaredType(t.arena, field.signature, chain.items[k]);
            agg = (try t.aggregateOf(ty, 0)) orelse return null;
        }
        return agg;
    }

    /// The declared type of identifier token `tok` of `cur`: a local or
    /// parameter, else a variable or function in scope.
    fn baseType(t: *Types, cur: View, tok: u32, name: []const u8) !?TypeName {
        if (try cur.file.findLocal(t.arena, tok)) |local| return declaredType(t.arena, local.signature, name);
        for ([_]bool{ false, true }) |project| {
            const views = if (project) try t.rest() else t.scope.views;
            for (views) |v| for (v.file.symbols) |s| {
                if (s.kind != .variable and s.kind != .function) continue;
                if (!std.mem.eql(u8, s.name, name)) continue;
                return declaredType(t.arena, s.signature, name);
            };
        }
        return null;
    }

    /// The struct or union a type name denotes, following typedefs.
    pub fn aggregateOf(t: *Types, ty_in: ?TypeName, depth: u8) anyerror!?Aggregate {
        const ty = ty_in orelse return null;
        if (depth > max_depth) return null;
        for ([_]bool{ false, true }) |project| {
            const views = if (project) try t.rest() else t.scope.views;
            for (views) |v| for (v.file.symbols, 0..) |s, si| {
                if (!std.mem.eql(u8, s.name, ty.name)) continue;
                const aggregate = s.kind == .@"struct" or s.kind == .@"union";
                // `typedef struct { ... } Name;` is a struct named Name
                // outside the tag namespace.
                if (aggregate and s.tag == ty.tag) return .{ .view = v, .index = @intCast(si) };
                if (!ty.tag and s.kind == .typedef) {
                    if (try t.aggregateOf(try declaredType(t.arena, s.signature, s.name), depth + 1)) |a| return a;
                }
            };
        }
        return null;
    }

    /// The member `name` of `agg`, looking into anonymous struct/union
    /// members.
    fn member(t: *Types, agg: Aggregate, name: []const u8, depth: u8) anyerror!?csyntax.Symbol {
        const syms = agg.view.file.symbols;
        for (syms, 0..) |s, si| {
            if (s.parent != agg.index) continue;
            if (s.kind == .field and std.mem.eql(u8, s.name, name)) return s;
            if (depth < max_depth and anonymousMember(syms, agg.index, s)) {
                if (try t.member(.{ .view = agg.view, .index = @intCast(si) }, name, depth + 1)) |m| return m;
            }
        }
        return null;
    }

    /// Offer every member of `agg`.
    fn members(t: *Types, c: *Collector, agg: Aggregate, depth: u8) anyerror!void {
        const syms = agg.view.file.symbols;
        for (syms, 0..) |s, si| {
            if (s.parent != agg.index) continue;
            if (s.kind == .field) try c.symbol(agg.view, s, 0);
            if (depth < max_depth and anonymousMember(syms, agg.index, s)) {
                try t.members(c, .{ .view = agg.view, .index = @intCast(si) }, depth + 1);
            }
        }
    }
};

/// A C11 anonymous struct/union member: an unnamed aggregate child with no
/// field declared in the same statement.
fn anonymousMember(syms: []const csyntax.Symbol, parent: u32, s: csyntax.Symbol) bool {
    if (s.kind != .@"struct" and s.kind != .@"union") return false;
    if (s.name.len == 0 or s.name[0] != '(') return false;
    for (syms) |o| {
        if (o.parent == parent and o.kind == .field and o.doc_anchor == s.doc_anchor) return false;
    }
    return true;
}

/// The token before `i`, skipping preprocessor lines.
fn prevToken(f: *const csyntax.File, i: u32) ?u32 {
    var k = i;
    while (k > 0) {
        k -= 1;
        if (f.tokens[k].kind != .directive) return k;
    }
    return null;
}

/// From a `)` or `]` at `close`, the index of its opening bracket.
fn openingBack(f: *const csyntax.File, close: u32) ?u32 {
    var depth: u32 = 0;
    var k = close + 1;
    while (k > 0) {
        k -= 1;
        const t = f.tokens[k];
        if (t.kind != .punct or t.end - t.start != 1) continue;
        switch (f.text[t.start]) {
            ')', ']' => depth += 1,
            '(', '[' => {
                depth -= 1;
                if (depth == 0) return k;
            },
            else => {},
        }
    }
    return null;
}

// ── tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

/// Parse `src` with a `|` marking the cursor; returns the file and offset.
fn parseAtCursor(src_marked: []const u8) !struct { file: *csyntax.File, off: u32 } {
    const bar = std.mem.indexOfScalar(u8, src_marked, '|').?;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try buf.appendSlice(testing.allocator, src_marked[0..bar]);
    try buf.appendSlice(testing.allocator, src_marked[bar + 1 ..]);
    return .{ .file = try csyntax.File.parse(testing.allocator, buf.items), .off = @intCast(bar) };
}

fn expectSite(src_marked: []const u8, expected: std.meta.Tag(Context), prefix: []const u8) !void {
    const p = try parseAtCursor(src_marked);
    defer p.file.destroy();
    const s = site(p.file, p.off);
    errdefer std.debug.print("site of `{s}`: {s} '{s}'\n", .{ src_marked, @tagName(s.ctx), p.file.text[s.start..p.off] });
    try testing.expectEqual(expected, std.meta.activeTag(s.ctx));
    try testing.expectEqualStrings(prefix, p.file.text[s.start..p.off]);
}

test "site: prefix and context at the cursor" {
    try expectSite("int main(void) { ret| }", .ident, "ret");
    try expectSite("int main(void) { |", .ident, "");
    try expectSite("int x = p.na|;", .member, "na");
    try expectSite("int x = p->|", .member, "");
    try expectSite("int x = p -> y . |", .member, "");
    try expectSite("struct Po| p;", .tag, "Po");
    try expectSite("int x; // com|ment", .none, "");
    try expectSite("/* open |", .none, "");
    try expectSite("/* done */ ab|", .ident, "ab");
    try expectSite("char *s = \"ab|c\";", .none, "");
    try expectSite("char *s = \"ab|", .none, "");
    try expectSite("char *s = \"ab\"|", .ident, "");
    try expectSite("double d = 1.|", .none, "");
    try expectSite("double d = 1.5e|", .none, "");
    try expectSite("#inc|", .directive, "inc");
    try expectSite("  #  |", .directive, "");
    try expectSite("#include \"sub/fo|", .include, "fo");
    try expectSite("#include <|>", .include, "");
    try expectSite("#include \"a.h\" |", .none, "");
    try expectSite("#ifdef FO|", .macro, "FO");
    try expectSite("#define X(p) p + Y|", .ident, "Y");

    const p = try parseAtCursor("#include <sys/ty|>\n");
    defer p.file.destroy();
    const inc = site(p.file, p.off).ctx.include;
    try testing.expect(inc.angled and inc.closed);
    try testing.expectEqualStrings("sys/", inc.typed_dir);
}

test "declaredType strips pointers, qualifiers and macros" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, []const u8, ?TypeName }{
        .{ "static const struct Point *p", "p", .{ .tag = true, .name = "Point" } },
        .{ "Node *next", "next", .{ .tag = false, .name = "Node" } },
        .{ "Vec items[4]", "items", .{ .tag = false, .name = "Vec" } },
        .{ "API(1) Node *make_node(int v)", "make_node", .{ .tag = false, .name = "Node" } },
        .{ "typedef struct Node { ... } Node", "Node", .{ .tag = true, .name = "Node" } },
        .{ "typedef struct Point *PointRef", "PointRef", .{ .tag = true, .name = "Point" } },
        .{ "struct { ... } anon", "anon", null },
        .{ "int count", "count", null },
        .{ "enum Color c", "c", null },
    };
    for (cases) |case| {
        const got = try declaredType(a, case[0], case[1]);
        errdefer std.debug.print("declaredType({s})\n", .{case[0]});
        if (case[2]) |want| {
            try testing.expect(got != null);
            try testing.expectEqual(want.tag, got.?.tag);
            try testing.expectEqualStrings(want.name, got.?.name);
        } else try testing.expect(got == null);
    }
}

const TestEnv = struct {
    arena: std.heap.ArenaAllocator,
    index: Index,
    docs: documents.Store,
    version: i64 = 0,

    fn init(self: *TestEnv) void {
        self.arena = .init(testing.allocator);
        self.index = .init(testing.allocator, testing.io, .{ .project_root = "/nonexistent-mc-lsp-test" });
        self.docs = .init(testing.allocator);
        self.version = 0;
    }

    fn deinit(self: *TestEnv) void {
        self.index.deinit();
        self.docs.deinit();
        self.arena.deinit();
    }

    /// Complete at the `|` in `src_marked`, opened as an untitled buffer.
    fn run(self: *TestEnv, src_marked: []const u8, opts: Options) !List {
        const a = self.arena.allocator();
        const bar = std.mem.indexOfScalar(u8, src_marked, '|').?;
        const text = try std.mem.concat(a, u8, &.{ src_marked[0..bar], src_marked[bar + 1 ..] });
        self.version += 1;
        const doc = try self.docs.open("untitled:t", null, self.version, text);
        self.index.beginRequest();
        const view = try self.index.document(a, doc);
        return complete(a, &self.index, &self.docs, view, @intCast(bar), opts);
    }
};

fn labels(a: std.mem.Allocator, list: List) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (list.items, 0..) |item, i| {
        if (i > 0) try out.append(a, ' ');
        try out.appendSlice(a, item.label);
    }
    return out.items;
}

fn findItem(list: List, label: []const u8) ?Item {
    for (list.items) |item| if (std.mem.eql(u8, item.label, label)) return item;
    return null;
}

const shapes =
    \\typedef struct { int w, h; } Size;
    \\struct Point { int x; int y; };
    \\typedef struct Point Point;
    \\typedef struct Node { struct Node *next; Point pos; union { int tag; float weight; }; } Node;
    \\typedef Node *NodeRef;
    \\struct Point origin;
    \\Node *head(void);
    \\
;

test "members: typedef struct, pointers, one-level chains" {
    var env: TestEnv = undefined;
    env.init();
    defer env.deinit();
    const a = env.arena.allocator();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "void f(Size s) { s.| }", "h w" },
        .{ "void f(Point *p) { p->| }", "x y" },
        .{ "void f(void) { origin.| }", "x y" },
        .{ "void f(NodeRef n) { n->| }", "next pos tag weight" },
        .{ "void f(Node *n) { n->next->| }", "next pos tag weight" },
        .{ "void f(Node *n) { n->pos.| }", "x y" },
        .{ "void f(void) { Node list[4]; list[0].pos.| }", "x y" },
        .{ "void f(void) { head()->| }", "next pos tag weight" },
        .{ "void f(Node *n) { n->ne| }", "next" },
    };
    for (cases) |case| {
        const src = try std.mem.concat(a, u8, &.{ shapes, case[0] });
        const got = try env.run(src, .{ .trigger = '.' });
        const got_labels = try labels(a, got);
        errdefer std.debug.print("members of `{s}`: {s}\n", .{ case[0], got_labels });
        try testing.expectEqualStrings(case[1], got_labels);
        try testing.expectEqual(ItemKind.field, got.items[0].kind);
    }
    // Unresolvable receivers fall back to every member name, ranked low.
    const fallback = try env.run(try std.mem.concat(a, u8, &.{ shapes, "void f(void *v) { ((Node *)v)->| }" }), .{});
    try testing.expectEqualStrings("h next pos tag w weight x y", try labels(a, fallback));
    // `>` that is not `->` and `.` in a number offer nothing.
    try testing.expectEqual(@as(usize, 0), (try env.run("int f(int a) { return a >| }", .{ .trigger = '>' })).items.len);
}

test "identifiers: locals first, then file symbols and keywords; snippets" {
    var env: TestEnv = undefined;
    env.init();
    defer env.deinit();
    const a = env.arena.allocator();
    const src =
        \\#define COUNT_MAX 10
        \\#define CLAMP(v) (v)
        \\/** Counts things. */
        \\int count_all(int n);
        \\int count_all(int n) { return n; }
        \\void go(void);
        \\int main(int count_arg) {
        \\    int counter = 0;
        \\    co|
        \\}
    ;
    const got = try env.run(src, .{});
    try testing.expectEqualStrings("count_arg counter count_all COUNT_MAX const continue", try labels(a, got));
    const all = findItem(got, "count_all").?;
    try testing.expectEqual(ItemKind.function, all.kind);
    try testing.expectEqualStrings("int count_all(int n)", all.detail.?);
    try testing.expectEqualStrings("Counts things.", all.documentation.?.value);
    try testing.expectEqualStrings("count_all", all.textEdit.newText);
    try testing.expectEqual(ctoken.Position{ .line = 8, .character = 4 }, all.textEdit.range.start);
    try testing.expectEqual(ctoken.Position{ .line = 8, .character = 6 }, all.textEdit.range.end);
    try testing.expectEqualStrings("int counter", findItem(got, "counter").?.detail.?);

    const snip = try env.run("void go(void);\nint add(int a, int b);\n#define SQ(x) ((x)*(x))\nint main(void) { |", .{ .snippets = true });
    try testing.expectEqualStrings("go()", findItem(snip, "go").?.textEdit.newText);
    try testing.expectEqualStrings("add($1)", findItem(snip, "add").?.textEdit.newText);
    try testing.expectEqual(@as(?u8, 2), findItem(snip, "add").?.insertTextFormat);
    try testing.expectEqualStrings("SQ($1)", findItem(snip, "SQ").?.textEdit.newText);
    try testing.expectEqual(ItemKind.keyword, findItem(snip, "_Static_assert").?.kind);

    // In `#ifdef` only macros; tags after `struct`.
    try testing.expectEqualStrings("COUNT_MAX", try labels(a, try env.run("#define COUNT_MAX 1\nint count;\n#ifdef COU|", .{})));
    try testing.expectEqualStrings("Point", try labels(a, try env.run("struct Point { int x; };\nint Pa;\nstruct P|", .{})));
    try testing.expectEqualStrings("include", try labels(a, try env.run("#incl|", .{})));
}

test "include completion lists headers and directories" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/src");
    try tmp.dir.createDirPath(io, "proj/include/sub");
    try tmp.dir.createDirPath(io, "proj/include/.hidden");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/local.h", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.c", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/only_here.h", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/include/lib.h", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/include/local.h", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/include/notes.txt", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/include/sub/deep.h", .data = "" });

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, "proj", a);
    const inc = try std.fs.path.join(a, &.{ root, "include" });
    var index: Index = .init(testing.allocator, io, .{ .project_root = root, .include_dirs = &.{inc} });
    defer index.deinit();
    var docs: documents.Store = .init(testing.allocator);
    defer docs.deinit();
    const main_path = try std.fs.path.join(a, &.{ root, "src", "main.c" });

    const quoted = try index.listIncludes(a, main_path, "", false, 100);
    var names: std.ArrayList([]const u8) = .empty;
    for (quoted) |e| try names.append(a, e.name);
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    try testing.expectEqualStrings("lib.h local.h only_here.h sub", try std.mem.join(a, " ", names.items));
    // The file's own directory comes first for quoted includes only.
    try testing.expect(std.mem.eql(u8, "local.h", quoted[0].name) or std.mem.eql(u8, "only_here.h", quoted[0].name));
    for (try index.listIncludes(a, main_path, "", true, 100)) |e| try testing.expect(!std.mem.eql(u8, e.name, "only_here.h"));

    const text = "#include \"sub/|\"\n";
    const doc = try docs.open("file:///main.c", main_path, 1, "#include \"sub/\"\n");
    const view = try index.document(a, doc);
    const got = try complete(a, &index, &docs, view, @intCast(std.mem.indexOfScalar(u8, text, '|').?), .{ .trigger = '/' });
    try testing.expectEqual(@as(usize, 1), got.items.len);
    try testing.expectEqualStrings("deep.h", got.items[0].label);
    try testing.expectEqual(@as(u8, ItemKind.file), got.items[0].kind);
    try testing.expectEqualStrings("deep.h", got.items[0].textEdit.newText);
    try testing.expectEqual(@as(u32, 14), got.items[0].textEdit.range.start.character);

    const doc2 = try docs.open("file:///main.c", main_path, 2, "#include <s");
    const view2 = try index.document(a, doc2);
    const open = try complete(a, &index, &docs, view2, 11, .{});
    try testing.expectEqualStrings("sub/", open.items[0].label);
    try testing.expectEqual(@as(u8, ItemKind.folder), open.items[0].kind);
    index.beginRequest();
}
