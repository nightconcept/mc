//! `clang-diagnostic-*`: compiler warnings. Most come from compiling the
//! file with tcc (`-Wall`), named after the clang warning flag that covers
//! the same problem (`tccCheckName`); clang warnings tcc lacks are native
//! checks here, with clang's message.

const std = @import("std");
const source = @import("source.zig");
const rules = @import("rules.zig");
const engine = @import("engine.zig");
const misc = @import("misc.zig");
const fix = @import("fix.zig");

const Ctx = rules.Ctx;
const Source = source.Source;
const Stmt = source.Stmt;
const none = source.none;

const TccName = struct { needle: []const u8, check: []const u8 };

/// tcc warning text -> clang flag. First match wins; the rest are
/// `clang-diagnostic-warning`, clang-tidy's name for a warning with no flag.
const tcc_names = [_]TccName{
    .{ .needle = "implicit declaration of function", .check = "clang-diagnostic-implicit-function-declaration" },
    .{ .needle = "assignment makes pointer from integer", .check = "clang-diagnostic-int-conversion" },
    .{ .needle = "assignment makes integer from pointer", .check = "clang-diagnostic-int-conversion" },
    .{ .needle = "assignment from incompatible pointer type", .check = "clang-diagnostic-incompatible-pointer-types" },
    .{ .needle = "discards qualifiers", .check = "clang-diagnostic-incompatible-pointer-types-discards-qualifiers" },
    .{ .needle = "cast between pointer and integer of different size", .check = "clang-diagnostic-pointer-to-int-cast" },
    .{ .needle = "pointer/integer mismatch", .check = "clang-diagnostic-pointer-integer-compare" },
    .{ .needle = "declared but not used", .check = "clang-diagnostic-unused-label" },
    .{ .needle = "multi-character character constant", .check = "clang-diagnostic-multichar" },
    .{ .needle = "label at end of compound statement", .check = "clang-diagnostic-c23-extensions" },
    .{ .needle = "#warning", .check = "clang-diagnostic-#warnings" },
    .{ .needle = " redefined", .check = "clang-diagnostic-macro-redefined" },
    .{ .needle = "might return no value", .check = "clang-diagnostic-return-type" },
    .{ .needle = "'return' with no value", .check = "clang-diagnostic-return-type" },
    .{ .needle = "void function returns a value", .check = "clang-diagnostic-return-type" },
    .{ .needle = "type defaults to int", .check = "clang-diagnostic-implicit-int" },
    .{ .needle = "shift count", .check = "clang-diagnostic-shift-count-overflow" },
    .{ .needle = "integer constant overflow", .check = "clang-diagnostic-integer-overflow" },
    .{ .needle = "initializer-string for array is too long", .check = "clang-diagnostic-excess-initializers" },
    .{ .needle = "unknown escape sequence", .check = "clang-diagnostic-unknown-escape-sequence" },
    .{ .needle = "missing terminating", .check = "clang-diagnostic-invalid-pp-token" },
    .{ .needle = "extra tokens after directive", .check = "clang-diagnostic-extra-tokens" },
    .{ .needle = "unknown preprocessing directive", .check = "clang-diagnostic-unknown-directives" },
    .{ .needle = "#pragma", .check = "clang-diagnostic-unknown-pragmas" },
    .{ .needle = "attribute ignored", .check = "clang-diagnostic-ignored-attributes" },
    .{ .needle = "useless type defines no instances", .check = "clang-diagnostic-missing-declarations" },
    .{ .needle = "ill-formed UTF-8", .check = "clang-diagnostic-invalid-source-encoding" },
    .{ .needle = "pasting", .check = "clang-diagnostic-invalid-token-paste" },
};

pub fn tccCheckName(message: []const u8) []const u8 {
    for (tcc_names) |n| if (std.mem.indexOf(u8, message, n.needle) != null) return n.check;
    return "clang-diagnostic-warning";
}

/// An assignment that is the whole condition of an `if`, `while`,
/// `do`-`while` or `for` (clang's -Wparentheses); extra parentheses
/// silence it.
pub fn parentheses(ctx: *Ctx) !void {
    const src = ctx.src;
    for (src.functions) |f| for (f.stmts) |s| {
        var lo: u32 = none;
        var hi: u32 = none;
        switch (s.kind) {
            .@"if", .@"while", .do => if (s.cond_open != none) {
                lo = s.cond_open;
                hi = s.cond_close;
            },
            .@"for" => {
                // The middle clause of the header.
                var j = s.cond_open + 1;
                var semis: [2]u32 = .{ none, none };
                var n: usize = 0;
                while (j < s.cond_close and n < 2) : (j += 1) {
                    if (src.isPunct(j, '(') or src.isPunct(j, '[') or src.isPunct(j, '{')) {
                        if (src.match[j] == none) break;
                        j = src.match[j];
                        continue;
                    }
                    if (src.isPunct(j, ';')) {
                        semis[n] = j;
                        n += 1;
                    }
                }
                if (n == 2) {
                    lo = semis[0];
                    hi = semis[1];
                }
            },
            else => {},
        }
        if (lo == none) continue;
        var assign: u32 = none;
        var j = lo + 1;
        while (j < hi) : (j += 1) {
            const t = src.toks[j];
            if (t.kind == .directive) continue;
            if (src.isPunct(j, '(') or src.isPunct(j, '[') or src.isPunct(j, '{')) {
                if (src.match[j] == none or src.match[j] > hi) break;
                j = src.match[j];
                continue;
            }
            if (src.isPunct(j, ',') or src.isPunct(j, '?')) {
                assign = none;
                break;
            }
            if (assign == none and src.isOp(j, "=")) assign = j;
        }
        if (assign == none) continue;
        // clang's two notes, offered in the editor; neither is applied by
        // `mc lint --fix` (clang-tidy doesn't apply note fixes either).
        const first = src.next(lo);
        const last = src.prev(hi);
        var fixes: []const fix.Fix = &.{};
        if (first != none and last != none and first <= last and !src.anyDirectiveBetween(lo, hi)) {
            const a = src.toks[first].start;
            const b = src.toks[last].end;
            const at = src.toks[assign].start;
            fixes = try ctx.arena.dupe(fix.Fix, &.{
                .{ .title = "Place parentheses around the assignment to silence this warning", .auto = false, .preferred = false, .edits = try ctx.arena.dupe(fix.Edit, &.{
                    .{ .start = a, .end = a, .text = "(" },
                    .{ .start = b, .end = b, .text = ")" },
                }) },
                .{ .title = "Use '==' to turn this assignment into an equality comparison", .auto = false, .preferred = false, .edits = try ctx.arena.dupe(fix.Edit, &.{
                    .{ .start = at, .end = at + 1, .text = "==" },
                }) },
            });
        }
        try ctx.reportFix(src.toks[assign].start, fixes, "using the result of an assignment as a condition without parentheses", .{});
    };
}

/// `if (x);` with the `;` on the line of the `)` and no `else`; `switch`
/// likewise; `for`/`while` likewise when the next statement is a block or
/// is indented deeper than the loop (clang's -Wempty-body).
pub fn emptyBody(ctx: *Ctx) !void {
    const src = ctx.src;
    for (src.functions) |f| for (f.stmts, 0..) |s, si| {
        if (s.body == none or s.cond_close == none) continue;
        const body = f.stmts[s.body];
        if (body.kind != .null) continue;
        if (src.lineOfTok(body.first) != src.lineOfTok(s.cond_close)) continue;
        const what: []const u8 = switch (s.kind) {
            .@"if" => if (s.else_tok != none) continue else "if statement",
            .@"switch" => "switch statement",
            .@"for", .@"while" => blk: {
                if (!s.direct) continue;
                const next = nextSibling(f.stmts, @intCast(si)) orelse continue;
                const n = f.stmts[next];
                if (n.kind != .compound and src.colOfTok(n.first) <= src.colOfTok(s.first)) continue;
                break :blk if (s.kind == .@"for") "for loop" else "while loop";
            },
            else => continue,
        };
        try ctx.reportTok(body.first, "{s} has empty body", .{what});
    };
}

fn nextSibling(stmts: []const Stmt, si: u32) ?u32 {
    const s = stmts[si];
    var k = si + 1;
    while (k < stmts.len) : (k += 1) {
        if (stmts[k].parent == s.parent and stmts[k].first > s.last) return k;
    }
    return null;
}

/// Is `sym` declared `static` (its declaration text has the word)?
fn isStatic(sym: source.Symbol) bool {
    return misc.containsWord(sym.signature, "static");
}

fn hasUnusedAttribute(sig: []const u8) bool {
    return misc.containsWord(sig, "unused") or misc.containsWord(sig, "__unused__") or
        misc.containsWord(sig, "used") or misc.containsWord(sig, "__used__") or
        misc.containsWord(sig, "constructor") or misc.containsWord(sig, "destructor");
}

/// Is the identifier `name` used anywhere in the file other than as the
/// name of one of its own declarations?
fn usedInFile(src: *const Source, name: []const u8, decl_offsets: []const u32) bool {
    for (src.toks, 0..) |t, k| {
        // A use in code the compiler skips is no use (clang agrees).
        if (src.isDead(@intCast(k))) continue;
        switch (t.kind) {
            .identifier => {
                if (!std.mem.eql(u8, t.text(src.text), name)) continue;
                if (std.mem.indexOfScalar(u32, decl_offsets, t.start) != null) continue;
                const p = src.prev(@intCast(k));
                if (p != none and (src.isPunct(p, '.') or src.isOp(p, "->"))) continue;
                return true;
            },
            .directive => if (misc.containsWord(t.text(src.text), name)) return true,
            else => {},
        }
    }
    return false;
}

fn declOffsets(ctx: *Ctx, name: []const u8, kind: @import("cparse").csyntax.Kind) ![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    for (ctx.src.file.symbols) |sym| {
        if (sym.kind == kind and std.mem.eql(u8, sym.name, name)) try out.append(ctx.arena, sym.name_start);
    }
    return out.items;
}

/// A `static` function defined in a source file (not a header) and never
/// used in it.
pub fn unusedFunction(ctx: *Ctx) !void {
    const src = ctx.src;
    if (src.is_header) return;
    for (src.file.symbols) |sym| {
        if (sym.kind != .function or sym.body == null) continue;
        // `static void f(void);` then `void f(void) { }` is static too.
        const static_somewhere = for (src.file.symbols) |d| {
            if (d.kind == .function and std.mem.eql(u8, d.name, sym.name) and isStatic(d)) break true;
        } else false;
        if (!static_somewhere) continue;
        if (hasUnusedAttribute(sym.signature)) continue;
        if (usedInFile(src, sym.name, try declOffsets(ctx, sym.name, .function))) continue;
        try ctx.report(sym.name_start, "unused function '{s}'", .{sym.name});
    }
}

/// Unused `static` file-scope variables (not `const` ones, see below) and
/// unused locals.
pub fn unusedVariable(ctx: *Ctx) !void {
    try unusedStatics(ctx, false);
    try unusedLocals(ctx);
}

/// Unused `static` file-scope variables that are themselves `const`
/// (`static const int x`, `static char *const p`).
pub fn unusedConstVariable(ctx: *Ctx) !void {
    try unusedStatics(ctx, true);
}

fn unusedStatics(ctx: *Ctx, want_const: bool) !void {
    const src = ctx.src;
    if (src.is_header) return;
    for (src.file.symbols) |sym| {
        if (sym.kind != .variable or !sym.definition or sym.parent != null or !isStatic(sym)) continue;
        if (hasUnusedAttribute(sym.signature)) continue;
        if (isConstObject(sym.signature, sym.name) != want_const) continue;
        if (usedInFile(src, sym.name, try declOffsets(ctx, sym.name, .variable))) continue;
        try ctx.report(sym.name_start, "unused variable '{s}'", .{sym.name});
    }
}

/// Is the declared object itself const: `const` after the last `*` of the
/// declarator, or anywhere when there is no `*`?
fn isConstObject(sig: []const u8, name: []const u8) bool {
    var before = sig;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, sig, from, name)) |at| : (from = at + 1) {
        const end = at + name.len;
        const ok_l = at == 0 or !isIdentChar(sig[at - 1]);
        const ok_r = end >= sig.len or !isIdentChar(sig[end]);
        if (ok_l and ok_r) {
            before = sig[0..at];
            break;
        }
    }
    if (std.mem.lastIndexOfScalar(u8, before, '*')) |star| return misc.containsWord(before[star..], "const");
    return misc.containsWord(before, "const");
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

fn unusedLocals(ctx: *Ctx) !void {
    const src = ctx.src;
    for (src.functions) |f| {
        const body = f.sym.body.?;
        // Bodies of local struct/union/enum definitions declare members,
        // not variables.
        var skip_until: u32 = 0;
        var i = body[0] + 1;
        while (i < body[1]) : (i += 1) {
            if (i < skip_until) continue;
            if (src.isPunct(i, '{')) {
                const p = src.prev(i);
                const pp = src.prev(p);
                if (p != none and (isAggregateWord(src, p) or (src.isIdent(p) and pp != none and isAggregateWord(src, pp)))) {
                    if (src.match[i] != none) skip_until = src.match[i];
                }
                continue;
            }
            if (src.toks[i].kind != .identifier) continue;
            const decl = src.file.localDeclStart(i, body[0]) orelse continue;
            var k = decl;
            var skip = false;
            while (k < i) : (k += 1) {
                if (src.toks[k].kind != .identifier) continue;
                const w = src.tokText(k);
                // `cleanup(fn)` runs fn on it: a use.
                if (std.mem.eql(u8, w, "extern") or std.mem.eql(u8, w, "typedef") or
                    std.mem.eql(u8, w, "unused") or std.mem.eql(u8, w, "__unused__") or
                    std.mem.eql(u8, w, "cleanup") or std.mem.eql(u8, w, "__cleanup__")) skip = true;
            }
            if (skip) continue;
            // `int a, b;` after a type that is a macro call: the scan can
            // take `FOO(x) y;` for a declaration; only trust names that
            // follow a type word or a `*`.
            const name = src.tokText(i);
            if (misc.usedIn(src, name, i + 1, body[1], none)) continue;
            // A macro defined elsewhere in the file may use it (`#define
            // jump() if (cond) ...`); without expanding, assume it does.
            if (inSomeDefine(src, name)) continue;
            try ctx.reportTok(i, "unused variable '{s}'", .{name});
        }
    }
}

fn inSomeDefine(src: *const Source, name: []const u8) bool {
    for (src.toks) |t| {
        if (t.kind != .directive) continue;
        const d = t.text(src.text);
        if (std.mem.indexOf(u8, d, "define") == null) continue;
        if (misc.containsWord(d, name)) return true;
    }
    return false;
}

fn isAggregateWord(src: *const Source, i: u32) bool {
    return src.isWord(i, "struct") or src.isWord(i, "union") or src.isWord(i, "enum");
}

// ── tests ───────────────────────────────────────────────────────────────────

const expect = engine.expectFindings;

test "tcc warnings map to clang flags" {
    try std.testing.expectEqualStrings("clang-diagnostic-implicit-function-declaration", tccCheckName("implicit declaration of function 'f'"));
    try std.testing.expectEqualStrings("clang-diagnostic-unused-label", tccCheckName("label 'out' declared but not used"));
    try std.testing.expectEqualStrings("clang-diagnostic-warning", tccCheckName("something new"));
}

test "clang-diagnostic-parentheses" {
    try expect("a.c", "clang-diagnostic-parentheses",
        \\int f(int a, int b) {
        \\    if (a = b) a++;
        \\    if ((a = b)) a++;
        \\    if ((a = b) != 0) a++;
        \\    while (a = b || a) a--;
        \\    for (a = 0; a = b; a++) {}
        \\    do a++; while (a = b);
        \\    if (a == b) a++;
        \\    if (a = b) a++; // NOLINT
        \\    return a;
        \\}
    , &.{
        .{ .line = 2, .col = 11, .check = "clang-diagnostic-parentheses" },
        .{ .line = 5, .col = 14, .check = "clang-diagnostic-parentheses" },
        .{ .line = 6, .col = 19, .check = "clang-diagnostic-parentheses" },
        .{ .line = 7, .col = 22, .check = "clang-diagnostic-parentheses" },
    });
    // clang's two notes, neither applied by `--fix`.
    try engine.expectFixes("a.c", "clang-diagnostic-parentheses", "void f(int a, int b) { while (a = b || a) a--; }", &.{
        "void f(int a, int b) { while ((a = b || a)) a--; }",
        "void f(int a, int b) { while (a == b || a) a--; }",
    }, &.{ false, false });
}

test "clang-diagnostic-empty-body" {
    try expect("a.c", "clang-diagnostic-empty-body",
        \\int f(int a) {
        \\    if (a);
        \\    if (a)
        \\        ;
        \\    if (a); else a++;
        \\    while (a--);
        \\        a++;
        \\    for (;;);
        \\    a++;
        \\    switch (a);
        \\    if (a); // NOLINT
        \\    return a;
        \\}
    , &.{
        .{ .line = 2, .col = 11, .check = "clang-diagnostic-empty-body" },
        .{ .line = 6, .col = 16, .check = "clang-diagnostic-empty-body" },
        .{ .line = 10, .col = 15, .check = "clang-diagnostic-empty-body" },
    });
}

test "clang-diagnostic-unused-function, -variable, -const-variable" {
    try expect("a.c", "clang-diagnostic-unused-*",
        \\static int helper(int);
        \\static int helper(int a) { return a; }
        \\static int used(void) { return 1; }
        \\static int __attribute__((unused)) kept(void) { return 2; }
        \\static int counter;
        \\static const int limit = 3;
        \\static const char *name = "x";
        \\static int referenced;
        \\#define REF referenced
        \\int f(void) {
        \\    int a = 1, b;
        \\    int c;
        \\    struct { int m; } s;
        \\    s.m = 0;
        \\    for (int i = 0; ; ) break;
        \\    return a + used() + REF;
        \\}
        \\static int nolint; // NOLINT
    , &.{
        .{ .line = 2, .col = 12, .check = "clang-diagnostic-unused-function" },
        .{ .line = 5, .col = 12, .check = "clang-diagnostic-unused-variable" },
        .{ .line = 6, .col = 18, .check = "clang-diagnostic-unused-const-variable" },
        .{ .line = 7, .col = 20, .check = "clang-diagnostic-unused-variable" },
        .{ .line = 11, .col = 16, .check = "clang-diagnostic-unused-variable" },
        .{ .line = 12, .col = 9, .check = "clang-diagnostic-unused-variable" },
        .{ .line = 15, .col = 14, .check = "clang-diagnostic-unused-variable" },
    });
    // A definition is static when an earlier declaration says so.
    try expect("a.c", "clang-diagnostic-unused-function",
        \\static void later(void);
        \\void later(void) { }
    , &.{
        .{ .line = 2, .col = 6, .check = "clang-diagnostic-unused-function" },
    });
    // `cleanup(fn)` uses the variable; so may a macro defined in the file.
    try expect("a.c", "clang-diagnostic-unused-variable",
        \\void done(int *p);
        \\#define jump() if (cond) return 1
        \\int f(int a) {
        \\    int __attribute__((cleanup(done))) d = 0;
        \\    int cond = a > 1;
        \\    jump();
        \\    return 0;
        \\}
    , &.{});
    // Headers: static functions and variables may be used by includers.
    try expect("a.h", "clang-diagnostic-unused-*", "static int helper(int a) { return a; }\nstatic int counter;\n", &.{});
}
