// SPDX-License-Identifier: MIT OR Apache-2.0
// bt-exe.o: the backtrace engine linked into executables built with -bt or -b.
//
// Each module (the executable and every -bt shared object or DLL) carries a
// debug context record written by the linker; its generated constructor
// hands the record to __bt_init and its destructor to __bt_exit. The
// executable's __bt_init also installs the crash handlers. _tcc_backtrace
// (called by bt-log.o's tcc_backtrace) and the crash handlers share one walk:
// it follows the frame-pointer chain and prints one line per frame,
// resolving code addresses through the records' stabs or DWARF line tables:
//
//     file.c:9: at f3: RUNTIME ERROR: invalid memory access
//     file.c:14: by f2
//
// Pieces, all #included into this one translation unit so the object
// exports only the three engine entry points:
//   bt/engine.h   record layout, lookup result, bounded byte reader
//   bt/stabs.c    stabs lookup
//   bt/dwarf.c    DWARF line-program lookup
//   bt/posix.c    Linux/macOS: lock, signal handlers, alternate stack
//   bt/windows.c  Windows: lock, base fix-up, vectored exception handler

#ifdef __linux__
#define _GNU_SOURCE 1 // REG_RIP / REG_RBP
#endif

// Weak imports, declared before any system header: glibc's <sys/cdefs.h>
// can define __attribute__ away for compilers that do not claim to be GCC.
// The bounds checker (bcheck.o) is only linked with -b.
__attribute__((weak)) void __bound_init(void *globals, int mode);
__attribute__((weak)) void __bound_exit_dll(void *globals);
__attribute__((weak)) int main(int argc, char **argv);

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "bt/engine.h"

#ifdef _WIN32
// DLLs built with -bt find these in the executable by name (bt-dll.o).
#define MCBT_EXPORT __attribute__((dllexport))
#else
#define MCBT_EXPORT
#endif

// The frame handed in by bt-log.o: a code address and the frame pointer of
// the function that contains it (the third slot is unused).
struct mcbt_frame {
    void *ip;
    void *fp;
    void *sp;
};

MCBT_EXPORT void __bt_init(struct mcbt_module *mod, int is_exe);
MCBT_EXPORT void __bt_exit(struct mcbt_module *mod);
int _tcc_backtrace(struct mcbt_frame *frame, const char *fmt, va_list ap);

#define MCBT_DEFAULT_CALLERS 6
#define MCBT_NAME_MAX 255     // longest file or function name printed
#define MCBT_MESSAGE_MAX 512  // formatted message, terminator included
#define MCBT_SKIP_MAX 64      // "^token^" prefix, terminator included
#define MCBT_LOWEST_FRAME 0x1000

// ---------------------------------------------------------------------------
// Text assembly into fixed buffers (no allocation; usable in handlers)

struct mcbt_text {
    char *buf;
    size_t size; // capacity, terminator included
    size_t len;
};

// Append at most `max` bytes of `s` (stopping at its terminator).
static void mcbt_put(struct mcbt_text *t, const char *s, size_t max)
{
    size_t i;

    for (i = 0; i < max && s[i] && t->len + 1 < t->size; ++i)
        t->buf[t->len++] = s[i];
    t->buf[t->len] = 0;
}

static void mcbt_put_decimal(struct mcbt_text *t, unsigned long v)
{
    char digits[24];
    size_t n = sizeof digits;

    digits[--n] = 0;
    do {
        digits[--n] = (char)('0' + v % 10);
        v /= 10;
    } while (v);
    mcbt_put(t, digits + n, sizeof digits);
}

static void mcbt_put_hex(struct mcbt_text *t, uint64_t v, unsigned min_digits)
{
    char digits[20];
    size_t n = sizeof digits;

    digits[--n] = 0;
    do {
        digits[--n] = "0123456789abcdef"[v & 15];
        v >>= 4;
    } while (v || sizeof digits - 1 - n < min_digits);
    mcbt_put(t, digits + n, sizeof digits);
}

static void mcbt_copy(char *dst, size_t size, const char *src)
{
    struct mcbt_text t = { dst, size, 0 };
    mcbt_put(&t, src, size);
}

// ---------------------------------------------------------------------------
// Module registry and the walk (platform layer and decoders included below)

static struct mcbt_module *mcbt_modules; // newest first
static struct mcbt_module *mcbt_exe;     // the executable's record

static void mcbt_report_fatal(uintptr_t pc, uintptr_t fp, int pc_is_return, const char *reason);

#include "bt/stabs.c"
#include "bt/dwarf.c"
#ifdef _WIN32
#include "bt/windows.c"
#else
#include "bt/posix.c"
#endif

// Find the module and place for a code address. `key` is the address to
// look up: the instruction itself, or one byte before a return address so
// that it falls inside the call (and so on the call's line and in the
// caller's function even when the call ends a line or a function).
static struct mcbt_module *mcbt_resolve(uintptr_t key, struct mcbt_place *place)
{
    struct mcbt_module *mod;

    for (mod = mcbt_modules; mod; mod = mod->next) {
        int found;
        memset(place, 0, sizeof *place);
        found = mod->format ? mcbt_dwarf_lookup(mod, key, place) : mcbt_stabs_lookup(mod, key, place);
        if (found)
            return mod;
    }
    memset(place, 0, sizeof *place);
    return 0;
}

// The executable's entry function: printing it ends the walk.
static int mcbt_is_top(const struct mcbt_module *mod, const struct mcbt_place *place)
{
    if (!mod || !place->func)
        return 0;
    if (mod->top && place->func_start == (uintptr_t)mod->top)
        return 1;
    return mod == mcbt_exe && mcbt_is_entry_name(place->func, place->func_len);
}

static int mcbt_contains(const char *text, const char *part)
{
    return strstr(text, part) != 0;
}

// Print the backtrace starting at `pc` (inside the function whose frame is
// `fp`). Caller holds the lock. `skip`: frames whose file name contains it
// are hidden and not counted. `one_line`: print only the first line, without
// its newline.
static void mcbt_trace(uintptr_t pc, uintptr_t fp, int pc_is_return, const char *skip, int one_line,
                       const char *message)
{
    int limit = mcbt_modules && mcbt_modules->callers > 0 ? mcbt_modules->callers : MCBT_DEFAULT_CALLERS;
    int shown = 0;
    uintptr_t newer = 0; // frame pointer of the previous record

    for (;;) {
        struct mcbt_place place;
        struct mcbt_module *mod = mcbt_resolve(pc_is_return && pc ? pc - 1 : pc, &place);
        char file[MCBT_NAME_MAX + 1];

        file[0] = 0;
        if (place.file)
            mcbt_copy(file, sizeof file, place.file);

        if (!(skip && place.file && mcbt_contains(file, skip))) {
            char line[2 * MCBT_NAME_MAX + MCBT_MESSAGE_MAX + 64];
            struct mcbt_text t = { line, sizeof line, 0 };

            if (place.file) {
                mcbt_put(&t, file, MCBT_NAME_MAX);
                mcbt_put(&t, ":", 1);
                mcbt_put_decimal(&t, place.line);
            } else {
                mcbt_put(&t, "0x", 2);
                mcbt_put_hex(&t, pc, 8);
            }
            mcbt_put(&t, shown == 0 ? ": at " : ": by ", 5);
            if (place.func)
                mcbt_put(&t, place.func, place.func_len < MCBT_NAME_MAX ? place.func_len : MCBT_NAME_MAX);
            else
                mcbt_put(&t, "???", 3);
            if (shown == 0) {
                mcbt_put(&t, ": ", 2);
                mcbt_put(&t, message, MCBT_MESSAGE_MAX);
            }
            if (!one_line)
                mcbt_put(&t, "\n", 1);
            fputs(line, stderr);
            fflush(stderr);
            if (one_line)
                return;
            ++shown;
        }
        if (mcbt_is_top(mod, &place) || shown >= limit)
            return;

        // Next frame: every target keeps {previous frame pointer, return
        // address} at the frame pointer. Stacks grow down, so a sound chain
        // only moves to higher, pointer-aligned, readable addresses.
        if (fp < MCBT_LOWEST_FRAME || (fp & (sizeof(void *) - 1)) != 0 || (newer && fp <= newer) ||
            !mcbt_frame_readable(fp))
            return;
        pc = ((const uintptr_t *)fp)[1];
        newer = fp;
        fp = ((const uintptr_t *)fp)[0];
        pc_is_return = 1;
    }
}

static void mcbt_report_fatal(uintptr_t pc, uintptr_t fp, int pc_is_return, const char *reason)
{
    char message[96];
    struct mcbt_text t = { message, sizeof message, 0 };

    mcbt_put(&t, "RUNTIME ERROR: ", 64);
    mcbt_put(&t, reason, 64);
    mcbt_lock();
    mcbt_trace(pc, fp, pc_is_return, 0, 0, message);
    mcbt_unlock();
}

// ---------------------------------------------------------------------------
// Entry points

int _tcc_backtrace(struct mcbt_frame *frame, const char *fmt, va_list ap)
{
    char skip[MCBT_SKIP_MAX];
    char message[MCBT_MESSAGE_MAX];
    const char *hide = 0;
    int one_line = 0;

    // "^token^rest": hide frames from files whose name contains token.
    if (fmt[0] == '^') {
        const char *close = strchr(fmt + 1, '^');
        if (close) {
            size_t n = (size_t)(close - (fmt + 1));
            if (n >= sizeof skip)
                n = sizeof skip - 1;
            memcpy(skip, fmt + 1, n);
            skip[n] = 0;
            if (n)
                hide = skip;
            fmt = close + 1;
        }
    }
    // "\001rest": a single line without newline (bounds-checker call traces).
    if (fmt[0] == '\001') {
        one_line = 1;
        ++fmt;
    }
    // Formatted before taking the lock: a bad argument faults in user terms.
    mcbt_vformat(message, sizeof message, fmt, ap);

    // The frame's ip is a return address into the caller of tcc_backtrace.
    mcbt_lock();
    mcbt_trace((uintptr_t)frame->ip, (uintptr_t)frame->fp, 1, hide, one_line, message);
    mcbt_unlock();
    return 0;
}

void __bt_init(struct mcbt_module *mod, int is_exe)
{
    struct mcbt_module *m;

    // The checker first: the handlers below are installed through its
    // sigaction (on Linux/macOS with -b).
    if (mod->bounds && __bound_init)
        __bound_init(mod->bounds, -1);
    mcbt_adjust_base(mod);
    if (is_exe)
        mod->top = main ? (void *)main : 0;

    mcbt_lock();
    for (m = mcbt_modules; m && m != mod; m = m->next)
        ;
    if (!m) {
        mod->next = mcbt_modules;
        mcbt_modules = mod;
    }
    if (is_exe)
        mcbt_exe = mod;
    mcbt_unlock();

    if (is_exe)
        mcbt_install_handlers();
}

void __bt_exit(struct mcbt_module *mod)
{
    struct mcbt_module **link;

    if (mod->bounds && __bound_exit_dll)
        __bound_exit_dll(mod->bounds);

    mcbt_lock();
    for (link = &mcbt_modules; *link; link = &(*link)->next) {
        if (*link == mod) {
            *link = mod->next;
            mod->next = 0;
            break;
        }
    }
    if (mcbt_exe == mod)
        mcbt_exe = 0;
    mcbt_unlock();
}
