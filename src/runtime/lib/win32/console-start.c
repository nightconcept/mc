// SPDX-License-Identifier: MIT OR Apache-2.0
// Windows console EXE entry point _start: msvcrt setup, constructors, main, destructors, exit.

#define MC_CRT_EXE_ENTRY
#define MC_CTOR_CHAR char
#include "crt.h"
#include "ctors.h"

int main(int argc, char **argv, char **envp);

// mingw-compatible knob: a program that defines "int _dowildcard = 1;" gets
// wildcard expansion of its command line. Weak, so that definition wins.
__attribute__((weak)) int _dowildcard = 0;

void _start(void)
{
    struct mc_startupinfo si = { 0 };
    int status;

    mc_install_exception_filter();
    __set_app_type(MC_APP_CONSOLE);
    _controlfp(MC_PC_53, MC_MCW_PC);
    __getmainargs(&__argc, &__argv, &_environ, _dowildcard, &si);

    mc_run_ctors(__argc, __argv, _environ);
    status = main(__argc, __argv, _environ);
    mc_run_dtors();
    // msvcrt's exit runs atexit handlers, flushes streams and ends the process.
    exit(status);
}
