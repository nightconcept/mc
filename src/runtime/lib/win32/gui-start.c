// SPDX-License-Identifier: MIT OR Apache-2.0
// Windows GUI EXE entry point _winstart for programs that define WinMain.

#define MC_CRT_EXE_ENTRY
#define MC_GUI_WIDE 0
#include "gui.h"

int _winstart(void)
{
    struct mc_startupinfo si = { 0 };

    mc_install_exception_filter();
    __set_app_type(MC_APP_GUI);
    __getmainargs(&__argc, &__argv, &_environ, 0, &si);
    exit(mc_gui_call(__argc > 1 ? __argv[1] : MC_NULL));
    return 0;
}
