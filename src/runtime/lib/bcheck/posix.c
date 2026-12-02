// SPDX-License-Identifier: MIT OR Apache-2.0
// Linux/macOS part of the bounds checker: lock, thread state, real allocator, interposed signal/sigaction/fork/pthread_create (included by bcheck.c only).
//
// bcheck.o defines malloc, free, signal, ... itself (50 sec. 2.7); the C
// library's versions are found with dlsym: RTLD_NEXT from an executable,
// the global scope for an in-memory program (mode 1 of __bound_init), which
// the dynamic loader does not know. dlsym may allocate while it works; such
// early requests are served from a small static pool (51 sec. 4.2).
//
// References: POSIX.1-2017 dlsym, pthread mutexes and keys,
// pthread_sigmask, sigaction/SA_SIGINFO, fork; GNU/Apple dlsym man pages
// (RTLD_NEXT, RTLD_DEFAULT); glibc manual ("Replacing malloc",
// __libc_freeres) and <ctype.h> (__ctype_b_loc, __ctype_tolower_loc,
// __ctype_toupper_loc, tables indexable from -128); Apple <runetype.h>
// (_DefaultRuneLocale).

#include <ctype.h>
#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <sys/mman.h>
#include <sys/types.h>
#include <unistd.h>
#ifdef __APPLE__
#include <runetype.h>
#endif

#ifdef NSIG
#define BC_NSIG NSIG
#else
#define BC_NSIG 65
#endif

typedef void (*bc_plain_handler)(int);
typedef void (*bc_info_handler)(int, siginfo_t *, void *);

// The C library's functions (0 until looked up).
static void *(*bc_sys_malloc)(size_t);
static void *(*bc_sys_calloc)(size_t, size_t);
static void *(*bc_sys_realloc)(void *, size_t);
static void (*bc_sys_free)(void *);
static void *(*bc_sys_memalign)(size_t, size_t);
static int (*bc_sys_pthread_create)(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *);
static bc_plain_handler (*bc_sys_signal)(int, bc_plain_handler);
static int (*bc_sys_sigaction)(int, const struct sigaction *, struct sigaction *);
static pid_t (*bc_sys_fork)(void);

// ---------------------------------------------------------------------------
// Signals that arrive while their thread is inside the checker (waiting for
// or holding the region lock, or in the C library's allocator) are queued
// and their handlers run when the thread leaves; a handler then never finds
// its own thread holding a lock it needs, nor the allocator half-updated.
// A signal already queued is not queued twice.

#define BC_PENDING 8

struct bc_pending {
    volatile int sig;
    int info;
    siginfo_t si;
};

struct bc_posix_thread {
    struct bc_thread base; // first: the record is also a struct bc_thread
    volatile int busy;
    volatile int queued;
    struct bc_pending pending[BC_PENDING];
};

static pthread_key_t bc_key;
static volatile int bc_key_made;

static void bc_run_pending(struct bc_posix_thread *p);

static struct bc_posix_thread *bc_self(void)
{
    return bc_key_made ? (struct bc_posix_thread *)pthread_getspecific(bc_key) : 0;
}

// bcheck.c's fast read of the thread's state (the record starts with it).
#define BC_THREAD_PEEK() (bc_key_made ? (struct bc_thread *)pthread_getspecific(bc_key) : 0)

static struct bc_posix_thread *bc_enter(void)
{
    struct bc_posix_thread *p = bc_self();

    if (p)
        ++p->busy;
    return p;
}

static void bc_leave(struct bc_posix_thread *p)
{
    if (p && --p->busy == 0 && p->queued)
        bc_run_pending(p);
}

// ---------------------------------------------------------------------------
// Bootstrap pool: allocations made before the real allocator is known. Each
// piece has a 16-byte header holding its size; nothing is ever reused, so
// the memory is zero as calloc requires.

#define BC_POOL_BYTES 8192
static unsigned char bc_pool[BC_POOL_BYTES] __attribute__((aligned(16)));
static size_t bc_pool_used;

static int bc_in_pool(const void *p)
{
    uintptr_t a = (uintptr_t)p;
    return a >= (uintptr_t)bc_pool && a < (uintptr_t)bc_pool + sizeof bc_pool;
}

static size_t bc_pool_size(const void *p)
{
    return *(const size_t *)((const unsigned char *)p - 16);
}

static void *bc_pool_take(size_t n)
{
    size_t need = 16 + ((n + 15) & ~(size_t)15);
    unsigned char *p;

    if (n > sizeof bc_pool || need > sizeof bc_pool - bc_pool_used)
        bc_die("bounds checker: bootstrap allocation pool exhausted");
    p = bc_pool + bc_pool_used;
    bc_pool_used += need;
    *(size_t *)p = n;
    return p + 16;
}

static void *bc_real_malloc(size_t n)
{
    struct bc_posix_thread *me;
    void *r;

    if (!bc_sys_malloc)
        return bc_pool_take(n);
    me = bc_enter();
    r = bc_sys_malloc(n);
    bc_leave(me);
    return r;
}

static void *bc_real_calloc(size_t count, size_t size)
{
    struct bc_posix_thread *me;
    void *r;

    if (!bc_sys_calloc)
        return bc_pool_take(count * size);
    me = bc_enter();
    r = bc_sys_calloc(count, size);
    bc_leave(me);
    return r;
}

static void *bc_real_realloc(void *p, size_t n)
{
    struct bc_posix_thread *me;
    void *r;

    if (!bc_sys_realloc)
        return 0;
    me = bc_enter();
    r = bc_sys_realloc(p, n);
    bc_leave(me);
    return r;
}

static void bc_real_free(void *p)
{
    struct bc_posix_thread *me;

    if (bc_in_pool(p) || !bc_sys_free)
        return;
    me = bc_enter();
    bc_sys_free(p);
    bc_leave(me);
}

static void *bc_real_memalign(size_t align, size_t n)
{
    struct bc_posix_thread *me;
    void *r;

    if (bc_sys_memalign) {
        me = bc_enter();
        r = bc_sys_memalign(align, n);
        bc_leave(me);
        return r;
    }
    if (!bc_sys_malloc && align <= 16)
        return bc_pool_take(n);
    return 0; // macOS has no memalign
}

// ---------------------------------------------------------------------------
// Locks. The region lock remembers its holder: a thread that re-enters the
// checker while holding it (a fork handler, code between
// __bound_checking_lock/unlock) does not wait for itself; bc_lock_take
// returns 0 and the caller treats the memory as unknown. Signal handlers
// wait (see bc_enter above) from before the lock is taken until after it is
// released.

static pthread_mutex_t bc_mutex = PTHREAD_MUTEX_INITIALIZER;
static volatile int bc_mutex_held;
static int bc_mutex_locked; // the holder took bc_mutex (not in solo mode)
static pthread_t bc_mutex_holder;
// Solo: no second thread has run yet, so the region lock needs no mutex.
// Cleared for good by pthread_create before the new thread starts, or when
// a thread created some other way first gets its state.
static volatile int bc_solo = 1;
static struct bc_posix_thread *bc_mutex_busy; // the holder's record, for bc_leave
static pthread_mutex_t bc_say_mutex = PTHREAD_MUTEX_INITIALIZER;

static int bc_lock_mine(void)
{
    return bc_mutex_held && (bc_solo || pthread_equal(bc_mutex_holder, pthread_self()));
}

static int bc_lock_take(void)
{
    struct bc_posix_thread *me;

    if (bc_lock_mine())
        return 0;
    me = bc_enter();
    if (bc_solo) {
        bc_mutex_locked = 0;
    } else {
        pthread_mutex_lock(&bc_mutex);
        bc_mutex_holder = pthread_self();
        bc_mutex_locked = 1;
    }
    bc_mutex_busy = me;
    bc_mutex_held = 1;
    return 1;
}

// Leaves solo mode. If this thread holds the region lock without the mutex
// (e.g. inside __bound_checking_lock), the mutex is taken now.
static void bc_end_solo(void)
{
    if (!bc_solo)
        return;
    if (bc_mutex_held && !bc_mutex_locked) {
        pthread_mutex_lock(&bc_mutex);
        bc_mutex_holder = pthread_self();
        bc_mutex_locked = 1;
    }
    bc_solo = 0;
}

static void bc_lock_drop(void)
{
    struct bc_posix_thread *me = bc_mutex_busy;

    int locked = bc_mutex_locked;

    bc_mutex_busy = 0;
    bc_mutex_held = 0;
    bc_mutex_locked = 0;
    if (locked)
        pthread_mutex_unlock(&bc_mutex);
    bc_leave(me);
}

// Reports from different threads must not interleave.
static void bc_say_lock(void)
{
    pthread_mutex_lock(&bc_say_mutex);
}

static void bc_say_unlock(void)
{
    pthread_mutex_unlock(&bc_say_mutex);
}

// ---------------------------------------------------------------------------
// Per-thread state, in a pthread key; released when the thread ends.

static int bc_main_seen; // the first thread's state was made

static void bc_thread_gone(void *v)
{
    struct bc_thread *t = (struct bc_thread *)v;

    while (t->jumps) {
        struct bc_jump *j = t->jumps;
        t->jumps = j->next;
        bc_real_free(j);
    }
    bc_real_free(t);
}

static struct bc_thread *bc_thread_peek(void)
{
    struct bc_posix_thread *p = bc_self();
    return p ? &p->base : 0;
}

static struct bc_thread *bc_thread_get(void)
{
    struct bc_thread *t = bc_thread_peek();

    if (t || !bc_key_made || bc_phase != BC_READY)
        return t;
    // A thread that did not come through our pthread_create.
    if (bc_solo && bc_main_seen)
        bc_end_solo();
    bc_main_seen = 1;
    t = (struct bc_thread *)bc_real_calloc(1, sizeof(struct bc_posix_thread));
    if (!t)
        bc_die("bounds checker: out of memory for thread state");
    pthread_setspecific(bc_key, t);
    return t;
}

// ---------------------------------------------------------------------------
// Initialisation and exit

static void *bc_resolve(const char *name, void *own)
{
    void *f = 0;

    if (bc_mode != 1)
        f = dlsym(RTLD_NEXT, name);
    if (!f || f == own)
        f = dlsym(RTLD_DEFAULT, name);
    return f == own ? 0 : f;
}

void *memalign(size_t align, size_t n);
int pthread_create(pthread_t *thread, const pthread_attr_t *attr, void *(*start)(void *), void *arg);
bc_plain_handler signal(int sig, bc_plain_handler handler);
int sigaction(int sig, const struct sigaction *act, struct sigaction *old);
pid_t fork(void);

static void bc_platform_boot(void)
{
    bc_sys_malloc = (void *(*)(size_t))bc_resolve("malloc", (void *)malloc);
    bc_sys_free = (void (*)(void *))bc_resolve("free", (void *)free);
    bc_sys_calloc = (void *(*)(size_t, size_t))bc_resolve("calloc", (void *)calloc);
    bc_sys_realloc = (void *(*)(void *, size_t))bc_resolve("realloc", (void *)realloc);
    bc_sys_memalign = (void *(*)(size_t, size_t))bc_resolve("memalign", (void *)memalign);
    bc_sys_pthread_create = (int (*)(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *))bc_resolve(
        "pthread_create", (void *)pthread_create);
    bc_sys_signal = (bc_plain_handler(*)(int, bc_plain_handler))bc_resolve("signal", (void *)signal);
    bc_sys_sigaction =
        (int (*)(int, const struct sigaction *, struct sigaction *))bc_resolve("sigaction", (void *)sigaction);
    bc_sys_fork = (pid_t(*)(void))bc_resolve("fork", (void *)fork);
    if (!bc_sys_malloc || !bc_sys_free || !bc_sys_calloc || !bc_sys_realloc)
        bc_die("bounds checker: cannot find the C library's malloc/calloc/realloc/free");
    if (!bc_sys_pthread_create || !bc_sys_signal || !bc_sys_sigaction || !bc_sys_fork)
        bc_die("bounds checker: cannot find the C library's pthread_create/signal/sigaction/fork");
    if (pthread_key_create(&bc_key, bc_thread_gone) != 0)
        bc_die("bounds checker: cannot create thread state");
    bc_key_made = 1;
}

// A table that ctype macros index from -128 to 255, and the pointer to it.
static void bc_add_ctype_table(const void *cell, size_t elem)
{
    const char *table = *(const char *const *)cell;

    bc_add((uintptr_t)cell, sizeof(void *), BC_LIBC, 0);
    if (table)
        bc_add((uintptr_t)(table - 128 * elem), 384 * elem, BC_LIBC, 0);
}

// C library data that macros index directly in checked code (51 sec. 5.4).
// Unknown, it could sit right after a registered object and be taken for
// "one past its end". Lock held.
static void bc_platform_libc_data(void)
{
#ifdef __GLIBC__
    bc_add_ctype_table(__ctype_b_loc(), sizeof(unsigned short));
    bc_add_ctype_table(__ctype_tolower_loc(), sizeof(int));
    bc_add_ctype_table(__ctype_toupper_loc(), sizeof(int));
#endif
#ifdef __APPLE__
    bc_add((uintptr_t)&_DefaultRuneLocale, sizeof _DefaultRuneLocale, BC_LIBC, 0);
#endif
    bc_add((uintptr_t)&errno, sizeof errno, BC_LIBC, 0);
}

// Narrow strings on these targets.
static int bc_platform_args_wide(char **argv)
{
    (void)argv;
    return 0;
}

#ifdef __APPLE__
// libSystem's copies of the arguments dyld passed to main
// (<crt_externs.h>); declared here so no SDK header is needed.
char ***_NSGetArgv(void);
int *_NSGetArgc(void);
char ***_NSGetEnviron(void);
#endif

// macOS initializers are not given (argc, argv, envp), so __bound_main_arg
// is no constructor there (50 sec. 2.6); register the executable's
// arguments from libSystem instead (51 sec. 5.5). Not for an in-memory
// program (mode 1): the process arguments are then mc's own.
static void bc_platform_program_args(void)
{
#ifdef __APPLE__
    if (bc_mode != 1)
        __bound_main_arg(*_NSGetArgc(), *_NSGetArgv(), *_NSGetEnviron());
#endif
}

// Before the leak listing: let glibc free its own allocations so they are
// not listed. Not inside mc's process (in-memory run), which goes on
// using its C library.
static void bc_platform_release_libc(void)
{
#ifdef __GLIBC__
    if (bc_mode != 1) {
        void (*release)(void) = (void (*)(void))dlsym(RTLD_DEFAULT, "__libc_freeres");
        if (release)
            release();
    }
#endif
}

static void bc_platform_exit(struct bc_thread *t)
{
    if (t) {
        pthread_setspecific(bc_key, 0);
        bc_thread_gone(t);
    }
    // The key's destructor lives in the in-memory program, which goes away.
    if (bc_mode == 1 && bc_key_made) {
        bc_key_made = 0;
        pthread_key_delete(bc_key);
    }
}

// ---------------------------------------------------------------------------
// Signals (51 sec. 8): handlers run with checking off for their thread, so a
// handler that interrupts the checker never needs the region lock.

static bc_plain_handler bc_user_plain[BC_NSIG];
static bc_info_handler bc_user_info[BC_NSIG];

// Runs the program's handler for sig with checking off for this thread.
static void bc_call_user(int sig, siginfo_t *info, void *context)
{
    struct bc_posix_thread *p = bc_self();
    bc_plain_handler plain = sig > 0 && sig < BC_NSIG ? bc_user_plain[sig] : 0;
    bc_info_handler full = sig > 0 && sig < BC_NSIG ? bc_user_info[sig] : 0;

    if (p)
        ++p->base.depth;
    if (info && full)
        full(sig, info, context);
    else if (plain)
        plain(sig);
    if (p)
        --p->base.depth;
}

// Queues sig if this thread is inside the checker; 1 when queued.
static int bc_defer(int sig, siginfo_t *info)
{
    struct bc_posix_thread *p = bc_self();
    int i, n;

    if (!p || !p->busy)
        return 0;
    n = p->queued;
    for (i = 0; i < n && i < BC_PENDING; ++i)
        if (p->pending[i].sig == sig)
            return 1;
    // A handler for another signal may interrupt this one: each takes its own slot.
    i = __atomic_fetch_add(&p->queued, 1, 5); // 5: sequentially consistent
    if (i < BC_PENDING) {
        p->pending[i].info = info != 0;
        if (info)
            p->pending[i].si = *info;
        p->pending[i].sig = sig;
    }
    return 1;
}

// Runs the queued handlers, oldest first, each with its signal blocked as
// the kernel would have done; errno is kept for the interrupted code.
static void bc_run_pending(struct bc_posix_thread *p)
{
    struct bc_pending got[BC_PENDING];
    sigset_t all, old, during;
    int i, n, saved = errno;

    sigfillset(&all);
    pthread_sigmask(SIG_SETMASK, &all, &old);
    n = p->queued < BC_PENDING ? p->queued : BC_PENDING;
    for (i = 0; i < n; ++i) {
        got[i] = p->pending[i];
        p->pending[i].sig = 0;
    }
    p->queued = 0;
    pthread_sigmask(SIG_SETMASK, &old, 0);
    for (i = 0; i < n; ++i) {
        if (!got[i].sig)
            continue;
        during = old;
        sigaddset(&during, got[i].sig);
        pthread_sigmask(SIG_SETMASK, &during, 0);
        bc_call_user(got[i].sig, got[i].info ? &got[i].si : 0, 0);
        pthread_sigmask(SIG_SETMASK, &old, 0);
    }
    errno = saved;
}

static void bc_on_plain(int sig)
{
    if (!bc_defer(sig, 0))
        bc_call_user(sig, 0, 0);
}

static void bc_on_info(int sig, siginfo_t *info, void *context)
{
    if (!bc_defer(sig, info))
        bc_call_user(sig, info, context);
}

static int bc_is_disposition(void *h)
{
    return h == (void *)SIG_DFL || h == (void *)SIG_IGN || h == (void *)SIG_ERR;
}

bc_plain_handler signal(int sig, bc_plain_handler handler)
{
    bc_plain_handler before, prev;

    bc_boot();
    if (!bc_sys_signal) {
        errno = ENOSYS;
        return SIG_ERR;
    }
    if (sig <= 0 || sig >= BC_NSIG || bc_is_disposition((void *)handler))
        prev = bc_sys_signal(sig, handler); // SIG_DFL/SIG_IGN unchanged; bad numbers fail there
    else {
        before = bc_user_plain[sig];
        bc_user_plain[sig] = handler;
        prev = bc_sys_signal(sig, bc_on_plain);
        if (prev == SIG_ERR) {
            bc_user_plain[sig] = before;
            return prev;
        }
        if (prev == bc_on_plain)
            return before;
    }
    // Report the program's own handlers, never the wrappers.
    if (sig > 0 && sig < BC_NSIG) {
        if (prev == bc_on_plain)
            return bc_user_plain[sig];
        if ((void *)prev == (void *)bc_on_info)
            return (bc_plain_handler)(void *)bc_user_info[sig];
    }
    return prev;
}

int sigaction(int sig, const struct sigaction *act, struct sigaction *old)
{
    struct sigaction mine, prev;
    bc_plain_handler was_plain;
    bc_info_handler was_info;
    int rc;

    bc_boot();
    if (!bc_sys_sigaction) {
        errno = ENOSYS;
        return -1;
    }
    if (sig <= 0 || sig >= BC_NSIG)
        return bc_sys_sigaction(sig, act, old);
    was_plain = bc_user_plain[sig];
    was_info = bc_user_info[sig];
    if (act) {
        mine = *act;
        if (act->sa_flags & SA_SIGINFO) {
            if (!bc_is_disposition((void *)act->sa_sigaction)) {
                bc_user_info[sig] = act->sa_sigaction;
                mine.sa_sigaction = bc_on_info;
            }
        } else if (!bc_is_disposition((void *)act->sa_handler)) {
            bc_user_plain[sig] = act->sa_handler;
            mine.sa_handler = bc_on_plain;
        }
    }
    rc = bc_sys_sigaction(sig, act ? &mine : 0, &prev);
    if (rc != 0) {
        bc_user_plain[sig] = was_plain;
        bc_user_info[sig] = was_info;
        return rc;
    }
    if (old) {
        *old = prev;
        if ((prev.sa_flags & SA_SIGINFO) && (void *)prev.sa_sigaction == (void *)bc_on_info)
            old->sa_sigaction = was_info;
        else if (!(prev.sa_flags & SA_SIGINFO) && (void *)prev.sa_handler == (void *)bc_on_plain)
            old->sa_handler = was_plain;
    }
    return 0;
}

// ---------------------------------------------------------------------------
// fork: the child must not inherit a half-updated map or a lock held by a
// thread that does not exist there.

pid_t fork(void)
{
    pid_t pid;
    int held;

    bc_boot();
    if (!bc_sys_fork) {
        errno = ENOSYS;
        return -1;
    }
    held = bc_lock_take();
    bc_say_lock();
    pid = bc_sys_fork();
    if (pid == 0) {
        struct bc_posix_thread *me = bc_mutex_busy;

        pthread_mutex_init(&bc_mutex, 0);
        pthread_mutex_init(&bc_say_mutex, 0);
        bc_mutex_busy = 0;
        bc_mutex_held = 0;
        bc_mutex_locked = 0;
        if (held)
            bc_leave(me);
    } else {
        bc_say_unlock();
        if (held)
            bc_lock_drop();
    }
    return pid;
}

// ---------------------------------------------------------------------------
// Threads: fresh checker state in every thread created here, and no signal
// until it exists (the creator's mask is restored inside the new thread).

struct bc_start {
    void *(*start)(void *);
    void *arg;
    sigset_t mask;
};

static void *bc_thread_main(void *v)
{
    struct bc_start s = *(struct bc_start *)v;
    struct bc_thread *t;
    void *result;

    bc_real_free(v);
    bc_thread_get();
    pthread_sigmask(SIG_SETMASK, &s.mask, 0);
    result = s.start(s.arg);
    t = bc_thread_peek();
    if (t) {
        pthread_setspecific(bc_key, 0);
        bc_thread_gone(t);
    }
    return result;
}

int pthread_create(pthread_t *thread, const pthread_attr_t *attr, void *(*start)(void *), void *arg)
{
    struct bc_start *s;
    sigset_t all, old;
    int rc;

    bc_boot();
    if (!bc_sys_pthread_create)
        return EAGAIN;
    s = (struct bc_start *)bc_real_malloc(sizeof *s);
    if (!s)
        return EAGAIN;
    s->start = start;
    s->arg = arg;
    sigfillset(&all);
    pthread_sigmask(SIG_SETMASK, &all, &old);
    s->mask = old;
    bc_end_solo();
    rc = bc_sys_pthread_create(thread, attr, bc_thread_main, s);
    pthread_sigmask(SIG_SETMASK, &old, 0);
    if (rc != 0)
        bc_real_free(s);
    return rc;
}
