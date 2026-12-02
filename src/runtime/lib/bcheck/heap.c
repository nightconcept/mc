// SPDX-License-Identifier: MIT OR Apache-2.0
// Heap side of the bounds checker: allocation functions, the free quarantine, strdup, mmap (included by bcheck.c only).
//
// Blocks come from the real C library allocator, one byte larger than
// asked, so the address one past a block is never another block's start.
// The pointer handed out is the allocator's own, so a block can always be
// given back to it unchanged. free() does not release a block at once: it
// poisons it and parks it in a quarantine of recent frees, where accesses
// and second frees are still recognised (51 sec. 4).
//
// References: ISO C 7.22.3 (memory management functions), POSIX mmap/munmap,
// glibc memalign.

#include <errno.h>

#define BC_QUARANTINE 256
#define BC_POISON_BYTE 0x5a

// Ring of freed block starts, oldest at bc_held_next once full.
static uintptr_t bc_held[BC_QUARANTINE];
static unsigned bc_held_next, bc_held_count;

// Lock held. Unregister a block and hand it back to the allocator.
static void bc_release_block(uintptr_t p)
{
    struct bc_region *r = bc_at(p);
    if (r)
        bc_remove(r);
    bc_real_free((void *)p);
}

// Lock held. Park a freed block; returns the block that falls out (or 0).
static uintptr_t bc_quarantine_push(uintptr_t p)
{
    uintptr_t out = 0;

    if (bc_held_count == BC_QUARANTINE)
        out = bc_held[bc_held_next];
    else
        ++bc_held_count;
    bc_held[bc_held_next] = p;
    bc_held_next = (bc_held_next + 1) % BC_QUARANTINE;
    return out;
}

// Lock held. Release everything in the quarantine, oldest first.
static void bc_quarantine_flush(void)
{
    unsigned i, first = (bc_held_next + BC_QUARANTINE - bc_held_count) % BC_QUARANTINE;

    for (i = 0; i < bc_held_count; ++i)
        bc_release_block(bc_held[(first + i) % BC_QUARANTINE]);
    bc_held_count = 0;
    bc_held_next = 0;
}

// A new block of n bytes (malloc(0) keeps one readable byte, decision 4).
static void *bc_allocate(size_t n, int kind, size_t align)
{
    size_t want = n ? n : 1;
    void *p;

    if (want == (size_t)-1) {
        errno = ENOMEM;
        return 0;
    }
    bc_boot();
    if (kind == BC_CALLOC)
        p = bc_real_calloc(1, want + 1);
    else if (kind == BC_MEMALIGN)
        p = bc_real_memalign(align, want + 1);
    else
        p = bc_real_malloc(want + 1);
    if (p && !bc_in_pool(p) && bc_tracking() && bc_lock_take()) {
        bc_add((uintptr_t)p, want, kind, 0);
        bc_lock_drop();
    }
    return p;
}

static void *bc_allocate_zeroed(size_t count, size_t size)
{
    if (count && size > (size_t)-1 / count) {
        errno = ENOMEM;
        return 0;
    }
    return bc_allocate(count * size, BC_CALLOC, 0);
}

static void bc_release(const struct bc_site *at, void *p)
{
    uintptr_t a = (uintptr_t)p;
    struct bc_region *r;
    int checking;

    if (!p || bc_in_pool(p))
        return;
    if (bc_phase != BC_READY) {
        bc_real_free(p);
        return;
    }
    checking = bc_tracking();
    // This thread is inside the checker already (a signal handler, a fork
    // handler): the block may be in the quarantine, so leak it rather than
    // risk releasing it twice.
    if (!bc_lock_take())
        return;
    r = bc_floor(a);
    if (r && r->lo == a && bc_is_heap_kind(r->kind)) {
        uintptr_t out;
        if (r->freed) { // still in the quarantine: a second free
            bc_lock_drop();
            if (checking) {
                bc_report_free(at);
                bc_after_error();
            }
            return;
        }
        if (!checking) {
            bc_remove(r);
            bc_real_free(p);
            bc_lock_drop();
            return;
        }
        r->freed = 1;
        ++bc_epoch;
        memset(p, BC_POISON_BYTE, r->len);
        out = bc_quarantine_push(a);
        if (out)
            bc_release_block(out);
        bc_lock_drop();
        return;
    }
    if (r && a - r->lo < r->len) {
        // Inside a known object but not the start of a heap block: an
        // interior pointer, a global, a local, ... (51 sec. 4.3).
        bc_lock_drop();
        if (checking) {
            bc_report_free(at);
            bc_after_error();
        }
        return;
    }
    bc_lock_drop();
    bc_real_free(p); // unknown: memory from unchecked code
}

static void *bc_resize(const struct bc_site *at, void *p, size_t n)
{
    uintptr_t a = (uintptr_t)p;
    struct bc_region *r;
    int checking;
    void *q;

    if (!p)
        return bc_allocate(n, BC_REALLOC, 0);
    if (n == 0) {
        bc_release(at, p);
        return 0;
    }
    if (n == (size_t)-1) {
        errno = ENOMEM;
        return 0;
    }
    if (bc_in_pool(p)) {
        size_t old = bc_pool_size(p);
        q = bc_allocate(n, BC_REALLOC, 0);
        if (q)
            memcpy(q, p, old < n ? old : n);
        return q;
    }
    if (bc_phase != BC_READY)
        return bc_real_realloc(p, n + 1);
    checking = bc_tracking();
    // Re-entered on this thread: the block's state cannot be read, and
    // moving a tracked block would leave a stale region. Report failure;
    // the caller still owns p.
    if (!bc_lock_take()) {
        errno = ENOMEM;
        return 0;
    }
    r = bc_floor(a);
    if (r && r->lo == a && bc_is_heap_kind(r->kind)) {
        if (r->freed) {
            // A use after free. The block stays in the quarantine; if the
            // program goes on, it gets a copy.
            size_t old = r->len;
            bc_lock_drop();
            if (checking) {
                bc_report_free(at);
                bc_after_error();
            }
            q = bc_allocate(n, BC_REALLOC, 0);
            if (q)
                memcpy(q, p, old < n ? old : n);
            return q;
        }
        q = bc_real_realloc(p, n + 1);
        if (q) {
            bc_remove(r);
            if (checking)
                bc_add((uintptr_t)q, n, BC_REALLOC, 0);
        }
        bc_lock_drop();
        return q;
    }
    if (r && a - r->lo < r->len) {
        bc_lock_drop();
        if (checking) {
            bc_report_free(at);
            bc_after_error();
        }
        return 0;
    }
    bc_lock_drop();
    q = bc_real_realloc(p, n + 1);
    if (q && checking && bc_lock_take()) {
        bc_add((uintptr_t)q, n, BC_REALLOC, 0);
        bc_lock_drop();
    }
    return q;
}

BC_API char *__bound_strdup(const char *s)
{
    BC_HERE(at);
    struct bc_thread *t;
    size_t n;
    char *copy;

    bc_tally(BC_N_STRDUP);
    BC_TRACE(at, "__bound_strdup", 1, s, 0, 0);
    n = strlen(s) + 1;
    if ((t = bc_checking()) != 0)
        bc_check_range(t, &at, s, n, "strdup");
    copy = (char *)bc_allocate(n, BC_STRDUP, 0);
    if (copy)
        memcpy(copy, s, n);
    return copy;
}

#ifdef _WIN32

// Windows: tccdefs.h renames the program's calls (50 sec. 2.5).
BC_API void *__bound_malloc(size_t n);
BC_API void *__bound_calloc(size_t count, size_t size);
BC_API void *__bound_realloc(void *p, size_t n);
BC_API void __bound_free(void *p);
BC_API void *__bound_memalign(size_t align, size_t n);

BC_API void *__bound_malloc(size_t n)
{
    BC_HERE(at);
    bc_tally(BC_N_MALLOC);
    BC_TRACE(at, "__bound_malloc", 1, n, 0, 0);
    return bc_allocate(n, BC_MALLOC, 0);
}

BC_API void *__bound_calloc(size_t count, size_t size)
{
    BC_HERE(at);
    bc_tally(BC_N_CALLOC);
    BC_TRACE(at, "__bound_calloc", 2, count, size, 0);
    return bc_allocate_zeroed(count, size);
}

BC_API void *__bound_realloc(void *p, size_t n)
{
    BC_HERE(at);
    bc_tally(BC_N_REALLOC);
    BC_TRACE(at, "__bound_realloc", 2, p, n, 0);
    return bc_resize(&at, p, n);
}

BC_API void __bound_free(void *p)
{
    BC_HERE(at);
    bc_tally(BC_N_FREE);
    BC_TRACE(at, "__bound_free", 1, p, 0, 0);
    bc_release(&at, p);
}

BC_API void *__bound_memalign(size_t align, size_t n)
{
    BC_HERE(at);
    bc_tally(BC_N_MEMALIGN);
    BC_TRACE(at, "__bound_memalign", 2, align, n, 0);
    return bc_allocate(n, BC_MEMALIGN, align);
}

#else

// Linux/macOS: the standard names themselves (50 sec. 2.7).
void *memalign(size_t align, size_t n);

void *malloc(size_t n)
{
    BC_HERE(at);
    bc_tally(BC_N_MALLOC);
    BC_TRACE(at, "malloc", 1, n, 0, 0);
    return bc_allocate(n, BC_MALLOC, 0);
}

void *calloc(size_t count, size_t size)
{
    BC_HERE(at);
    bc_tally(BC_N_CALLOC);
    BC_TRACE(at, "calloc", 2, count, size, 0);
    return bc_allocate_zeroed(count, size);
}

void *realloc(void *p, size_t n)
{
    BC_HERE(at);
    bc_tally(BC_N_REALLOC);
    BC_TRACE(at, "realloc", 2, p, n, 0);
    return bc_resize(&at, p, n);
}

void free(void *p)
{
    BC_HERE(at);
    bc_tally(BC_N_FREE);
    BC_TRACE(at, "free", 1, p, 0, 0);
    bc_release(&at, p);
}

void *memalign(size_t align, size_t n)
{
    BC_HERE(at);
    bc_tally(BC_N_MEMALIGN);
    BC_TRACE(at, "memalign", 2, align, n, 0);
    return bc_allocate(n, BC_MEMALIGN, align);
}

BC_API void *__bound_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t offset);
BC_API int __bound_munmap(void *addr, size_t len);

BC_API void *__bound_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t offset)
{
    BC_HERE(at);
    void *r;

    bc_tally(BC_N_MMAP);
    BC_TRACE(at, "__bound_mmap", 2, addr, len, 0);
    r = mmap(addr, len, prot, flags, fd, offset);
    if (r != MAP_FAILED && bc_tracking() && bc_lock_take()) {
        bc_add((uintptr_t)r, len, BC_MAPPED, 0);
        bc_lock_drop();
    }
    return r;
}

BC_API int __bound_munmap(void *addr, size_t len)
{
    BC_HERE(at);

    bc_tally(BC_N_MUNMAP);
    BC_TRACE(at, "__bound_munmap", 2, addr, len, 0);
    if (bc_phase == BC_READY && bc_lock_take()) {
        struct bc_region *r = bc_at((uintptr_t)addr);
        if (r && r->kind == BC_MAPPED)
            bc_remove(r);
        bc_lock_drop();
    }
    return munmap(addr, len);
}

#endif
