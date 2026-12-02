// SPDX-License-Identifier: MIT OR Apache-2.0
// Windows in-memory (-run) entry _runwinmain for WinMain programs.

#define MC_GUI_WIDE 0
#include "gui.h"

int _runwinmain(int argc, char **argv, char **envp)
{
    (void)envp;
    __argc = argc;
    __argv = argv;
    // GetCommandLineA is mc's command line here; the search for argv[1] in
    // mc_gui_call finds where the program's own arguments begin.
    return mc_gui_call(argc > 1 ? argv[1] : MC_NULL);
}
