/* Test runner for `mc test`: compiled once into every runner, next to the
 * test sources (which are compiled with -DMC_TEST). It holds the registry,
 * the assertion helpers declared in <mc/test.h>, and main().
 *
 * mc compiles the project with -Dmain=mc__app_main so the application's own
 * main() (and its inline tests) can be linked in; undo that here.
 *
 *   runner [--tu FILE]... [--filter NAME]... [--start-after INDEX]
 *
 * --tu keeps tests compiled in the given translation units (__BASE_FILE__),
 * --filter keeps tests whose name contains any given substring, and
 * --start-after skips tests up to and including INDEX (mc relaunches the
 * runner that way after a test crashed the process).
 *
 * Output is plain text for mc to parse and render; each test is framed by
 * marker lines (mc reads them, the user never sees them):
 *
 *   @@mc:plan <selected> <filtered>
 *   @@mc:start <index> <line> <name> <file>
 *   ...anything the test or its failed checks printed...
 *   @@mc:end <index> pass <usec>
 *   @@mc:end <index> fail <usec> <line> <file>     (first failed check)
 *   @@mc:done
 */
#undef main
#ifndef MC_TEST
#define MC_TEST 1
#endif
#include <mc/test.h>
#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
/* Declared by hand: <windows.h> would add noticeably to every runner's compile. */
__declspec(dllimport) int __stdcall QueryPerformanceCounter(long long *count);
__declspec(dllimport) int __stdcall QueryPerformanceFrequency(long long *freq);
static unsigned long long mc_test__usec(void) {
    long long count, freq;
    QueryPerformanceCounter(&count);
    QueryPerformanceFrequency(&freq);
    return (unsigned long long)(count / freq * 1000000 + count % freq * 1000000 / freq);
}
#else
#include <time.h>
static unsigned long long mc_test__usec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (unsigned long long)ts.tv_sec * 1000000u + (unsigned long long)ts.tv_nsec / 1000u;
}
#endif

static mc_test *mc_test__head;
static jmp_buf mc_test__jmp;
static int mc_test__running;
static const char *mc_test__fail_file;
static int mc_test__fail_line;

/* Keep tests in (file, line) order regardless of constructor run order, so
 * indices are stable across relaunches of the same runner. */
void mc_test__register(mc_test *t) {
    mc_test **at = &mc_test__head;
    while (*at && (strcmp((*at)->file, t->file) < 0 || (!strcmp((*at)->file, t->file) && (*at)->line < t->line)))
        at = &(*at)->next;
    t->next = *at;
    *at = t;
}

/* ---- values ---- */

mc_test_val mc_test__vi(long long v) {
    mc_test_val r = {MC_TEST__INT};
    r.i = v;
    return r;
}
mc_test_val mc_test__vu(unsigned long long v) {
    mc_test_val r = {MC_TEST__UINT};
    r.u = v;
    return r;
}
mc_test_val mc_test__vb(int v) {
    mc_test_val r = {MC_TEST__BOOL};
    r.i = v != 0;
    return r;
}
mc_test_val mc_test__vc(int v) {
    mc_test_val r = {MC_TEST__CHAR};
    r.i = (char)v;
    return r;
}
mc_test_val mc_test__vf(double v) {
    mc_test_val r = {MC_TEST__FLOAT};
    r.f = v;
    return r;
}
mc_test_val mc_test__vs(const char *v) {
    mc_test_val r = {MC_TEST__STR};
    r.p = v;
    return r;
}
mc_test_val mc_test__vp(const void *v) {
    mc_test_val r = {MC_TEST__PTR};
    r.p = v;
    return r;
}

static int mc_test__is_int(int k) { return k == MC_TEST__INT || k == MC_TEST__BOOL || k == MC_TEST__CHAR; }
static int mc_test__is_integral(int k) { return mc_test__is_int(k) || k == MC_TEST__UINT; }
static int mc_test__is_addr(int k) { return k == MC_TEST__STR || k == MC_TEST__PTR; }

static double mc_test__as_double(mc_test_val v) {
    if (v.kind == MC_TEST__FLOAT)
        return v.f;
    if (v.kind == MC_TEST__UINT)
        return (double)v.u;
    return (double)v.i;
}

static unsigned long long mc_test__as_addr(mc_test_val v) {
    if (mc_test__is_addr(v.kind))
        return (unsigned long long)(size_t)v.p;
    return v.kind == MC_TEST__UINT ? v.u : (unsigned long long)v.i;
}

/* -1, 0, 1, or 2 when unordered (NaN). */
static int mc_test__order(mc_test_val a, mc_test_val b) {
    if (a.kind == MC_TEST__STR && b.kind == MC_TEST__STR) {
        int c;
        if (!a.p || !b.p)
            return a.p == b.p ? 0 : a.p ? 1 : -1;
        c = strcmp((const char *)a.p, (const char *)b.p);
        return c < 0 ? -1 : c > 0;
    }
    if (mc_test__is_addr(a.kind) || mc_test__is_addr(b.kind)) {
        unsigned long long x = mc_test__as_addr(a), y = mc_test__as_addr(b);
        return x < y ? -1 : x > y;
    }
    if (a.kind == MC_TEST__FLOAT || b.kind == MC_TEST__FLOAT) {
        double x = mc_test__as_double(a), y = mc_test__as_double(b);
        if (x != x || y != y)
            return 2;
        return x < y ? -1 : x > y;
    }
    /* Integers: compare mathematically, so -1 < 0u and huge unsigned values
     * never wrap through a signed type. */
    if (mc_test__is_int(a.kind) && mc_test__is_int(b.kind))
        return a.i < b.i ? -1 : a.i > b.i;
    if (a.kind == MC_TEST__UINT && b.kind == MC_TEST__UINT)
        return a.u < b.u ? -1 : a.u > b.u;
    if (mc_test__is_int(a.kind)) {
        if (a.i < 0)
            return -1;
        return (unsigned long long)a.i < b.u ? -1 : (unsigned long long)a.i > b.u;
    }
    if (b.i < 0)
        return 1;
    return a.u < (unsigned long long)b.i ? -1 : a.u > (unsigned long long)b.i;
}

/* ---- printing ---- */

static void mc_test__put_char_escaped(int c, int quote) {
    switch (c) {
    case '\n': printf("\\n"); break;
    case '\r': printf("\\r"); break;
    case '\t': printf("\\t"); break;
    case '\\': printf("\\\\"); break;
    case 0: printf("\\0"); break;
    default:
        if (c == quote)
            printf("\\%c", c);
        else if ((unsigned char)c < 0x20 || (unsigned char)c == 0x7f)
            printf("\\x%02x", (unsigned char)c);
        else
            putchar(c);
    }
}

#define MC_TEST__STR_WINDOW 80

/* A quoted, escaped string, showing at most MC_TEST__STR_WINDOW bytes from
 * `from` (so a long string is shown around its first difference). */
static void mc_test__put_str(const char *s, size_t from) {
    size_t len, i, end;
    if (!s) {
        printf("NULL");
        return;
    }
    len = strlen(s);
    if (from > len)
        from = len;
    end = from + MC_TEST__STR_WINDOW < len ? from + MC_TEST__STR_WINDOW : len;
    if (from > 0)
        printf("...");
    putchar('"');
    for (i = from; i < end; i++)
        mc_test__put_char_escaped(s[i], '"');
    putchar('"');
    if (end < len)
        printf("... (%lu bytes)", (unsigned long)len);
}

static void mc_test__put_double(double d) {
    char buf[64];
    int prec;
    /* Shortest form that reads back as the same double. */
    for (prec = 1; prec <= 17; prec++) {
        snprintf(buf, sizeof buf, "%.*g", prec, d);
        if (strtod(buf, 0) == d)
            break;
    }
    printf("%s", buf);
}

static void mc_test__put_val(mc_test_val v, int as_char, size_t str_from) {
    switch (v.kind) {
    case MC_TEST__INT:
        if (as_char && v.i >= 0x20 && v.i < 0x7f) {
            printf("'");
            mc_test__put_char_escaped((int)v.i, '\'');
            printf("' (%lld)", v.i);
        } else
            printf("%lld", v.i);
        break;
    case MC_TEST__UINT: printf("%llu", v.u); break;
    case MC_TEST__BOOL: printf("%s", v.i ? "true" : "false"); break;
    case MC_TEST__CHAR:
        printf("'");
        mc_test__put_char_escaped((int)v.i, '\'');
        printf("' (%lld)", v.i);
        break;
    case MC_TEST__FLOAT: mc_test__put_double(v.f); break;
    case MC_TEST__STR: mc_test__put_str((const char *)v.p, str_from); break;
    default:
        if (v.p)
            printf("0x%llx", (unsigned long long)(size_t)v.p);
        else
            printf("NULL");
    }
}

/* ---- failures ---- */

/* Print the `file:line: EXPR` header and remember the test's first failure. */
static void mc_test__fail(const char *expr, const char *file, int line) {
    if (!mc_test__fail_file) {
        mc_test__fail_file = file;
        mc_test__fail_line = line;
    }
    printf("%s:%d: %s\n", file, line, expr);
}

static int mc_test__done(int fatal) {
    if (fatal && mc_test__running)
        longjmp(mc_test__jmp, 1);
    return 0;
}

int mc_test__bool(int ok, int want, const char *expr, const char *file, int line, int fatal) {
    if (ok == want)
        return 1;
    mc_test__fail(expr, file, line);
    printf("  actual:   %s\n", ok ? "true" : "false");
    return mc_test__done(fatal);
}

int mc_test__cmp(int op, mc_test_val a, mc_test_val b, const char *expr, const char *file, int line, int fatal) {
    static const char *const labels[2][2] = {{"actual:  ", "expected:"}, {"left:    ", "right:   "}};
    int c = mc_test__order(a, b), ok, as_char;
    size_t from = 0;
    switch (op) {
    case MC_TEST__EQ: ok = c == 0; break;
    case MC_TEST__NE: ok = c != 0; break;
    case MC_TEST__LT: ok = c == -1; break;
    case MC_TEST__LE: ok = c == -1 || c == 0; break;
    case MC_TEST__GT: ok = c == 1; break;
    default: ok = c == 1 || c == 0; break;
    }
    if (ok)
        return 1;
    mc_test__fail(expr, file, line);
    as_char = a.kind == MC_TEST__CHAR || b.kind == MC_TEST__CHAR;
    if (a.kind == MC_TEST__STR && b.kind == MC_TEST__STR && a.p && b.p) {
        const char *x = (const char *)a.p, *y = (const char *)b.p;
        size_t d = 0;
        while (x[d] && x[d] == y[d])
            d++;
        if (strlen(x) > MC_TEST__STR_WINDOW || strlen(y) > MC_TEST__STR_WINDOW)
            from = d > 20 ? d - 20 : 0;
    }
    printf("  %s ", labels[op != MC_TEST__EQ][0]);
    mc_test__put_val(a, as_char, from);
    printf("\n  %s ", labels[op != MC_TEST__EQ][1]);
    mc_test__put_val(b, as_char, from);
    printf("\n");
    return mc_test__done(fatal);
}

int mc_test__null(int want_null, mc_test_val v, const char *expr, const char *file, int line, int fatal) {
    int is_null = mc_test__is_addr(v.kind) ? v.p == 0 : mc_test__is_integral(v.kind) ? mc_test__as_addr(v) == 0 : 0;
    if (is_null == want_null)
        return 1;
    mc_test__fail(expr, file, line);
    printf("  actual:   ");
    mc_test__put_val(v, 0, 0);
    printf("\n");
    return mc_test__done(fatal);
}

int mc_test__near(double a, double b, double tol, const char *expr, const char *file, int line, int fatal) {
    double diff = a > b ? a - b : b - a;
    if (diff <= tol)
        return 1;
    mc_test__fail(expr, file, line);
    printf("  actual:   ");
    mc_test__put_double(a);
    printf("\n  expected: ");
    mc_test__put_double(b);
    printf("\n  diff:     ");
    mc_test__put_double(diff);
    printf(" > ");
    mc_test__put_double(tol);
    printf("\n");
    return mc_test__done(fatal);
}

static void mc_test__hex_row(const char *label, const unsigned char *p, size_t from, size_t to, size_t n) {
    size_t i;
    printf("  %s %s", label, from ? "..." : "");
    for (i = from; i < to; i++)
        printf("%s%02x", i > from || from ? " " : "", p[i]);
    printf("%s\n", to < n ? " ..." : "");
}

int mc_test__mem(const void *a, const void *b, size_t n, const char *expr, const char *file, int line, int fatal) {
    const unsigned char *x = (const unsigned char *)a, *y = (const unsigned char *)b;
    size_t d = 0, from, to, i;
    if (a && b) {
        while (d < n && x[d] == y[d])
            d++;
        if (d == n)
            return 1;
    } else if (a == b) {
        return 1;
    }
    mc_test__fail(expr, file, line);
    if (!a || !b) {
        printf("  actual:   %s\n  expected: %s\n", a ? "(non-NULL)" : "NULL", b ? "(non-NULL)" : "NULL");
        return mc_test__done(fatal);
    }
    /* A 16-byte window starting at the 8-byte row holding the first difference. */
    from = d - d % 8;
    to = from + 16 < n ? from + 16 : n;
    printf("  first difference at byte %lu of %lu\n", (unsigned long)d, (unsigned long)n);
    mc_test__hex_row("actual:  ", x, from, to, n);
    mc_test__hex_row("expected:", y, from, to, n);
    printf("            %s", from ? "    " : "");
    for (i = from; i < d; i++)
        printf("   ");
    printf("^^\n");
    return mc_test__done(fatal);
}

/* ---- main ---- */

static int mc_test__selected(mc_test *t, int argc, char **argv, int *name_ok) {
    int i, has_tu = 0, tu_ok = 0, has_filter = 0, filter_ok = 0;
    for (i = 1; i + 1 < argc; i += 2) {
        if (!strcmp(argv[i], "--tu")) {
            has_tu = 1;
            if (!strcmp(argv[i + 1], t->tu))
                tu_ok = 1;
        } else if (!strcmp(argv[i], "--filter")) {
            has_filter = 1;
            if (strstr(t->name, argv[i + 1]))
                filter_ok = 1;
        }
    }
    *name_ok = !has_filter || filter_ok;
    return !has_tu || tu_ok;
}

int main(int argc, char **argv) {
    long start_after = -1;
    int index = 0, selected = 0, filtered = 0, i, name_ok;
    mc_test *t;

    /* Unbuffered: if a test crashes, everything it printed so far survives. */
    setvbuf(stdout, 0, _IONBF, 0);
    for (i = 1; i + 1 < argc; i += 2)
        if (!strcmp(argv[i], "--start-after"))
            start_after = atol(argv[i + 1]);

    for (t = mc_test__head; t; t = t->next) {
        if (mc_test__selected(t, argc, argv, &name_ok)) {
            if (name_ok)
                selected++;
            else
                filtered++;
        }
    }
    printf("@@mc:plan %d %d\n", selected, filtered);

    for (t = mc_test__head; t; t = t->next, index++) {
        unsigned long long t0;
        if (index <= start_after || !mc_test__selected(t, argc, argv, &name_ok) || !name_ok)
            continue;
        printf("@@mc:start %d %d %s %s\n", index, t->line, t->name, t->file);
        mc_test__fail_file = 0;
        t0 = mc_test__usec();
        mc_test__running = 1;
        if (!setjmp(mc_test__jmp))
            t->fn();
        mc_test__running = 0;
        fflush(stdout);
        if (mc_test__fail_file)
            printf("\n@@mc:end %d fail %llu %d %s\n", index, mc_test__usec() - t0, mc_test__fail_line,
                   mc_test__fail_file);
        else
            printf("\n@@mc:end %d pass %llu\n", index, mc_test__usec() - t0);
    }
    printf("@@mc:done\n");
    return 0;
}
