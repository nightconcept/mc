# `tccdefs.h`: analysis and recommendation (keep; do not replace)

## 1. How it is used in mc's build

`tccdefs.h` is TinyCC's set of predefined macros, typedefs and declarations
that are logically part of the compiler. tccpp.c (`tcc_predefs`, called for
every translation unit) emits the command-line-dependent predefines and then
either:

- with `CONFIG_TCC_PREDEFS` set (upstream's default `configure` build): the
  contents of `tccdefs_.h`, a C-string rendering of `tccdefs.h` generated at
  build time by `conftest.c -DC2STR` ("c2str"), which keeps only indented lines
  and substitutes target macros, so the text is compiled **into the compiler
  binary**; or
- without it: the line `#include <tccdefs.h>`, so the file is read **at run
  time** from `{B}/include`.

mc's `build.py` writes a minimal `config.h` that does not define
`CONFIG_TCC_PREDEFS`, so in mc the second path is taken: `tccdefs.h` is
**shipped** in `mc-runtime/include/` and included into every translation unit
a user compiles (the comment in `build.py` states this explicitly).
`docs/licensing.md` lists it under "include/*.h ... macros, typedefs and
declarations only", which matches.

## 2. What it contains (by kind)

1. Target data-model and type macros the compiler does not set itself:
   `__SIZE_TYPE__`, `__PTRDIFF_TYPE__`, `__INT64_TYPE__`, `__WCHAR_TYPE__`,
   `__WINT_TYPE__`, `__UINTPTR_TYPE__`, `__INTPTR_TYPE__`, `__INT32_TYPE__`,
   `__LP64__`/`__LLP64__`, sizes/limits (`__INT_MAX__`, `__LONG_MAX__`, ...),
   byte order, C11 feature-absence macros (`__STDC_NO_ATOMICS__`,
   `__STDC_NO_COMPLEX__`, `__STDC_NO_THREADS__`), `__STDC_UTF_16/32__`.
2. Per-OS system-header compatibility shims: on macOS it pretends to be
   GCC 4 (`__GNUC__`) and sets `_FORTIFY_SOURCE 0`, `__FINITE_MATH_ONLY__`,
   a fake `_Float16`, etc., so that the SDK headers parse; on Windows it maps
   `__declspec(x)` to `__attribute__((x))` and empties `__cdecl`; on Linux it
   provides glibc's `__REDIRECT*` macros; it stubs `__has_builtin`,
   `__has_feature`, `__has_attribute` to 0 and empties `_Nonnull` and friends;
   `__int128_t`/`__uint128_t` as a 16-byte aligned dummy struct.
3. The variadic-argument machinery, which is a code-generation contract with
   the back ends: the x86_64 SysV `__builtin_va_list` structure, a
   `__builtin_va_start` that copies a structure the variadic prologue builds
   at a fixed offset below the frame pointer, a `__builtin_va_arg` that calls
   `__va_arg` with the class from the `__builtin_va_arg_types` builtin; the
   Win64 `va_arg` rule (arguments larger than 8 bytes or with a size that is
   not a power of two are passed by reference); the AArch64 `va_list`
   layouts (AAPCS64 struct on Linux, single pointer on Apple).
4. Builtin and bounds-checking aliasing: `__builtin_memcpy` etc. declared with
   assembler names so they resolve to the plain libc functions, or to
   `__bound_*` replacements under `-b` (`__TCC_BCHECK__`), plus the same
   renaming of the plain functions under `-b` and malloc-family redirection
   rules per OS; `alloca` declaration.
5. Declarations of the runtime bit builtins (`__builtin_ffs` ... `__builtin_parity`
   with `l`/`ll` variants; see 21-builtin.md), `__builtin_offsetof`,
   `__builtin_extract_return_addr`, and on some OSes `__builtin_huge_val*`,
   `__builtin_nanf`, `__builtin_flt_rounds`, `__builtin_bzero` as macros.

## 3. Why replacing it is out of proportion

- Items 3 and 4 are internal contracts between this header and the
  compiler's code generator and runtime (frame offsets used by the variadic
  prologue, the class numbering of `__builtin_va_arg_types`, the exact
  assembler names the bounds checker exports, which libc functions get
  redirected on which OS). A clean-room replacement would require the spec
  writer to transcribe those internals one by one from the compiler, and any
  future change in the TinyCC fork would have to be mirrored by hand in two
  places. The replacement would be a near-copy of facts derived from the
  compiler source rather than an independent work, for no functional gain.
- Item 2 is a body of empirically found workarounds for system headers. Each
  is a fact (a macro the SDK checks), but reconstructing the set without
  looking at the original means rediscovering every breakage on every
  supported OS version.
- It is not linked code: nothing in it becomes object code in user programs
  except through macro expansion.

## 4. License analysis

- mc already ships the TinyCC compiler under LGPL-2.1 (compliance handled
  in `docs/licensing.md`, "What each release ships"). `tccdefs.h` is part of
  the compiler (upstream even compiles it into the binary); shipping it as a
  file next to the compiler is covered by the same compliance (source
  available, notices included).
- For programs compiled with mc, LGPL-2.1 section 5 states that when an object
  file uses material from a header file that is part of the Library and that
  material is only "numerical parameters, data structure layouts and
  accessors, and small macros and small inline functions (ten lines or less
  in length)", the use of the object file is unrestricted. What
  `tccdefs.h` contributes to a compiled program is exactly that: constant
  macros, typedefs, one struct layout dictated by the psABI (`va_list`), a
  dummy 128-bit type, declarations and asm-name bindings (which produce no
  code), and one- or two-line expression macros (`__builtin_va_start`,
  `__builtin_va_arg`, `__builtin_offsetof`). It contains no functions and no
  inline functions.
- Therefore binaries built by mc carry no LGPL obligations because of
  `tccdefs.h`.

## 5. Recommendation

Keep `tccdefs.h` unchanged from the TinyCC fork. Optionally build mc with
`CONFIG_TCC_PREDEFS=1` (generating `tccdefs_.h` with c2str during the build)
so the text is compiled into `mc` and no longer appears as a separate file in
the user-visible include directory; this does not change the license
analysis, it only removes a file users might mistake for a library header.
If that is done, `build.py`'s comment and the Windows runtime-header staging
(which currently relies on finding `tccdefs.h` in `{B}/include`) must be
updated, and the runtime self-compile step must still find it (the
self-compile `tcc` would then also have it compiled in).

Note the dependency direction for the replacement work: the new `stdarg.h`,
`stddef.h` and `__va_arg` must stay compatible with what `tccdefs.h` defines
(30-headers-standard.md section 0, 20-va_list.md).
