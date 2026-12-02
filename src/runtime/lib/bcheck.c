// SPDX-License-Identifier: MIT OR Apache-2.0
// bcheck.o: the bounds checker linked into programs built with -b (object table, pointer and library-call checks).
//
// Method: Jones and Kelly's object table ("Backwards-compatible bounds
// checking for arrays and pointers in C programs", AADEBUG 1997). Pointers
// keep their plain representation; the checker keeps a map of the objects
// it knows (globals and tracked locals of -b code, alloca/VLA blocks, heap
// blocks, program arguments, a few C library tables) and decides, from the
// object a *base* pointer points into, whether arithmetic and accesses stay
// inside it. Unknown memory is never reported.
//
// The compiler calls the __bound_* entry points (prologues/epilogues,
// pointer arithmetic, accesses, renamed C library calls); bt-exe.o (or the
// host, for in-memory runs) calls __bound_init per module. Reports go to
// the backtrace engine starting at the user's frame, so the checker's own
// frames never show:
//
//     file.c:11: at main: BCHECK: 0x... (size 4) is outside of the region (0x...)
//
// Pieces, #included into this one translation unit so the object exports
// only the interface names:
//   bcheck/posix.c    Linux/macOS: lock, thread state, real allocator via
//                     dlsym, interposed signal/sigaction/fork/pthread_create
//   bcheck/windows.c  Windows: lock, thread state, argv width
//   bcheck/map.c      region map (AVL tree) and its record pool
//   bcheck/heap.c     allocation functions, quarantine, bootstrap pool, mmap
//   bcheck/strings.c  checked mem*/str* functions

#ifdef __linux__
#define _GNU_SOURCE 1 // RTLD_NEXT, RTLD_DEFAULT, memalign
#endif

#include <stddef.h>

// Declared before any system header (see bt-log.c): the backtrace engine,
// bt-exe.o in executables or tcc itself for in-memory runs.
struct bc_frame_record {
    void *ip;
    void *fp;
    void *sp;
};
__attribute__((weak)) int _tcc_backtrace(struct bc_frame_record *frame, const char *fmt,
                                         __builtin_va_list ap);

#ifdef _WIN32
// DLLs built with -b reach these in the executable by name (bt-dll.o).
#define BC_API __attribute__((dllexport))
#else
#define BC_API
#endif

// Pointer checks (50 sec. 2.1)
BC_API void *__bound_ptr_add(void *p, size_t offset);
BC_API void *__bound_ptr_indir1(void *p, size_t offset);
BC_API void *__bound_ptr_indir2(void *p, size_t offset);
BC_API void *__bound_ptr_indir4(void *p, size_t offset);
BC_API void *__bound_ptr_indir8(void *p, size_t offset);
BC_API void *__bound_ptr_indir12(void *p, size_t offset);
BC_API void *__bound_ptr_indir16(void *p, size_t offset);
// Stack objects, alloca/VLA blocks, setjmp/longjmp (50 sec. 2.2-2.4)
BC_API void __bound_local_new(void *table);
BC_API void __bound_local_delete(void *table);
BC_API void __bound_new_region(void *p, size_t size);
BC_API void __bound_setjmp(void *env);
BC_API void __bound_longjmp(void *env, int value);
// Renamed C library functions (50 sec. 2.5)
BC_API void *__bound_memcpy(void *dst, const void *src, size_t n);
BC_API void *__bound_memmove(void *dst, const void *src, size_t n);
BC_API void *__bound_memset(void *dst, int c, size_t n);
BC_API int __bound_memcmp(const void *a, const void *b, size_t n);
BC_API size_t __bound_strlen(const char *s);
BC_API char *__bound_strcpy(char *dst, const char *src);
BC_API char *__bound_strncpy(char *dst, const char *src, size_t n);
BC_API int __bound_strcmp(const char *a, const char *b);
BC_API int __bound_strncmp(const char *a, const char *b, size_t n);
BC_API char *__bound_strcat(char *dst, const char *src);
BC_API char *__bound_strncat(char *dst, const char *src, size_t n);
BC_API char *__bound_strchr(const char *s, int c);
BC_API char *__bound_strrchr(const char *s, int c);
BC_API char *__bound_strdup(const char *s);
// Lifecycle (50 sec. 2.6)
void __bound_init(size_t *globals, int mode);
__attribute__((destructor)) void __bound_exit(void);
void __bound_exit_dll(size_t *globals);
#if defined(__APPLE__)
void __bound_main_arg(int argc, char **argv, char **envp);
#else
__attribute__((constructor)) void __bound_main_arg(int argc, char **argv, char **envp);
#endif
// Public user API (50 sec. 2.8)
void __bounds_checking(int delta);
void __bound_never_fatal(int delta);
void __bound_checking_lock(void);
void __bound_checking_unlock(void);

#include <errno.h>
#include <setjmp.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// ---------------------------------------------------------------------------
// Shared definitions

// Region kinds. The heap kinds are contiguous (bc_is_heap_kind) and in the
// order of bc_kind_names.
enum {
    BC_GLOBAL,  // static storage of -b code (.bounds)
    BC_LOCAL,   // tracked local (.lbounds)
    BC_BLOCK,   // alloca / VLA block
    BC_MALLOC,  // heap kinds ...
    BC_CALLOC,
    BC_REALLOC,
    BC_MEMALIGN,
    BC_STRDUP,  // ... up to here
    BC_ARGS,    // argv / envp
    BC_MAPPED,  // mmap
    BC_LIBC     // C library data indexed by checked code
};

static const char *const bc_kind_names[] = {
    "global", "local", "alloca", "malloc", "calloc", "realloc", "memalign", "strdup", "args", "mmap", "libc",
};

// Where a checked operation came from: the return address into the user's
// code and that function's frame pointer. Reports start their backtrace
// here (52 sec. 2).
struct bc_site {
    void *ip;
    void *fp;
};

#define BC_HERE(s)                                                                                  \
    struct bc_site s;                                                                               \
    s.ip = __builtin_return_address(0);                                                             \
    s.fp = __builtin_frame_address(1)

// A copy of a region as one lookup saw it; also a thread's cache entry.
struct bc_seen {
    uintptr_t lo;
    size_t len;
    unsigned long epoch;
    int freed;
};

#define BC_CACHE 4

// setjmp record (51 sec. 7): the jmp_buf, the frame of setjmp's caller and the
// stack position just below it.
struct bc_jump {
    struct bc_jump *next;
    void *env;
    uintptr_t frame;
    uintptr_t mark;
    int depth; // the thread's handler depth when setjmp ran
};

// Per-thread state. Checking is on for a thread while both counters are 0.
struct bc_thread {
    int off;               // __bounds_checking() total
    int depth;             // signal handlers running, reports being printed
    unsigned blocks;       // alloca/VLA blocks registered (hint for sweeps)
    unsigned next_slot;    // cache replacement
    struct bc_jump *jumps; // newest first
    struct bc_seen cache[BC_CACHE];
};

// Life of the checker: inactive before init and after exit (everything
// passes through), booting while the real allocator is being looked up.
enum { BC_NONE, BC_BOOTING, BC_READY, BC_DONE };
static volatile int bc_phase = BC_NONE;
static int bc_mode;                // __bound_init mode of the first call (1: in-memory run)
static volatile int bc_never_fatal_count; // 52 sec. 4
static int bc_warn_add;            // *_BOUNDS_WARN_POINTER_ADD
static int bc_trace_calls;         // *_BOUNDS_PRINT_CALLS
static int bc_show_heap;           // *_BOUNDS_PRINT_HEAP
static int bc_show_stats;          // *_BOUNDS_PRINT_STATISTIC

// The value returned for an invalid pointer: in no region, never mapped,
// faults with any small offset (51 sec. 3.1).
#define BC_POISON ((void *)(uintptr_t)-2)

static void bc_die(const char *reason);
static void bc_boot(void);
static void *bc_real_malloc(size_t n);
static void bc_real_free(void *p);
static struct bc_region *bc_add(uintptr_t lo, size_t len, int kind, uintptr_t frame);

// Statistics (*_BOUNDS_PRINT_STATISTIC): one counter per kind of call.
enum {
    BC_N_ADD, BC_N_INDIR1, BC_N_INDIR2, BC_N_INDIR4, BC_N_INDIR8, BC_N_INDIR12, BC_N_INDIR16,
    BC_N_LOCAL_NEW, BC_N_LOCAL_DELETE, BC_N_ALLOCA, BC_N_SETJMP, BC_N_LONGJMP,
    BC_N_MALLOC, BC_N_CALLOC, BC_N_REALLOC, BC_N_FREE, BC_N_MEMALIGN, BC_N_STRDUP, BC_N_MMAP, BC_N_MUNMAP,
    BC_N_MEMCPY, BC_N_MEMMOVE, BC_N_MEMSET, BC_N_MEMCMP, BC_N_STRLEN, BC_N_STRCPY, BC_N_STRNCPY,
    BC_N_STRCMP, BC_N_STRNCMP, BC_N_STRCAT, BC_N_STRNCAT, BC_N_STRCHR, BC_N_STRRCHR,
    BC_N_UNKNOWN, BC_N_COUNT
};

static const char *const bc_stat_names[BC_N_COUNT] = {
    "ptr_add", "access1", "access2", "access4", "access8", "access12", "access16",
    "local_new", "local_delete", "alloca", "setjmp", "longjmp",
    "malloc", "calloc", "realloc", "free", "memalign", "strdup", "mmap", "munmap",
    "memcpy", "memmove", "memset", "memcmp", "strlen", "strcpy", "strncpy",
    "strcmp", "strncmp", "strcat", "strncat", "strchr", "strrchr",
    "no_region",
};

static unsigned long bc_stats[BC_N_COUNT];

// A macro: tcc does not inline, and this sits on every check.
#define bc_tally(which)                                                                             \
    do {                                                                                            \
        if (bc_show_stats)                                                                          \
            ++bc_stats[which];                                                                      \
    } while (0)

// ---------------------------------------------------------------------------
// Text into fixed buffers (no allocation)

struct bc_text {
    char *buf;
    size_t cap; // terminator included
    size_t len;
};

static void bc_put(struct bc_text *t, const char *s)
{
    while (*s && t->len + 1 < t->cap)
        t->buf[t->len++] = *s++;
    t->buf[t->len] = 0;
}

static void bc_put_number(struct bc_text *t, uint64_t v, unsigned base)
{
    char digits[24];
    int n = 0;

    do {
        digits[n++] = "0123456789abcdef"[v % base];
        v /= base;
    } while (v);
    while (n > 0 && t->len + 1 < t->cap)
        t->buf[t->len++] = digits[--n];
    t->buf[t->len] = 0;
}

// Lower-case hex without prefix or padding (the "%lx" of 52 sec. 3, 64 bits on
// every target).
static const char *bc_hex(char *buf, size_t cap, uint64_t v)
{
    struct bc_text t;
    t.buf = buf;
    t.cap = cap;
    t.len = 0;
    bc_put_number(&t, v, 16);
    return buf;
}

// ---------------------------------------------------------------------------
// Platform layer: lock, per-thread state, real allocator, interposers

#ifdef _WIN32
#include "bcheck/windows.c"
#else
#include "bcheck/posix.c"
#endif

#include "bcheck/map.c"

// Whether checks run for the calling thread; its state when they do.
// BC_THREAD_PEEK is the platform's cheapest read of the thread's state.
static struct bc_thread *bc_checking(void)
{
    struct bc_thread *t;

    if (bc_phase != BC_READY)
        return 0;
    t = BC_THREAD_PEEK();
    if (!t)
        t = bc_thread_get();
    return t && t->off == 0 && t->depth == 0 ? t : 0;
}

// The pointer checks' fast path, written out where they use it: the state
// of a checking thread (0 otherwise), then a cached region of p, if any.
#define BC_FAST_THREAD(t)                                                                           \
    do {                                                                                            \
        (t) = 0;                                                                                    \
        if (bc_phase == BC_READY) {                                                                 \
            (t) = BC_THREAD_PEEK();                                                                 \
            if (!(t))                                                                               \
                (t) = bc_thread_get();                                                              \
            if ((t) && ((t)->off || (t)->depth))                                                    \
                (t) = 0;                                                                            \
        }                                                                                           \
    } while (0)

#define BC_CACHED(t, p, c)                                                                          \
    do {                                                                                            \
        unsigned bc_i_;                                                                             \
        (c) = 0;                                                                                    \
        for (bc_i_ = 0; bc_i_ < BC_CACHE; ++bc_i_)                                                  \
            if ((t)->cache[bc_i_].epoch == bc_epoch && (p) - (t)->cache[bc_i_].lo < (t)->cache[bc_i_].len) { \
                (c) = &(t)->cache[bc_i_];                                                           \
                break;                                                                              \
            }                                                                                       \
    } while (0)

// Like bc_checking for paths that must not create thread state (allocation
// functions; creating the state allocates).
static int bc_tracking(void)
{
    struct bc_thread *t;

    if (bc_phase != BC_READY)
        return 0;
    t = bc_thread_peek();
    return !t || (t->off == 0 && t->depth == 0);
}

static void bc_die(const char *reason)
{
    fputs("FATAL: ", stderr);
    fputs(reason, stderr);
    fputs("\n", stderr);
    fflush(stderr);
    exit(1);
}

// ---------------------------------------------------------------------------
// Lookup (51 sec. 2)

// The region of base pointer p: the one containing it, else the one it is
// one past the end of. Returns 0 when p is unchecked (or the map cannot be
// consulted because this thread already holds the lock).
static int bc_find(struct bc_thread *t, uintptr_t p, struct bc_seen *out)
{
    struct bc_region *r;
    unsigned i;
    int found;

    for (i = 0; i < BC_CACHE; ++i) {
        struct bc_seen *c = &t->cache[i];
        if (c->epoch == bc_epoch && p - c->lo < c->len) {
            *out = *c;
            return 1;
        }
    }
    if (!bc_lock_take())
        return 0;
    r = bc_floor(p);
    found = r && p - r->lo <= r->len;
    if (found) {
        out->lo = r->lo;
        out->len = r->len;
        out->freed = r->freed;
        out->epoch = bc_epoch;
        if (p - r->lo < r->len) {
            t->cache[t->next_slot] = *out;
            t->next_slot = (t->next_slot + 1) % BC_CACHE;
        }
    }
    bc_lock_drop();
    if (!found)
        bc_tally(BC_N_UNKNOWN);
    return found;
}

// ---------------------------------------------------------------------------
// Reports (52)

static void bc_frame_of(const struct bc_site *at, struct bc_frame_record *f)
{
    f->ip = at->ip;
    f->fp = at->fp;
    f->sp = 0;
}

// Print `fmt` (which starts with "BCHECK: ") with a backtrace from `at`.
// Checker calls made while printing (the C library allocating) pass
// through unchecked.
static void bc_report(const struct bc_site *at, const char *fmt, ...)
{
    struct bc_thread *t = bc_thread_peek();
    va_list ap;

    if (t)
        ++t->depth;
    bc_say_lock();
    va_start(ap, fmt);
    if (_tcc_backtrace) {
        struct bc_frame_record f;
        bc_frame_of(at, &f);
        _tcc_backtrace(&f, fmt, ap);
    } else {
        vfprintf(stderr, fmt, ap);
        fputc('\n', stderr);
        fflush(stderr);
    }
    va_end(ap);
    bc_say_unlock();
    if (t)
        --t->depth;
}

// Pass a formatted message to the engine (it takes a va_list).
static void bc_engine(struct bc_frame_record *f, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    _tcc_backtrace(f, fmt, ap);
    va_end(ap);
}

// The engine's single-line mode: the location of f and `text`, no newline.
static void bc_engine_line(struct bc_frame_record *f, const char *text)
{
    bc_engine(f, "\001%s", text);
}

// After a report of an error that is fatal by default.
static void bc_after_error(void)
{
    if (bc_never_fatal_count == 0)
        exit(255);
}

static void bc_report_access(const struct bc_site *at, uintptr_t q, size_t size, const struct bc_seen *r)
{
    char a[24], b[24];
    bc_report(at, "BCHECK: %p (size %d) is outside of the region (0x%s..0x%s)", (void *)q, (int)size,
              bc_hex(a, sizeof a, r->lo), bc_hex(b, sizeof b, r->lo + r->len - 1));
}

static void bc_report_free(const struct bc_site *at)
{
    bc_report(at, "BCHECK: freeing invalid region");
}

// *_BOUNDS_PRINT_CALLS: one line per checker call,
//     file.c:12: at f: BCHECK call: __bound_ptr_indir4(0x..., 0x8)
// (the engine prints the location in its single-line mode).
static void bc_trace(const struct bc_site *at, const char *name, int count, uint64_t a, uint64_t b, uint64_t c)
{
    struct bc_thread *t = bc_thread_peek();
    char line[200];
    struct bc_text x;
    uint64_t args[3];
    int i;

    if (bc_phase != BC_READY || (t && (t->off || t->depth)))
        return;
    args[0] = a;
    args[1] = b;
    args[2] = c;
    x.buf = line;
    x.cap = sizeof line;
    x.len = 0;
    bc_put(&x, "BCHECK call: ");
    bc_put(&x, name);
    bc_put(&x, "(");
    for (i = 0; i < count; ++i) {
        bc_put(&x, i ? ", 0x" : "0x");
        bc_put_number(&x, args[i], 16);
    }
    bc_put(&x, ")");

    if (t)
        ++t->depth;
    bc_say_lock();
    if (_tcc_backtrace) {
        struct bc_frame_record f;
        bc_frame_of(at, &f);
        bc_engine_line(&f, line);
        fputc('\n', stderr);
    } else {
        fputs(line, stderr);
        fputc('\n', stderr);
    }
    fflush(stderr);
    bc_say_unlock();
    if (t)
        --t->depth;
}

#define BC_TRACE(at, name, count, a, b, c)                                                          \
    do {                                                                                            \
        if (bc_trace_calls)                                                                         \
            bc_trace(&(at), name, count, (uint64_t)(uintptr_t)(a), (uint64_t)(uintptr_t)(b),        \
                     (uint64_t)(uintptr_t)(c));                                                     \
    } while (0)

// ---------------------------------------------------------------------------
// Pointer checks (51 sec. 3)

// p + offset; the region rule of __bound_ptr_add.
static void *bc_check_add(const struct bc_site *at, void *p, size_t offset)
{
    uintptr_t q = (uintptr_t)p + offset;
    struct bc_thread *t;
    struct bc_seen r, *c;

    BC_FAST_THREAD(t);
    if (!t)
        return (void *)q;
    BC_CACHED(t, (uintptr_t)p, c);
    if (c && !c->freed && q - c->lo <= c->len)
        return (void *)q;
    if (!bc_find(t, (uintptr_t)p, &r))
        return (void *)q;
    // One past the end is a valid pointer; "outside" is the unsigned
    // distance from the start, so moving below the start is caught too.
    if (!r.freed && q - r.lo <= r.len)
        return (void *)q;
    if (bc_warn_add) {
        char a[24], b[24];
        bc_report(at, "BCHECK: %p is outside of the region (0x%s..0x%s)", (void *)q, bc_hex(a, sizeof a, r.lo),
                  bc_hex(b, sizeof b, r.lo + r.len - 1));
    }
    return bc_never_fatal_count > 0 ? (void *)q : BC_POISON;
}

// An access of `size` bytes at p + offset.
static void *bc_check_access(const struct bc_site *at, void *p, size_t offset, size_t size)
{
    uintptr_t q = (uintptr_t)p + offset, d;
    struct bc_thread *t;
    struct bc_seen r, *c;

    BC_FAST_THREAD(t);
    if (!t)
        return (void *)q;
    BC_CACHED(t, (uintptr_t)p, c);
    if (c) {
        d = q - c->lo;
        if (!c->freed && d < c->len && c->len - d >= size)
            return (void *)q;
    }
    if (!bc_find(t, (uintptr_t)p, &r))
        return (void *)q;
    d = q - r.lo;
    if (!r.freed && d < r.len && r.len - d >= size)
        return (void *)q;
    // Not fatal here: the caller dereferences the poison pointer and the
    // backtrace engine reports the fault (51 sec. 3.2).
    bc_report_access(at, q, size, &r);
    return bc_never_fatal_count > 0 ? (void *)q : BC_POISON;
}

// Library wrappers: [a, a + n) must stay in a's region (51 sec. 3.3). Returns 1
// when it does not (after reporting; fatal by default).
static int bc_check_range(struct bc_thread *t, const struct bc_site *at, const void *a, size_t n, const char *label)
{
    uintptr_t p = (uintptr_t)a;
    struct bc_seen r;
    char size[24];

    if (n == 0 || !bc_find(t, p, &r))
        return 0;
    if (!r.freed && n <= r.len - (p - r.lo))
        return 0;
    bc_report(at, "BCHECK: invalid pointer %p, size 0x%s in %s", a, bc_hex(size, sizeof size, n), label);
    bc_after_error();
    return 1;
}

// Source and destination spans of a copy must not overlap. Returns 1 when
// the operation must be skipped (never-fatal < 0, 52 sec. 4).
static int bc_check_overlap(const struct bc_site *at, const void *dst, size_t dn, const void *src, size_t sn,
                            const char *name)
{
    uintptr_t d = (uintptr_t)dst, s = (uintptr_t)src;
    char a[24], b[24];

    if (dn == 0 || sn == 0 || d >= s + sn || s >= d + dn)
        return 0;
    bc_report(at, "BCHECK: overlapping regions %p(0x%s), %p(0x%s) in %s", dst, bc_hex(a, sizeof a, dn), src,
              bc_hex(b, sizeof b, sn), name);
    bc_after_error();
    return bc_never_fatal_count < 0;
}

BC_API void *__bound_ptr_add(void *p, size_t offset)
{
    BC_HERE(at);
    bc_tally(BC_N_ADD);
    BC_TRACE(at, "__bound_ptr_add", 2, p, offset, 0);
    return bc_check_add(&at, p, offset);
}

#define BC_INDIR(n)                                                                                 \
    BC_API void *__bound_ptr_indir##n(void *p, size_t offset)                                       \
    {                                                                                               \
        BC_HERE(at);                                                                                \
        bc_tally(BC_N_INDIR##n);                                                                    \
        BC_TRACE(at, "__bound_ptr_indir" #n, 2, p, offset, 0);                                      \
        return bc_check_access(&at, p, offset, n);                                                  \
    }

BC_INDIR(1)
BC_INDIR(2)
BC_INDIR(4)
BC_INDIR(8)
BC_INDIR(12)
BC_INDIR(16)

// ---------------------------------------------------------------------------
// Stack objects (51 sec. 6) and setjmp/longjmp (51 sec. 7)

// .lbounds: (frame offset, size) word pairs, then a zero word.
BC_API void __bound_local_new(void *table)
{
    const uintptr_t *e = (const uintptr_t *)table;
    BC_HERE(at);
    uintptr_t fp = (uintptr_t)at.fp;

    bc_tally(BC_N_LOCAL_NEW);
    BC_TRACE(at, "__bound_local_new", 1, table, 0, 0);
    if (bc_phase != BC_READY || !e || !e[0] || !bc_lock_take())
        return;
    for (; e[0]; e += 2)
        bc_add(fp + e[0], (size_t)e[1], BC_LOCAL, fp);
    bc_lock_drop();
}

// Drop this thread's setjmp records of frames at or below fp (returned or
// abandoned).
static void bc_forget_jumps(struct bc_thread *t, uintptr_t fp)
{
    struct bc_jump **link = &t->jumps;

    while (*link) {
        struct bc_jump *j = *link;
        if (j->frame <= fp) {
            *link = j->next;
            bc_real_free(j);
        } else {
            link = &j->next;
        }
    }
}

BC_API void __bound_local_delete(void *table)
{
    const uintptr_t *e = (const uintptr_t *)table;
    BC_HERE(at);
    uintptr_t fp = (uintptr_t)at.fp;
    uintptr_t below = (uintptr_t)__builtin_frame_address(0);
    struct bc_thread *t;

    bc_tally(BC_N_LOCAL_DELETE);
    BC_TRACE(at, "__bound_local_delete", 1, table, 0, 0);
    if (bc_phase != BC_READY)
        return;
    t = bc_thread_peek();
    if ((e && e[0]) || (t && t->blocks)) {
        if (!bc_lock_take())
            return;
        for (; e && e[0]; e += 2) {
            struct bc_region *r = bc_at(fp + e[0]);
            if (r && r->kind == BC_LOCAL)
                bc_remove(r);
        }
        // alloca/VLA blocks of this frame (and of frames below it, which
        // are gone) lie between our own frame and fp.
        if (t && t->blocks) {
            unsigned n = bc_remove_range(below, fp - 1, 1u << BC_BLOCK);
            t->blocks = n < t->blocks ? t->blocks - n : 0;
        }
        bc_lock_drop();
    }
    if (t && t->jumps)
        bc_forget_jumps(t, fp);
}

BC_API void __bound_new_region(void *p, size_t size)
{
    BC_HERE(at);
    struct bc_thread *t;

    bc_tally(BC_N_ALLOCA);
    BC_TRACE(at, "__bound_new_region", 2, p, size, 0);
    if (bc_phase != BC_READY)
        return;
    t = bc_thread_get();
    if (!bc_lock_take())
        return;
    if (bc_add((uintptr_t)p, size, BC_BLOCK, (uintptr_t)at.fp) && t)
        ++t->blocks;
    bc_lock_drop();
}

BC_API void __bound_setjmp(void *env)
{
    BC_HERE(at);
    struct bc_thread *t;
    struct bc_jump *j, **link;

    bc_tally(BC_N_SETJMP);
    BC_TRACE(at, "__bound_setjmp", 1, env, 0, 0);
    if (bc_phase != BC_READY || !(t = bc_thread_get()))
        return;
    for (link = &t->jumps; *link && (*link)->env != env; link = &(*link)->next)
        ;
    j = *link;
    if (j) {
        *link = j->next;
    } else {
        j = (struct bc_jump *)bc_real_malloc(sizeof *j);
        if (!j)
            return;
        j->env = env;
    }
    j->frame = (uintptr_t)at.fp;
    j->mark = (uintptr_t)__builtin_frame_address(0); // just below the caller's frame
    j->depth = t->depth;
    j->next = t->jumps;
    t->jumps = j;
}

// Before a longjmp to env from the frame at `here`: forget newer setjmp
// records and the stack regions of the frames being abandoned.
static void bc_unwind(void *env, uintptr_t here)
{
    struct bc_thread *t;
    struct bc_jump *j;
    unsigned n;

    if (bc_phase != BC_READY || !(t = bc_thread_peek()))
        return;
    for (j = t->jumps; j && j->env != env; j = j->next)
        ;
    if (!j)
        return;
    while (t->jumps != j) {
        struct bc_jump *newer = t->jumps;
        t->jumps = newer->next;
        bc_real_free(newer);
    }
    // Jumping out of a signal handler (through its wrapper) ends it.
    t->depth = j->depth;
    if (t->off || t->depth || !bc_lock_take())
        return;
    n = bc_remove_range(here, j->mark, (1u << BC_LOCAL) | (1u << BC_BLOCK));
    t->blocks = n < t->blocks ? t->blocks - n : 0;
    bc_lock_drop();
}

BC_API void __bound_longjmp(void *env, int value)
{
    BC_HERE(at);
    bc_tally(BC_N_LONGJMP);
    BC_TRACE(at, "__bound_longjmp", 2, env, value, 0);
    bc_unwind(env, (uintptr_t)__builtin_frame_address(0));
    longjmp(env, value);
}

#ifndef _WIN32
void __bound_siglongjmp(void *env, int value);

void __bound_siglongjmp(void *env, int value)
{
    BC_HERE(at);
    bc_tally(BC_N_LONGJMP);
    BC_TRACE(at, "__bound_siglongjmp", 2, env, value, 0);
    bc_unwind(env, (uintptr_t)__builtin_frame_address(0));
    siglongjmp(env, value);
}
#endif

#include "bcheck/heap.c"
#include "bcheck/strings.c"

// ---------------------------------------------------------------------------
// Lifecycle (51 sec. 5)

// A variable counts as set when it exists, whatever its value (52 sec. 5).
static int bc_env(const char *name)
{
    char a[64], b[64];
    struct bc_text x;

    x.buf = a;
    x.cap = sizeof a;
    x.len = 0;
    bc_put(&x, "TCC_BOUNDS_");
    bc_put(&x, name);
    x.buf = b;
    x.cap = sizeof b;
    x.len = 0;
    bc_put(&x, "MC_BOUNDS_");
    bc_put(&x, name);
    return getenv(a) != 0 || getenv(b) != 0;
}

// First use: options, real allocator, C library data (51 sec. 5.1).
static void bc_boot(void)
{
    if (bc_phase != BC_NONE)
        return;
    bc_phase = BC_BOOTING;
    bc_warn_add = bc_env("WARN_POINTER_ADD");
    bc_trace_calls = bc_env("PRINT_CALLS");
    bc_show_heap = bc_env("PRINT_HEAP");
    bc_show_stats = bc_env("PRINT_STATISTIC");
    if (bc_env("NEVER_FATAL"))
        ++bc_never_fatal_count;
    bc_platform_boot();
    bc_phase = BC_READY;
    if (bc_lock_take()) {
        bc_platform_libc_data();
        bc_lock_drop();
    }
}

void __bound_init(size_t *globals, int mode)
{
    static int args_done;

    if (bc_phase == BC_NONE)
        bc_mode = mode;
    bc_boot();
    if (bc_phase != BC_READY)
        return;
    // Where no constructor receives the arguments (macOS), the platform
    // finds them itself, once.
    if (!args_done) {
        args_done = 1;
        bc_platform_program_args();
    }
    if (!globals || !bc_lock_take())
        return;
    // (address, size) word pairs up to a zero address (50 sec. 3.1).
    for (; globals[0]; globals += 2)
        bc_add((uintptr_t)globals[0], globals[1], BC_GLOBAL, 0);
    bc_lock_drop();
}

void __bound_exit_dll(size_t *globals)
{
    if (bc_phase != BC_READY || !globals || !bc_lock_take())
        return;
    for (; globals[0]; globals += 2) {
        struct bc_region *r = bc_at((uintptr_t)globals[0]);
        if (r && r->kind == BC_GLOBAL)
            bc_remove(r);
    }
    bc_lock_drop();
}

static void bc_add_argv_strings(char **v, int count, int wide)
{
    int i;

    for (i = 0; count < 0 ? v[i] != 0 : i < count; ++i) {
        size_t n;
        if (!v[i])
            continue;
        if (wide) {
            const unsigned short *w = (const unsigned short *)v[i];
            for (n = 0; w[n]; ++n)
                ;
            n = (n + 1) * sizeof *w;
        } else {
            n = strlen(v[i]) + 1;
        }
        bc_add((uintptr_t)v[i], n, BC_ARGS, 0);
    }
    bc_add((uintptr_t)v, (size_t)(i + 1) * sizeof *v, BC_ARGS, 0);
}

// Called as a constructor with the program's arguments (51 sec. 5.5).
void __bound_main_arg(int argc, char **argv, char **envp)
{
    int wide;

    bc_boot();
    if (bc_phase != BC_READY || !bc_lock_take())
        return;
    wide = bc_platform_args_wide(argv);
    if (wide >= 0) {
        if (argv && argc >= 0)
            bc_add_argv_strings(argv, argc, wide);
        if (envp)
            bc_add_argv_strings(envp, -1, wide);
    }
    bc_lock_drop();
}

static void bc_show_leak(struct bc_region *r)
{
    char line[160];
    struct bc_text x;

    if (!bc_is_heap_kind(r->kind) || r->freed)
        return;
    x.buf = line;
    x.cap = sizeof line;
    x.len = 0;
    bc_put(&x, "BCHECK: leak: ");
    bc_put(&x, bc_kind_names[r->kind]);
    bc_put(&x, " ");
    bc_put_number(&x, r->len, 10);
    bc_put(&x, " bytes at 0x");
    bc_put_number(&x, r->lo, 16);
    bc_put(&x, "\n");
    fputs(line, stderr);
}

static void bc_show_statistics(void)
{
    int i;

    for (i = 0; i < BC_N_COUNT; ++i) {
        char line[96];
        struct bc_text x;
        x.buf = line;
        x.cap = sizeof line;
        x.len = 0;
        bc_put(&x, "BCHECK: stat: ");
        bc_put(&x, bc_stat_names[i]);
        bc_put(&x, " ");
        bc_put_number(&x, bc_stats[i], 10);
        bc_put(&x, "\n");
        fputs(line, stderr);
    }
    fflush(stderr);
}

// End of the program (51 sec. 5.2). A destructor; the in-memory host also
// calls it after a fatal signal. Later calls do nothing.
void __bound_exit(void)
{
    struct bc_thread *t;

    if (bc_phase != BC_READY)
        return;
    t = bc_thread_peek();
    if (t)
        ++t->depth;
    if (bc_show_heap) {
        bc_platform_release_libc();
        if (bc_lock_take()) {
            bc_each(bc_root, bc_show_leak);
            bc_lock_drop();
        }
        fflush(stderr);
    }
    // From here on every entry point passes through.
    bc_phase = BC_DONE;
    if (bc_lock_take()) {
        bc_quarantine_flush();
        bc_map_clear();
        bc_lock_drop();
    }
    bc_platform_exit(t);
    if (bc_show_stats)
        bc_show_statistics();
}

// ---------------------------------------------------------------------------
// User API (50 sec. 2.8)

void __bounds_checking(int delta)
{
    struct bc_thread *t;

    bc_boot();
    t = bc_thread_get();
    if (t)
        t->off += delta;
}

void __bound_never_fatal(int delta)
{
    bc_never_fatal_count += delta;
}

void __bound_checking_lock(void)
{
    bc_lock_take();
}

void __bound_checking_unlock(void)
{
    if (bc_lock_mine())
        bc_lock_drop();
}
