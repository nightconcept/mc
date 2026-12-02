// SPDX-License-Identifier: MIT OR Apache-2.0
// Windows in-memory (-run) entry _runwmain for wmain programs; returns to tcc instead of exiting.

#include <stdio.h>

#define MC_CTOR_CHAR unsigned short
#include "crt.h"
#include "ctors.h"

int wmain(int argc, unsigned short **argv, unsigned short **envp);

int _runwmain(int argc, char **argv, char **envp)
{
    struct mc_startupinfo si = { 0 };
    int status;

    (void)argv;
    (void)envp;
    // tcc hands over narrow arguments; take the wide ones from the process
    // command line instead. That line belongs to the host (for example
    // "mc run prog.c a b"), and the program's arguments are its last argc
    // entries.
    __wgetmainargs(&__argc, &__wargv, &_wenviron, 0, &si);
    if (argc < __argc) {
        __wargv += __argc - argc;
        __argc = argc;
    }
    _controlfp(MC_PC_53, MC_MCW_PC);

    mc_run_ctors(__argc, __wargv, _wenviron);
    status = wmain(__argc, __wargv, _wenviron);
    fflush(stdout);
    fflush(stderr);
    mc_run_dtors();
    __run_on_exit(status);
    return status;
}
