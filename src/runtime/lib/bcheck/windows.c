// SPDX-License-Identifier: MIT OR Apache-2.0
// Windows part of the bounds checker: lock, thread state, real allocator, argument width (included by bcheck.c only).
//
// tccdefs.h renames the program's malloc/free/... to __bound_* here, so the
// checker calls msvcrt's allocator directly. signal() is left to msvcrt
// (50 sec. 2.7). Thread state lives in fiber-local storage, whose callback frees
// it when a thread ends; the thread that started the checker keeps its
// state in a plain variable (the common, single-threaded case is then one
// GetCurrentThreadId call).
//
// References (Microsoft Learn): slim reader/writer locks
// (AcquireSRWLockExclusive), GetCurrentThreadId, FlsAlloc/FlsGetValue/
// FlsSetValue/FlsFree, GetLastError/SetLastError, the CRT's __wargv and
// atexit, malloc's 16-byte alignment on x64.

void AcquireSRWLockExclusive(void **lock);
void ReleaseSRWLockExclusive(void **lock);
unsigned int GetCurrentThreadId(void);
unsigned long FlsAlloc(void (*callback)(void *));
void *FlsGetValue(unsigned long index);
int FlsSetValue(unsigned long index, void *value);
int FlsFree(unsigned long index);
unsigned long GetLastError(void);
void SetLastError(unsigned long code);

#define BC_NO_FLS 0xffffffffUL
#define BC_MALLOC_ALIGN 16

static void *bc_real_malloc(size_t n)
{
    return malloc(n);
}

static void *bc_real_calloc(size_t count, size_t size)
{
    return calloc(count, size);
}

static void *bc_real_realloc(void *p, size_t n)
{
    return realloc(p, n);
}

static void bc_real_free(void *p)
{
    free(p);
}

// msvcrt has no memalign; its blocks are 16-aligned, which covers every
// alignment up to 16. Larger ones are refused (51 sec. 4.1).
static void *bc_real_memalign(size_t align, size_t n)
{
    if (align == 0 || (align & (align - 1)) != 0 || align > BC_MALLOC_ALIGN) {
        errno = EINVAL;
        return 0;
    }
    return malloc(n);
}

// No bootstrap pool on Windows: the allocator is linked directly.
static int bc_in_pool(const void *p)
{
    (void)p;
    return 0;
}

static size_t bc_pool_size(const void *p)
{
    (void)p;
    return 0;
}

// ---------------------------------------------------------------------------
// Locks (see bcheck/posix.c for the holder rule).

static void *bc_srw;
static volatile unsigned int bc_srw_holder;
static void *bc_say_srw;

static int bc_lock_mine(void)
{
    return bc_srw_holder != 0 && bc_srw_holder == GetCurrentThreadId();
}

static int bc_lock_take(void)
{
    unsigned int self = GetCurrentThreadId();

    if (bc_srw_holder == self)
        return 0;
    AcquireSRWLockExclusive(&bc_srw);
    bc_srw_holder = self;
    return 1;
}

static void bc_lock_drop(void)
{
    bc_srw_holder = 0;
    ReleaseSRWLockExclusive(&bc_srw);
}

static void bc_say_lock(void)
{
    AcquireSRWLockExclusive(&bc_say_srw);
}

static void bc_say_unlock(void)
{
    ReleaseSRWLockExclusive(&bc_say_srw);
}

// ---------------------------------------------------------------------------
// Per-thread state

static unsigned int bc_first_tid;            // thread that started the checker
static struct bc_thread *bc_first_state;
static unsigned long bc_fls = BC_NO_FLS;

static void bc_thread_gone(void *v)
{
    struct bc_thread *t = (struct bc_thread *)v;

    if (!t)
        return;
    while (t->jumps) {
        struct bc_jump *j = t->jumps;
        t->jumps = j->next;
        free(j);
    }
    free(t);
}

static struct bc_thread *bc_thread_peek(void)
{
    unsigned long err;
    void *v;

    if (bc_first_tid && GetCurrentThreadId() == bc_first_tid)
        return bc_first_state;
    if (bc_fls == BC_NO_FLS)
        return 0;
    // Fls/Tls getters may reset the thread's last-error code; the program
    // may be about to read it.
    err = GetLastError();
    v = FlsGetValue(bc_fls);
    SetLastError(err);
    return (struct bc_thread *)v;
}

#define BC_THREAD_PEEK() bc_thread_peek()

static struct bc_thread *bc_thread_get(void)
{
    struct bc_thread *t = bc_thread_peek();
    unsigned long err;

    if (t || bc_fls == BC_NO_FLS || bc_phase != BC_READY)
        return t;
    t = (struct bc_thread *)calloc(1, sizeof *t);
    if (!t)
        bc_die("bounds checker: out of memory for thread state");
    err = GetLastError();
    FlsSetValue(bc_fls, t);
    SetLastError(err);
    return t;
}

// ---------------------------------------------------------------------------
// Initialisation and exit

static void bc_exit_hook(void)
{
    __bound_exit();
}

static void bc_platform_boot(void)
{
    bc_first_state = (struct bc_thread *)calloc(1, sizeof *bc_first_state);
    if (!bc_first_state)
        bc_die("bounds checker: out of memory for thread state");
    bc_first_tid = GetCurrentThreadId();
    bc_fls = FlsAlloc(bc_thread_gone);
    // Destructors run only when main returns; exit() runs atexit handlers.
    atexit(bc_exit_hook);
}

static void bc_platform_libc_data(void)
{
}

// Constructors of wmain/wWinMain programs receive UTF-16 arguments (the
// CRT's __wargv, declared by <stdlib.h>); measure those in 16-bit units
// (51 sec. 5.5).
static int bc_platform_args_wide(char **argv)
{
    return argv && __wargv && (void *)__wargv == (void *)argv;
}

// The startup objects pass the arguments to __bound_main_arg (a constructor).
static void bc_platform_program_args(void)
{
}

static void bc_platform_release_libc(void)
{
}

static void bc_platform_exit(struct bc_thread *t)
{
    (void)t;
    bc_first_tid = 0;
    bc_thread_gone(bc_first_state);
    bc_first_state = 0;
    // An in-memory program's callback goes away with it; FlsFree runs it
    // for the threads that still have state.
    if (bc_mode == 1 && bc_fls != BC_NO_FLS) {
        unsigned long index = bc_fls;
        bc_fls = BC_NO_FLS;
        FlsFree(index);
    }
}
