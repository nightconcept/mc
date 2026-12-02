// SPDX-License-Identifier: MIT OR Apache-2.0
// Private declarations shared by mc's Windows startup objects (not installed).
//
// The startup objects declare the few msvcrt.dll and kernel32.dll entry
// points they need themselves, from Microsoft's documentation, instead of
// including the CRT headers: <stdlib.h> turns __argc and friends into macros
// and the startup code wants the plain data imports. Handles and Win32
// structures are reduced to what the code touches.

#ifndef MC_RT_WIN32_CRT_H
#define MC_RT_WIN32_CRT_H

#define MC_NULL ((void *)0)

// msvcrt data exports, written by __getmainargs/__wgetmainargs. dllimport
// makes tcc access them through the import table, so stores go to msvcrt's
// own copies (what the C runtime and the program read).
extern __attribute__((dllimport)) int __argc;
extern __attribute__((dllimport)) char **__argv;
extern __attribute__((dllimport)) unsigned short **__wargv;
extern __attribute__((dllimport)) char **_environ;
extern __attribute__((dllimport)) unsigned short **_wenviron;

// "new mode" handed to __getmainargs (_set_new_mode); always zero here.
struct mc_startupinfo {
    int new_mode;
};

int __getmainargs(int *argc, char ***argv, char ***envp, int expand_wildcards,
                  struct mc_startupinfo *si);
int __wgetmainargs(int *argc, unsigned short ***argv, unsigned short ***envp,
                   int expand_wildcards, struct mc_startupinfo *si);
void __set_app_type(int type);
unsigned int _controlfp(unsigned int value, unsigned int mask);
void exit(int status);

#define MC_APP_CONSOLE 1
#define MC_APP_GUI 2

// _controlfp(_PC_53, _MCW_PC): 53-bit x87 precision, msvcrt's documented
// default. Kept for parity with earlier startup code.
#define MC_PC_53 0x00010000u
#define MC_MCW_PC 0x00030000u

// Only the leading members of EXCEPTION_RECORD / EXCEPTION_POINTERS are used.
struct mc_exception_record {
    unsigned long code;
    unsigned long flags;
};
struct mc_exception_pointers {
    struct mc_exception_record *record;
    void *context;
};

int _XcptFilter(unsigned long code, struct mc_exception_pointers *info);
typedef long (*mc_top_filter)(struct mc_exception_pointers *info);
mc_top_filter SetUnhandledExceptionFilter(mc_top_filter filter);

#ifdef MC_CRT_EXE_ENTRY
// Route unhandled SEH exceptions through msvcrt so signal() handlers for
// SIGSEGV/SIGFPE/SIGILL run. Only the EXE entry points install it; under
// -run the host process (mc) owns exception handling.
static long mc_unhandled_filter(struct mc_exception_pointers *info)
{
    return _XcptFilter(info->record->code, info);
}

static void mc_install_exception_filter(void)
{
    SetUnhandledExceptionFilter(mc_unhandled_filter);
}
#endif

// The -run exit hook collected by runmain.o (only linked for -run).
void __run_on_exit(int status);

#endif
