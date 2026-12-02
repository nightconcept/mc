// SPDX-License-Identifier: MIT OR Apache-2.0
// Shared "call WinMain/wWinMain" step of mc's Windows GUI startup objects.
//
// Include after defining MC_GUI_WIDE to 0 (WinMain, ANSI) or 1 (wWinMain,
// UTF-16). Provides mc_gui_call(first_arg), which computes nCmdShow and
// lpCmdLine, runs constructors, calls the user's entry and runs destructors.

#ifndef MC_RT_WIN32_GUI_H
#define MC_RT_WIN32_GUI_H

#if MC_GUI_WIDE
#define MC_CTOR_CHAR unsigned short
#else
#define MC_CTOR_CHAR char
#endif

#include "crt.h"
#include "ctors.h"

typedef MC_CTOR_CHAR mc_gchar;

// STARTUPINFOA/W (identical layout; only the string pointer types differ).
struct mc_startup_info {
    unsigned long cb;
    mc_gchar *reserved;
    mc_gchar *desktop;
    mc_gchar *title;
    unsigned long x, y, x_size, y_size, x_chars, y_chars, fill_attribute;
    unsigned long flags;
    unsigned short show_window;
    unsigned short reserved2_size;
    unsigned char *reserved2;
    void *std_input, *std_output, *std_error;
};

#define MC_STARTF_USESHOWWINDOW 0x00000001ul
#define MC_SW_SHOWDEFAULT 10

#if MC_GUI_WIDE
void GetStartupInfoW(struct mc_startup_info *info);
unsigned short *GetCommandLineW(void);
void *GetModuleHandleW(const unsigned short *name);
unsigned short *wcsstr(const unsigned short *haystack, const unsigned short *needle);
unsigned short *_wcsdup(const unsigned short *s);
int wWinMain(void *instance, void *prev, unsigned short *cmdline, int show);
#define mc_get_startup_info GetStartupInfoW
#define mc_get_command_line GetCommandLineW
#define mc_get_module_handle GetModuleHandleW
#define mc_strstr wcsstr
#define mc_strdup _wcsdup
#define mc_user_entry wWinMain
#define mc_gui_argv __wargv
#define mc_gui_envp _wenviron
#else
void GetStartupInfoA(struct mc_startup_info *info);
char *GetCommandLineA(void);
void *GetModuleHandleA(const char *name);
char *strstr(const char *haystack, const char *needle);
char *_strdup(const char *s);
int WinMain(void *instance, void *prev, char *cmdline, int show);
#define mc_get_startup_info GetStartupInfoA
#define mc_get_command_line GetCommandLineA
#define mc_get_module_handle GetModuleHandleA
#define mc_strstr strstr
#define mc_strdup _strdup
#define mc_user_entry WinMain
#define mc_gui_argv __argv
#define mc_gui_envp _environ
#endif

// nCmdShow: the show mode from STARTUPINFO when the launcher set one,
// SW_SHOWDEFAULT otherwise.
static int mc_gui_show_mode(void)
{
    struct mc_startup_info info;

    info.cb = sizeof info;
    mc_get_startup_info(&info);
    return (info.flags & MC_STARTF_USESHOWWINDOW) ? info.show_window : MC_SW_SHOWDEFAULT;
}

// lpCmdLine is the command line minus the program name. Find where the
// first argument starts in the raw line (keeping an opening quote), so the
// remaining arguments keep their original quoting. Without arguments it is
// a freshly allocated empty string.
static mc_gchar *mc_gui_command_line(const mc_gchar *first_arg)
{
    static const mc_gchar empty[1] = { 0 };
    mc_gchar *full = mc_get_command_line();
    mc_gchar *cmdline = MC_NULL;

    if (first_arg && full) {
        cmdline = mc_strstr(full, first_arg);
        if (cmdline && cmdline > full && cmdline[-1] == '"')
            --cmdline;
    }
    if (!cmdline)
        cmdline = mc_strdup(empty);
    return cmdline;
}

static int mc_gui_call(const mc_gchar *first_arg)
{
    int show = mc_gui_show_mode();
    mc_gchar *cmdline = mc_gui_command_line(first_arg);
    int status;

    _controlfp(MC_PC_53, MC_MCW_PC);
    mc_run_ctors(__argc, mc_gui_argv, mc_gui_envp);
    status = mc_user_entry(mc_get_module_handle(MC_NULL), MC_NULL, cmdline, show);
    mc_run_dtors();
    return status;
}

#endif
