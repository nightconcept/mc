// SPDX-License-Identifier: MIT OR Apache-2.0
// Windows GUI EXE entry point _wwinstart for programs that define wWinMain.

#define MC_CRT_EXE_ENTRY
#define MC_GUI_WIDE 1
#include "gui.h"

int _wwinstart(void)
{
    struct mc_startupinfo si = { 0 };

    mc_install_exception_filter();
    __set_app_type(MC_APP_GUI);
    __wgetmainargs(&__argc, &__wargv, &_wenviron, 0, &si);
    exit(mc_gui_call(__argc > 1 ? __wargv[1] : MC_NULL));
    return 0;
}
