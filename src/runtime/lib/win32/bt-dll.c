// SPDX-License-Identifier: MIT OR Apache-2.0
// bt-dll.o (Windows): forwards a -bt/-b DLL's backtrace and bounds-checking calls to the main executable.
//
// A DLL cannot carry its own backtrace engine or bounds checker; it uses the
// executable's (which must be built with -bt or -b and exports them). Each
// forwarded name is defined here as a stub that jumps through a pointer
// slot, leaving registers, stack arguments and the return address untouched,
// so any signature works (variadic, setjmp/longjmp). __bt_init_dll fills the
// slots with GetProcAddress on the executable's module at DLL load.

#include <stdio.h>

#define MC_NULL ((void *)0)

void *GetModuleHandleA(const char *name);
void *GetProcAddress(void *module, const char *name);
void *GetStdHandle(unsigned long which);
void ExitProcess(unsigned int code);
int MessageBoxA(void *owner, const char *text, const char *caption, unsigned int type);

#define MC_STD_ERROR_HANDLE ((unsigned long)-12)
#define MC_INVALID_HANDLE ((void *)(long long)-1)
#define MC_MB_ICONERROR 0x00000010u

// X(name): always bound. B(name): bound only for bounds-checked code (-b).
#define MC_BT_FORWARDS(X, B)                                                  \
    X(__bt_init) X(__bt_exit) X(tcc_backtrace)                                \
    B(__bound_ptr_add) B(__bound_ptr_indir1) B(__bound_ptr_indir2)            \
    B(__bound_ptr_indir4) B(__bound_ptr_indir8) B(__bound_ptr_indir12)        \
    B(__bound_ptr_indir16) B(__bound_local_new) B(__bound_local_delete)       \
    B(__bound_new_region) B(__bound_free) B(__bound_malloc)                   \
    B(__bound_realloc) B(__bound_calloc) B(__bound_memalign)                  \
    B(__bound_memcpy) B(__bound_memcmp)                                       \
    B(__bound_memmove) B(__bound_memset) B(__bound_strlen)                    \
    B(__bound_strcpy) B(__bound_strncpy) B(__bound_strcmp)                    \
    B(__bound_strncmp) B(__bound_strcat) B(__bound_strchr)                    \
    B(__bound_strdup) B(__bound_strncat) B(__bound_strrchr)                   \
    B(__bound_setjmp) B(__bound_longjmp)

// One pointer slot per forwarded name, plus tables of names and slot
// addresses in the same order.
#define MC_SLOT(name) void *mc_bt_slot_##name;
MC_BT_FORWARDS(MC_SLOT, MC_SLOT)

#define MC_NAME(name) #name,
static const char *const mc_names[] = { MC_BT_FORWARDS(MC_NAME, MC_NAME) };
#define MC_SLOT_ADDR(name) &mc_bt_slot_##name,
static void **const mc_slots[] = { MC_BT_FORWARDS(MC_SLOT_ADDR, MC_SLOT_ADDR) };

#define MC_ONE(name) +1
#define MC_NONE(name)
#define MC_ALWAYS_COUNT (0 MC_BT_FORWARDS(MC_ONE, MC_NONE))
#define MC_SLOT_COUNT (sizeof mc_names / sizeof mc_names[0])

// The stubs: "name: jmp *mc_bt_slot_name(%rip)".
#define MC_STUB(name) ".globl " #name "\n" #name ":\n    jmp *mc_bt_slot_" #name "(%rip)\n"
__asm__(".text\n" MC_BT_FORWARDS(MC_STUB, MC_STUB));

static void mc_bt_fail(const char *missing)
{
    static const char head[] = "mc: bt-dll: function '";
    static const char tail[] = "' not found in the executable; build the executable with -bt or -b\n";
    char msg[256];
    unsigned int n = 0, i;
    void *err;

    for (i = 0; head[i] && n < sizeof msg - 1; ++i)
        msg[n++] = head[i];
    for (i = 0; missing[i] && n < sizeof msg - 1; ++i)
        msg[n++] = missing[i];
    for (i = 0; tail[i] && n < sizeof msg - 1; ++i)
        msg[n++] = tail[i];
    msg[n] = 0;

    err = GetStdHandle(MC_STD_ERROR_HANDLE);
    if (err && err != MC_INVALID_HANDLE) {
        fputs(msg, stderr);
        fflush(stderr);
    } else {
        MessageBoxA(MC_NULL, msg, "mc: bt-dll", MC_MB_ICONERROR);
    }
    ExitProcess(1);
}

void __bt_init_dll(int bcheck)
{
    void *exe = GetModuleHandleA(MC_NULL);
    unsigned int i, count = bcheck ? MC_SLOT_COUNT : MC_ALWAYS_COUNT;

    for (i = 0; i < count; ++i) {
        void *target = GetProcAddress(exe, mc_names[i]);
        if (!target)
            mc_bt_fail(mc_names[i]);
        *mc_slots[i] = target;
    }
}
