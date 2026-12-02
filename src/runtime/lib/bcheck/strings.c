// SPDX-License-Identifier: MIT OR Apache-2.0
// Checked mem*/str* functions of the bounds checker, the targets of tccdefs.h's renames under -b (included by bcheck.c only).
//
// Each wrapper works out the bytes the C function will read or write,
// checks those spans against their regions in the order of 52 sec. 3 (labels
// and order are part of the output format), checks overlap where copying
// over itself is undefined, and then calls the C library function.
//
// Reference: ISO C 7.24 (string handling: what each function reads and
// writes, the strncpy padding and the strncat terminator).

// strlen(s), but looking at no more than max bytes.
static size_t bc_length_upto(const char *s, size_t max)
{
    size_t n = 0;
    while (n < max && s[n])
        ++n;
    return n;
}

// Bytes strncpy/strncat take from a source of (bounded) length len: the
// terminator too when it comes before the limit.
static size_t bc_taken(size_t len, size_t limit)
{
    return len < limit ? len + 1 : limit;
}

BC_API void *__bound_memcpy(void *dst, const void *src, size_t n)
{
    BC_HERE(at);
    struct bc_thread *t;

    bc_tally(BC_N_MEMCPY);
    BC_TRACE(at, "__bound_memcpy", 3, dst, src, n);
    if ((t = bc_checking()) != 0) {
        bc_check_range(t, &at, dst, n, "memcpy dest");
        bc_check_range(t, &at, src, n, "memcpy src");
        if (bc_check_overlap(&at, dst, n, src, n, "memcpy"))
            return dst;
    }
    return memcpy(dst, src, n);
}

BC_API void *__bound_memmove(void *dst, const void *src, size_t n)
{
    BC_HERE(at);
    struct bc_thread *t;

    bc_tally(BC_N_MEMMOVE);
    BC_TRACE(at, "__bound_memmove", 3, dst, src, n);
    if ((t = bc_checking()) != 0) {
        bc_check_range(t, &at, dst, n, "memmove dest");
        bc_check_range(t, &at, src, n, "memmove src");
    }
    return memmove(dst, src, n);
}

BC_API void *__bound_memset(void *dst, int c, size_t n)
{
    BC_HERE(at);
    struct bc_thread *t;

    bc_tally(BC_N_MEMSET);
    BC_TRACE(at, "__bound_memset", 3, dst, c, n);
    if ((t = bc_checking()) != 0)
        bc_check_range(t, &at, dst, n, "memset");
    return memset(dst, c, n);
}

BC_API int __bound_memcmp(const void *a, const void *b, size_t n)
{
    BC_HERE(at);
    struct bc_thread *t;

    bc_tally(BC_N_MEMCMP);
    BC_TRACE(at, "__bound_memcmp", 3, a, b, n);
    if ((t = bc_checking()) != 0) {
        // The bytes compared: up to the first difference, else all n.
        const unsigned char *x = (const unsigned char *)a, *y = (const unsigned char *)b;
        size_t i = 0;
        while (i < n && x[i] == y[i])
            ++i;
        if (i < n)
            ++i;
        bc_check_range(t, &at, a, i, "memcmp s1");
        bc_check_range(t, &at, b, i, "memcmp s2");
    }
    return memcmp(a, b, n);
}

BC_API size_t __bound_strlen(const char *s)
{
    BC_HERE(at);
    struct bc_thread *t;
    size_t n;

    bc_tally(BC_N_STRLEN);
    BC_TRACE(at, "__bound_strlen", 1, s, 0, 0);
    n = strlen(s);
    if ((t = bc_checking()) != 0)
        bc_check_range(t, &at, s, n + 1, "strlen");
    return n;
}

BC_API char *__bound_strcpy(char *dst, const char *src)
{
    BC_HERE(at);
    struct bc_thread *t;

    bc_tally(BC_N_STRCPY);
    BC_TRACE(at, "__bound_strcpy", 2, dst, src, 0);
    if ((t = bc_checking()) != 0) {
        size_t n = strlen(src) + 1;
        bc_check_range(t, &at, dst, n, "strcpy dest");
        bc_check_range(t, &at, src, n, "strcpy src");
        if (bc_check_overlap(&at, dst, n, src, n, "strcpy"))
            return dst;
    }
    return strcpy(dst, src);
}

BC_API char *__bound_strncpy(char *dst, const char *src, size_t n)
{
    BC_HERE(at);
    struct bc_thread *t;

    bc_tally(BC_N_STRNCPY);
    BC_TRACE(at, "__bound_strncpy", 3, dst, src, n);
    if ((t = bc_checking()) != 0) {
        size_t span = bc_taken(bc_length_upto(src, n), n);
        int bad = bc_check_range(t, &at, dst, span, "strncpy dest");
        bc_check_range(t, &at, src, span, "strncpy src");
        if (bc_check_overlap(&at, dst, span, src, span, "strncpy"))
            return dst;
        // strncpy pads the destination with zeros up to n.
        if (!bad && n > span)
            bc_check_range(t, &at, dst, n, "strncpy dest");
    }
    return strncpy(dst, src, n);
}

// Bytes strcmp/strncmp look at: up to the first difference or terminator,
// at most `limit`.
static size_t bc_compared(const char *a, const char *b, size_t limit)
{
    size_t i = 0;

    while (i < limit && a[i] == b[i] && a[i])
        ++i;
    return i < limit ? i + 1 : limit;
}

BC_API int __bound_strcmp(const char *a, const char *b)
{
    BC_HERE(at);
    struct bc_thread *t;

    bc_tally(BC_N_STRCMP);
    BC_TRACE(at, "__bound_strcmp", 2, a, b, 0);
    if ((t = bc_checking()) != 0) {
        size_t n = bc_compared(a, b, (size_t)-1);
        bc_check_range(t, &at, a, n, "strcmp s1");
        bc_check_range(t, &at, b, n, "strcmp s2");
    }
    return strcmp(a, b);
}

BC_API int __bound_strncmp(const char *a, const char *b, size_t n)
{
    BC_HERE(at);
    struct bc_thread *t;

    bc_tally(BC_N_STRNCMP);
    BC_TRACE(at, "__bound_strncmp", 3, a, b, n);
    if ((t = bc_checking()) != 0) {
        size_t span = bc_compared(a, b, n);
        bc_check_range(t, &at, a, span, "strncmp s1");
        bc_check_range(t, &at, b, span, "strncmp s2");
    }
    return strncmp(a, b, n);
}

BC_API char *__bound_strcat(char *dst, const char *src)
{
    BC_HERE(at);
    struct bc_thread *t;

    bc_tally(BC_N_STRCAT);
    BC_TRACE(at, "__bound_strcat", 2, dst, src, 0);
    if ((t = bc_checking()) != 0) {
        size_t s = strlen(src) + 1, d = strlen(dst) + s;
        bc_check_range(t, &at, dst, d, "strcat dest");
        bc_check_range(t, &at, src, s, "strcat src");
        if (bc_check_overlap(&at, dst, d, src, s, "strcat"))
            return dst;
    }
    return strcat(dst, src);
}

BC_API char *__bound_strncat(char *dst, const char *src, size_t n)
{
    BC_HERE(at);
    struct bc_thread *t;

    bc_tally(BC_N_STRNCAT);
    BC_TRACE(at, "__bound_strncat", 3, dst, src, n);
    if ((t = bc_checking()) != 0) {
        size_t len = bc_length_upto(src, n), s = bc_taken(len, n), base = strlen(dst);
        int bad = bc_check_range(t, &at, dst, base + s, "strncat dest");
        bc_check_range(t, &at, src, s, "strncat src");
        if (bc_check_overlap(&at, dst, base + s, src, s, "strncat"))
            return dst;
        // A source cut at n still gets a terminator after it.
        if (!bad && len == n)
            bc_check_range(t, &at, dst, base + len + 1, "strncat dest");
    }
    return strncat(dst, src, n);
}

BC_API char *__bound_strchr(const char *s, int c)
{
    BC_HERE(at);
    struct bc_thread *t;

    bc_tally(BC_N_STRCHR);
    BC_TRACE(at, "__bound_strchr", 2, s, c, 0);
    if ((t = bc_checking()) != 0) {
        size_t i = 0;
        while (s[i] != (char)c && s[i])
            ++i;
        bc_check_range(t, &at, s, i + 1, "strchr");
    }
    return strchr(s, c);
}

BC_API char *__bound_strrchr(const char *s, int c)
{
    BC_HERE(at);
    struct bc_thread *t;

    bc_tally(BC_N_STRRCHR);
    BC_TRACE(at, "__bound_strrchr", 2, s, c, 0);
    if ((t = bc_checking()) != 0)
        bc_check_range(t, &at, s, strlen(s) + 1, "strrchr");
    return strrchr(s, c);
}
