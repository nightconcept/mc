# Clean-room runtime replacement for mc: overview

This directory specifies first-party (MIT) replacements for the TinyCC runtime
pieces that carry no license header (so default to LGPL-2.1 with no linking
exception) and that get linked into, or are textually included by, programs that
mc compiles.

The documents describe required behavior and interfaces only. Where a symbol
name, calling convention, data layout or macro name appears, it is there because
the compiler (TinyCC as embedded in mc), the platform ABI, the C standard or the
host C library requires that exact spelling or layout. Everything else (internal
names, algorithms, file structure, comments) is the implementer's choice.

## 1. Ground rules for the implementer

1. **Every runtime source is compiled by tcc itself**, not by zig/clang/gcc.
   `scripts/build.py` first builds a plain `tcc` driver, then runs
   `tcc -c <src> -o <obj> -B <tinycc> -I <tinycc> -I <config dir> [-I win32/include -I win32/include/winapi]`
   for each runtime source. tcc's object loader only accepts its own ELF objects,
   so a foreign compiler cannot be used. Consequences:
   - C sources must be accepted by TinyCC (C99 plus common GNU extensions:
     `__attribute__((weak))`, `__attribute__((visibility("hidden")))`,
     `__attribute__((constructor/destructor))`, `__asm__` labels, GNU inline asm
     on x86_64, top-level `__asm__("...")` blocks).
   - Assembly sources (`.S`) are preprocessed by tcc and assembled by tcc's
     built-in GAS-compatible assembler. x86_64 uses AT&T syntax. The tcc fork
     in mc has an AArch64 assembler (`arm64-asm.c`); if a needed AArch64
     mnemonic is not accepted, emit the instruction as a raw 32-bit word
     (`.int 0x........`), computing the encoding from the Arm Architecture
     Reference Manual (A64 instruction encodings). Do not copy encodings from
     the TinyCC sources.
   - tcc predefines, among others: `__TINYC__`, `__x86_64__` / `__aarch64__`,
     `_WIN32` and `_WIN64` (Windows), `__linux__`, `__APPLE__`,
     `__leading_underscore` (only on targets whose C symbols get a `_` prefix at
     the object level: macOS), `__SIZEOF_POINTER__`, `__SIZEOF_LONG__`,
     `__STDC_VERSION__`, `__TCC_RUN__` (when compiling for `-run`),
     `__TCC_BCHECK__` (with `-b`), `__TCC_BACKTRACE__` (with `-bt`).
2. **Leading underscores.** On macOS the object-level name of C identifier
   `foo` is `_foo`. C code compiled by tcc gets this automatically. Hand-written
   assembly must add the prefix itself when `__leading_underscore` is defined.
   Where this spec says "object-level symbol `X`", the C identifier on macOS is
   `X` with one leading underscore removed.
3. **Archive granularity matters.** `libtcc1.a` is searched like any static
   archive: a member is pulled in only when it defines a currently-undefined
   symbol. Keep the member boundaries described per file (for example the
   default `DllMain` must be its own member so that a user-supplied `DllMain`
   wins; each Windows entry point lives in its own member). Object (member)
   file names inside the archive are free.
4. **Loose objects are requested by exact file name.** tcc loads
   `runmain.o`, `bt-exe.o`, `bt-log.o`, `bt-dll.o`, `bcheck.o` by those names
   from its library path, and `libtcc1.a` by that name.
5. **No identifiers from the TinyCC sources** other than the public/ABI names
   listed in these specs.

## 2. Targets mc builds

`scripts/build.py` builds the runtime for the *host* only (no cross builds).
`runtime_sources(os_name, arch)` supports four host combinations; CI and
releases build three of them:

| Target | Built by CI/release | Notes |
| --- | --- | --- |
| windows x86_64 | yes (`windows-2025`) | PE output, msvcrt.dll |
| linux x86_64 | yes (`ubuntu-latest`) | ELF, glibc |
| macos arm64 | yes (`macos-latest`) | Mach-O, libSystem, leading underscore |
| linux arm64 | no (supported by build.py, not in CI) | ELF, glibc |

(`build.py` would also handle macOS x86_64 through the generic `x86_64` branch,
which adds `libtcc1.c` and `va_list.c`; it is not built anywhere today.)

## 3. Per-target object lists (current state, from `scripts/build.py`)

`COMMON_ARCHIVE` = `stdatomic.c atomic.S builtin.c alloca.S alloca-bt.S tcov.c`
`COMMON_LOOSE` = `runmain.c bt-exe.c bt-log.c bcheck.c`

Legend: **R** = in scope, replace with first-party MIT code; **K** = keep
(already permissively licensed or exception-licensed); **X** = explicit LGPL
header, out of scope (keep); **D** = recommended to defer/keep (see section 6).

### windows x86_64

libtcc1.a members:

| Source | Status | Spec |
| --- | --- | --- |
| stdatomic.c | R | 22-stdatomic.md |
| atomic.S | K (GPL-3+ WITH GCC-exception-3.1) | - |
| builtin.c | R | 21-builtin.md |
| alloca.S | R | 23-alloca.md |
| alloca-bt.S | R (low priority, only with `-b`) | 23-alloca.md |
| tcov.c | R | 27-tcov.md |
| libtcc1.c | K (GPL-2+ with linking exception) | - |
| chkstk.S | R | 14-win-chkstk.md |
| crt1.c, crt1w.c | R | 11-win-crt1-console.md |
| wincrt1.c, wincrt1w.c | R | 12-win-wincrt1-gui.md |
| dllcrt1.c, dllmain.c | R | 13-win-dll.md |
| winex.c | R | 15-win-winex.md |
| (crtinit.c) | R, not a member: textually included by crt1/wincrt1/dllcrt1 | 10-win-crtinit.md |

Loose objects (staged under `lib/`, `.obj` renamed to `.o`): `runmain.o` (R,
26-runmain.md), `bt-exe.o` (D, 28-backtrace.md), `bt-log.o` (R,
28-backtrace.md), `bcheck.o` (X), `bt-dll.o` (R, 28-backtrace.md).

### linux x86_64

libtcc1.a: COMMON_ARCHIVE + `libtcc1.c` (K) + `va_list.c` (R, 20-va_list.md)
+ `dsohandle.c` (R, 24-dsohandle.md).
Loose: COMMON_LOOSE.

### macos arm64

libtcc1.a: COMMON_ARCHIVE + `lib-arm64.c` (K, FSF all-permissive).
Loose: COMMON_LOOSE.

### linux arm64 (not shipped)

libtcc1.a: COMMON_ARCHIVE + `lib-arm64.c` (K) + `armflush.c` (R,
25-armflush.md) + `dsohandle.c` (R).
Loose: COMMON_LOOSE.

### Headers (all targets)

`build.py` stages `mc-runtime/include/` as follows: on Windows it first copies
TinyCC's `win32/include/**` (mingw-w64 derived, public-domain notices), then on
every OS copies every `include/*.h` of TinyCC over it, then `tcclib.h`, then mc's
own `src/runtime/include/**`. Files from TinyCC's `include/`:

| Header | Status | Spec |
| --- | --- | --- |
| stdarg.h, stddef.h, float.h, stdbool.h, stdalign.h, stdnoreturn.h, tgmath.h | R | 30-headers-standard.md |
| tcclib.h (from TinyCC top level) | R | 31-tcclib-h.md |
| tccdefs.h | D: keep (compiler-internal) | 32-tccdefs-h.md |
| stdatomic.h | K (Apache-2.0 WITH LLVM-exception) | - |
| varargs.h | K (public-domain notice; it only emits `#error`) | 30-headers-standard.md section 8 |

## 4. How the compiler finds and uses these pieces (summary)

- Every link (exe/dll, and `-run`) adds `libtcc1.a` as a support library unless
  `-nostdlib` (`tcc_add_runtime` in tccelf.c for ELF/Mach-O;
  `pe_add_runtime` in tccpe.c for PE).
- PE: `pe_add_runtime` chooses the entry symbol and forces it undefined so it
  is pulled from `libtcc1.a` (details in 11/12/13).
- `-run`: `tcc_run` (tccrun.c) registers host symbol `__rt_exit`, sets the run
  entry to `_runmain` and loads `runmain.o`; on PE `pe_add_runtime` replaces
  the run entry with the PE-specific `_run*main` symbol.
- `-bt`: loads `bt-exe.o` (exe output), `bt-log.o` (non-DLL output),
  `bt-dll.o` (PE DLL output) and compiles a small generated constructor /
  destructor pair that calls `__bt_init` / `__bt_exit` (see 28).
- `-b`: additionally loads `bcheck.o` (LGPL, out of scope) and makes `alloca`
  calls go to `__bound_alloca`.
- `-ftest-coverage` (tcc option `-ftest-coverage`, internally "test-coverage"):
  emits a `.tcov` data section and a generated destructor that calls
  `__store_test_coverage` (see 27).
- Code generation calls runtime helpers by fixed name: `__chkstk` and `alloca`
  (Windows x86_64), `alloca` / `__bound_alloca` / `__bound_alloca_nr`,
  `__va_arg` (via a `tccdefs.h` macro, x86_64 SysV), `__atomic_<op>_<N>`
  (tccgen.c `parse_atomic`), plus helpers in the files that are kept
  (`libtcc1.c`, `lib-arm64.c`, `atomic.S`).

## 5. Integrating the new sources into `scripts/build.py`

1. Put the new sources in a first-party directory (suggested:
   `src/runtime/lib/` for C/asm, `src/runtime/include-tcc/` for headers), all
   MIT (or MIT OR Apache-2.0 like the rest of mc) with SPDX headers.
2. `find_source(compiler_dir, name)` currently looks in `<tinycc>/lib` and
   `<tinycc>/win32/lib`. Make it look in the first-party directory first (or
   only, for replaced names) and keep TinyCC as the source for the kept files
   (`atomic.S`, `libtcc1.c`, `lib-arm64.c`, `bcheck.c`, and `bt-exe.c` if
   deferred).
3. Replace the names in `COMMON_ARCHIVE`, `COMMON_LOOSE` and the per-target
   lists in `runtime_sources()` with the new file names. Note that the Windows
   startup split differs from upstream: upstream builds the wide variants by
   re-including the narrow source with `UNICODE` defined; the new code may use
   any file split as long as each entry symbol ends up in its own archive
   member (section 1, rule 3).
4. Loose objects must still be staged under the exact names `runmain.o`,
   `bt-exe.o`, `bt-log.o`, `bt-dll.o`, `bcheck.o` (`self_compile` derives the
   object name from the source stem, so either keep those stems or rename when
   copying).
5. Headers: after copying TinyCC's `include/*.h`, copy the first-party
   replacement headers on top (or skip the replaced TinyCC files), and copy
   the replacement `tcclib.h` instead of `<tinycc>/tcclib.h`. `tccdefs.h` and
   `stdatomic.h` stay from TinyCC. `varargs.h` stays or is dropped.
6. Update `docs/licensing.md` table (b), `THIRD_PARTY_NOTICES`/`licenses/`
   accordingly.

Runtime sources are compiled with these include paths: `-B <tinycc>` (so
`{B}/include` is TinyCC's `include/`, where `tccdefs.h`, `stdarg.h` etc. are
found at runtime-build time), `-I <tinycc>`, `-I <build>/tcc-config`, and on
Windows `-I <tinycc>/win32/include -I <tinycc>/win32/include/winapi`. If the
replacement headers are not placed where the runtime-build `tcc` finds them,
the runtime is built against TinyCC's headers, which is fine (they are only
used at build time, not shipped, if replaced in staging). Prefer building
against the replacement headers so the shipped header set is what is tested.

## 6. Recommendations on scope

- **Replace (small, well specified, high value):** all Windows startup
  objects (in every Windows binary), `chkstk.S`, `winex.c`, `alloca.S`,
  `va_list.c`, `builtin.c`, `stdatomic.c`, `dsohandle.c`, `armflush.c`,
  `runmain.c` (only `-run`, nothing distributed, but cheap), `tcov.c`,
  `bt-log.c`, `bt-dll.c`, `alloca-bt.S`, and the standard headers.
- **Keep `bcheck.c`** (explicit LGPL header, ~2300 lines, only with `-b`).
  Programs built with `-b` stay LGPL-encumbered; document this.
- **Defer `bt-exe.c`.** It is the whole backtrace engine of `tccrun.c`
  (stabs and DWARF line-table decoding, signal/exception handlers, stack
  walking) compiled into the program. It is used only for executables linked
  with `-bt`; `mc test` uses `-bt` only together with `-run` (in-process, the
  engine lives in mc itself, nothing distributed). A clean-room replacement
  is possible from the interface spec in 28-backtrace.md plus the public
  DWARF/stabs documents, but it is the largest single item and needs care to
  stay in sync with the compiler's `__rt_info` layout. Recommended: document
  that `-bt` executables include LGPL code (like `-b`), and schedule the
  replacement separately if wanted.
- **Keep `tccdefs.h`.** It is compiler-internal (see 32-tccdefs-h.md):
  replacing it means re-deriving tcc's code-generation contracts, and what it
  contributes to user programs is macro expansions, typedefs and declarations,
  which LGPL-2.1 section 5 lets programs use without restriction.

## 7. Public references the implementer may consult

Do not consult TinyCC sources. These are fine:

- ISO/IEC 9899:1999 (C99) and ISO/IEC 9899:2011 (C11); the final public
  drafts N1256 (C99+TC3) and N1570 (C11) are freely available. Relevant:
  5.2.4.2.2 (float.h), 7.15/7.16 (stdarg), 7.16/7.18 (stdbool), 7.17/7.19
  (stddef), 7.15 (C11 stdalign), 7.23 (C11 stdnoreturn), 7.22/7.25 (tgmath),
  7.20.4.2/7.22.4.2 (atexit), 7.20.4.3/7.22.4.4 (exit), Annex F (IEC 60559).
- System V Application Binary Interface, AMD64 Architecture Processor
  Supplement (psABI), sections 3.2.3 (parameter passing, classification) and
  3.5.7 (variable argument lists, `va_list` layout and the `va_arg`
  algorithm).
- Procedure Call Standard for the Arm 64-bit Architecture (AAPCS64), and
  Apple's "Writing ARM64 code for Apple platforms" (variadic arguments differ
  on Apple).
- Arm Architecture Reference Manual for A-profile (A64 encodings, `CTR_EL0`,
  `DC CVAU`, `IC IVAU`, `DSB`, `ISB`).
- Microsoft Learn: "x64 calling convention", "x64 stack usage" (stack probes,
  `__chkstk`), "PE Format" (entry point, subsystem), "DllMain entry point",
  "WinMain application entry point", `GetStartupInfo`, `GetCommandLine`,
  `GetModuleHandle`, `SetUnhandledExceptionFilter`,
  `AddVectoredExceptionHandler`, `GetProcAddress`, `LockFileEx`,
  `VirtualQuery`, `__faststorefence` intrinsic, and the CRT reference pages
  for `__getmainargs`/`__wgetmainargs`, `__set_app_type`, `_controlfp`,
  `_XcptFilter`, `__argc`/`__argv`/`__wargv`, `_environ`/`_wenviron`,
  `_dowildcard` (mingw), `exit`, `atexit`.
- GCC manual: "Other Built-in Functions" (`__builtin_ffs`, `clz`, `ctz`,
  `clrsb`, `popcount`, `parity`), "Built-in Functions for Memory Model Aware
  Atomic Operations" (`__atomic_*`), the GCC libatomic ABI
  (`__atomic_<op>_<N>` naming), `__clear_cache`, and gcov's text output
  format (for 27-tcov).
- ELF gABI and the Itanium C++ ABI section on `__dso_handle` /
  `__cxa_atexit`; glibc manual on `atexit`/`on_exit`.
- DWARF Debugging Information Format v2 to v5 (section 6.2, line number
  information), and the stabs documentation (GNU "The 'stabs' debug format")
  if bt-exe is ever replaced.
- The C sources of mc itself (`src/**`, MIT OR Apache-2.0) and the mc test
  suite (`tests/`).

## 8. Index of names the implementation must match exactly

Object-level names (add one `_` on macOS for C-defined symbols; asm must do it
itself under `__leading_underscore`).

| Name | Kind | Defined by (new) | Referenced by | Spec |
| --- | --- | --- | --- | --- |
| `_start`, `_wstart`, `_winstart`, `_wwinstart`, `_dllstart` | PE entry points | Windows startup members | tccpe.c `pe_add_runtime` | 11, 12, 13 |
| `_runmain`, `_runwmain`, `_runwinmain`, `_runwwinmain` | `-run` entries (Windows) | Windows startup members | tccpe.c, tccrun.c | 11, 12 |
| `_runmain` | `-run` entry (Linux/macOS) | runmain.o | tccrun.c `tcc_run` | 26 |
| `DllMain` (default) | function | separate libtcc1.a member | `_dllstart` | 13 |
| `main`, `wmain`, `WinMain`, `wWinMain` | user entry points | user | startup code; tccpe.c detection | 11, 12 |
| `_dowildcard` | overridable `int` | Windows console startup | user code (optional) | 11 |
| `__init_array_start/end`, `__fini_array_start/end` | linker-defined | tcc linker | startup code, runmain.o | 10, 26 |
| `__run_on_exit` | function | runmain.o | Windows `-run` entries | 11, 26 |
| `__rt_exit` | function (host) | tcc in mc | runmain.o `exit` | 26 |
| `exit`, `atexit`, `on_exit` | overrides in `-run` | runmain.o | user code | 26 |
| `__chkstk` | asm helper, custom contract | chkstk member | x86_64-gen.c prologue | 14 |
| `alloca` | asm helper | alloca member | user code, x86_64-gen.c (Windows VLAs) | 23 |
| `__bound_alloca`, `__bound_alloca_nr` | asm helpers | alloca-bt member | `-b` code | 23 |
| `__bound_new_region` | import | bcheck.o (kept) | alloca-bt | 23 |
| `__faststorefence` | function | winex member | Windows headers (`MemoryBarrier`) | 15 |
| `__va_arg` | function | va_list member | `tccdefs.h` `va_arg` macro | 20 |
| `__builtin_{ffs,clz,ctz,clrsb,popcount,parity}{,l,ll}` | functions | builtin member | user code via `tccdefs.h` declarations | 21 |
| `__atomic_<op>_{1,2,4,8}`, `__atomic_is_lock_free` | functions | stdatomic member | tccgen.c atomic builtins, `stdatomic.h` | 22 |
| `__dso_handle` | hidden data | dsohandle member | glibc `libc_nonshared.a` | 24 |
| `__clear_cache` | function | armflush member | user code | 25 |
| `__store_test_coverage`, `__tcov_data` | function / compiler-local data | tcov member / compiler | generated destructor | 27 |
| `tcc_backtrace`, `_tcc_backtrace` | functions | bt-log.o / bt-exe.o or host | user code / bt-log.o | 28 |
| `__bt_init`, `__bt_exit`, `__bt_init_dll`, `__rt_info` | functions / compiler data | bt-exe.o, bt-dll.o / compiler | generated constructor | 28 |
| `__bound_*` (29 names in 28 section 3.2) | forwarding stubs | bt-dll.o | DLL code built with `-b` | 28 |
| `libtcc1.a`, `runmain.o`, `bt-exe.o`, `bt-log.o`, `bt-dll.o`, `bcheck.o` | file names | build.py staging | tcc `tcc_add_support` | 00 |
