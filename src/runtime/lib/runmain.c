// SPDX-License-Identifier: MIT OR Apache-2.0
// runmain.o: exit/atexit/on_exit for programs run in memory by tcc (mc run, mc test), plus _runmain off Windows.
//
// tcc links this object ahead of the C library when it runs a program inside
// the mc process, so the definitions here replace libc's for that program:
// exit() must return control to tcc (through the host function __rt_exit)
// instead of ending mc. Each run loads a fresh copy, so the handler registry
// starts empty every time.

// Object-level names: __init_array_start etc.; on targets with a leading
// underscore on C symbols (macOS) the C spelling has one underscore less.
#ifdef __leading_underscore
#define MC_INIT_START _init_array_start
#define MC_INIT_END _init_array_end
#define MC_FINI_START _fini_array_start
#define MC_FINI_END _fini_array_end
#else
#define MC_INIT_START __init_array_start
#define MC_INIT_END __init_array_end
#define MC_FINI_START __fini_array_start
#define MC_FINI_END __fini_array_end
#endif

typedef void (*mc_dtor_fn)(void);
extern mc_dtor_fn MC_FINI_START[];
extern mc_dtor_fn MC_FINI_END[];

// Frame record handed to tcc: ip identifies the program (any address inside
// its code), fp = 0 says the call did not come from a signal handler.
struct mc_rt_frame {
    void *ip;
    void *fp;
    void *sp;
};
void __rt_exit(struct mc_rt_frame *frame, int status);

#define MC_MAX_HANDLERS 32

// One registry for both kinds, so they run interleaved in reverse order of
// registration, each with its own signature.
static struct {
    void (*plain)(void);
    void (*with_status)(int status, void *arg);
    void *arg;
} mc_handlers[MC_MAX_HANDLERS];
static int mc_handler_count;

int atexit(void (*fn)(void))
{
    if (mc_handler_count >= MC_MAX_HANDLERS)
        return -1;
    mc_handlers[mc_handler_count].plain = fn;
    mc_handlers[mc_handler_count].with_status = 0;
    mc_handlers[mc_handler_count].arg = 0;
    ++mc_handler_count;
    return 0;
}

int on_exit(void (*fn)(int status, void *arg), void *arg)
{
    if (mc_handler_count >= MC_MAX_HANDLERS)
        return -1;
    mc_handlers[mc_handler_count].plain = 0;
    mc_handlers[mc_handler_count].with_status = fn;
    mc_handlers[mc_handler_count].arg = arg;
    ++mc_handler_count;
    return 0;
}

// Runs and forgets the registered handlers, newest first. Each entry is
// removed before its handler runs, so a handler that calls exit() (or a
// second call here) never runs anything twice.
void __run_on_exit(int status)
{
    while (mc_handler_count > 0) {
        int i = --mc_handler_count;
        if (mc_handlers[i].plain)
            mc_handlers[i].plain();
        else if (mc_handlers[i].with_status)
            mc_handlers[i].with_status(status, mc_handlers[i].arg);
    }
}

static void mc_run_dtors(void)
{
    mc_dtor_fn *it = MC_FINI_END;
    while (it > MC_FINI_START) {
        --it;
        if (*it)
            (*it)();
    }
}

#ifdef _WIN32
// The program's msvcrt streams may not be the ones mc uses; flush them so
// output printed before exit() is not lost when control returns to mc.
int fflush(void *stream);
#endif

void exit(int status)
{
    struct mc_rt_frame frame;

    mc_run_dtors();
    __run_on_exit(status);
#ifdef _WIN32
    fflush(0);
#endif
    frame.ip = (void *)exit;
    frame.fp = 0;
    frame.sp = 0;
    __rt_exit(&frame, status);
    for (;;) {
    }
}

#ifndef _WIN32
// Run entry on Linux/macOS (Windows uses the startup objects' _runmain).
typedef void (*mc_ctor_fn)(int argc, char **argv, char **envp);
extern mc_ctor_fn MC_INIT_START[];
extern mc_ctor_fn MC_INIT_END[];

int main(int argc, char **argv, char **envp);

int _runmain(int argc, char **argv, char **envp)
{
    mc_ctor_fn *it;
    int status;

    for (it = MC_INIT_START; it < MC_INIT_END; ++it) {
        if (*it)
            (*it)(argc, argv, envp);
    }
    status = main(argc, argv, envp);
    mc_run_dtors();
    __run_on_exit(status);
    return status;
}
#endif
