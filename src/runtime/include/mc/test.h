/* mc/test.h -- minimal header-only C test library shipped inside mc.
 *
 *   #include <mc/test.h>
 *
 *   TEST(adds_numbers) {
 *       EXPECT_EQ(add(1, 2), 3);
 *       ASSERT_TRUE(ptr != NULL);   // stops this test on failure
 *       EXPECT_STREQ(name, "mc");
 *       EXPECT_NEAR(ratio, 0.5, 1e-9);
 *   }
 *
 * `mc test` compiles each test file with the project's sources and a runner
 * (mc/test_main.c, which defines MC_TEST_MAIN before including this header)
 * and runs it. Tests register themselves via __attribute__((constructor)).
 *
 * EXPECT_* records a failure and keeps going; ASSERT_* records it and returns
 * from the test function, so use ASSERT_* only directly in a TEST body.
 * Integer comparisons evaluate each operand once, as long long.
 */
#ifndef MC_TEST_H
#define MC_TEST_H

typedef struct mc_test {
    const char *name;
    const char *file;
    int line;
    void (*fn)(void);
    struct mc_test *next;
} mc_test;

void mc_test__register(mc_test *t);
int mc_test__check(int ok, const char *file, int line, const char *expr);
int mc_test__int(int ok, long long a, long long b, const char *ea, const char *op, const char *eb, const char *file,
                 int line);
int mc_test__str(const char *a, const char *b, const char *ea, const char *eb, const char *file, int line);
int mc_test__near(double a, double b, double tol, const char *ea, const char *eb, const char *file, int line);

#define TEST(name)                                                                                                    \
    static void mc_test_fn_##name(void);                                                                              \
    static mc_test mc_test_rec_##name = {#name, __FILE__, __LINE__, mc_test_fn_##name, 0};                            \
    static void mc_test_reg_##name(void) __attribute__((constructor));                                                \
    static void mc_test_reg_##name(void) { mc_test__register(&mc_test_rec_##name); }                                 \
    static void mc_test_fn_##name(void)

#define MC_TEST__BOOL(cond, text, on_fail)                                                                            \
    do {                                                                                                              \
        if (!mc_test__check((cond) ? 1 : 0, __FILE__, __LINE__, text))                                                \
            on_fail;                                                                                                  \
    } while (0)

#define MC_TEST__CMP(a, op, b, on_fail)                                                                               \
    do {                                                                                                              \
        long long mc_test_a_ = (long long)(a), mc_test_b_ = (long long)(b);                                           \
        if (!mc_test__int(mc_test_a_ op mc_test_b_, mc_test_a_, mc_test_b_, #a, #op, #b, __FILE__, __LINE__))         \
            on_fail;                                                                                                  \
    } while (0)

#define MC_TEST__STR(a, b, on_fail)                                                                                   \
    do {                                                                                                              \
        if (!mc_test__str((a), (b), #a, #b, __FILE__, __LINE__))                                                      \
            on_fail;                                                                                                  \
    } while (0)

#define MC_TEST__NEAR(a, b, tol, on_fail)                                                                             \
    do {                                                                                                              \
        if (!mc_test__near((a), (b), (tol), #a, #b, __FILE__, __LINE__))                                              \
            on_fail;                                                                                                  \
    } while (0)

#define EXPECT_TRUE(c) MC_TEST__BOOL(c, #c " to be true, got false", (void)0)
#define EXPECT_FALSE(c) MC_TEST__BOOL(!(c), #c " to be false, got true", (void)0)
#define EXPECT_EQ(a, b) MC_TEST__CMP(a, ==, b, (void)0)
#define EXPECT_NE(a, b) MC_TEST__CMP(a, !=, b, (void)0)
#define EXPECT_LT(a, b) MC_TEST__CMP(a, <, b, (void)0)
#define EXPECT_LE(a, b) MC_TEST__CMP(a, <=, b, (void)0)
#define EXPECT_GT(a, b) MC_TEST__CMP(a, >, b, (void)0)
#define EXPECT_GE(a, b) MC_TEST__CMP(a, >=, b, (void)0)
#define EXPECT_STREQ(a, b) MC_TEST__STR(a, b, (void)0)
#define EXPECT_NEAR(a, b, tol) MC_TEST__NEAR(a, b, tol, (void)0)

#define ASSERT_TRUE(c) MC_TEST__BOOL(c, #c " to be true, got false", return)
#define ASSERT_FALSE(c) MC_TEST__BOOL(!(c), #c " to be false, got true", return)
#define ASSERT_EQ(a, b) MC_TEST__CMP(a, ==, b, return)
#define ASSERT_NE(a, b) MC_TEST__CMP(a, !=, b, return)
#define ASSERT_LT(a, b) MC_TEST__CMP(a, <, b, return)
#define ASSERT_LE(a, b) MC_TEST__CMP(a, <=, b, return)
#define ASSERT_GT(a, b) MC_TEST__CMP(a, >, b, return)
#define ASSERT_GE(a, b) MC_TEST__CMP(a, >=, b, return)
#define ASSERT_STREQ(a, b) MC_TEST__STR(a, b, return)
#define ASSERT_NEAR(a, b, tol) MC_TEST__NEAR(a, b, tol, return)

/* ---- Runner: compiled once per test binary (see mc/test_main.c) ---- */
#ifdef MC_TEST_MAIN
#include <stdio.h>
#include <string.h>

static mc_test *mc_test__head;
static int mc_test__failed;

/* Keep tests in source order regardless of constructor run order. */
void mc_test__register(mc_test *t) {
    mc_test **at = &mc_test__head;
    while (*at && (strcmp((*at)->file, t->file) < 0 || (!strcmp((*at)->file, t->file) && (*at)->line < t->line)))
        at = &(*at)->next;
    t->next = *at;
    *at = t;
}

static int mc_test__fail(const char *file, int line) {
    mc_test__failed = 1;
    printf("%s:%d: ", file, line);
    return 0;
}

int mc_test__check(int ok, const char *file, int line, const char *expr) {
    if (ok)
        return 1;
    mc_test__fail(file, line);
    printf("expected %s\n", expr);
    return 0;
}

int mc_test__int(int ok, long long a, long long b, const char *ea, const char *op, const char *eb, const char *file,
                 int line) {
    if (ok)
        return 1;
    mc_test__fail(file, line);
    printf("expected %s %s %s, got %lld vs %lld\n", ea, op, eb, a, b);
    return 0;
}

int mc_test__str(const char *a, const char *b, const char *ea, const char *eb, const char *file, int line) {
    if (a == b || (a && b && strcmp(a, b) == 0))
        return 1;
    mc_test__fail(file, line);
    printf("expected %s == %s, got ", ea, eb);
    printf(a ? "\"%s\"" : "%s", a ? a : "NULL");
    printf(" vs ");
    printf(b ? "\"%s\"" : "%s", b ? b : "NULL");
    printf("\n");
    return 0;
}

int mc_test__near(double a, double b, double tol, const char *ea, const char *eb, const char *file, int line) {
    double diff = a > b ? a - b : b - a;
    if (diff <= tol)
        return 1;
    mc_test__fail(file, line);
    printf("expected %s within %g of %s, got %.17g vs %.17g\n", ea, tol, eb, a, b);
    return 0;
}

/* Usage: <runner> [filter]. Runs tests whose name contains `filter`. The
 * last line ("N passed, M failed[, K filtered out]") is what `mc test`
 * reads to build its overall summary. */
int main(int argc, char **argv) {
    const char *filter = argc > 1 ? argv[1] : "";
    const char *header = 0;
    int passed = 0, failed = 0, skipped = 0;
    mc_test *t;
    for (t = mc_test__head; t; t = t->next) {
        if (filter[0] && !strstr(t->name, filter)) {
            skipped++;
            continue;
        }
        if (!header || strcmp(header, t->file) != 0) {
            header = t->file;
            printf("%s\n", header);
        }
        fflush(stdout);
        mc_test__failed = 0;
        t->fn();
        if (mc_test__failed) {
            printf("  FAIL %s\n", t->name);
            failed++;
        } else {
            printf("  ok   %s\n", t->name);
            passed++;
        }
        fflush(stdout);
    }
    if (filter[0])
        printf("%d passed, %d failed, %d filtered out\n", passed, failed, skipped);
    else
        printf("%d passed, %d failed\n", passed, failed);
    fflush(stdout);
    return failed ? 1 : 0;
}
#endif /* MC_TEST_MAIN */

#endif /* MC_TEST_H */
