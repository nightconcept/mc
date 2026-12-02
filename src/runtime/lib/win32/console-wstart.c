// SPDX-License-Identifier: MIT OR Apache-2.0
// Windows console EXE entry point _wstart for programs that define wmain (UTF-16 arguments).

#define MC_CRT_EXE_ENTRY
#define MC_CTOR_CHAR unsigned short
#include "crt.h"
#include "ctors.h"

int wmain(int argc, unsigned short **argv, unsigned short **envp);

// See console-start.c; only one of the two entry members is ever linked.
__attribute__((weak)) int _dowildcard = 0;

void _wstart(void)
{
    struct mc_startupinfo si = { 0 };
    int status;

    mc_install_exception_filter();
    __set_app_type(MC_APP_CONSOLE);
    _controlfp(MC_PC_53, MC_MCW_PC);
    __wgetmainargs(&__argc, &__wargv, &_wenviron, _dowildcard, &si);

    mc_run_ctors(__argc, __wargv, _wenviron);
    status = wmain(__argc, __wargv, _wenviron);
    mc_run_dtors();
    exit(status);
}
