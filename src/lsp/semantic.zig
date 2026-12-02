//! textDocument/semanticTokens for the native `mc lsp`: every identifier
//! of a document classified with the same name-space rules as the
//! definition lookup (index.zig), over the cached token list. Keywords,
//! literals and comments are left to the editor's TextMate grammar.
//!
//! Names are resolved against a table built once per request from the
//! document and the headers it includes (`Names`). That is the translation
//! unit as the compiler sees it: a C name must be declared there before it
//! is used, so the rest of the project is never consulted. Inside a function
//! body a single forward pass tracks the locals declared so far (the
//! local-scope scan's rules: block nesting ignored, the nearest earlier
//! declaration wins) and the parameters. Nothing is compiled, and
//! preprocessor conditionals are not evaluated: code in `#if 0` is
//! classified like any other.

const std = @import("std");
const ctoken = @import("cparse").ctoken;
const csyntax = @import("cparse").csyntax;
const index_mod = @import("index.zig");
const documents = @import("documents.zig");
const refs = @import("refs.zig");

const View = index_mod.View;
const Symbol = csyntax.Symbol;
const File = csyntax.File;

pub const TokenType = enum(u32) { type, @"struct", @"enum", enum_member, function, macro, variable, parameter, property, keyword };

/// The legend, in `TokenType` order.
pub const token_types = [_][]const u8{ "type", "struct", "enum", "enumMember", "function", "macro", "variable", "parameter", "property", "keyword" };
/// Modifier names; bit `n` of a token's modifiers is `token_modifiers[n]`.
pub const token_modifiers = [_][]const u8{ "declaration", "definition", "readonly", "static", "defaultLibrary" };

pub const mod_declaration: u32 = 1 << 0;
pub const mod_definition: u32 = 1 << 1;
pub const mod_readonly: u32 = 1 << 2;
pub const mod_static: u32 = 1 << 3;
pub const mod_default_library: u32 = 1 << 4;

pub const Class = struct { type: TokenType, mods: u32 = 0 };

/// One classified identifier (byte offsets).
pub const Classified = struct { start: u32, end: u32, class: Class };

/// The names visible in a document: its own symbols and those of the
/// headers it includes, by C name space. The first declaration of a name
/// wins (the document first, then its headers in include order).
pub const Names = struct {
    ordinary: std.StringHashMapUnmanaged(Entry) = .empty,
    macros: std.StringHashMapUnmanaged(Entry) = .empty,
    tags: std.StringHashMapUnmanaged(Entry) = .empty,
    members: std.StringHashMapUnmanaged(Entry) = .empty,
    /// The files the names come from: the document, then its headers.
    views: []const View = &.{},

    pub const Entry = struct {
        class: Class,
        symbol: Symbol,
        view: View,
        /// A macro taking arguments: it only expands before a `(`.
        function_like: bool = false,
    };

    pub fn build(arena: std.mem.Allocator, index: *index_mod.Index, docs: *documents.Store, cur: View) !Names {
        const scope = try index.includeClosure(arena, docs, cur);
        var n: Names = .{ .views = scope.views };
        for (scope.views) |v| {
            const library: u32 = if (v.path) |p| (if (try index.isSystemHeader(arena, p)) mod_default_library else 0) else 0;
            for (v.file.symbols) |s| try n.add(arena, v, s, library);
        }
        return n;
    }

    /// Names from the symbols of one file only (tests).
    pub fn fromFile(arena: std.mem.Allocator, v: View) !Names {
        const views = try arena.alloc(View, 1);
        views[0] = v;
        var n: Names = .{ .views = views };
        for (v.file.symbols) |s| try n.add(arena, v, s, 0);
        return n;
    }

    fn add(n: *Names, arena: std.mem.Allocator, v: View, s: Symbol, library: u32) !void {
        const map = if (s.kind == .macro) &n.macros else if (s.kind == .field) &n.members else if (s.tag) &n.tags else &n.ordinary;
        const gop = try map.getOrPut(arena, s.name);
        if (gop.found_existing) return;
        var class = symbolClass(s);
        class.mods |= library;
        gop.value_ptr.* = .{
            .class = class,
            .symbol = s,
            .view = v,
            .function_like = s.kind == .macro and s.name_end < v.file.text.len and v.file.text[s.name_end] == '(',
        };
    }

    /// An ordinary identifier (not after `.`/`->`/`struct`): a macro, then
    /// a function, variable, typedef or enum constant, then (as the
    /// definition lookup does) a member name.
    pub fn ordinaryClass(n: *const Names, name: []const u8, before_paren: bool) ?Class {
        if (n.macros.get(name)) |m| {
            if (!m.function_like or before_paren) return m.class;
        }
        if (n.ordinary.get(name)) |e| return e.class;
        if (n.members.get(name)) |e| return e.class;
        return null;
    }
};

/// The token type and the modifiers that don't depend on where the name
/// occurs (`static`, `readonly`).
pub fn symbolClass(s: Symbol) Class {
    return switch (s.kind) {
        .function => .{ .type = .function, .mods = if (qualifiersOf(s.signature, s.name).static) mod_static else 0 },
        .variable => blk: {
            const q = qualifiersOf(s.signature, s.name);
            break :blk .{ .type = .variable, .mods = (if (q.static) mod_static else 0) | (if (q.readonly) mod_readonly else 0) };
        },
        .field => .{ .type = .property },
        .@"struct", .@"union" => .{ .type = if (s.tag) .@"struct" else .type },
        .@"enum" => .{ .type = if (s.tag) .@"enum" else .type },
        .enum_member => .{ .type = .enum_member, .mods = mod_readonly },
        .typedef => .{ .type = .type },
        .macro => .{ .type = .macro },
    };
}

/// The modifiers at a declaration of `s`.
fn declMods(s: Symbol) u32 {
    return mod_declaration | (if (s.definition) mod_definition else 0);
}

pub const Qualifiers = struct { static: bool = false, readonly: bool = false };

/// `static` among the words before `name` in a declaration, and whether
/// the object itself (not what it points to) is `const`: a `const` after
/// the last `*`, or anywhere when there is no `*`.
pub fn qualifiersOf(decl: []const u8, name: []const u8) Qualifiers {
    var q: Qualifiers = .{};
    var i: usize = 0;
    while (i < decl.len) {
        const c = decl[i];
        if (ctoken.isIdentStart(c)) {
            const s = i;
            while (i < decl.len and ctoken.isIdentChar(decl[i])) i += 1;
            const w = decl[s..i];
            if (std.mem.eql(u8, w, name)) break;
            if (csyntax.isUnqualTypeof(w)) {
                // `typeof_unqual(const int) x`: the qualifiers inside don't apply.
                while (i < decl.len and std.ascii.isWhitespace(decl[i])) i += 1;
                if (i < decl.len and decl[i] == '(') i = skipParens(decl, i);
                continue;
            }
            if (std.mem.eql(u8, w, "static")) q.static = true;
            if (std.mem.eql(u8, w, "const")) q.readonly = true;
            continue;
        }
        if (c == '*') q.readonly = false;
        i += 1;
    }
    return q;
}

/// Index just past the `)` matching the `(` at `open` (or the end).
fn skipParens(s: []const u8, open: usize) usize {
    var depth: usize = 0;
    var i = open;
    while (i < s.len) : (i += 1) {
        if (s[i] == '(') depth += 1;
        if (s[i] == ')') {
            depth -= 1;
            if (depth == 0) return i + 1;
        }
    }
    return s.len;
}

/// The `typeof` family is classified `keyword`: editors' C grammars
/// predate C23's `typeof_unqual` (and often miss the GNU spellings), so
/// the server colors all five the same way.
const keyword_class: Class = .{ .type = .keyword };

/// Words never classified: keywords, type specifiers and qualifiers.
fn isReservedWord(w: []const u8) bool {
    return csyntax.keywords.has(w) or refs.isReserved(w) or attribute_like.has(w);
}

const attribute_like = std.StaticStringMap(void).initComptime(.{
    .{"__attribute__"}, .{"__attribute"}, .{"__declspec"}, .{"__asm__"}, .{"__asm"},
    .{"__typeof__"},    .{"__typeof"},    .{"_Pragma"},    .{"defined"},
});

const Operator = enum { none, member, tag_struct, tag_enum };

fn operatorOf(prev: []const u8) Operator {
    if (std.mem.eql(u8, prev, ".") or std.mem.eql(u8, prev, "->")) return .member;
    if (std.mem.eql(u8, prev, "struct") or std.mem.eql(u8, prev, "union")) return .tag_struct;
    if (std.mem.eql(u8, prev, "enum")) return .tag_enum;
    return .none;
}

/// The token following `i`, skipping preprocessor lines.
fn nextToken(f: *const File, i: u32) ?ctoken.Token {
    var k = i + 1;
    while (k < f.tokens.len) : (k += 1) {
        if (f.tokens[k].kind != .directive) return f.tokens[k];
    }
    return null;
}

/// Index of the bracket closing the one at token `open` (or the last
/// token when unterminated). Preprocessor branches are not special-cased.
pub fn matchingToken(f: *const File, open: u32) u32 {
    var depth: u32 = 0;
    var j = open;
    while (j < f.tokens.len) : (j += 1) {
        const t = f.tokens[j];
        if (t.kind != .punct or t.end - t.start != 1) continue;
        switch (f.text[t.start]) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => {
                depth -|= 1;
                if (depth == 0) return j;
            },
            else => {},
        }
    }
    return @intCast(f.tokens.len - 1);
}

/// Classify the identifiers of `f` that start in `[start_off, end_off)`,
/// in source order.
pub fn classify(arena: std.mem.Allocator, names: *const Names, f: *const File, start_off: u32, end_off: u32) ![]Classified {
    var c: Classifier = .{ .arena = arena, .names = names, .f = f, .start_off = start_off, .end_off = end_off };
    try c.run();
    return c.out.items;
}

const Classifier = struct {
    arena: std.mem.Allocator,
    names: *const Names,
    f: *const File,
    start_off: u32,
    end_off: u32,
    out: std.ArrayList(Classified) = .empty,
    /// Symbols of this file by the offset of their name.
    decls: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Parameter names of the prototypes in this file, by offset.
    proto_params: std.AutoHashMapUnmanaged(u32, Class) = .empty,
    /// The function definition being walked: its parameters and the
    /// locals declared so far.
    params: std.StringHashMapUnmanaged(Class) = .empty,
    param_decls: std.AutoHashMapUnmanaged(u32, Class) = .empty,
    locals: std.StringHashMapUnmanaged(Class) = .empty,

    fn run(c: *Classifier) !void {
        const f = c.f;
        if (f.tokens.len == 0) return;
        var funcs: std.ArrayList(*const Symbol) = .empty;
        for (f.symbols, 0..) |*s, si| {
            if (s.kind != .macro) try c.decls.put(c.arena, s.name_start, @intCast(si));
            if (s.kind != .function) continue;
            if (s.body != null and s.params != null) {
                try funcs.append(c.arena, s);
            } else if (s.end > c.start_off and s.start < c.end_off) {
                try c.prototypeParams(s.*);
            }
        }
        std.mem.sort(*const Symbol, funcs.items, {}, struct {
            fn lessThan(_: void, a: *const Symbol, b: *const Symbol) bool {
                return a.params.?[0] < b.params.?[0];
            }
        }.lessThan);

        // Start at the first token in range, or at the function around it
        // so the locals declared before the range are known.
        var i: u32 = if (f.lastTokenBefore(c.start_off + 1)) |k| k else 0;
        if (f.tokens[i].end <= c.start_off and i + 1 < f.tokens.len) i += 1;
        if (f.enclosingFunction(i)) |func| i = @min(i, func.params.?[0]);

        var next_func: usize = 0;
        while (next_func < funcs.items.len and funcs.items[next_func].body.?[1] < i) next_func += 1;
        var func: ?*const Symbol = null;
        while (i < f.tokens.len) : (i += 1) {
            const t = f.tokens[i];
            if (t.start >= c.end_off) break;
            // (Two definitions can share a start: `#if` variants.)
            while (next_func < funcs.items.len and funcs.items[next_func].params.?[0] <= i) : (next_func += 1) {
                if (funcs.items[next_func].params.?[0] != i) continue;
                func = funcs.items[next_func];
                try c.enterFunction(func.?.*);
            }
            if (func) |fn_sym| if (i > fn_sym.body.?[1]) {
                func = null;
            };
            switch (t.kind) {
                .directive => if (t.end > c.start_off) try c.directive(t),
                .identifier => {
                    const class = try c.identifier(i, func) orelse continue;
                    if (t.start >= c.start_off) try c.out.append(c.arena, .{ .start = t.start, .end = t.end, .class = class });
                },
                else => {},
            }
        }
    }

    fn enterFunction(c: *Classifier, s: Symbol) !void {
        c.params.clearRetainingCapacity();
        c.param_decls.clearRetainingCapacity();
        c.locals.clearRetainingCapacity();
        for (try c.f.parameters(c.arena, s.params.?)) |p| {
            const q = qualifiersOf(p.signature, p.text(c.f.text));
            const class: Class = .{ .type = .parameter, .mods = if (q.readonly) mod_readonly else 0 };
            try c.params.put(c.arena, p.text(c.f.text), class);
            try c.param_decls.put(c.arena, p.name_start, .{ .type = .parameter, .mods = class.mods | mod_declaration | mod_definition });
        }
    }

    /// The named parameters of a prototype (`int add(int a, int b);`).
    fn prototypeParams(c: *Classifier, s: Symbol) !void {
        const f = c.f;
        const k = f.tokenStartingAt(s.name_start) orelse return;
        if (k + 1 >= f.tokens.len or !f.tokens[k + 1].isPunct(f.text, '(')) return;
        const close = matchingToken(f, k + 1);
        for (try f.parameters(c.arena, .{ k + 1, close })) |p| {
            const q = qualifiersOf(p.signature, p.text(f.text));
            try c.proto_params.put(c.arena, p.name_start, .{ .type = .parameter, .mods = mod_declaration | (if (q.readonly) mod_readonly else 0) });
        }
    }

    fn identifier(c: *Classifier, i: u32, func: ?*const Symbol) !?Class {
        const f = c.f;
        const t = f.tokens[i];
        const name = t.text(f.text);
        if (csyntax.typeof_words.has(name)) return keyword_class;
        if (isReservedWord(name)) return null;
        if (c.decls.get(t.start)) |si| {
            const s = f.symbols[si];
            var class = symbolClass(s);
            class.mods |= declMods(s);
            return class;
        }
        if (c.proto_params.get(t.start)) |class| return class;
        const op = if (f.previousToken(i)) |p| operatorOf(p.text(f.text)) else .none;
        const before_paren = if (nextToken(f, i)) |n| n.isPunct(f.text, '(') else false;
        if (func) |s| {
            const params = s.params.?;
            const body = s.body.?;
            if (i > params[0] and i < params[1]) {
                if (c.param_decls.get(t.start)) |class| return class;
            } else if (i > body[0] and i < body[1] and op == .none) {
                if (f.localDeclStart(i, body[0])) |decl_start| {
                    const class = c.localClass(decl_start, i);
                    try c.locals.put(c.arena, name, class);
                    return .{ .type = class.type, .mods = class.mods | mod_declaration | mod_definition };
                }
                if (c.locals.get(name)) |class| return class;
                if (c.params.get(name)) |class| return class;
            }
        }
        return c.global(name, op, before_paren);
    }

    /// A local declared by tokens `[decl_start, name]`.
    fn localClass(c: *const Classifier, decl_start: u32, name: u32) Class {
        const f = c.f;
        var q: Qualifiers = .{};
        var k = decl_start;
        while (k < name) : (k += 1) {
            const t = f.tokens[k];
            if (t.isPunct(f.text, '*')) q.readonly = false;
            if (t.kind != .identifier) continue;
            const w = t.text(f.text);
            if (csyntax.isUnqualTypeof(w) and k + 1 < name and f.tokens[k + 1].isPunct(f.text, '(')) {
                k = matchingToken(f, k + 1);
                continue;
            }
            if (std.mem.eql(u8, w, "static")) q.static = true;
            if (std.mem.eql(u8, w, "const")) q.readonly = true;
        }
        return .{ .type = .variable, .mods = (if (q.static) mod_static else 0) | (if (q.readonly) mod_readonly else 0) };
    }

    /// A name resolved at file scope, after operator `op`.
    fn global(c: *const Classifier, name: []const u8, op: Operator, before_paren: bool) ?Class {
        return switch (op) {
            // Syntactically a member or a tag even when nothing declares it.
            .member => if (c.names.members.get(name)) |e| e.class else .{ .type = .property },
            .tag_struct => if (c.names.tags.get(name)) |e| e.class else .{ .type = .@"struct" },
            .tag_enum => if (c.names.tags.get(name)) |e| e.class else .{ .type = .@"enum" },
            .none => c.names.ordinaryClass(name, before_paren),
        };
    }

    /// Identifiers inside one preprocessor line: the macro and parameter
    /// names of a `#define` and the names its body uses, and macro names
    /// in `#ifdef`, `#ifndef`, `#undef`, `#if`/`#elif` (`defined(X)` or a
    /// known macro).
    fn directive(c: *Classifier, d: ctoken.Token) !void {
        const body = d.text(c.f.text)[1..]; // after the `#`
        const base = d.start + 1;
        const toks = (try ctoken.tokenize(c.arena, body)).tokens;
        if (toks.len < 2 or toks[0].kind != .identifier) return;
        const kw = toks[0].text(body);
        const is = struct {
            fn is(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.is;
        if (is(kw, "define")) {
            if (toks[1].kind != .identifier) return;
            const name = toks[1].text(body);
            const known = c.names.macros.get(name);
            const lib = if (known) |m| m.class.mods & mod_default_library else 0;
            try c.emit(base, toks[1], .{ .type = .macro, .mods = mod_declaration | mod_definition | lib });
            var params: std.StringHashMapUnmanaged(void) = .empty;
            var k: usize = 2;
            if (toks.len > 2 and toks[2].isPunct(body, '(') and toks[2].start == toks[1].end) {
                k = 3;
                while (k < toks.len and !toks[k].isPunct(body, ')')) : (k += 1) {
                    if (toks[k].kind == .identifier) {
                        try params.put(c.arena, toks[k].text(body), {});
                        try c.emit(base, toks[k], .{ .type = .parameter, .mods = mod_declaration });
                    } else if (toks[k].is(body, .punct, "...")) {
                        try params.put(c.arena, "__VA_ARGS__", {});
                    }
                }
                k += 1;
            }
            while (k < toks.len) : (k += 1) {
                const t = toks[k];
                if (t.kind != .identifier) continue;
                const w = t.text(body);
                if (params.contains(w)) {
                    try c.emit(base, t, .{ .type = .parameter });
                    continue;
                }
                if (csyntax.typeof_words.has(w)) {
                    try c.emit(base, t, keyword_class);
                    continue;
                }
                if (isReservedWord(w)) continue;
                const op = operatorOf(toks[k - 1].text(body));
                const before_paren = k + 1 < toks.len and toks[k + 1].isPunct(body, '(');
                if (c.global(w, op, before_paren)) |class| try c.emit(base, t, class);
            }
        } else if (is(kw, "ifdef") or is(kw, "ifndef") or is(kw, "undef")) {
            if (toks[1].kind == .identifier) try c.emit(base, toks[1], c.macroClass(toks[1].text(body)));
        } else if (is(kw, "if") or is(kw, "elif")) {
            for (toks[1..], 1..) |t, k| {
                if (t.kind != .identifier) continue;
                const w = t.text(body);
                const after_defined = toks[k - 1].is(body, .identifier, "defined") or
                    (k >= 2 and toks[k - 1].isPunct(body, '(') and toks[k - 2].is(body, .identifier, "defined"));
                if (after_defined or c.names.macros.contains(w)) try c.emit(base, t, c.macroClass(w));
            }
        }
    }

    fn macroClass(c: *const Classifier, name: []const u8) Class {
        if (c.names.macros.get(name)) |m| return m.class;
        return .{ .type = .macro };
    }

    /// Append a token of a directive body that starts at `base`.
    fn emit(c: *Classifier, base: u32, t: ctoken.Token, class: Class) !void {
        const start = base + t.start;
        if (start < c.start_off or start >= c.end_off) return;
        try c.out.append(c.arena, .{ .start = start, .end = base + t.end, .class = class });
    }
};

/// The LSP relative encoding: five integers per token (deltaLine,
/// deltaStart, length, type, modifiers), positions in UTF-16 code units.
/// `deltaStart` is relative to the previous token's start on the same
/// line, else to the start of the line.
pub fn encode(arena: std.mem.Allocator, f: *const File, tokens: []const Classified) ![]u32 {
    const data = try arena.alloc(u32, tokens.len * 5);
    var prev_line: u32 = 0;
    var prev_char: u32 = 0;
    for (tokens, 0..) |t, n| {
        const pos = f.position(t.start);
        const delta_line = pos.line - prev_line;
        data[n * 5 + 0] = delta_line;
        data[n * 5 + 1] = if (delta_line == 0) pos.character - prev_char else pos.character;
        data[n * 5 + 2] = utf16Len(f.text[t.start..t.end]);
        data[n * 5 + 3] = @intFromEnum(t.class.type);
        data[n * 5 + 4] = t.class.mods;
        prev_line = pos.line;
        prev_char = pos.character;
    }
    return data;
}

fn utf16Len(s: []const u8) u32 {
    var n: u32 = 0;
    for (s) |b| {
        if (b & 0xC0 != 0x80) n += 1;
        if (b >= 0xF0) n += 1;
    }
    return n;
}

/// A semanticTokens/full/delta edit: replace `deleteCount` integers at
/// `start` of the previous data with `data`.
pub const Edit = struct { start: u32, deleteCount: u32, data: []const u32 };

/// The single edit turning `old` into `new` (common prefix and suffix
/// kept), or null when they are equal.
pub fn diff(old: []const u32, new: []const u32) ?Edit {
    var prefix: usize = 0;
    while (prefix < old.len and prefix < new.len and old[prefix] == new[prefix]) prefix += 1;
    if (prefix == old.len and prefix == new.len) return null;
    var suffix: usize = 0;
    while (suffix < old.len - prefix and suffix < new.len - prefix and
        old[old.len - 1 - suffix] == new[new.len - 1 - suffix]) suffix += 1;
    return .{
        .start = @intCast(prefix),
        .deleteCount = @intCast(old.len - prefix - suffix),
        .data = new[prefix .. new.len - suffix],
    };
}

// ── tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

/// `name:type[+mods]` for each classified identifier of `src`, space
/// separated; modifiers as letters: d(eclaration) D(efinition) r(eadonly)
/// s(tatic) l(ibrary).
fn describe(arena: std.mem.Allocator, src: []const u8) ![]const u8 {
    const f = try File.parse(testing.allocator, src);
    defer f.destroy();
    const v: View = .{ .file = f, .path = null, .uri = "untitled:t" };
    const names = try Names.fromFile(arena, v);
    var out: std.ArrayList(u8) = .empty;
    for (try classify(arena, &names, f, 0, @intCast(src.len))) |t| {
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.print(arena, "{s}:{s}", .{ src[t.start..t.end], token_types[@intFromEnum(t.class.type)] });
        if (t.class.mods != 0) try out.append(arena, '+');
        for ("dDrsl", 0..) |letter, bit| {
            if (t.class.mods & (@as(u32, 1) << @intCast(bit)) != 0) try out.append(arena, letter);
        }
    }
    return out.items;
}

test "classify: locals shadow globals, parameters, members, tags" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        "count:variable+dD P:struct+dD x:property+dD count:function+d n:parameter+d f:function+dD P:struct p:parameter+dD p:parameter x:property count:variable count:variable+dD count:variable",
        try describe(a,
            \\int count;
            \\struct P { int x; };
            \\int count(int n);
            \\int f(struct P *p) { p->x = count; int count = 1; return count; }
        ),
    );
}

test "classify: macros, typedefs, enum constants, function pointers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        "MAX:macro+dD a:parameter+d b:parameter+d a:parameter b:parameter a:parameter b:parameter " ++
            "LIMIT:macro+dD size_type:type+dD Color:enum+dD RED:enumMember+dDr GREEN:enumMember+dDr " ++
            "handler:variable+dD f:function+d g:function+dDs size_type:type s:variable+dD LIMIT:macro " ++
            "Color:enum c:variable+dD RED:enumMember+r handler:variable f:function MAX:macro s:variable c:variable",
        try describe(a,
            \\#define MAX(a, b) ((a) > (b) ? (a) : (b))
            \\#define LIMIT 10
            \\typedef unsigned long size_type;
            \\enum Color { RED, GREEN };
            \\int (*handler)(int);
            \\int f(void);
            \\static int g(void) { size_type s = LIMIT; enum Color c = RED; handler(f()); return MAX(s, c); }
        ),
    );
}

test "classify: readonly and static, function-like macros need a paren" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        "max:macro+dD x:parameter+d x:parameter max:function+d ptr:variable+dD cptr:variable+dDr arr:variable+dDr " ++
            "f:function+dD k:parameter+dDr local:variable+dDrs p:variable+dD max:function max:macro k:parameter+r local:variable+rs",
        try describe(a,
            \\#define max(x) (x)
            \\int max(int, int);
            \\const char *ptr;
            \\char *const cptr = 0;
            \\const int arr[2];
            \\void f(const int k) { static const int local = 1; int (*p)(int, int) = max; max(k); (void)local; }
        ),
    );
}

test "classify: the typeof family is a keyword; typeof_unqual drops const" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        "limit:variable+dDr typeof_unqual:keyword limit:variable+r counter:variable+dD " ++
            "__typeof_unqual__:keyword copy:variable+dD __typeof__:keyword limit:variable+r same:variable+dD " ++
            "T:macro+dD typeof:keyword " ++
            "f:function+dD typeof_unqual:keyword limit:variable+r v:parameter+dD " ++
            "typeof_unqual:keyword v:parameter local:variable+dD typeof:keyword ro:variable+dDr " ++
            "local:variable ro:variable+r v:parameter",
        try describe(a,
            \\const int limit = 1;
            \\typeof_unqual(limit) counter;
            \\__typeof_unqual__(const int) copy;
            \\__typeof__(limit) same;
            \\#define T typeof(int)
            \\int f(typeof_unqual(limit) v) {
            \\    typeof_unqual(v) local = 0;
            \\    typeof(const int) ro = 1;
            \\    return local + ro + v;
            \\}
        ),
    );
}

test "classify: directives and range" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        "FEATURE:macro+dD FEATURE:macro OTHER:macro FEATURE:macro v:variable+dD",
        try describe(a,
            \\#define FEATURE 1
            \\#ifdef FEATURE
            \\#if defined(OTHER) && FEATURE > 0 && UNKNOWN
            \\int v;
            \\#endif
            \\#endif
            \\#include "x.h"
        ),
    );

    // A range inside a function still knows its locals.
    const src = "int g;\nint f(int g) {\n  int x = g;\n  return x;\n}\n";
    const f = try File.parse(testing.allocator, src);
    defer f.destroy();
    const v: View = .{ .file = f, .path = null, .uri = "untitled:t" };
    const names = try Names.fromFile(a, v);
    const line3: u32 = @intCast(std.mem.indexOf(u8, src, "  return").?);
    const got = try classify(a, &names, f, line3, @intCast(src.len));
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqual(TokenType.variable, got[0].class.type);
    try testing.expectEqual(@as(u32, 0), got[0].class.mods);
}

test "encode: relative positions in UTF-16 units" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // "é" is one UTF-16 unit, "😀" two.
    const src = "int a; /* é😀 */ int b;\nint cé;\n";
    const f = try File.parse(testing.allocator, src);
    defer f.destroy();
    const v: View = .{ .file = f, .path = null, .uri = "untitled:t" };
    const names = try Names.fromFile(a, v);
    const data = try encode(a, f, try classify(a, &names, f, 0, @intCast(src.len)));
    const def = mod_declaration | mod_definition;
    const variable = @intFromEnum(TokenType.variable);
    try testing.expectEqualSlices(u32, &.{
        0, 4, 1, variable, def,
        0, 17, 1, variable, def, // `b` at column 21: 4 + 17
        1, 4, 2, variable, def, // next line, absolute column; `cé` is 2 units
    }, data);
}

test "diff: one edit between common prefix and suffix" {
    try testing.expect(diff(&.{ 1, 2, 3 }, &.{ 1, 2, 3 }) == null);
    const e = diff(&.{ 1, 2, 3, 4, 5 }, &.{ 1, 2, 9, 9, 4, 5 }).?;
    try testing.expectEqual(@as(u32, 2), e.start);
    try testing.expectEqual(@as(u32, 1), e.deleteCount);
    try testing.expectEqualSlices(u32, &.{ 9, 9 }, e.data);
    const grow = diff(&.{ 1, 1 }, &.{ 1, 1, 1 }).?;
    try testing.expectEqual(@as(u32, 2), grow.start);
    try testing.expectEqual(@as(u32, 0), grow.deleteCount);
    try testing.expectEqualSlices(u32, &.{1}, grow.data);
}
