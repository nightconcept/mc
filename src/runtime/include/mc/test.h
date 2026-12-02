/* mc/test.h -- the C test library shipped inside mc (see docs/test.md).
 *
 *   #include <mc/test.h>
 *
 *   TEST(adds) {
 *       EXPECT_EQ(add(2, 2), 4);          // ints, unsigned, floats, strings, pointers
 *       ASSERT_NOT_NULL(p);               // stops this test, even from a helper
 *       EXPECT_NEAR(ratio, 0.5, 1e-9);
 *   }
 *
 * Tests live in `*.test.c` files or inline in ordinary sources. `mc test`
 * compiles with MC_TEST defined, so TEST(name) registers a test (via a
 * constructor, spelled `__attribute` rather than `__attribute__`: code that
 * does `#define __attribute__(x)` for compilers it doesn't know -- as glibc's
 * <sys/cdefs.h> did for tcc before 2.43 -- can't drop it, which would leave
 * `mc test` finding no tests). Everywhere else -- `mc build`, `mc run` --
 * TEST(name) becomes an unused `static inline` function, which tcc never
 * emits: no test code, strings, or references to the runner reach the binary.
 * Helpers used only by tests should be `static inline` for the same reason.
 *
 * EXPECT_* records a failure and keeps going; ASSERT_* records it and ends
 * the current test (longjmp back to the runner), so it works in helpers too.
 * Every macro evaluates its operands exactly once.
 */
#ifndef MC_TEST_H
#define MC_TEST_H

#include <stddef.h>

typedef struct mc_test {
    const char *name;
    const char *file; /* __FILE__ of the TEST */
    const char *tu;   /* __BASE_FILE__: the translation unit it was compiled in */
    int line;
    void (*fn)(void);
    struct mc_test *next;
} mc_test;

/* One operand of a comparison, classified by _Generic. */
typedef struct mc_test_val {
    int kind;
    long long i;          /* MC_TEST__INT, MC_TEST__BOOL, MC_TEST__CHAR */
    unsigned long long u; /* MC_TEST__UINT */
    double f;             /* MC_TEST__FLOAT */
    const void *p;        /* MC_TEST__STR, MC_TEST__PTR */
} mc_test_val;

enum { MC_TEST__INT = 1, MC_TEST__UINT, MC_TEST__BOOL, MC_TEST__CHAR, MC_TEST__FLOAT, MC_TEST__STR, MC_TEST__PTR };
enum { MC_TEST__EQ, MC_TEST__NE, MC_TEST__LT, MC_TEST__LE, MC_TEST__GT, MC_TEST__GE };

void mc_test__register(mc_test *t);
mc_test_val mc_test__vi(long long v);
mc_test_val mc_test__vu(unsigned long long v);
mc_test_val mc_test__vb(int v);
mc_test_val mc_test__vc(int v);
mc_test_val mc_test__vf(double v);
mc_test_val mc_test__vs(const char *v);
mc_test_val mc_test__vp(const void *v);
int mc_test__bool(int ok, int want, const char *expr, const char *file, int line, int fatal);
int mc_test__cmp(int op, mc_test_val a, mc_test_val b, const char *expr, const char *file, int line, int fatal);
int mc_test__null(int want_null, mc_test_val v, const char *expr, const char *file, int line, int fatal);
int mc_test__near(double a, double b, double tol, const char *expr, const char *file, int line, int fatal);
int mc_test__mem(const void *a, const void *b, size_t n, const char *expr, const char *file, int line, int fatal);

#ifdef MC_TEST
#define TEST(name)                                                                                                    \
    static void mc_test_fn_##name(void);                                                                              \
    static mc_test mc_test_rec_##name = {#name, __FILE__, __BASE_FILE__, __LINE__, mc_test_fn_##name, 0};            \
    static void mc_test_reg_##name(void) __attribute((constructor));                                                  \
    static void mc_test_reg_##name(void) { mc_test__register(&mc_test_rec_##name); }                                 \
    static void mc_test_fn_##name(void)
#else
/* Not under `mc test`: an unused static inline function. tcc stores its body
 * as tokens and drops it, so nothing below is compiled or linked. */
#define TEST(name) static inline void mc_test_off_##name(void)
#endif

/* _Generic picks the operand's class; the selected function is then called
 * with the operand, so it is evaluated once. Arrays decay (tcc applies lvalue
 * conversion), so `char buf[8]` and string literals compare as strings.
 * Anything else that converts to a pointer compares by address. */
#define MC_TEST__VAL(x)                                                                                               \
    _Generic((x),                                                                                                     \
        _Bool: mc_test__vb,                                                                                           \
        char: mc_test__vc,                                                                                            \
        signed char: mc_test__vi,                                                                                     \
        unsigned char: mc_test__vu,                                                                                   \
        short: mc_test__vi,                                                                                           \
        unsigned short: mc_test__vu,                                                                                  \
        int: mc_test__vi,                                                                                             \
        unsigned int: mc_test__vu,                                                                                    \
        long: mc_test__vi,                                                                                            \
        unsigned long: mc_test__vu,                                                                                   \
        long long: mc_test__vi,                                                                                       \
        unsigned long long: mc_test__vu,                                                                              \
        float: mc_test__vf,                                                                                           \
        double: mc_test__vf,                                                                                          \
        long double: mc_test__vf,                                                                                     \
        char *: mc_test__vs,                                                                                          \
        const char *: mc_test__vs,                                                                                    \
        default: mc_test__vp)(x)

/* The expression text is stringized by the public macros themselves, so it
 * shows what was written (NULL, UINT64_MAX), not its expansion. */
#define MC_TEST__CMP(op, text, a, b, fatal)                                                                           \
    mc_test__cmp(op, MC_TEST__VAL(a), MC_TEST__VAL(b), text, __FILE__, __LINE__, fatal)
#define MC_TEST__STREQ(text, a, b, fatal)                                                                             \
    mc_test__cmp(MC_TEST__EQ, mc_test__vs(a), mc_test__vs(b), text, __FILE__, __LINE__, fatal)

#define EXPECT_TRUE(c) mc_test__bool((c) ? 1 : 0, 1, "EXPECT_TRUE(" #c ")", __FILE__, __LINE__, 0)
#define EXPECT_FALSE(c) mc_test__bool((c) ? 1 : 0, 0, "EXPECT_FALSE(" #c ")", __FILE__, __LINE__, 0)
#define EXPECT_EQ(a, b) MC_TEST__CMP(MC_TEST__EQ, "EXPECT_EQ(" #a ", " #b ")", a, b, 0)
#define EXPECT_NE(a, b) MC_TEST__CMP(MC_TEST__NE, "EXPECT_NE(" #a ", " #b ")", a, b, 0)
#define EXPECT_LT(a, b) MC_TEST__CMP(MC_TEST__LT, "EXPECT_LT(" #a ", " #b ")", a, b, 0)
#define EXPECT_LE(a, b) MC_TEST__CMP(MC_TEST__LE, "EXPECT_LE(" #a ", " #b ")", a, b, 0)
#define EXPECT_GT(a, b) MC_TEST__CMP(MC_TEST__GT, "EXPECT_GT(" #a ", " #b ")", a, b, 0)
#define EXPECT_GE(a, b) MC_TEST__CMP(MC_TEST__GE, "EXPECT_GE(" #a ", " #b ")", a, b, 0)
#define EXPECT_STREQ(a, b) MC_TEST__STREQ("EXPECT_STREQ(" #a ", " #b ")", a, b, 0)
#define EXPECT_NULL(p) mc_test__null(1, MC_TEST__VAL(p), "EXPECT_NULL(" #p ")", __FILE__, __LINE__, 0)
#define EXPECT_NOT_NULL(p) mc_test__null(0, MC_TEST__VAL(p), "EXPECT_NOT_NULL(" #p ")", __FILE__, __LINE__, 0)
#define EXPECT_NEAR(a, b, tol)                                                                                        \
    mc_test__near((a), (b), (tol), "EXPECT_NEAR(" #a ", " #b ", " #tol ")", __FILE__, __LINE__, 0)
#define EXPECT_MEMEQ(a, b, n)                                                                                         \
    mc_test__mem((a), (b), (n), "EXPECT_MEMEQ(" #a ", " #b ", " #n ")", __FILE__, __LINE__, 0)

#define ASSERT_TRUE(c) mc_test__bool((c) ? 1 : 0, 1, "ASSERT_TRUE(" #c ")", __FILE__, __LINE__, 1)
#define ASSERT_FALSE(c) mc_test__bool((c) ? 1 : 0, 0, "ASSERT_FALSE(" #c ")", __FILE__, __LINE__, 1)
#define ASSERT_EQ(a, b) MC_TEST__CMP(MC_TEST__EQ, "ASSERT_EQ(" #a ", " #b ")", a, b, 1)
#define ASSERT_NE(a, b) MC_TEST__CMP(MC_TEST__NE, "ASSERT_NE(" #a ", " #b ")", a, b, 1)
#define ASSERT_LT(a, b) MC_TEST__CMP(MC_TEST__LT, "ASSERT_LT(" #a ", " #b ")", a, b, 1)
#define ASSERT_LE(a, b) MC_TEST__CMP(MC_TEST__LE, "ASSERT_LE(" #a ", " #b ")", a, b, 1)
#define ASSERT_GT(a, b) MC_TEST__CMP(MC_TEST__GT, "ASSERT_GT(" #a ", " #b ")", a, b, 1)
#define ASSERT_GE(a, b) MC_TEST__CMP(MC_TEST__GE, "ASSERT_GE(" #a ", " #b ")", a, b, 1)
#define ASSERT_STREQ(a, b) MC_TEST__STREQ("ASSERT_STREQ(" #a ", " #b ")", a, b, 1)
#define ASSERT_NULL(p) mc_test__null(1, MC_TEST__VAL(p), "ASSERT_NULL(" #p ")", __FILE__, __LINE__, 1)
#define ASSERT_NOT_NULL(p) mc_test__null(0, MC_TEST__VAL(p), "ASSERT_NOT_NULL(" #p ")", __FILE__, __LINE__, 1)
#define ASSERT_NEAR(a, b, tol)                                                                                        \
    mc_test__near((a), (b), (tol), "ASSERT_NEAR(" #a ", " #b ", " #tol ")", __FILE__, __LINE__, 1)
#define ASSERT_MEMEQ(a, b, n)                                                                                         \
    mc_test__mem((a), (b), (n), "ASSERT_MEMEQ(" #a ", " #b ", " #n ")", __FILE__, __LINE__, 1)

#endif /* MC_TEST_H */
