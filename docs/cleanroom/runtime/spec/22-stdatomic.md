# Atomic read-modify-write helpers (replaces `lib/stdatomic.c`)

Targets: all (COMMON_ARCHIVE).

## 1. Purpose and when it is linked

TinyCC parses the GCC `__atomic_*` builtins (tccgen.c, the atomic builtin
parser `parse_atomic`) and, for each use, emits a call to a library function
named `<builtin>_<N>`, where `N` is the size in bytes (1, 2, 4 or 8) of the
pointed-to atomic object. The `<stdatomic.h>` that mc ships (kept, from clang)
maps C11 `atomic_*` operations onto these builtins. Sizes other than 1, 2, 4,
8 are rejected at compile time.

The functions are split between two files:

- `atomic.S` (kept, GCC exception): `__atomic_load_N`, `__atomic_store_N`,
  `__atomic_compare_exchange_N`, `__atomic_test_and_set_N`,
  `atomic_thread_fence`, `atomic_signal_fence`, `atomic_flag_*`.
- **This file:** `__atomic_exchange_N` and the twelve fetch-and-op /
  op-and-fetch families, plus `__atomic_is_lock_free`.

All names follow the GCC libatomic ABI (GCC manual, "Built-in Functions for
Memory Model Aware Atomic Operations"; the size-suffixed names are the
libatomic entry points). The compiler hard-codes the naming scheme.

## 2. Interface

For each `N` in {1, 2, 4, 8}, with `T_N` = unsigned 8/16/32/64-bit integer:

```
T_N __atomic_exchange_N  (volatile void *ptr, T_N val, int memorder);
T_N __atomic_fetch_add_N (volatile void *ptr, T_N val, int memorder);
T_N __atomic_fetch_sub_N (...same...);
T_N __atomic_fetch_and_N (...);
T_N __atomic_fetch_or_N  (...);
T_N __atomic_fetch_xor_N (...);
T_N __atomic_fetch_nand_N(...);
T_N __atomic_add_fetch_N (...);
T_N __atomic_sub_fetch_N (...);
T_N __atomic_and_fetch_N (...);
T_N __atomic_or_fetch_N  (...);
T_N __atomic_xor_fetch_N (...);
T_N __atomic_nand_fetch_N(...);
```

That is 13 operations x 4 sizes = 52 functions.

```
_Bool __atomic_is_lock_free(size_t size, const volatile void *ptr);
```

(`<stdatomic.h>` declares it with a non-const `void *`; the ABI is the same.)

Calling convention: the target's normal C convention. The compiler converts
the value argument to the atomic object's type and passes `memorder` as
`int` (values 0 relaxed, 1 consume, 2 acquire, 3 release, 4 acq_rel,
5 seq_cst, as in GCC's `__ATOMIC_*`). Return values of 1- and 2-byte types
should be zero-extended into the full return register (the caller converts
the result back to the object type, signed or unsigned, by truncation).

Imports: may use `__atomic_load_N` and `__atomic_compare_exchange_N` (from
`atomic.S`, via the compiler builtins `__atomic_load` /
`__atomic_compare_exchange`, which tcc compiles into calls to them), or use
inline assembly (`lock xadd`/`lock cmpxchg`/`xchg` on x86_64; `LDAXR`/`STLXR`
loops or LSE `LDADDAL`/`SWPAL` etc. on AArch64, but LSE is not guaranteed on
all Linux arm64 CPUs, so use exclusive-pair loops there unless feature-tested;
all Apple arm64 CPUs have LSE).

## 3. Required behavior

1. Each function performs its read-modify-write atomically on the `N`-byte
   object at `ptr` (naturally aligned; behavior for misaligned objects is
   undefined).
2. Operation `op(old, val)`: add, sub (wrapping, modulo 2^(8N)), and, or, xor,
   nand = bitwise NOT of (old AND val). Exchange stores `val`.
3. `fetch_<op>` and `exchange` return the value the object held immediately
   before the update; `<op>_fetch` returns the newly stored value.
4. Memory ordering: it is acceptable to ignore `memorder` and always provide
   sequentially consistent ordering (the strongest); weaker orders may be
   honored if done correctly.
5. A compare-and-swap retry loop is acceptable: read the current value (a
   plain atomic load), compute the new value, compare-exchange; on failure
   retry with the value observed by the failed compare-exchange. Spurious
   failure (weak CAS) is fine inside such a loop.
6. `__atomic_is_lock_free(size, ptr)`: true for `size` 1, 2, 4 and 8 on all
   mc targets (all are 64-bit), false for any other size. `ptr` is ignored
   (objects are assumed naturally aligned).

## 4. Test ideas

- Single-thread semantics for each op, size and signedness: e.g. 8-bit
  `fetch_add` of 1 on 255 returns 255 and stores 0; `sub_fetch` of 1 on 0
  returns the maximum value; `nand_fetch(0xF0, 0x3C)` on an 8-bit object
  stores and returns `0xCF`.
- Via `<stdatomic.h>`: `atomic_int c; atomic_fetch_add(&c, 1)` from 8 threads
  x 1,000,000 iterations gives exactly 8,000,000. Same for `_Atomic long long`,
  `_Atomic short`, `_Atomic char` with `atomic_fetch_sub`, `atomic_fetch_or`
  building bitmasks from per-thread bits, `atomic_exchange` used as a spinlock.
- Signed types: `_Atomic signed char x = -1; atomic_fetch_add(&x, 1)` returns
  -1 and leaves 0 (truncation/sign handled by the caller).
- `atomic_is_lock_free(&x)` is 1 for 1/2/4/8-byte atomics;
  `__atomic_is_lock_free(16, 0)` is 0.
- Pointer-typed atomics: `_Atomic(int *) p; atomic_exchange(&p, q)` returns
  the old pointer (8-byte exchange).
