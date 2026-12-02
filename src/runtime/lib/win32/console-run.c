// SPDX-License-Identifier: MIT OR Apache-2.0
// Windows in-memory (-run) entry _runmain for console programs; returns to tcc instead of exiting.

#include <stdio.h>

#define MC_CTOR_CHAR char
#include "crt.h"
#include "ctors.h"

int main(int argc, char **argv, char **envp);

// The program may use another C runtime instance than mc itself, so its
// buffered output is flushed before control goes back to the host.
static void mc_flush_std_streams(void)
{
    fflush(stdout);
    fflush(stderr);
}

int _runmain(int argc, char **argv, char **envp)
{
    int status;

    (void)envp;
    __argc = argc;
    __argv = argv;
    _controlfp(MC_PC_53, MC_MCW_PC);

    mc_run_ctors(__argc, __argv, _environ);
    status = main(__argc, __argv, _environ);
    mc_flush_std_streams();
    mc_run_dtors();
    __run_on_exit(status);
    return status;
}
