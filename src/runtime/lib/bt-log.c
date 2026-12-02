// SPDX-License-Identifier: MIT OR Apache-2.0
// bt-log.o: tcc_backtrace(fmt, ...), the public "print a message with a backtrace" call for -bt programs.
//
// The backtrace engine is _tcc_backtrace, supplied by bt-exe.o in -bt
// executables or by tcc itself under -run. The reference is weak: where no
// engine is linked, the message is printed without a backtrace.

#include <stdarg.h>
#include <stdio.h>
#include <string.h>

struct mc_rt_frame {
    void *ip;
    void *fp;
    void *sp;
};

__attribute__((weak)) int _tcc_backtrace(struct mc_rt_frame *frame, const char *fmt, va_list ap);

// Exported from Windows executables: DLLs built with -bt find it in the
// main program by name (see bt-dll.c).
#ifdef _WIN32
__attribute__((dllexport))
#endif
int tcc_backtrace(const char *fmt, ...)
{
    va_list ap;
    int result;

    va_start(ap, fmt);
    if (_tcc_backtrace) {
        struct mc_rt_frame frame;
        // Start the walk at our caller: its code address and its frame.
        frame.ip = __builtin_return_address(0);
        frame.fp = __builtin_frame_address(1);
        frame.sp = 0;
        result = _tcc_backtrace(&frame, fmt, ap);
    } else {
        int newline = 1;
        // "^file^" prefixes tell the engine which frames to skip; "\001"
        // asks for no trailing newline.
        if (fmt[0] == '^') {
            const char *end = strchr(fmt + 1, '^');
            if (end)
                fmt = end + 1;
        }
        if (fmt[0] == '\001') {
            ++fmt;
            newline = 0;
        }
        result = vfprintf(stderr, fmt, ap);
        if (newline)
            fputc('\n', stderr);
        fflush(stderr);
    }
    va_end(ap);
    return result;
}
