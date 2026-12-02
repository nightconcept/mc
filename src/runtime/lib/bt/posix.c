// SPDX-License-Identifier: MIT OR Apache-2.0
// Linux/macOS part of the bt-exe.o engine: lock, fatal-signal handlers (included by bt-exe.c only).
//
// References: POSIX.1-2017 sigaction (SA_SIGINFO, SA_ONSTACK), sigaltstack,
// pthread_sigmask, siginfo_t codes; mincore (Linux man page); Apple
// pthread_get_stackaddr_np / pthread_get_stacksize_np (<pthread.h>);
// Linux getcontext(3)/<sys/ucontext.h> register names; Apple
// <mach/arm/_structs.h> / <mach/i386/_structs.h> thread-state fields.

#include <pthread.h>
#include <signal.h>
#include <sys/mman.h>
#include <unistd.h>
#ifdef __linux__
#include <sys/ucontext.h>
#endif

// One lock guards the module chain and serialises whole backtraces. The
// holder is remembered so that a fault raised while this thread is inside
// the engine ends the process instead of waiting on itself.
static pthread_mutex_t mcbt_mutex = PTHREAD_MUTEX_INITIALIZER;
static volatile int mcbt_held;
static pthread_t mcbt_holder;

static void mcbt_lock(void)
{
    pthread_mutex_lock(&mcbt_mutex);
    mcbt_holder = pthread_self();
    mcbt_held = 1;
}

static void mcbt_unlock(void)
{
    mcbt_held = 0;
    pthread_mutex_unlock(&mcbt_mutex);
}

static int mcbt_lock_is_mine(void)
{
    return mcbt_held && pthread_equal(mcbt_holder, pthread_self());
}

static int mcbt_vformat(char *buf, size_t size, const char *fmt, va_list ap)
{
    return vsnprintf(buf, size, fmt, ap);
}

// Stabs addresses need no load-time adjustment on ELF and Mach-O.
static void mcbt_adjust_base(struct mcbt_module *mod)
{
    (void)mod;
}

// Only main ends a walk here (wmain/WinMain exist on Windows only).
static int mcbt_is_entry_name(const char *name, size_t len)
{
    (void)name;
    (void)len;
    return 0;
}

// Whether the frame record at `fp` (two pointers) can be read. Frame chains
// through code built without frame pointers (the C library) can hold any
// value. Linux: mincore reports unmapped pages as ENOMEM instead of faulting.
// macOS: mincore does not reliably fail for unmapped addresses, so the
// record must instead lie inside the current thread's stack, whose bounds
// libpthread keeps (no allocation, usable in a signal handler). Every frame
// the walk follows is on that stack: the handler runs on the faulting
// thread and reads the interrupted frames, not the alternate stack.
static int mcbt_frame_readable(uintptr_t fp)
{
#ifdef __APPLE__
    pthread_t self = pthread_self();
    uintptr_t top = (uintptr_t)pthread_get_stackaddr_np(self);
    uintptr_t size = (uintptr_t)pthread_get_stacksize_np(self);

    return top > size && fp >= top - size && fp <= top - 2 * sizeof(void *);
#else
    static uintptr_t page_size;
    unsigned char pages[2];
    uintptr_t first, last;

    if (!page_size) {
        long n = sysconf(_SC_PAGESIZE);
        page_size = n > 0 ? (uintptr_t)n : 4096;
    }
    first = fp & ~(page_size - 1);
    last = (fp + 2 * sizeof(void *) - 1) & ~(page_size - 1);
    return mincore((void *)first, (size_t)(last - first + page_size), pages) == 0;
#endif
}

// Program counter and frame pointer of the interrupted code.
static void mcbt_interrupted_at(void *context, uintptr_t *pc, uintptr_t *fp)
{
    ucontext_t *uc = (ucontext_t *)context;
#if defined(__APPLE__) && (defined(__aarch64__) || defined(__arm64__))
    *pc = (uintptr_t)uc->uc_mcontext->__ss.__pc;
    *fp = (uintptr_t)uc->uc_mcontext->__ss.__fp;
#elif defined(__APPLE__) && defined(__x86_64__)
    *pc = (uintptr_t)uc->uc_mcontext->__ss.__rip;
    *fp = (uintptr_t)uc->uc_mcontext->__ss.__rbp;
#elif defined(__linux__) && defined(__x86_64__)
    *pc = (uintptr_t)uc->uc_mcontext.gregs[REG_RIP];
    *fp = (uintptr_t)uc->uc_mcontext.gregs[REG_RBP];
#elif defined(__linux__) && defined(__aarch64__)
    *pc = (uintptr_t)uc->uc_mcontext.pc;
    *fp = (uintptr_t)uc->uc_mcontext.regs[29];
#else
#error "bt-exe: unsupported target"
#endif
}

static void mcbt_on_signal(int sig, siginfo_t *info, void *context)
{
    char reason[40];
    uintptr_t pc, fp;
    sigset_t unblock;

    if (mcbt_lock_is_mine())
        _exit(255); // the engine itself faulted: give up at once

    switch (sig) {
    case SIGFPE:
        mcbt_copy(reason, sizeof reason,
                  info && (info->si_code == FPE_INTDIV || info->si_code == FPE_FLTDIV)
                      ? "division by zero"
                      : "floating point exception");
        break;
    case SIGSEGV:
    case SIGBUS:
        mcbt_copy(reason, sizeof reason, "invalid memory access");
        break;
    case SIGILL:
        mcbt_copy(reason, sizeof reason, "illegal instruction");
        break;
    case SIGABRT:
        mcbt_copy(reason, sizeof reason, "abort() called");
        break;
    default: {
        struct mcbt_text t = { reason, sizeof reason, 0 };
        mcbt_put(&t, "caught signal ", 64);
        mcbt_put_decimal(&t, (unsigned long)sig);
        break;
    }
    }

    mcbt_interrupted_at(context, &pc, &fp);
    mcbt_report_fatal(pc, fp, 0, reason);

    sigemptyset(&unblock);
    sigaddset(&unblock, sig);
    pthread_sigmask(SIG_UNBLOCK, &unblock, 0);
    exit(255);
}

// Room for the handler (formatting, lookups, stdio, exit) after the
// thread's own stack is exhausted. Static, so it costs no file space.
static unsigned char mcbt_signal_stack[64 * 1024] __attribute__((aligned(16)));

static void mcbt_install_handlers(void)
{
    static const int fatal[] = { SIGFPE, SIGILL, SIGSEGV, SIGBUS, SIGABRT };
    struct sigaction sa;
    stack_t current;
    unsigned i;

    // Stack overflow can only be reported from another stack. Keep any
    // alternate stack the program already set up.
    if (sigaltstack(0, &current) == 0 && (current.ss_flags & SS_DISABLE)) {
        stack_t alt;
        memset(&alt, 0, sizeof alt);
        alt.ss_sp = mcbt_signal_stack;
        alt.ss_size = sizeof mcbt_signal_stack;
        sigaltstack(&alt, 0);
    }

    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = mcbt_on_signal;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    for (i = 0; i < sizeof fatal / sizeof fatal[0]; ++i)
        sigaction(fatal[i], &sa, 0);
}
