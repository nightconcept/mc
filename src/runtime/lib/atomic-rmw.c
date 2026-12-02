// SPDX-License-Identifier: MIT OR Apache-2.0
// Atomic read-modify-write helpers __atomic_{exchange,fetch_OP,OP_fetch}_N and __atomic_is_lock_free.
//
// tcc lowers each GCC __atomic_* builtin to a call to "<builtin>_<size>"
// (the libatomic naming). Loads, stores and compare-exchange come from the
// separately licensed atomic.S; this file builds everything else on top of
// them with a compare-and-swap loop, always sequentially consistent (the
// memorder argument may be ignored: seq_cst is the strongest order). Only
// the generic __atomic_load/__atomic_compare_exchange builtins are used
// here, which tcc turns into calls to atomic.S, never into this file.

#define MC_SEQ_CST 5

typedef unsigned char mc_u8;
typedef unsigned short mc_u16;
typedef unsigned int mc_u32;
typedef unsigned long long mc_u64;

// New value for each operation, given the old value o and the operand v.
#define MC_OP_add(o, v) ((o) + (v))
#define MC_OP_sub(o, v) ((o) - (v))
#define MC_OP_and(o, v) ((o) & (v))
#define MC_OP_or(o, v) ((o) | (v))
#define MC_OP_xor(o, v) ((o) ^ (v))
#define MC_OP_nand(o, v) (~((o) & (v)))
#define MC_OP_xchg(o, v) (v)

// Atomically replace *p by op(*p, v); returns the old value (want_new == 0)
// or the stored value (want_new == 1). R is the return type: unsigned int
// for the 1- and 2-byte forms, so the result is zero-extended in the
// return register.
#define MC_RMW_BODY(T, op, want_new)                                          \
    {                                                                         \
        volatile T *obj = (volatile T *)p;                                    \
        T old, next;                                                          \
        (void)memorder;                                                       \
        __atomic_load(obj, &old, MC_SEQ_CST);                                 \
        do {                                                                  \
            next = (T)MC_OP_##op(old, v);                                     \
        } while (!__atomic_compare_exchange(obj, &old, &next, 0, MC_SEQ_CST,  \
                                            MC_SEQ_CST));                     \
        return want_new ? next : old;                                         \
    }

#define MC_RMW_SIZE(N, T, R)                                                  \
    R __atomic_exchange_##N(volatile void *p, T v, int memorder)              \
        MC_RMW_BODY(T, xchg, 0)                                               \
    R __atomic_fetch_add_##N(volatile void *p, T v, int memorder)             \
        MC_RMW_BODY(T, add, 0)                                                \
    R __atomic_fetch_sub_##N(volatile void *p, T v, int memorder)             \
        MC_RMW_BODY(T, sub, 0)                                                \
    R __atomic_fetch_and_##N(volatile void *p, T v, int memorder)             \
        MC_RMW_BODY(T, and, 0)                                                \
    R __atomic_fetch_or_##N(volatile void *p, T v, int memorder)              \
        MC_RMW_BODY(T, or, 0)                                                 \
    R __atomic_fetch_xor_##N(volatile void *p, T v, int memorder)             \
        MC_RMW_BODY(T, xor, 0)                                                \
    R __atomic_fetch_nand_##N(volatile void *p, T v, int memorder)            \
        MC_RMW_BODY(T, nand, 0)                                               \
    R __atomic_add_fetch_##N(volatile void *p, T v, int memorder)             \
        MC_RMW_BODY(T, add, 1)                                                \
    R __atomic_sub_fetch_##N(volatile void *p, T v, int memorder)             \
        MC_RMW_BODY(T, sub, 1)                                                \
    R __atomic_and_fetch_##N(volatile void *p, T v, int memorder)             \
        MC_RMW_BODY(T, and, 1)                                                \
    R __atomic_or_fetch_##N(volatile void *p, T v, int memorder)              \
        MC_RMW_BODY(T, or, 1)                                                 \
    R __atomic_xor_fetch_##N(volatile void *p, T v, int memorder)             \
        MC_RMW_BODY(T, xor, 1)                                                \
    R __atomic_nand_fetch_##N(volatile void *p, T v, int memorder)            \
        MC_RMW_BODY(T, nand, 1)

MC_RMW_SIZE(1, mc_u8, mc_u32)
MC_RMW_SIZE(2, mc_u16, mc_u32)
MC_RMW_SIZE(4, mc_u32, mc_u32)
MC_RMW_SIZE(8, mc_u64, mc_u64)

// Every mc target is 64-bit with native 1/2/4/8-byte atomics; naturally
// aligned objects are assumed, so ptr is not inspected.
_Bool __atomic_is_lock_free(__SIZE_TYPE__ size, const volatile void *ptr)
{
    (void)ptr;
    return size == 1 || size == 2 || size == 4 || size == 8;
}
