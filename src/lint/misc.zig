//! `misc-*` and `cert-*` checks.

const std = @import("std");
const cparse = @import("cparse");
const csyntax = cparse.csyntax;
const source = @import("source.zig");
const rules = @import("rules.zig");
const engine = @import("engine.zig");

const Ctx = rules.Ctx;
const Source = source.Source;
const none = source.none;

/// Does an identifier `name` occur in the tokens `from..to` (exclusive)
/// other than as a member name (`.name`, `->name`) or at `skip`? Words of
/// preprocessor lines count too: a macro defined in the body may use it.
pub fn usedIn(src: *const Source, name: []const u8, from: u32, to: u32, skip: u32) bool {
    var i = from;
    while (i < to) : (i += 1) {
        if (i == skip or src.isDead(i)) continue;
        const t = src.toks[i];
        switch (t.kind) {
            .identifier => {
                if (!std.mem.eql(u8, t.text(src.text), name)) continue;
                const p = src.prev(i);
                if (p != none and (src.isPunct(p, '.') or src.isOp(p, "->"))) continue;
                return true;
            },
            .directive => if (containsWord(t.text(src.text), name)) return true,
            else => {},
        }
    }
    return false;
}

pub fn containsWord(text: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, word)) |at| : (from = at + 1) {
        const before_ok = at == 0 or !cparse.ctoken.isIdentChar(text[at - 1]);
        const end = at + word.len;
        const after_ok = end >= text.len or !cparse.ctoken.isIdentChar(text[end]);
        if (before_ok and after_ok) return true;
    }
    return false;
}

/// Named parameters a function definition's body never mentions. Like
/// clang-tidy (StrictMode off), functions with an empty body are exempt,
/// and so are old-style (K&R) definitions and `__attribute__((unused))`
/// parameters.
pub fn unusedParameters(ctx: *Ctx) !void {
    const src = ctx.src;
    const strict = ctx.optionBool("StrictMode", false);
    for (src.functions) |f| {
        const params = f.sym.params orelse continue;
        const body = f.sym.body.?;
        // K&R: declarations between `)` and `{`.
        if (src.next(params[1]) != body[0] and !onlyAttributes(src, params[1], body[0])) continue;
        if (!strict and emptyBody(src, body[0], body[1])) continue;
        for (try src.file.parameters(ctx.arena, params)) |p| {
            if (std.mem.indexOf(u8, p.signature, "unused") != null) continue;
            const name = p.text(src.text);
            if (usedIn(src, name, body[0] + 1, body[1], none)) continue;
            try ctx.report(p.name_start, "parameter '{s}' is unused", .{name});
        }
    }
}

/// No live token between `open` and `close` (code the compiler skipped
/// counts as nothing, as clang sees it).
fn emptyBody(src: *const Source, open: u32, close: u32) bool {
    var i = src.next(open);
    while (i != none and i < close) : (i = src.next(i)) {
        if (!src.isDead(i)) return false;
    }
    return true;
}

/// Only `__attribute__((...))` / `__asm__(...)` groups between `a` and `b`.
fn onlyAttributes(src: *const Source, a: u32, b: u32) bool {
    var i = src.next(a);
    while (i != none and i < b) {
        const w = src.tokText(i);
        if (!(std.mem.startsWith(u8, w, "__attribute") or std.mem.startsWith(u8, w, "__asm") or std.mem.eql(u8, w, "asm"))) return false;
        const open = src.next(i);
        if (!src.isPunct(open, '(') or src.match[open] == none) return false;
        i = src.next(src.match[open]);
    }
    return true;
}

/// clang-tidy's default cert-err33-c CheckedFunctions.
pub const err33_functions = [_][]const u8{
    "aligned_alloc", "asctime_s",   "at_quick_exit", "atexit",        "bsearch",     "bsearch_s",     "btowc",        "c16rtomb",    "c32rtomb",
    "calloc",        "clock",       "cnd_broadcast", "cnd_init",      "cnd_signal",  "cnd_timedwait", "cnd_wait",     "ctime_s",     "fclose",
    "fflush",        "fgetc",       "fgetpos",       "fgets",         "fgetwc",      "fopen",         "fopen_s",      "fprintf",     "fprintf_s",
    "fputc",         "fputs",       "fputwc",        "fputws",        "fread",       "freopen",       "freopen_s",    "fscanf",      "fscanf_s",
    "fseek",         "fsetpos",     "ftell",         "fwprintf",      "fwprintf_s",  "fwrite",        "fwscanf",      "fwscanf_s",   "getc",
    "getchar",       "getenv",      "getenv_s",      "gets_s",        "getwc",       "getwchar",      "gmtime",       "gmtime_s",    "localtime",
    "localtime_s",   "malloc",      "mbrtoc16",      "mbrtoc32",      "mbsrtowcs",   "mbsrtowcs_s",   "mbstowcs",     "mbstowcs_s",  "memchr",
    "mktime",        "mtx_init",    "mtx_lock",      "mtx_timedlock", "mtx_trylock", "mtx_unlock",    "printf_s",     "putc",        "putwc",
    "raise",         "realloc",     "remove",        "rename",        "scanf",       "scanf_s",       "setlocale",    "setvbuf",     "signal",
    "snprintf",      "snprintf_s",  "sprintf",       "sprintf_s",     "sscanf",      "sscanf_s",      "strchr",       "strerror_s",  "strftime",
    "strpbrk",       "strrchr",     "strstr",        "strtod",        "strtof",      "strtoimax",     "strtok",       "strtok_s",    "strtol",
    "strtold",       "strtoll",     "strtoul",       "strtoull",      "strtoumax",   "strxfrm",       "swprintf",     "swprintf_s",  "swscanf",
    "swscanf_s",     "thrd_create", "thrd_detach",   "thrd_join",     "thrd_sleep",  "time",          "timespec_get", "tmpfile",     "tmpfile_s",
    "tmpnam",        "tmpnam_s",    "tss_create",    "tss_get",       "tss_set",     "ungetc",        "ungetwc",      "vfprintf",    "vfprintf_s",
    "vfscanf",       "vfscanf_s",   "vfwprintf",     "vfwprintf_s",   "vfwscanf",    "vfwscanf_s",    "vprintf_s",    "vscanf",      "vscanf_s",
    "vsnprintf",     "vsnprintf_s", "vsprintf",      "vsprintf_s",    "vsscanf",     "vsscanf_s",     "vswprintf",    "vswprintf_s", "vswscanf",
    "vswscanf_s",    "vwprintf_s",  "vwscanf",       "vwscanf_s",     "wcrtomb",     "wcschr",        "wcsftime",     "wcspbrk",     "wcsrchr",
    "wcsrtombs",     "wcsrtombs_s", "wcsstr",        "wcstod",        "wcstof",      "wcstoimax",     "wcstok",       "wcstok_s",    "wcstol",
    "wcstold",       "wcstoll",     "wcstombs",      "wcstombs_s",    "wcstoul",     "wcstoull",      "wcstoumax",    "wcsxfrm",     "wctob",
    "wctrans",       "wctype",      "wmemchr",       "wprintf_s",     "wscanf",      "wscanf_s",
};

fn checkedFunction(ctx: *const Ctx, name: []const u8) bool {
    if (ctx.cfg.option(ctx.check, "CheckedFunctions")) |list| {
        // `^::name$;^::other$` (or plain names).
        var it = std.mem.tokenizeScalar(u8, list, ';');
        while (it.next()) |raw| {
            var n = std.mem.trim(u8, raw, " ");
            if (std.mem.startsWith(u8, n, "^")) n = n[1..];
            if (std.mem.startsWith(u8, n, "::")) n = n[2..];
            if (std.mem.endsWith(u8, n, "$")) n = n[0 .. n.len - 1];
            if (std.mem.eql(u8, n, name)) return true;
        }
        return false;
    }
    for (err33_functions) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// A call to a function in CheckedFunctions as a whole statement, its
/// result dropped (a `(void)` cast is the documented way to say so).
pub fn certErr33c(ctx: *Ctx) !void {
    const src = ctx.src;
    for (src.functions) |f| for (f.stmts) |s| {
        if (s.kind != .other) continue;
        const name_tok = s.first;
        if (!src.isIdent(name_tok)) continue;
        const open = src.next(name_tok);
        if (!src.isPunct(open, '(') or src.match[open] == none) continue;
        if (src.next(src.match[open]) != s.last or !src.isPunct(s.last, ';')) continue;
        const name = src.tokText(name_tok);
        if (!checkedFunction(ctx, name)) continue;
        try ctx.reportTok(name_tok, "the value returned by this function should not be disregarded; neglecting it may lead to errors", .{});
    };
}

// ── tests ───────────────────────────────────────────────────────────────────

const expect = engine.expectFindings;

test "misc-unused-parameters" {
    try expect("a.c", "misc-unused-parameters",
        \\struct s { int a; };
        \\int f(int a, int b, int c, int __attribute__((unused)) d) {
        \\#define USE_C (c + 1)
        \\    (void)b;
        \\    return USE_C;
        \\}
        \\int g(int a) {}
        \\int h(int a, struct s *p) { return p->a; }
        \\int k(a) int a; { return 0; }
        \\int m(int a) { return 0; } // NOLINT
        \\int n(void (*cb)(int x)) { return 0; }
    , &.{
        .{ .line = 2, .col = 11, .check = "misc-unused-parameters" },
        .{ .line = 8, .col = 11, .check = "misc-unused-parameters" },
        .{ .line = 11, .col = 14, .check = "misc-unused-parameters" },
    });
    // A body the compiler skips entirely counts as empty.
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cfg = try @import("config.zig").merge(arena, "-*", &.{}, .{ .checks = "misc-unused-parameters" });
    const r = try engine.lintText(arena, "a.c", "void f(int a)\n{\n#if ORIGCODE\n    g();\n#endif\n}\n", &cfg, .{ .inactive = &.{.{ .first = 3, .last = 3 }} });
    try std.testing.expectEqual(@as(usize, 0), r.findings.len);
}

test "cert-err33-c" {
    try expect("a.c", "cert-err33-c",
        \\typedef struct F FILE;
        \\int fclose(FILE *);
        \\int fputs(const char *, FILE *);
        \\void *malloc(unsigned long);
        \\int printf(const char *, ...);
        \\struct P { void *(*malloc)(int); } *p;
        \\void f(FILE *fp) {
        \\    fclose(fp);
        \\    (void)fclose(fp);
        \\    if (fclose(fp)) return;
        \\    if (fp) fputs("x", fp);
        \\    printf("x");
        \\    p->malloc(3);
        \\    malloc(3); // NOLINT(cert-err33-c)
        \\}
    , &.{
        .{ .line = 8, .col = 5, .check = "cert-err33-c" },
        .{ .line = 11, .col = 13, .check = "cert-err33-c" },
    });
}

test {
    _ = csyntax;
}
