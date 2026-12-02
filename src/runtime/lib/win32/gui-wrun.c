// SPDX-License-Identifier: MIT OR Apache-2.0
// Windows in-memory (-run) entry _runwwinmain for wWinMain programs.

#define MC_GUI_WIDE 1
#include "gui.h"

int _runwwinmain(int argc, char **argv, char **envp)
{
    struct mc_startupinfo si = { 0 };

    (void)argv;
    (void)envp;
    // Wide arguments come from the host's command line; keep its last argc
    // entries, which are the program's (see console-wrun.c).
    __wgetmainargs(&__argc, &__wargv, &_wenviron, 0, &si);
    if (argc < __argc) {
        __wargv += __argc - argc;
        __argc = argc;
    }
    return mc_gui_call(__argc > 1 ? __wargv[1] : MC_NULL);
}
