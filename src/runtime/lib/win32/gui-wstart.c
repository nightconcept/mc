// SPDX-License-Identifier: MIT OR Apache-2.0
// Windows GUI EXE entry point _wwinstart for programs that define wWinMain.

#define MC_CRT_EXE_ENTRY
#define MC_GUI_WIDE 1
#include "gui.h"

int _wwinstart(void)
{
    struct mc_startupinfo si = { 0 };
    const mc_gchar *first_arg = MC_NULL;
    int status;

    mc_install_exception_filter();
    __set_app_type(MC_APP_GUI);
    __wgetmainargs(&__argc, &__wargv, &_wenviron, 0, &si);
    if (__argc > 1)
        first_arg = __wargv[1];
    status = mc_gui_call(first_arg);
    exit(status);
    return 0;
}
