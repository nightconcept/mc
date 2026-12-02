// SPDX-License-Identifier: MIT OR Apache-2.0
// Default DllMain (own archive member): used only when the DLL does not define one; accepts every notification.

int DllMain(void *instance, unsigned long reason, void *reserved)
{
    (void)instance;
    (void)reason;
    (void)reserved;
    return 1;
}
