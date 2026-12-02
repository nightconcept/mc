// SPDX-License-Identifier: MIT OR Apache-2.0
// Windows DLL entry point _dllstart: constructors on attach, DllMain, destructors on detach.

#define MC_CTOR_CHAR char
#include "crt.h"
#include "ctors.h"

#define MC_DLL_PROCESS_DETACH 0
#define MC_DLL_PROCESS_ATTACH 1

int DllMain(void *instance, unsigned long reason, void *reserved);

int _dllstart(void *instance, unsigned long reason, void *reserved)
{
    int result;

    if (reason == MC_DLL_PROCESS_ATTACH)
        mc_run_ctors(0, MC_NULL, MC_NULL);
    result = DllMain(instance, reason, reserved);
    if (reason == MC_DLL_PROCESS_DETACH)
        mc_run_dtors();
    return result;
}
