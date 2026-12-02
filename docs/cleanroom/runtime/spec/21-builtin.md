# Bit-manipulation builtins (replaces `lib/builtin.c`)

Targets: all (in `libtcc1.a` on every target via COMMON_ARCHIVE).

## 1. Purpose and when it is linked

TinyCC does not expand the GCC bit builtins inline. `tccdefs.h` (kept)
declares them as ordinary external functions:

- `int __builtin_X(T)`, `int __builtin_Xl(LT)`, `int __builtin_Xll(LLT)` for
  `X` in `ffs`, `clz`, `ctz`, `clrsb`, `popcount`, `parity`,
- where the parameter types are `int`/`long`/`long long` for `ffs` and
  `clrsb`, and `unsigned int`/`unsigned long`/`unsigned long long` for `clz`,
  `ctz`, `popcount`, `parity`.

A user call such as `__builtin_popcount(x)` is therefore a normal call to the
object-level symbol `__builtin_popcount` (with a `_` prefix on macOS), which
pulls this member from `libtcc1.a`. The 18 symbol names are fixed by
`tccdefs.h`.

## 2. Interface (18 exported functions, all return `int`)

| Symbol | Parameter |
| --- | --- |
| `__builtin_ffs`, `__builtin_ffsl`, `__builtin_ffsll` | `int`, `long`, `long long` |
| `__builtin_clz`, `__builtin_clzl`, `__builtin_clzll` | `unsigned int`, `unsigned long`, `unsigned long long` |
| `__builtin_ctz`, `__builtin_ctzl`, `__builtin_ctzll` | same unsigned types |
| `__builtin_clrsb`, `__builtin_clrsbl`, `__builtin_clrsbll` | `int`, `long`, `long long` |
| `__builtin_popcount`, `__builtin_popcountl`, `__builtin_popcountll` | unsigned types |
| `__builtin_parity`, `__builtin_parityl`, `__builtin_parityll` | unsigned types |

`long` is 32 bits on Windows (LLP64) and 64 bits on Linux/macOS (LP64); the
`l` variants must use the target's `long` width (they may be aliases of the
`int` or `long long` variants, or separate functions). Standard calling
convention of the target. No imports.

Implementation note: tcc must accept definitions of functions with these
names (they are only declared, not reserved, in `tccdefs.h`). Writing them
in C compiled by tcc is fine. Do not use the builtins themselves to implement
them (that would recurse). Any correct algorithm is acceptable (loops,
divide-and-conquer bit tricks, table lookups of your own design); there is no
performance contract, but O(log width) or a small table is suggested.

## 3. Required behavior (GCC manual, "Other Built-in Functions")

Let `W` be the bit width of the parameter type (32 or 64).

1. `ffs(x)`: 0 if `x == 0`, else 1 + index of the least significant set bit.
2. `clz(x)`: number of leading zero bits, counting from the most significant
   bit. Undefined for `x == 0` in GCC; here it must not trap and should return
   `W` (recommended; the original returned an arbitrary table value). Tests
   must not depend on `clz(0)`.
3. `ctz(x)`: number of trailing zero bits. Same rule for 0 (recommend `W`).
4. `clrsb(x)`: number of bits following the most significant bit that are
   equal to it ("leading redundant sign bits"). Defined for all inputs:
   `clrsb(0) == W - 1`, `clrsb(-1) == W - 1`, `clrsb(1) == W - 2`,
   `clrsb(INT_MIN) == 0`. If implemented via clz, handle the case where the
   shifted value is 0 so that the result is `W - 1`, independent of the
   `clz(0)` choice.
5. `popcount(x)`: number of set bits (0..W).
6. `parity(x)`: `popcount(x) mod 2`.

Signed parameters (`ffs`, `clrsb`) operate on the two's-complement bit
pattern.

## 4. Test ideas

For each of the three widths, compare against a naive bit loop for: 0, 1, 2,
3, all powers of two, all powers of two minus one, the maximum unsigned value,
`INT_MIN`/`LONG_MIN`/`LLONG_MIN`, -1, alternating patterns `0x55...`,
`0xAA...`, and 10^6 pseudo-random values (excluding 0 for clz/ctz).
Spot checks: `__builtin_ffs(0x10) == 5`, `__builtin_clz(1) == 31`,
`__builtin_clzll(1) == 63`, `__builtin_ctz(0x80000000u) == 31`,
`__builtin_popcountll(~0ull) == 64`, `__builtin_parity(7) == 1`,
`__builtin_clrsb(0) == 31`, `__builtin_clrsbll(-1) == 63`.
On Windows: `__builtin_clzl(1) == 31`; on Linux/macOS: `__builtin_clzl(1) == 63`.
