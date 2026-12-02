# x86_64 SysV: `__va_arg` (replaces `lib/va_list.c`)

Targets: linux x86_64 (and macOS x86_64 if ever built). Not used on Windows
(the Windows `va_arg` is a pure macro) nor on arm64 (the compiler expands
`va_arg` inline).

## 1. Purpose and when it is linked

On x86_64 SysV, TinyCC does not expand `va_arg` inline. `tccdefs.h` (kept, see
32-tccdefs-h.md) defines, for x86_64 non-Windows:

- `__builtin_va_list` as a one-element array of the psABI `va_list` structure
  (layout in section 2),
- `__builtin_va_start(ap, last)` as a copy of a structure that the function
  prologue of every variadic function builds in its own frame,
- `__builtin_va_arg(ap, T)` as dereferencing, as a `T *`, the pointer
  returned by `__va_arg(ap, __builtin_va_arg_types(T), sizeof(T), __alignof__(T))`,
- `__builtin_va_copy` as a structure copy, and a declaration
  `void *__va_arg(__builtin_va_list ap, int arg_type, int size, int align);`.

`__builtin_va_arg_types(T)` is a compiler builtin (tccgen.c, calling
`classify_x86_64_va_arg` in x86_64-gen.c) that yields an integer class:

| Value | Meaning |
| --- | --- |
| 0 | general-purpose register class (INTEGER): the value was passed in one or two GP registers if they were available |
| 1 | SSE class: the value was passed in one or two XMM registers if available |
| 2 | memory class: always passed on the stack (structs > 16 bytes, `long double`, structs containing `long double`) |

So every `va_arg` in a user program on linux x86_64 calls `__va_arg`. The
symbol name and the parameter order/meaning are hard-coded by `tccdefs.h`
and the compiler.

## 2. Interface

```
void *__va_arg(__builtin_va_list ap, int arg_type, int size, int align);
```

(`__builtin_va_list` decays to a pointer to the structure, so `ap` is passed
by reference and updated in place.) Returns a pointer to the storage of the
next argument; the caller immediately loads a `T` from it.

`va_list` structure (psABI section 3.5.7, figure "va_list Type
Declaration"), size 24, alignment 8:

| Offset | Size | psABI field | Meaning |
| --- | --- | --- | --- |
| 0 | 4 | `gp_offset` | unsigned; byte offset into the register save area of the next unused GP register slot, 0..48 |
| 4 | 4 | `fp_offset` | unsigned; byte offset of the next unused XMM slot, 48..176 |
| 8 | 8 | `overflow_arg_area` | pointer to the next stack-passed argument |
| 16 | 8 | `reg_save_area` | pointer to the register save area |

(TinyCC's declaration overlays offset 8 with an unsigned int member in a union;
this does not change size or offsets. Field names are free in the
implementation; `tccdefs.h` owns the type.)

Register save area as built by TinyCC's prologue (x86_64-gen.c `gfunc_prolog`,
variadic case): bytes 0..47 hold RDI, RSI, RDX, RCX, R8, R9 (8 bytes each);
bytes 48..175 hold XMM0..XMM7 in 16-byte slots, where TinyCC stores only the
low 8 bytes of each XMM register and zeroes the upper 8 bytes. `gp_offset`
and `fp_offset` are initialized to the amounts consumed by named parameters;
`overflow_arg_area` points to the first stack argument after the named ones.
`va_list` objects may also come from other compilers (for example a
`va_list` passed in from glibc callbacks); then the SSE slots hold full
16-byte register images. The implementation must work for both.

Imports: none required (`abort` if you choose to trap on an invalid class).
Must not call anything that itself uses `va_arg` on the same `ap`.

## 3. Required behavior

Follow the psABI 3.5.7 `va_arg` algorithm, adapted to TinyCC's
classification (one class for the whole argument, computed by the compiler):

Let `sz = round_up(size, 8)` and `al = max(8, round_up(align, 8))`.

1. Class 0 (GP): if `gp_offset + sz <= 48`, the value is in GP slots: return
   `reg_save_area + gp_offset`, then `gp_offset += sz`. A 16-byte INTEGER
   struct occupies two consecutive slots, which are contiguous, so no copy is
   needed. Otherwise go to step 3 (do not change `gp_offset`).
2. Class 1 (SSE): `n = 1` if `sz <= 8`, else `n = 2`. If
   `fp_offset + 16*n <= 176`:
   - `n == 1`: return `reg_save_area + fp_offset`; `fp_offset += 16`.
   - `n == 2`: the two eightbytes are the low halves of two consecutive
     16-byte slots and are not contiguous. Produce 16 contiguous bytes (first
     slot's low 8 bytes followed by the second slot's low 8 bytes) and return
     a pointer to them; `fp_offset += 32`. The recommended place is the first
     slot itself: copy the second slot's low 8 bytes into the first slot's
     upper 8 bytes (both slots are consumed, so overwriting is safe) and
     return the first slot's address. The result must stay valid at least
     until the caller has loaded the value; it must not be static storage
     (threads, reentrancy).
   Otherwise go to step 3 without changing `fp_offset` (psABI: an argument
   never straddles registers and stack). This is a deliberate correction of
   the original, which consumed one XMM slot before falling back to the stack
   when only one slot remained.
3. Class 2, or fallback: align `overflow_arg_area` up to `al`; the result is
   that address; then advance `overflow_arg_area` by `sz`.
4. Any other class value: call `abort()` (or otherwise trap); never return
   garbage silently.

Note: since `sizeof(T)` is always a multiple of `_Alignof(T)`, "align, take
address, then advance" (above) and "advance by size, align, step back by size"
give identical results; either is acceptable.

## 4. Edge cases

- `float` arguments are promoted to `double` by the caller (C default argument
  promotions), so `va_arg(ap, double)` is the norm; `size` 8, class 1.
- `char`/`short` are promoted to `int` by the caller; reading them with
  `va_arg(ap, int)` is the user's job.
- Structs of 9..16 bytes containing only floats/doubles: class 1, n = 2.
- Structs mixing integer and floating fields of <= 16 bytes: TinyCC classifies
  them as class 0 (whole struct in GP registers). Follow the class value given;
  do not re-classify.
- `long double` and `struct { long double x; }`: class 2, size 16, align 16:
  the stack slot is 16-aligned.
- Structs > 16 bytes: class 2; the value is copied onto the stack by value.
- Exhaustion: after 6 GP / 8 SSE register arguments, everything comes from
  the overflow area in order.

## 5. Test ideas

All via `<stdarg.h>` in user code (compiled by mc on linux x86_64):

- Sum of 20 `int` arguments (crosses from registers to stack at the 6th).
- Sum of 20 `double` arguments (crosses at the 9th).
- Interleaved `int, double, int, double, ...` with 15 of each.
- `long long`, pointers, `size_t`.
- `struct { double a, b; }` passed variadically 6 times (registers run out
  after 4 pairs; the 5th and 6th come from the stack).
- Straddle case: `f(n, d1, d2, d3, d4, d5, d6, d7, pair, d8)` with seven
  lone doubles, then a two-double struct, then one more double. The caller
  puts `pair` on the stack and `d8` in XMM7; the callee must read `pair` from
  the stack and `d8` from the register save area. (The original runtime gets
  `d8` wrong here.)
- `struct { float a, b, c; }` (12 bytes, SSE, n = 2).
- `struct { long a; double b; }` (mixed, class 0).
- `struct { char c[40]; }` (memory class) and `long double` (16-aligned):
  values intact; print with `%Lf`.
- `va_copy`: walk the list twice from a copy, and continue the original
  after a partial walk of the copy.
- Pass a `va_list` to `vsnprintf` (glibc consumes a va_list built by TinyCC)
  and implement a function receiving a `va_list` from `vfprintf`-style
  wrappers compiled by tcc (TinyCC consuming its own va_list).
- `printf("%d %f %s %Lf\n", ...)` from TinyCC code works (glibc reads
  TinyCC's register save area; proves the layout is psABI-compatible).
