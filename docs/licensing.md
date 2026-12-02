# Licensing

This page records which licenses apply to what mc ships, what each release
does to comply, and what applies to programs compiled with mc. It is an
engineering audit, not legal advice: items marked **Review** need a decision
from the maintainer or a lawyer.

## First-party code

Everything in this repository except `licenses/third-party/` is
`MIT OR Apache-2.0` ([LICENSE-MIT](../LICENSE-MIT),
[LICENSE-APACHE](../LICENSE-APACHE)). That includes the CLI, the `src/`
packages, the runtime support code in `src/runtime/lib/` (startup objects,
`__chkstk`, `alloca`, `__va_arg`, builtins, atomics, `runmain.o`, coverage
and backtrace helpers), the runtime headers in `src/runtime/include/` (the
standard `stdarg.h`, `stddef.h`, `float.h`, `stdbool.h`, `stdalign.h`,
`stdnoreturn.h`, `tgmath.h`, plus `<mc/test.h>` and `mc/test_main.c`) and
the VS Code extension. The runtime code and headers were written as a
clean-room reimplementation from a written interface specification, without
access to the TinyCC files they replace. The runtime's `sys/cdefs.h` (a shim
in front of the C library's header, not a TinyCC replacement) is also
first-party.

## Audit

Audited against TinyCC commit `da44b601fa08646b3dd06a0b7aff03dcbb958de2`
(nightconcept/tinycc `mc` branch, `build.zig.zon` hash
`N-V-__8AAO09RgB1lnVFXGTlWdy_VkdQiv0BL2Tw733FsEqg`, VERSION `0.9.28rc`),
zig-toml `8685923e`, and Zig 0.16.0. The current pin, commit
`e54ac521a162765377daea449a754011a62d2225` (fork branch `dev/0.1.0`, hash
`N-V-__8AANAIRwCJgwor8QOPYpQqHecFUMqRlyqE1-E7_Eqp`), merges upstream `mob`
up to `79ba9908` (2026-12-02) and keeps the fork's own changes on top: the
macOS include-order fix in `src/libtcc.c`, the aarch64 compare-exchange in
`src/lib/atomic.S` taking its memory order from the success-order argument,
and the LGPL-2.1 §2(a) change notices on modified files (see
[Fork changes](#fork-changes)). The fork's earlier `PT_GNU_STACK` change to
`src/tccelf.c` was dropped in favour of upstream's own (`772dc70d`), so
`tccelf.c` is unmodified again. Re-audited on 2026-12-02 for that merge:
upstream added no runtime file. Of the runtime pieces in (b), it changed
`lib/bcheck.c` (LGPL-2.1 header unchanged), `lib/bt-exe.c` (no header of its
own; it compiles `src/tccrun.c`, which keeps its LGPL-2.1 header; mc no
longer ships it, its `bt-exe.o` is first-party now) and
`include/stdatomic.h` (Apache-2.0 WITH LLVM-exception header unchanged);
`lib/va_list.c` also changed but mc does not ship it. `libtcc1.c`,
`atomic.S`, `lib-arm64.c`, `tccdefs.h` and `win32/include/**` are unchanged,
so the rows below still hold. Paths in the TinyCC rows are relative to
the TinyCC repository root. A file is listed as "no header" when it has no
license notice of its own. Those files fall under the project-wide license
in `src/COPYING` (LGPL-2.1). The TinyCC file headers say "version 2 of the
License, or (at your option) any later version" and ship the 2.1 text, so
this page writes LGPL-2.1-or-later. Re-check these rows after
`just update-tinycc`.

### Fork changes

nightconcept/tinycc moves the upstream tree under `src/` and changes the
files below relative to upstream `mob` (merge-base `79ba9908`, checked
against the pinned commit). LGPL-2.1 §2(a) asks a modified file to carry a
prominent notice that it was changed and when. Each file has a short comment
right after its license header (for the Makefiles and `configure`, at the
end of the opening comment block) of the form:

```c
/* Modified for mc (ModC) by nightconcept; see git history.
   Changes: <one line>.
   Dates: <YYYY-MM-DD or range>. */
```

| File (fork path) | Change recorded in the notice | Dates |
| --- | --- | --- |
| `src/libtcc.c` | macOS SDK paths are added before the object/preprocess early returns in `tcc_set_output_type()` | 2026-07-19 |
| `src/tcc.c` | `main()` can be renamed with `-DTCC_MAIN=<name>` so tcc can be linked into another program | 2026-07-19 |
| `src/arm64-gen.c` (FSF all-permissive) | Mach-O: thread-local variables are a compile error (tcc has no TLV support) | 2026-12-02 |
| `src/lib/atomic.S` (GPL-3.0-or-later WITH GCC-exception-3.1) | aarch64 `__atomic_compare_exchange_N` reads the success order from w4 (tcc passes the weak flag in w3) | 2026-12-02 |
| `src/tccmacho.c` | `tcc_add_macos_sdkpath()` finds the SDK via `$SDKROOT` or `xcrun` and adds its include and lib paths | 2026-07-19 |
| `src/win32/include/_mingw.h` | `__LONG32` and `__MSABI_LONG()` as in mingw-w64 | 2026-08-04 |
| `src/win32/include/winapi/shellapi.h` | `HDROP` and the `DragQueryFile`/`DragAcceptFiles` API | 2026-08-04 |
| `src/win32/include/winapi/winnt.h` | `_WIN32_WINNT_*` version constants | 2026-08-04 |
| `src/win32/include/winapi/winuser.h` | `MAPVK_*` and flattened `MONITORINFOEXA/W` as in mingw-w64 | 2026-08-04 |
| `src/Makefile` | `ztcc` build targets; `$(TOPSRC)/tcc.c` in the coverage/sanitizer targets | 2026-07-19 to 2026-07-22 |
| `src/tests/Makefile` | `VPATH` adjusted for the move under `src/` | 2026-07-19 |
| `src/configure` | on macOS, only auto-detect `cc` when `--cc`/`CC` was not given | 2026-07-19 |

The four `win32/include` headers are public domain (mingw-w64 / "not
copyrighted"), not LGPL; they carry the notice anyway. Other upstream files
the fork touches but that are not part of the library get no notice:
`src/RELICENSING` (adds the fork author to the relicensing list),
`.gitignore` and `.github/workflows/build.yml` (paths moved under `src/`),
and `COPYING`, moved verbatim to `LICENSE` and copied to `src/COPYING`.
Files the fork adds (`ztcc.zig`, `scripts/*.py`, `bench/**`, `justfile`,
`mise.toml`, `lefthook.yml`, docs and CI) are not compiled into the tcc that
mc builds and have no license headers of their own. The fork's `README.md`
puts the whole repository under LGPL-2.1 (`LICENSE`).

### (a) Inside the shipped `mc` binary

| Component | License | Source |
| --- | --- | --- |
| TinyCC compiler + libtcc (unity build of `tcc.c`, which includes `libtcc.c`, `tccpp.c`, `tccgen.c`, `tccelf.c`, `tccrun.c`, `tccpe.c`/`tccmacho.c` and the x86_64/arm64 backends), statically linked | LGPL-2.1-or-later | `src/tcc.c`, `src/libtcc.c` headers; `src/COPYING`; `src/README` "License" |
| Embedded runtime tarball (`mc-runtime.tar`): runtime objects and headers (mc's own plus the TinyCC pieces listed in (b)), extracted at first run | See (b): it is the same material | `scripts/build.py` |
| zig-toml | MIT | `LICENSE` in the zig-toml package |
| Zig standard library and compiler_rt (always linked by Zig) | MIT (compiler_rt includes code from LLVM compiler-rt: Apache-2.0 WITH LLVM-exception, which needs no attribution in object form) | Zig `LICENSE` |
| mingw-w64 CRT startup/support code (Windows only, linked by `zig build-exe -lc`) | ZPL-2.1, with some parts public domain/BSD | Zig `lib/libc/mingw/COPYING` |
| glibc start files and `libc_nonshared` (Linux only); glibc itself is loaded dynamically from the host | LGPL-2.1-or-later with a linking exception ("unlimited permission to link the compiled version") | Zig `lib/libc/glibc/` file headers |
| macOS `libSystem` | Dynamic, from the host OS (not shipped) | |

The clang-format and clang-tidy binaries that `mc fmt`, `mc lint` and
`mc lsp` formatting call are found on the user's machine and are not shipped.

### (b) Inside programs compiled with mc

tcc links `libtcc1.a` into every executable and DLL it produces. A static
archive contributes only the members a program references, so most members
show up only when a program uses the feature. Most of the runtime is mc's
own code (first rows); the rest is TinyCC's. TinyCC paths are relative to
the TinyCC repository root, first-party paths to this repository.

| Runtime piece | License | Linked into a user program when |
| --- | --- | --- |
| `src/runtime/lib/win32/console-*.c`, `gui-*.c`, `dll-start.c`, `dll-main.c`, `ctors.h` (startup code and constructor/destructor runner, in `libtcc1.a`; replace TinyCC's `win32/lib/crt1.c`, `crt1w.c`, `wincrt1.c`, `wincrt1w.c`, `dllcrt1.c`, `dllmain.c`, `crtinit.c`) | MIT OR Apache-2.0 (first-party) | **every Windows .exe/.dll** (tcc pulls the entry symbol from `libtcc1.a`, `src/tccpe.c`) |
| `src/runtime/lib/win32/stack-probe.S` (`__chkstk`), `win32/fence.c` (`__faststorefence`) | MIT OR Apache-2.0 (first-party) | Windows: functions with frames of 4 KiB or more; `MemoryBarrier()` |
| `src/runtime/lib/stackalloc.S` (`alloca`) | MIT OR Apache-2.0 (first-party) | `alloca()` calls; on Windows also every variable-length array |
| `src/runtime/lib/sysv-va-arg.c` (`__va_arg`) | MIT OR Apache-2.0 (first-party) | x86_64 Linux/macOS programs that use `va_arg` |
| `src/runtime/lib/bitops.c`, `atomic-rmw.c`, `dso-handle.c`, `clear-cache.c` | MIT OR Apache-2.0 (first-party) | `__builtin_*` bit ops; atomic read-modify-write operations; `__dso_handle` in every Linux program or shared object that calls `atexit` (glibc's `libc_nonshared.a` references it); `__clear_cache` (arm64 Linux) |
| `src/runtime/lib/coverage.c` (`__store_test_coverage`) | MIT OR Apache-2.0 (first-party) | only with `-ftest-coverage` |
| `src/runtime/lib/stackalloc-bound.S` (`__bound_alloca`) | MIT OR Apache-2.0 (first-party) | only with `-b` |
| `src/runtime/lib/bt-log.c` (`bt-log.o`), `win32/bt-dll.c` (`bt-dll.o`) | MIT OR Apache-2.0 (first-party) | with `-bt`/`-b`: `bt-log.o` in executables, `bt-dll.o` in Windows DLLs |
| `src/runtime/lib/bt-exe.c` with `bt/*` (`bt-exe.o`, the backtrace engine; replaces TinyCC's `lib/bt-exe.c`, which compiled `src/tccrun.c`) | MIT OR Apache-2.0 (first-party) | executables linked with `-bt` (or `-b`); not used by `mc run`/`mc test`, whose in-memory backtraces come from the tcc inside `mc` |
| `src/runtime/lib/runmain.c` (`runmain.o`) | MIT OR Apache-2.0 (first-party) | only `mc run`/`mc test`/`-run`: runs in memory, nothing is distributed |
| `lib/libtcc1.c` | GPL-2.0-or-later **with linking exception** (libgcc style) | long long / float conversion helpers (x86_64) |
| `lib/atomic.S` (from GCC libatomic) | GPL-3.0-or-later **WITH GCC-exception-3.1** | atomic loads, stores and compare-exchange (`<stdatomic.h>` and the `__atomic_*` builtins) |
| `lib/lib-arm64.c` | FSF all-permissive | arm64 (macOS/Linux) helpers |
| `lib/bcheck.c` (`bcheck.o`) | LGPL-2.1 (explicit header) | only with `-b` (bounds checking) |
| `include/tccdefs.h` | no header, so LGPL-2.1 | included into every translation unit: macros, typedefs and declarations only (see below) |
| `include/stdatomic.h` (derived from clang) | Apache-2.0 WITH LLVM-exception | macros and declarations |
| `include/varargs.h`, `win32/include/**` (mingw-w64 headers) | public domain ("no copyright assigned") | Windows headers |
| `win32/include/tcc/tcc_libm.h` (included by Windows `math.h`) | musl MIT for the marked part, rest no header, so LGPL-2.1 | Windows: inline math functions are compiled into programs that call them |
| `src/runtime/include/*.h` (`stdarg.h`, `stddef.h`, `float.h`, `stdbool.h`, `stdalign.h`, `stdnoreturn.h`, `tgmath.h`; staged over TinyCC's copies) and `src/runtime/include/mc/*` | MIT OR Apache-2.0 (first-party) | standard headers; `<mc/test.h>` test runners |
| `src/runtime/include/sys/cdefs.h` | MIT OR Apache-2.0 (first-party) | preprocessor shim in front of the C library's `<sys/cdefs.h>`, no code |

TinyCC's `tcclib.h` is no longer shipped (nothing in mc used it).

`win32/lib/*.def` are not shipped: tcc reads import tables from the system
DLLs.

`src/RELICENSING` in TinyCC records most contributors agreeing to relicense
their TinyCC contributions under MIT. It does not change any file's license
and some contributors are missing or said no (`arm-gen.c`, `tcccoff.c`,
`c67-gen.c`, `tiny_libmaker.c`, none of which mc builds), so this audit
treats TinyCC as LGPL throughout.

### (c) The VS Code extension (`editors/vscode/`)

`dist/extension.js` bundles these npm packages (the esbuild metafile's
inputs, as of `package-lock.json`): `vscode-languageclient` 12.0.0,
`vscode-jsonrpc` 10.0.2, `vscode-languageserver-protocol` 3.18.7,
`vscode-languageserver-types` 3.18.6, `vscode-languageserver-textdocument`
1.0.16, `balanced-match` 4.0.4 and `brace-expansion` 5.1.2 (all MIT),
`semver` 7.8.6 (ISC), and `minimatch` 11.0.10 and
`@isaacs/nonrecursive-glob-match` 1.1.0 (BlueOak-1.0.0). Their licenses
require the notices to accompany the bundle, so the `.vsix` ships
`THIRD_PARTY_NOTICES.txt` next to the extension's own `LICENSE`. It lists each
package's name, version and license with the full text of its `LICENSE*`
(and the Microsoft `thirdpartynotices.txt` files the `vscode-*` packages
carry).

`esbuild.mjs` writes the bundle's metafile to `dist/meta.json`, and
`editors/vscode/scripts/notices.mjs` (`npm run notices`) builds the notices
file from the packages that appear in it, reading from `node_modules`.
`npm run check-notices` fails if the committed file differs from what the
current bundle needs. CI runs it after the build, and `vscode:prepublish`
runs it before `vsce package`, so a dependency change that is not followed
by `npm run notices` breaks the build. The CI `.vsix` is a build artifact
and is not a release asset today.

## What each release ships (LGPL-2.1 compliance for `mc`)

mc links TinyCC statically, so it is a "work based on the Library" under
LGPL-2.1 §5–6. The approach chosen is **§6(a) with §6(d)**: ship the
complete source of the work and of the library, together with its build
scripts, from the same place as the binaries.

- Every release zip contains `mc`/`mc.exe`, `LICENSE-MIT`, `LICENSE-APACHE`
  and `THIRD_PARTY_NOTICES`. `THIRD_PARTY_NOTICES` is generated by
  `scripts/notices.py`. It holds the component summary and the full texts of:
  LGPL-2.1 (read from the pinned TinyCC `src/COPYING`), GPL-2.0, GPL-3.0, GCC
  Runtime Library Exception 3.1, the LLVM exception, musl MIT, zig-toml MIT
  (read from the pinned package), Zig MIT and mingw-w64 ZPL-2.1. Texts that no
  pinned dependency carries are checked in under `licenses/third-party/`.
- Each release has `tinycc-src-<commit>.tar.gz` attached. It contains the
  exact TinyCC tree compiled into the binaries, laid out as
  `zig-pkg/<hash>/`, plus `TINYCC-SOURCE.txt` with the URL, commit and
  package hash. `scripts/package.py --source` writes it. Because
  `build.zig.zon` pins a branch tarball by content hash, the script names
  the archive by commit only after confirming that the branch head's tarball
  hashes to the pinned value (`zig fetch`). Otherwise it names the archive by
  package hash. Either way, the contents are the exact source that was built.
- The release notes link to this page and name the source asset. The mc
  source is the tag's source archive, which GitHub attaches to every release.
- Wiring: `.github/workflows/release.yml` runs `package.py --source` in the
  linux-x64 job. It uploads the license files and the source archive as the
  `mc-legal` artifact. The release job adds the license files to all three
  zips and attaches the source archive.

### Relinking mc against a modified TinyCC

LGPL-2.1 §6 requires that users can relink the work with a modified
library. mc is fully open source, so the relinking path is a rebuild from
source:

1. Get the mc source for the release: the tag's "Source code" archive, or
   `git clone --branch v<version> https://github.com/nightconcept/mc`.
2. Download `tinycc-src-<commit>.tar.gz` from the same release and extract
   it at the root of the mc tree. This creates `zig-pkg/<hash>/`, which
   `scripts/_env.py` uses as-is without fetching.
3. Modify the TinyCC sources under `zig-pkg/<hash>/src/`. You can also put
   your own TinyCC tree with the same layout there, or point `build.zig.zon`
   at your fork with `zig fetch --save=tinycc <url>`.
4. Install the pinned tools (`mise install`: Zig 0.16.0, Python 3.12) and run
   `python scripts/build.py --cpu baseline`. `build/mc` now contains your
   TinyCC, with its runtime rebuilt and re-embedded.

Steps 2 to 4 were verified on Windows on 2026-12-01: tinycc was extracted
into a clean `git archive` of the tree, `src/tcc.c` was edited, and
`build.py` built `mc.exe` without fetching TinyCC.

**Review:** confirm that this approach (complete corresponding source plus
build scripts at the same download location, with no separate object files
and no written offer) satisfies LGPL-2.1 §6 for your distribution channels.
If binaries are ever redistributed somewhere other than the GitHub release
(package managers, installers), each channel must carry the notices and
offer the same source.

## Obligations for programs compiled with mc

Compiling with mc puts no license on your source code. The license question
is only about the runtime pieces from table (b) that end up in your binary:

- mc's own runtime (startup code, `__chkstk`, `alloca`, `__va_arg`, the bit
  builtins, atomic helpers, `__dso_handle`, the coverage writer, `bt-log.o`,
  `bt-dll.o`, the `bt-exe.o` backtrace engine) is MIT OR Apache-2.0, like
  the rest of mc. That covers everything a program built without `-b`
  (with or without `-bt`) gets from the runtime objects, apart from the
  exception-licensed files in the next point.
- `libtcc1.c` (linking exception), `atomic.S` (GCC Runtime Library
  Exception) and `lib-arm64.c` (permissive) impose no conditions on the
  programs they are linked into.
- Headers contribute macros, typedefs and declarations. LGPL-2.1 §5 lets
  programs use such header material without restriction (also small inline
  functions up to ten lines); this is what `tccdefs.h`, the one TinyCC
  header without its own license that every program still includes,
  contributes. `stdatomic.h`'s LLVM exception waives attribution for
  compiled output. The standard headers (`stdarg.h`, `stddef.h`,
  `float.h`, ...) are mc's own.
- **Review: `-b` executables.** Bounds checking (`-b`) links TinyCC's
  `bcheck.o`, which is LGPL-2.1 without a linking exception, so a binary
  distributed with it statically linked carries LGPL-2.1 §6 duties (ship
  the LGPL notice and let recipients relink, for example by providing the
  program's object files). These are debugging builds; release builds
  without `-b` do not contain it. `-bt` alone links no TinyCC code: the
  backtrace engine `bt-exe.o` is mc's own clean-room replacement, written
  from a specification by an implementer who did not see TinyCC's sources
  (record: [cleanroom/bounds-backtrace](cleanroom/bounds-backtrace/README.md)).
  A DLL built with `-bt`/`-b` gets only mc's `bt-dll.o` and uses the engine
  (and checker) in the executable that loads it. `mc run` and `mc test` use
  `-bt` in memory only, with the engine inside `mc`, so nothing is
  distributed.
- **Review: Windows `tcc_libm.h`.** Programs that call the math functions it
  implements inline get compiled musl-derived code, whose MIT license asks
  for its notice in copies of "substantial portions". Code that is not from
  musl in that header has no license header of its own.
- Programs link the host C library (glibc/macOS libSystem dynamically,
  `msvcrt.dll` on Windows). mc does not ship it, and its terms are the
  platform's.
- `mc run` and `mc test` run programs in memory and distribute nothing.

## Open items

- **Review:** the LGPL runtime object that remains, `bcheck.o`, linked only
  with `-b` (above): replace it (a clean-room specification exists; `bt-exe.o`
  was replaced from the same set) or get an exception from the TinyCC
  authors.
- **Review:** the §6(a)+(d) source-offer approach for the `mc` binary (above).
- **Review:** files the TinyCC fork adds (`ztcc.zig`, `scripts/*.py`,
  `bench/**`) have no license header. The fork's README puts the repository
  under LGPL-2.1. Decide whether that build glue should say so per file or
  be MIT OR Apache-2.0 like mc. None of it is compiled into mc.
- glibc's `LICENSES` notices file is not included in `THIRD_PARTY_NOTICES`.
  The glibc pieces Zig links into the Linux `mc` (start files) are LGPL with
  the unlimited-link exception, so the BSD-style notices in that file should
  not apply. Re-check this if the Linux link mode changes (for example to
  static glibc or musl).
