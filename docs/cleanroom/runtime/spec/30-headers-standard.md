# Freestanding standard headers (replaces TinyCC `include/stdarg.h`, `stddef.h`, `float.h`, `stdbool.h`, `stdalign.h`, `stdnoreturn.h`, `tgmath.h`)

Shipped on every target in `mc-runtime/include/` and found by tcc before the
system's include directories (tcc's system include path starts with
`{B}/include`). On Linux and macOS the system C library does not provide these
compiler headers, so these are the ones every program sees. On Windows they
are overlaid on TinyCC's mingw-derived `win32/include` set, whose headers
include them.

Almost everything here is dictated by the C standard (cited per header) and
the target ABI; the only tcc-specific parts are which predefined macro or
builtin each item maps to, and a few compatibility macros that other headers
in the shipped set (or glibc/macOS SDK headers) depend on. Those are marked
**compat** and are required.

## 0. What the headers can rely on (provided by the compiler / `tccdefs.h`)

`tccdefs.h` (kept; 32-tccdefs-h.md) is preprocessed before every translation
unit and defines:

| Macro / type | Value on mc targets |
| --- | --- |
| `__SIZE_TYPE__` | `unsigned long` (Linux, macOS), `unsigned long long` (Windows) |
| `__PTRDIFF_TYPE__` | `long` (Linux, macOS), `long long` (Windows) |
| `__WCHAR_TYPE__` | `int` (Linux, macOS), `unsigned short` (Windows) |
| `__WINT_TYPE__` | `unsigned int` (Linux), `int` (macOS), `unsigned short` (Windows) |
| `__builtin_va_list` | the target's `va_list` type (typedef) |
| `__builtin_va_start`, `__builtin_va_arg`, `__builtin_va_copy`, `__builtin_va_end` | macros or compiler builtins (see 1) |
| `__builtin_offsetof(type, member)` | macro yielding a `size_t` constant |

The compiler predefines `__STDC_VERSION__` (`199901L` by default, `201112L`
with `-std=c11`), `__x86_64__`/`__aarch64__`, `_WIN32`/`_WIN64`,
`__linux__`, `__APPLE__`, `__TINYC__`. tcc recognizes the keywords `_Bool`,
`_Alignas`, `_Alignof`, `_Noreturn`, `_Generic`, `_Static_assert` in every
language mode.

Every header must have an include guard (any reserved name) and must be
usable from C99 and C11 modes.

## 1. `<stdarg.h>` (C99 7.15, C11 7.16)

Required:

1. `typedef __builtin_va_list va_list;` (exactly this type: system headers
   define their own `va_list`-compatible typedefs from `__builtin_va_list`,
   e.g. macOS `__darwin_va_list`, glibc `__gnuc_va_list`; they must be the
   same type).
2. Function-like or object-like macros mapping:
   `va_start(ap, parmN)` -> `__builtin_va_start(ap, parmN)`,
   `va_arg(ap, type)` -> `__builtin_va_arg(ap, type)`,
   `va_end(ap)` -> `__builtin_va_end(ap)`,
   `va_copy(dest, src)` -> `__builtin_va_copy(dest, src)`.
   The builtins are: x86_64 Linux/macOS: all four are `tccdefs.h` macros
   (va_arg calls `__va_arg`, 20-va_list.md); Windows x86_64: `va_start` is a
   compiler builtin, the others are `tccdefs.h` macros; AArch64: `va_start`
   and `va_arg` are compiler builtins, `va_copy`/`va_end` are macros.
   Either form of the mapping works with all of them.
3. **compat** `typedef va_list __gnuc_va_list;` (glibc's `<stdio.h>` and
   `<wchar.h>` include `<stdarg.h>` with `__need___va_list` defined and then
   use `__gnuc_va_list`; TinyCC's Windows `wchar.h` also uses it).
4. **compat** `#define _VA_LIST_DEFINED` (TinyCC's Windows headers test it to
   avoid a second `va_list` typedef).
5. Ignore `__need___va_list` (always define everything); defining all of the
   above on every inclusion request is acceptable.

## 2. `<stddef.h>` (C99 7.17, C11 7.19)

Required:

1. `typedef __PTRDIFF_TYPE__ ptrdiff_t;`
2. `typedef __SIZE_TYPE__ size_t;`
3. `typedef __WCHAR_TYPE__ wchar_t;`
4. `#define NULL ((void*)0)` (only if not already defined).
5. `offsetof(type, member)`: expands to `__builtin_offsetof(type, member)`;
   result is an integer constant expression of type `size_t`. `#undef` any
   previous definition first.
6. C11 (`__STDC_VERSION__ >= 201112L`): `max_align_t`, a complete object type
   whose alignment is at least that of every scalar type: the alignment of
   `long double`, `long long`, `double` and `void *`. On mc targets this is
   16 on Linux x86_64 and Linux arm64, 8 on Windows x86_64 and macOS arm64
   (there `long double` is `double` under tcc). A struct or union containing
   `long long` and `long double` members satisfies this.
7. **compat (required on Windows, kept everywhere):**
   `typedef __PTRDIFF_TYPE__ ssize_t;`, `typedef __PTRDIFF_TYPE__ intptr_t;`,
   `typedef __SIZE_TYPE__ uintptr_t;`. TinyCC's Windows `_mingw.h` includes
   `<stddef.h>` and then marks `size_t`, `ssize_t`, `ptrdiff_t`, `wchar_t`,
   `intptr_t`, `uintptr_t` as already defined, so no other Windows header
   defines them. On Linux/macOS these typedefs name the same types the system
   headers use (`long`/`unsigned long`), so the redefinitions are compatible.
   They must use exactly these underlying types.
8. **compat** `wint_t`: if `__need_wint_t` is defined when the header is
   included, define `typedef __WINT_TYPE__ wint_t;` (guarded by the macro
   `_WINT_T`, which is also used by other headers as "wint_t already
   defined": define it alongside) and `#undef __need_wint_t`. This must work
   even if `<stddef.h>` was included before (so this part is outside the main
   include guard). Older glibc `<wchar.h>` relies on it.
9. Optional compat: a declaration `void *alloca(size_t);` (the original has
   it; `tccdefs.h` already declares `alloca`, so it may be omitted).
10. Other `__need_*` macros (`__need_size_t`, `__need_NULL`,
    `__need_wchar_t`, `__need_ptrdiff_t`) used by glibc may be ignored (define
    everything). Optionally `#undef` them after use.

## 3. `<float.h>` (C99 5.2.4.2.2 and 7.7; C11 5.2.4.2.2 and 7.7)

All values are dictated by the floating-point formats of the target as used
by tcc. Radix 2 everywhere. Formats:

| Type | Format | p (mantissa bits incl. implicit) | emin (C's `*_MIN_EXP`) | emax (C's `*_MAX_EXP`) |
| --- | --- | --- | --- | --- |
| `float` | IEEE binary32 | 24 | -125 | 128 |
| `double` | IEEE binary64 | 53 | -1021 | 1024 |
| `long double`, Linux x86_64 (and macOS x86_64) | x87 80-bit extended | 64 | -16381 | 16384 |
| `long double`, Linux arm64 | IEEE binary128 | 113 | -16381 | 16384 |
| `long double`, Windows x86_64 and macOS arm64 | same as `double` (tcc uses double for long double there) | 53 | -1021 | 1024 |

Select the `long double` row with the predefined macros (`_WIN32`,
`__APPLE__` with `__aarch64__`, `__x86_64__`, `__aarch64__`).

**Correction of the original:** the original header gives Windows x86_64 the
80-bit values and macOS arm64 the binary128 values, which is wrong for tcc on
those targets (`sizeof(long double) == 8`). The replacement must follow the
table above.

Required macros (C99): `FLT_RADIX`, `FLT_ROUNDS`, `FLT_EVAL_METHOD`,
`DECIMAL_DIG`, and for each prefix `FLT_`, `DBL_`, `LDBL_`: `MANT_DIG`,
`DIG`, `MIN_EXP`, `MIN_10_EXP`, `MAX_EXP`, `MAX_10_EXP`, `MAX`, `EPSILON`,
`MIN`. C11 adds (define when `__STDC_VERSION__ >= 201112L`; defining them
always is also acceptable): `FLT_DECIMAL_DIG`, `DBL_DECIMAL_DIG`,
`LDBL_DECIMAL_DIG`, `FLT_HAS_SUBNORM`, `DBL_HAS_SUBNORM`, `LDBL_HAS_SUBNORM`
(all 1), `FLT_TRUE_MIN`, `DBL_TRUE_MIN`, `LDBL_TRUE_MIN`.
(The original lacks `FLT_EVAL_METHOD` and all C11 additions.)

Values (use the formulas of C11 5.2.4.2.2p11-13 with b = 2):

- `*_MANT_DIG` = p; `*_MIN_EXP` = emin; `*_MAX_EXP` = emax.
- `*_DIG` = floor((p - 1) * log10(2)).
- `*_DECIMAL_DIG` = ceil(1 + p * log10(2)); `DECIMAL_DIG` = the
  `LDBL_DECIMAL_DIG` value (widest type).
- `*_MIN_10_EXP` = ceil(log10(2^(emin - 1))); `*_MAX_10_EXP` =
  floor(log10((1 - 2^-p) * 2^emax)).
- `*_MAX` = (1 - 2^-p) * 2^emax; `*_EPSILON` = 2^(1 - p);
  `*_MIN` = 2^(emin - 1); `*_TRUE_MIN` = 2^(emin - p).
- Constants must have the right type: suffix `F` for float, none for
  double, `L` for long double. Hexadecimal floating constants (C99 6.4.4.2)
  are exact and recommended (for example float max is
  `0x1.fffffep127F`). Verify that tcc parses each `L` constant exactly on
  the 80-bit and binary128 targets; if not, use decimal constants with
  enough digits (`DECIMAL_DIG` significant digits).
- `FLT_RADIX` = 2. `FLT_EVAL_METHOD` = 0 (tcc evaluates `float` and `double`
  operations in their own type on SSE and AArch64). `FLT_ROUNDS` = 1 (round
  to nearest; a constant like the original; a fully conforming version would
  query the current rounding mode, which needs a library call: not required).

C11 5.2.4.2.2p13 lists the IEEE single/double values as an example and can be
used to check the results.

## 4. `<stdbool.h>` (C99 7.16, C11 7.18)

`#define bool _Bool`, `#define true 1`, `#define false 0`,
`#define __bool_true_false_are_defined 1`. All usable in `#if`.

## 5. `<stdalign.h>` (C11 7.15)

`#define alignas _Alignas`, `#define alignof _Alignof`,
`#define __alignas_is_defined 1`, `#define __alignof_is_defined 1`.
tcc accepts `_Alignas`/`_Alignof` in all modes, so no pre-C11 fallback is
needed (the original maps them to GNU attributes before C11; not required).

## 6. `<stdnoreturn.h>` (C11 7.23)

`#define noreturn _Noreturn`.

## 7. `<tgmath.h>` (C99 7.22, C11 7.25)

1. Includes `<math.h>` (C99 7.22p1; `<complex.h>` too in the standard, but tcc
   has no complex types and predefines `__STDC_NO_COMPLEX__` in C11 mode, so
   only the real-floating part is provided).
2. Defines a type-generic function-like macro for each of these `<math.h>`
   functions (C99 7.22p4 and p5): `acos asin atan acosh asinh atanh cos sin tan
   cosh sinh tanh exp log pow sqrt fabs atan2 cbrt ceil copysign erf erfc exp2
   expm1 fdim floor fma fmax fmin fmod frexp hypot ilogb ldexp lgamma llrint
   llround log10 log1p log2 logb lrint lround nearbyint nextafter nexttoward
   remainder remquo rint round scalbn scalbln tgamma trunc`. The macro name is
   the double function's name.
3. Generic parameters (C99 7.22p2): every parameter declared `double` in the
   double version's synopsis. So: `frexp(x, int*)`, `ldexp(x, int)`,
   `scalbn(x, int)`, `scalbln(x, long)`, `nexttoward(x, long double)`,
   `ilogb(x)`, `llrint`, `llround`, `lrint`, `lround` are generic in `x`
   only; `remquo(x, y, int*)` in `x` and `y`; `fma` in all three; the other
   two-argument functions in both.
4. Type selection (C99 7.22p3): if any generic argument has type
   `long double`, call the `l`-suffixed function; otherwise if any generic
   argument has type `double` or any integer type, call the unsuffixed
   function; otherwise (all `float`) call the `f`-suffixed function.
   **Correction of the original:** the original decides two- and
   three-argument cases from the type of the sum of the arguments, which picks
   the `float` version for a `float` mixed with an integer (`pow(2.0f, 3)`)
   and uses the sum also for `nexttoward`'s non-generic parameter. The
   replacement must follow the standard rule. Hint: with `_Generic`, map
   each generic argument separately to a zero constant of the selected type
   (`float` -> float zero, `long double` -> long double zero, anything else ->
   double zero) and select on the type of the sum of those constants.
5. Each argument must be evaluated exactly once (`_Generic` does not
   evaluate its controlling expression).
6. Complex-only macros (`carg`, `cimag`, `conj`, `cproj`, `creal`) are not
   provided.

Note: the selected `f`/`l` functions must exist in the platform's math
library. On Windows the `math.h` shipped by TinyCC supplies some of them
inline (`tcc_libm.h`, a separate licensing review item); missing ones fail at
link time, which is acceptable.

## 8. `<varargs.h>`

The TinyCC file carries a public-domain notice and only emits `#error`
directives telling the user to use `<stdarg.h>`. Out of scope; keep it or
drop it from the staged headers.

## 9. Test ideas

- `stdarg.h`: covered by 20-va_list.md tests; plus compile-only checks that
  `__gnuc_va_list` and `_VA_LIST_DEFINED` exist and that `#include <stdio.h>`
  then `<stdarg.h>` (and the reverse order) compiles on every target.
- `stddef.h`: `_Static_assert(sizeof(size_t) == sizeof(void*), "")`;
  `offsetof(struct {char a; double b;}, b) == 8` usable in an array size;
  `NULL` is `(void*)0`; `sizeof(wchar_t)` is 2 on Windows, 4 elsewhere;
  `-std=c11`: `_Alignof(max_align_t)` equals the table in 2.6;
  on Windows, `#include <windows.h>` and `<stdint.h>` compile (relies on 2.7);
  on Linux, `#include <wchar.h>` with and without a prior `<stddef.h>`
  defines `wint_t` once.
- `float.h`: for every target, `FLT_MAX`, `DBL_MAX`, `LDBL_MAX` equal the
  values obtained by computing them at run time (e.g. `nextafter(INFINITY, 0)`
  and the `l` variant), `1.0 + DBL_EPSILON != 1.0` and
  `1.0 + DBL_EPSILON / 2 == 1.0` (likewise for float with volatile
  variables, and for long double), `DBL_MIN` is the smallest normal
  (`fpclassify(DBL_MIN) == FP_NORMAL`, `fpclassify(DBL_MIN / 2) == FP_SUBNORMAL`),
  `DBL_TRUE_MIN / 2 == 0`; `sizeof(long double) == 8` on Windows and macOS arm64
  and `LDBL_MANT_DIG == 53` there; printf round-trip with `DBL_DECIMAL_DIG`
  digits preserves values.
- `stdbool.h`: `#if true == 1 && false == 0`; `bool b = 5; b == 1`.
- `stdalign.h`: `alignas(16) char buf[16];` is 16-aligned;
  `alignof(double) == 8`.
- `stdnoreturn.h`: `noreturn void f(void) { exit(0); }` compiles.
- `tgmath.h`: use `_Generic` on the result type: `sqrt(2.0f)` is `float`,
  `sqrt(2.0)` is `double`, `sqrt(2)` is `double`, `pow(2.0f, 3)` is `double`,
  `pow(2.0f, 3.0f)` is `float`, `pow(2.0L, 1.0f)` is `long double`,
  `ldexp(1.0f, 3)` is `float`, `nexttoward(1.0f, 2.0L)` is `float`,
  `fma(1.0f, 2.0f, 3)` is `double`; values equal the explicit calls;
  `sqrt(i++)` increments `i` once.
