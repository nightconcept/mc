# Windows: `__faststorefence` (replaces `win32/lib/winex.c`)

Target: windows x86_64.

## 1. Purpose and when it is linked

`__faststorefence` is an MSVC compiler intrinsic. TinyCC has no intrinsic for
it, so it must exist as a real function. The Windows headers TinyCC ships
(`win32/include/winapi/winnt.h`) declare `VOID __faststorefence(VOID);` and
define `MemoryBarrier` and `FastFence` as `__faststorefence` on x64. Any program
using `MemoryBarrier()` (common in Win32 code, lock-free code, and some
libraries) references the symbol, which then pulls this member from
`libtcc1.a`.

Not referenced by the compiler itself.

The original file also contains, for Windows arm64 only, data definitions
(`_environ`, `_wenviron`, `__argc`, `__argv`, `__wargv`) replacing msvcrt data
exports that are missing or broken on arm64. mc does not build Windows arm64;
if that target is added, those definitions are needed (zero-initialized
globals of the documented types, filled by `__getmainargs`), and the startup
code and `stdlib.h` must agree on them.

## 2. Interface

| Symbol | Prototype | Convention |
| --- | --- | --- |
| `__faststorefence` | `void __faststorefence(void)` | Microsoft x64 |

## 3. Required behavior

1. Act as a full memory barrier: every load and store issued before the call
   is globally visible before any load or store issued after the call
   (Microsoft documents `__faststorefence` as guaranteeing that every previous
   load and store is globally visible before any subsequent memory
   reference). Acceptable x86_64 implementations: a
   `lock`-prefixed read-modify-write of a stack location that does not change
   its value (for example OR with zero at the current stack pointer), or
   `mfence`.
2. The function call itself must also act as a compiler barrier, which an
   out-of-line call already is for TinyCC.
3. Preserve all non-volatile registers; return nothing.

## 4. Test ideas

- `#include <windows.h>` then call `MemoryBarrier();` in a program: it links
  and runs.
- Store-buffer litmus test (Dekker): two threads, `x = 1; MemoryBarrier(); r1 = y;`
  and `y = 1; MemoryBarrier(); r2 = x;`, repeated a million times with
  resets; the outcome `r1 == 0 && r2 == 0` must never occur. (Without the
  barrier it does occur on x86.)
