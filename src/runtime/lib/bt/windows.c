// SPDX-License-Identifier: MIT OR Apache-2.0
// Windows x64 part of the bt-exe.o engine: lock, base fix-up, vectored exception handler (included by bt-exe.c only).
//
// References (Microsoft Learn): AddVectoredExceptionHandler and
// EXCEPTION_POINTERS / EXCEPTION_RECORD / CONTEXT (x64 layout), exception
// codes and the severity field of NTSTATUS values, VirtualQuery and
// MEMORY_BASIC_INFORMATION, SetThreadStackGuarantee, slim reader/writer
// locks, GetCurrentThreadId, the CRT's _vsnprintf and _exit.
//
// The Win32 declarations are written out here (only what is used) instead
// of including <windows.h>.

struct mcbt_exception_record {
    unsigned int code;
    unsigned int flags;
    struct mcbt_exception_record *chained;
    void *address;
    unsigned int parameter_count;
    uintptr_t parameters[15];
};

// CONTEXT for x64, up to Rip (offsets as documented: Rsp 0x98, Rbp 0xa0,
// Rip 0xf8).
struct mcbt_cpu_context {
    uint64_t home[6];
    unsigned int context_flags;
    unsigned int mx_csr;
    unsigned short seg_cs, seg_ds, seg_es, seg_fs, seg_gs, seg_ss;
    unsigned int eflags;
    uint64_t dr0, dr1, dr2, dr3, dr6, dr7;
    uint64_t rax, rcx, rdx, rbx, rsp, rbp, rsi, rdi;
    uint64_t r8, r9, r10, r11, r12, r13, r14, r15;
    uint64_t rip;
};

struct mcbt_exception_pointers {
    struct mcbt_exception_record *record;
    struct mcbt_cpu_context *context;
};

struct mcbt_region_info {
    void *base;
    void *allocation_base;
    unsigned int allocation_protect;
    unsigned short partition_id;
    size_t region_size;
    unsigned int state;
    unsigned int protect;
    unsigned int type;
};

typedef long (*mcbt_exception_handler)(struct mcbt_exception_pointers *info);

void *AddVectoredExceptionHandler(unsigned int first, mcbt_exception_handler handler);
size_t VirtualQuery(const void *address, struct mcbt_region_info *info, size_t size);
int SetThreadStackGuarantee(unsigned int *size);
void AcquireSRWLockExclusive(void **lock);
void ReleaseSRWLockExclusive(void **lock);
unsigned int GetCurrentThreadId(void);
int _vsnprintf(char *buf, size_t size, const char *fmt, va_list ap);
void _exit(int status);

#define MCBT_CONTINUE_SEARCH 0
#define MCBT_ACCESS_VIOLATION 0xc0000005u
#define MCBT_INT_DIVIDE_BY_ZERO 0xc0000094u
#define MCBT_STACK_OVERFLOW 0xc00000fdu
#define MCBT_BREAKPOINT 0x80000003u
#define MCBT_SINGLE_STEP 0x80000004u
#define MCBT_MEM_COMMIT 0x1000u
#define MCBT_PAGE_NOACCESS 0x01u
#define MCBT_PAGE_GUARD 0x100u
// Stack kept in reserve for the handler after a stack overflow.
#define MCBT_STACK_RESERVE (64 * 1024)

// Slim reader/writer lock: statically initialised to zero. The holder's
// thread id lets a fault inside the engine end the process instead of
// deadlocking on the lock it already holds.
static void *mcbt_srw;
static volatile unsigned int mcbt_holder;

static void mcbt_lock(void)
{
    AcquireSRWLockExclusive(&mcbt_srw);
    mcbt_holder = GetCurrentThreadId();
}

static void mcbt_unlock(void)
{
    mcbt_holder = 0;
    ReleaseSRWLockExclusive(&mcbt_srw);
}

static int mcbt_lock_is_mine(void)
{
    return mcbt_holder != 0 && mcbt_holder == GetCurrentThreadId();
}

// msvcrt's _vsnprintf does not terminate a truncated result.
static int mcbt_vformat(char *buf, size_t size, const char *fmt, va_list ap)
{
    int n = _vsnprintf(buf, size - 1, fmt, ap);
    buf[size - 1] = 0;
    return n;
}

// The stabs values hold the low 32 bits of link-time addresses; the base
// field holds the loader-adjusted base. Under ASLR the image can load above
// 4 GiB, so keep the high half of the real allocation base and the low half
// implied by the link.
static void mcbt_adjust_base(struct mcbt_module *mod)
{
    struct mcbt_region_info info;
    uintptr_t load;

    if (mod->base == 0 || VirtualQuery(mod, &info, sizeof info) == 0)
        return;
    load = (uintptr_t)info.allocation_base;
    mod->base = load - ((load - mod->base) & 0xffffffffu);
}

// Whether the frame record at `fp` (two pointers) can be read. Chains
// through system code without frame pointers can hold any value.
static int mcbt_readable_at(uintptr_t addr)
{
    struct mcbt_region_info info;

    if (VirtualQuery((const void *)addr, &info, sizeof info) == 0)
        return 0;
    return info.state == MCBT_MEM_COMMIT && !(info.protect & (MCBT_PAGE_NOACCESS | MCBT_PAGE_GUARD));
}

static int mcbt_frame_readable(uintptr_t fp)
{
    return mcbt_readable_at(fp) && mcbt_readable_at(fp + 2 * sizeof(void *) - 1);
}

// Windows entry points other than main that also end a walk.
static int mcbt_is_entry_name(const char *name, size_t len)
{
    static const char *const entries[] = { "wmain", "WinMain", "wWinMain" };
    unsigned i;

    for (i = 0; i < sizeof entries / sizeof entries[0]; ++i) {
        if (strlen(entries[i]) == len && memcmp(entries[i], name, len) == 0)
            return 1;
    }
    return 0;
}

static long mcbt_on_exception(struct mcbt_exception_pointers *info)
{
    unsigned int code = info->record->code;
    struct mcbt_cpu_context *cpu = info->context;
    char reason[40];

    if (code == MCBT_BREAKPOINT || code == MCBT_SINGLE_STEP) {
        // Reported, then left to the debugger or the default handling. The
        // trap is inside a system routine without a frame: its caller's
        // return address is on top of the stack.
        if (!mcbt_lock_is_mine())
            mcbt_report_fatal(*(const uintptr_t *)(uintptr_t)cpu->rsp, cpu->rbp, 1,
                              "breakpoint/single-step exception:");
        return MCBT_CONTINUE_SEARCH;
    }
    // Only error-severity system codes (0xC...) are fatal. Everything else
    // (debug output, C++ and other software exceptions) is raised and handled
    // routinely by system and third-party code; leave it alone.
    if ((code & 0xf0000000u) != 0xc0000000u)
        return MCBT_CONTINUE_SEARCH;
    if (mcbt_lock_is_mine())
        _exit(255);

    switch (code) {
    case MCBT_ACCESS_VIOLATION:
        mcbt_copy(reason, sizeof reason, "invalid memory access");
        break;
    case MCBT_STACK_OVERFLOW:
        mcbt_copy(reason, sizeof reason, "stack overflow");
        break;
    case MCBT_INT_DIVIDE_BY_ZERO:
        mcbt_copy(reason, sizeof reason, "division by zero");
        break;
    default: {
        struct mcbt_text t = { reason, sizeof reason, 0 };
        mcbt_put(&t, "caught exception ", 64);
        mcbt_put_hex(&t, code, 8);
        break;
    }
    }
    mcbt_report_fatal(cpu->rip, cpu->rbp, 0, reason);
    exit(255);
    return MCBT_CONTINUE_SEARCH;
}

static void mcbt_install_handlers(void)
{
    unsigned int reserve = MCBT_STACK_RESERVE;

    // Without a reserve the handler would run on the last page of an
    // overflowed stack and die silently. Main thread only.
    SetThreadStackGuarantee(&reserve);
    AddVectoredExceptionHandler(1, mcbt_on_exception);
}
