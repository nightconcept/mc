# Existing C libraries mc could adopt

Status: research, 2026-12-02. Nothing here is decided. The std library and
the registry are still open ([002](002-mc-stdlib.md), [003](003-mc-registry.md));
this note only records what already exists, how it behaves under mc's
TinyCC, and what adopting it would take. Questions for the maintainer are
collected under [Questions](#questions).

## Goal

002 proposes a small `std` package written from scratch. Before writing
anything, it is worth knowing which C "standard library"-style libraries
people already use, whether they compile and run under mc (TinyCC, the
Windows `msvcrt.dll` CRT, XP-era Win32 headers), whether their licenses fit
a permissive default, and how they would get into an mc project: vendored
into `std`, wrapped as packages, or only recommended.

## Summary

- **Most popular libraries work under mc unchanged.** 50 libraries were
  compiled with the mc built from this branch and run with a small
  program each. On Windows, 37 built and ran correctly with no changes to
  the library and no tcc workaround, 7 more with a one-line workaround, and
  5 failed (one is POSIX-only). On Linux (WSL Debian) the counts were 43, 3
  and 3. 18 of the top candidates also pass under mc's bounds checker
  (`-b`) on Windows. See the [test log](#appendix-test-log).
- **The failures come from a short list of tcc and mc gaps, not from the
  libraries.** The same gaps keep showing up: tcc does not predefine
  `__GNUC__`; Windows headers define `_M_X64` but tcc has none of the MSVC
  intrinsics that libraries then expect (`_umul128`, `_Interlocked*`,
  `<intrin.h>`); the runtime lacks `_alloca` and `strtoumax`; there is no
  `mmsystem.h`/`mswsock.h`/`timezoneapi.h`; `#pragma comment(lib, "x.lib")`
  fails; there is no `__int128`, no `u""`/`U""` literals and no `__sync_*`
  builtins; and a VLA parameter sized by `*p` is rejected. Each one has a
  workaround, and most could be fixed once in mc's runtime or headers (see
  [tcc and mc gaps](#tcc-and-mc-gaps-found)).
- **Windows UTF-8 paths are the weak spot of almost everything.** Libraries
  that do file I/O through `fopen` or `*A` Win32 calls break non-ASCII
  paths under msvcrt. `nob.h` wrote `café.txt` as `cafÃ©.txt`. Of the
  tested libraries, only `subprocess.h` (process spawn), zpl and libuv
  convert UTF-8 to UTF-16 properly, and the last two do not build under tcc
  on Windows. Of 002's modules, `fs` and `os` are the ones existing
  libraries cover least well.
- **No existing library matches 002's API style.** None takes a
  `std_alloc *` per call, and few return error codes. Containers use
  global `realloc` macros (stb_ds, STC, klib) or an allocator struct
  (yyjson, tidwall `hashmap.c`). Adopting a library as-is means its style
  sits next to std's, not inside it.
- **Upstream repositories cannot be `mc add`ed directly.** mc packages need
  an `mc.toml` at the repository root, and no surveyed library has one.
  Adoption therefore needs a wrapper: a fork with an added `mc.toml`, a
  repackaging repo, or an upstream PR. Both the fork and the repackaged
  header-only shape worked end to end (`mc add`, `mc.lock`, `mc build`,
  `mc run`). A git-submodule wrapper does not work, because submodules are
  not fetched.
- **Licensing is mostly clean, with two kinds of exception.** The strong
  candidates are MIT, BSD-2/3, ISC or Zlib. The LGPL/GPL options
  (GLib, gnulib, Collections-C) are out for a permissive default. Several
  favourites (sheredom's headers, wyhash, tiny-regex-c, skeeto/getopt) are
  Unlicense **only**, with no fallback license, which some companies cannot
  accept.

## Method

- **mc under test:** this branch (`wip/stdsurvey`, based on `b907ea0`),
  `mc 0.1.0 (tcc 0.9.28rc)`, built with `python scripts/build.py` on
  Windows 11 x64 and in WSL Debian x64. macOS was not tested.
- **Sources:** each library was shallow-cloned into its own directory
  outside the repo. No library build script, CMake file or configure step
  was run. Library sources were passed straight to
  `mc build <flags> -I<lib> t.c <lib .c files> -o t.exe`, and the result
  was run. Exact commits are in the [appendix](#appendix-test-log).
- **Test programs:** each test is 10 to 30 lines that use the library's main
  features (push 1000 items and look one up, parse and re-serialize JSON,
  compress and round-trip, spawn a child and read its stdout, four threads
  incrementing a counter under a mutex, ...) and exit non-zero on a
  wrong result. Hash outputs (xxHash, wyhash) were checked against the same
  program compiled with `zig cc` (clang).
- **Default mode:** C99. That is what tcc does without `-std=c11`, and
  project-mode `mc build` cannot pass `-std` today (002, "Current state").
  `-std=c11` was tried only where a library asks for it.
- **Signals:** stars, last push and last release come from the GitHub API on
  2026-12-02. They are rough adoption signals, not quality measures.
- The test programs, the harness and the downloaded code are not committed.

## tcc and mc gaps found

These issues explain every failure in the tables below. "Fix in mc" is a
place a fix could go, not a decision.

| Gap | Effect | Hit | Workaround used | Possible fix in mc |
| --- | --- | --- | --- | --- |
| tcc does not define `__GNUC__` | Libraries switch off `typeof`, `__builtin_expect`, `__int128` paths and pick slower or less flexible ones | stb_ds (rvalue keys need `typeof`), wyhash, xxHash | Use lvalue keys in `hmput`/`hmget`; the portable paths are correct | None needed; document it. Defining `__GNUC__` would enable code paths tcc cannot compile |
| Windows headers define `_M_X64`, but tcc has no MSVC intrinsics or `<intrin.h>` | Code that checks `_M_X64` (or `_WIN32` alone) calls `_umul128`, `_InterlockedExchangeAdd`, `__m128i` and fails to compile or link | xxHash (default build), thread.h, zpl | xxHash: `-DXXH_VECTOR=0` plus a 10-line `_umul128` | A small `<intrin.h>` in mc's runtime headers with portable inline versions of the common intrinsics |
| No `_alloca` symbol (only `alloca`) | Link error | sheredom `subprocess.h` on Windows | `-D_alloca=alloca` | Alias `_alloca` in the runtime (`stackalloc.S`) or `malloc.h` |
| `strtoumax` missing (msvcrt does not export it) | Link error | sheredom `json.h` on Windows | `-Dstrtoumax=_strtoui64` | Inline `strtoumax`/`strtoimax` in `inttypes.h` |
| No `mmsystem.h`, `mswsock.h`, `timezoneapi.h` in tcc's Win32 headers | Include errors | thread.h, libuv, zpl | Declare `TIMECAPS` and friends by hand | Add headers to the tinycc fork as needed (mingw-w64, public domain) |
| `#pragma comment(lib, "winmm.lib")` looks for a library literally named `winmm.lib` | Link error | thread.h | `tcc -impdef winmm.dll -o winmm.lib.def` | Strip a trailing `.lib` in tcc's pragma handling (fork change) |
| Windows detected by `_MSC_VER`/`__MINGW32__` | `#error Unsupported platform` | utest.h | `-D__MINGW32__` | None; upstream issue |
| No `__int128` | Libraries fall back to 64-bit pieces (works) or fail | wyhash and xxHash (fallbacks work) | None needed | Known tcc limitation |
| No `u""`/`U""` string literals (C11) | Compile error even with `-std=c11` | CC (Convenient Containers) | None | tcc parser change |
| VLA parameter sized by a dereference, `f(size_t *n, char *p[*n])` | "size of variable length array should be an integer" | µnit (both OSes) | None without editing the source | tcc bug; minimal repro is that one line |
| No `__sync_*` legacy builtins on Linux | Link errors | thread.h | None | Runtime could add them next to `atomic-rmw.c` |
| msvcrt formats `%g` exponents with three digits | cJSON prints `1e+020` on Windows, `1e+20` on Linux | cJSON | None (still valid JSON) | std's own formatting (002 `fmt`) avoids this |
| msvcrt `fopen` and `*A` Win32 calls use the ANSI code page | UTF-8 file names are corrupted | nob.h, tronkko dirent | None | std `fs` with UTF-16 calls (002) |
| Project mode has no `c_standard` and no per-package flags or defines | C11-only libraries and libraries that need `-D` knobs cannot be built as packages | Verstable (C11 hash inference), any library that needs a config define | Compile in raw `mc build` mode | 002 step 1 (forward `build.c_standard`); maybe `[package].defines` |

On Linux the only other change was adding `-lm` for libraries that call
`<math.h>` (STC, cJSON, parson). That is normal C behaviour, not a tcc
issue.

## Results by area

Columns: **tcc** gives the Windows / Linux result: *pass* means built and
ran correctly as-is, *pass\** means it needed a workaround from the table
above, *fail* means it did not build, and *untested* means no test was run.
**Windows** describes the library's own Windows support (UTF-8 paths, Win32
API use). **Fit** is fit with 002's goals and style.

### Strings and builders

| Candidate | License | Form | tcc | Windows | Maintenance | Fit |
| --- | --- | --- | --- | --- | --- | --- |
| [sds](https://github.com/antirez/sds) | BSD-2-Clause | `sds.c`/`.h` | pass / pass | n/a (no I/O) | 5.6k stars; last push 2025-04 | `char *` with a hidden header; 002 already rejects this model |
| [STC](https://github.com/stclib/STC) `cstr`/`csview` | MIT | headers + `src/*.c` | pass / pass | n/a | 2.1k; active (2026-11); v5.0 | Full UTF-8 string and view types; STL-like API |
| [stb_sprintf](https://github.com/nothings/stb_sprintf) | MIT OR Unlicense | single header | pass / pass | CRT-independent | Moved out of `nothings/stb` on 2026-10-19 (the `stb` copy is marked deprecated) | Fixes the msvcrt `%zu`/`%lld`/float issues; `%'d` grouping worked |
| [eyalroz/printf](https://github.com/eyalroz/printf) | MIT | `.c`/`.h` | pass / pass | CRT-independent | 651; v6.4.0 (2026-09) | Maintained fork of mpaland/printf; `snprintf_` etc. |
| klib `kstring` | MIT | header + `kstring.c` | pass / pass | n/a | see containers | Minimal |
| tezc/sc `sc_str` | BSD-3-Clause | per-module `.c`/`.h` | pass / untested | n/a | 2.6k; last release 2021, push 2026-07 | Small, readable |
| [nob.h](https://github.com/tsoding/nob.h) `String_Builder`/`String_View` | MIT OR Unlicense | single header | pass / pass | see fs | 3.5k; active | Build-script oriented; see fs |

### Dynamic arrays and hash maps

| Candidate | License | Form | tcc | Windows | Maintenance | Fit |
| --- | --- | --- | --- | --- | --- | --- |
| [stb_ds](https://github.com/nothings/stb) | MIT OR Unlicense | single header | pass / pass (also `-b`) | n/a | 35k stars (repo); v0.98; active | Closest to 002's `STD_VEC` idea. Under tcc keys must be lvalues (no `__GNUC__`). Global `STBDS_REALLOC`; aborts via assert. The stb README warns that security bugs are discussed in public and fixed slowly |
| [STC](https://github.com/stclib/STC) | MIT | headers + `src/*.c` | pass / pass (also `-b`) | n/a | 2.1k; active | Type-safe templates via `#define T Name, Key, Val`; many containers; rich but large API |
| [M\*LIB](https://github.com/P-p-H-d/mlib) | BSD-2-Clause | header-only macros | pass / pass (also `-b`) | n/a | 1.2k; V0.8.2 (2026-07) | Very complete; heavy macro expansion makes errors hard to read (002's concern about klib applies even more) |
| [klib](https://github.com/attractivechaos/klib) `khash`/`kvec` | MIT | headers | pass / pass (also `-b`) | n/a | 4.8k; 2025-12 | Fast, generated code; 002 names it as a design reference |
| [khashl](https://github.com/attractivechaos/khashl) | MIT (in header; no LICENSE file) | single header | pass / untested | n/a | 48; 2026-01 | khash successor |
| [tidwall/hashmap.c](https://github.com/tidwall/hashmap.c) | MIT | `.c`/`.h` | pass / pass (also `-b`) | n/a | 1.1k; active | `void *` + element size, user hash/compare, custom allocator constructor, SipHash/Murmur/xxHash3 included. Nearest in spirit to 002 |
| [Verstable](https://github.com/JacksonAllan/Verstable) | MIT | single header | pass\* / pass\* | n/a | 209; v2.2.1 (2025-05) | Needs `-std=c11` (or an explicit `HASH_FN`) |
| [CC](https://github.com/JacksonAllan/CC) | MIT | single header | fail / fail | n/a | 516; v1.4.3 (2025-07) | Needs C11 `_Generic` and `u""` literals, which tcc lacks |
| [rurban/ctl](https://github.com/rurban/ctl) | MIT | headers | pass / pass | n/a | 294; 2026-09 | STL clone (fork of glouw/ctl, which is idle since 2021) |
| [c-algorithms](https://github.com/fragglet/c-algorithms) | ISC | `.c`/`.h` | pass / pass | n/a | 3.6k; last release 2015, push 2026-11 | `void *` containers; dated API |
| tezc/sc `sc_map`/`sc_array` | BSD-3-Clause | `.c`/`.h` | pass / untested | n/a | see above | Macro-typed maps for common key types |
| [rxi/vec](https://github.com/rxi/vec), [rxi/map](https://github.com/rxi/map) | MIT | `.c`/`.h` | pass / pass | n/a | archived | Small, readable; archived |
| [Collections-C](https://github.com/srdja/Collections-C) | **LGPL-3.0** | `.c`/`.h`, CMake | untested | | 3.0k | Avoid: copyleft |
| [GLib](https://gitlab.gnome.org/GNOME/glib) | **LGPL-2.1-or-later** | large, Meson | untested | | very active | Avoid: copyleft, size, build system |

### Allocation and arenas

| Candidate | License | Form | tcc | Windows | Maintenance | Fit |
| --- | --- | --- | --- | --- | --- | --- |
| [tsoding/arena](https://github.com/tsoding/arena) | MIT | single header | pass / pass | uses `VirtualAlloc` or malloc | 874; 2025-04 | Region allocator plus `arena_sprintf`; no allocator interface |
| Allocator hooks in other libraries | | | | | | stb_ds `STBDS_REALLOC`, STC `i_allocator`, yyjson `yyjson_alc`, tidwall `hashmap_new_with_allocator`, miniz `mz_alloc_func`, zlib `zalloc`. Only yyjson, tidwall `hashmap.c`, miniz and zlib take a per-instance context, so a 002 `std_alloc` could be adapted to them |

Nothing surveyed provides 002's `std_alloc` interface. That part of std has
no library to adopt; the Zig and Lua (`lua_Alloc`) designs 002 cites remain
the references.

### File system and paths

| Candidate | License | Form | tcc | Windows | Maintenance | Fit |
| --- | --- | --- | --- | --- | --- | --- |
| [cwalk](https://github.com/likle/cwalk) | MIT | `.c`/`.h` | pass / pass (also `-b`) | Pure string code; handles both Windows and Unix styles on any OS | 341; v1.2.9 (2024-02) | Strong fit for 002 `path` as-is: join, normalize, basename, extension, relative |
| [tronkko/dirent](https://github.com/tronkko/dirent) | MIT | Windows-only header | pass / n/a | Calls `FindFirstFileExW` but converts names with `mbstowcs` (ANSI code page under msvcrt), so not UTF-8 | 1.2k; 1.26 (2025-07) | POSIX `opendir` on Windows; not UTF-8-correct |
| [nob.h](https://github.com/tsoding/nob.h) file helpers | MIT OR Unlicense | single header | pass / pass | `fopen`, `CreateProcessA`, `FindFirstFile` (ANSI). **Confirmed:** writing `"café.txt"` created `cafÃ©.txt` | 3.5k; active | Design reference; not UTF-8-correct on Windows |
| [zpl](https://github.com/zpl-c/zpl) file module | Unlicense OR BSD-3-Clause | big single header (+ split sources) | fail / pass | Converts UTF-8 to UTF-16 and calls `CreateFileW`/`FindFirstFileW` correctly | 1.1k; 19.5.0 (2024-08), push 2025-04 | Under tcc on Windows: needs `intrin.h`, `timezoneapi.h`, `tmpfile_s` |
| [libuv](https://github.com/libuv/libuv) fs | MIT (+ notices in `LICENSE-extra`) | ~60 `.c` | fail / pass | Wide-char correct (MSVC/MinGW) | 27k; v1.53.0 (2026-09); very active | Linux: a timer + `uv_cwd` program ran. Windows: needs `mswsock.h` and more. Async-first and large |
| [APR](https://github.com/apache/apr) | Apache-2.0 | autotools; `apr.h` generated by configure | untested | yes (via `apr.hw`) | 539; active | Needs a configure step, which mc packages cannot run |

### Processes and environment

| Candidate | License | Form | tcc | Windows | Maintenance | Fit |
| --- | --- | --- | --- | --- | --- | --- |
| [subprocess.h](https://github.com/sheredom/subprocess.h) | Unlicense (only) | single header | pass\* / pass | `CreateProcessW` with UTF-8 to UTF-16 conversion; declares the Win32 functions itself instead of including `windows.h` | 1.4k; active | Good fit for 002 `os` spawn + captured output. Windows needs `-D_alloca=alloca` until mc's runtime has `_alloca` |
| nob.h `Cmd` | MIT OR Unlicense | single header | pass / pass | `CreateProcessA` (ANSI) | active | Design reference |
| libuv `uv_spawn` | MIT | see above | fail / pass | yes | | Too large for this alone |

### Time

| Candidate | License | Form | tcc | Windows | Maintenance | Fit |
| --- | --- | --- | --- | --- | --- | --- |
| [sokol_time.h](https://github.com/floooh/sokol) | Zlib | single header | pass / pass | `QueryPerformanceCounter` | sokol: 10k; very active | Monotonic clock only; tiny. 002 `time` wants wall clock and sleep too |

There is no well-known portable "time" library for C beyond this; most
projects copy the 20 lines `utest.h`/`sokol_time.h` use.

### Threads and atomics

| Candidate | License | Form | tcc | Windows | Maintenance | Fit |
| --- | --- | --- | --- | --- | --- | --- |
| [tinycthread](https://github.com/tinycthread/tinycthread) | Zlib | `.c`/`.h` | pass / pass (also `-b`) | Win32 threads + `CRITICAL_SECTION`, condition variables emulated | 1.1k; code unchanged since 2016 | Provides the C11 `<threads.h>` API that tcc lacks. It would answer 002 question 6, but it is unmaintained |
| [mattiasgustavsson thread.h](https://github.com/mattiasgustavsson/libs) | MIT OR Unlicense | single header | fail / fail | | 2.3k; active | Windows: `mmsystem.h`, `#pragma comment(lib, "winmm.lib")`, `_Interlocked*`. Linux: `__sync_*` |
| [C-Thread-Pool](https://github.com/Pithikos/C-Thread-Pool) | MIT | `.c`/`.h` | n/a / pass | pthreads only | 2.4k; 2025-05 | Not portable to Windows |

### Unicode and UTF-8

| Candidate | License | Form | tcc | Windows | Maintenance | Fit |
| --- | --- | --- | --- | --- | --- | --- |
| [utf8.h](https://github.com/sheredom/utf8.h) | Unlicense (only) | single header | pass / pass (also `-b`) | n/a | 2.0k; active | `str*`-style UTF-8 functions on NUL-terminated strings |
| [utf8proc](https://github.com/JuliaStrings/utf8proc) | MIT, plus the Unicode data license for its tables | `.c`/`.h` (+ `utf8proc_data.c`) | pass / pass (also `-b`) | n/a | 1.3k; v2.12.0 (2026-09); Julia-maintained | Normalization, case mapping, categories (Unicode 18.0.0); the "unicode tables" 002 defers |
| [branchless-utf8](https://github.com/skeeto/branchless-utf8) | Unlicense | header | untested | | 631; 2022 | Decoder only; reference |

### JSON

| Candidate | License | Form | tcc | Windows | Maintenance | Fit |
| --- | --- | --- | --- | --- | --- | --- |
| [yyjson](https://github.com/ibireme/yyjson) | MIT | `.c`/`.h` | pass / pass (also `-b`) | Own number formatting: a u64 max and doubles round-trip exactly on both OSes | 4.0k; 0.13.0 (2026-09); active; has fixed tcc issues before | Strongest candidate. Allocator struct, read and mutable-write APIs, error info |
| [cJSON](https://github.com/DaveGamble/cJSON) | MIT | `.c`/`.h` | pass / pass (also `-b`) | Uses CRT `sprintf("%1.15g")`, so Windows prints `1e+020` | 13k; v1.7.19 (2025-09) | Most widely used; DOM style; global hooks |
| [parson](https://github.com/kgabis/parson) | MIT | `.c`/`.h` | pass / pass (also `-b`) | | 1.5k; 2026-09 | Dot-path getters; simple |
| [jsmn](https://github.com/zserge/jsmn) | MIT | single header | pass / pass | | 4.2k; v1.1.0 (2019) | Tokenizer only, no allocation |
| [json.h](https://github.com/sheredom/json.h) | Unlicense (only) | single header | pass\* / pass | needs `-Dstrtoumax=_strtoui64` | 845; active | One-allocation DOM |
| [sj.h](https://github.com/rxi/sj.h) | Unlicense (only) | single header | pass / pass | | 1.6k; 2025-09 | Tiny pull reader |

### Hashing

| Candidate | License | Form | tcc | Windows | Maintenance | Fit |
| --- | --- | --- | --- | --- | --- | --- |
| [xxHash](https://github.com/Cyan4973/xxHash) | BSD-2-Clause (library); **`cli/` is GPL-2.0** | `xxhash.h` (+ optional `xxhash.c`) | pass\* / pass | Windows default build fails (SSE2 path via `_M_X64`); with `-DXXH_VECTOR=0` plus a `_umul128` shim, results match clang | 11k; v0.8.4 (2026-09) | Standard choice. A package must export only `xxhash.c`/`.h`, never `cli/` |
| [wyhash](https://github.com/wangyi-fudan/wyhash) | Unlicense (only) | single header | pass / pass | | 1.2k; "final4" (2023) | Matches clang output (portable 64-bit multiply path) |
| SipHash/Murmur in tidwall `hashmap.c` | MIT | | pass | | | Comes free with that map |

### Compression

| Candidate | License | Form | tcc | Windows | Maintenance | Fit |
| --- | --- | --- | --- | --- | --- | --- |
| [miniz](https://github.com/richgel999/miniz) | MIT | 4 `.c` + headers (amalgamated `miniz.c` in releases) | pass\* / pass\* (also `-b`) | | 2.9k; 3.1.2 (2026-07) | Repo sources include a CMake-generated `miniz_export.h`; a one-line shim, or the release amalgamation, fixes it. zlib-compatible API plus ZIP read/write |
| [zlib](https://github.com/madler/zlib) | Zlib | 11 `.c` | pass / pass (also `-b`) | | 7.3k; v1.4 (2026-11) | The reference; no ZIP container |
| libdeflate, zstd, lz4, brotli | MIT / BSD-or-GPL / BSD-2 / MIT | | untested | | | Not tested; zstd and lz4 are dual-licensed, so a package must pick the BSD side |

### Testing (compared with `<mc/test.h>`)

| Candidate | License | Form | tcc | Notes |
| --- | --- | --- | --- | --- |
| [utest.h](https://github.com/sheredom/utest.h) | Unlicense (only) | single header | pass\* / pass | Windows path is gated on `_MSC_VER`/`__MINGW32__` |
| [greatest](https://github.com/silentbicycle/greatest) | ISC | single header | pass / pass | |
| [acutest](https://github.com/mity/acutest) | MIT | single header | pass / pass | Runs each test in a child process |
| [Unity](https://github.com/ThrowTheSwitch/Unity) | MIT | `unity.c`/`.h` | pass / pass | Needs `-DUNITY_INCLUDE_DOUBLE` for double asserts |
| [µnit](https://github.com/nemequ/munit) | MIT | `.c`/`.h` | fail / fail | tcc VLA-parameter bug; idle since 2020 |

`<mc/test.h>` already gives what these add (auto-registration, process
isolation, crash and timeout reporting, `mc test` discovery, inline tests
for static functions), so none of them is a reason to change it. The only
case to support is a project that already uses one of these: it can keep
compiling it as ordinary sources.

### CLI arguments, logging, configuration, regex

| Candidate | License | Form | tcc | Notes |
| --- | --- | --- | --- | --- |
| [skeeto/getopt](https://github.com/skeeto/getopt) | Unlicense (only) | single header | pass / pass | POSIX `getopt` for Windows |
| [cofyc/argparse](https://github.com/cofyc/argparse) | MIT | `.c`/`.h` | pass / pass | Long options, help output |
| [rxi/log.c](https://github.com/rxi/log.c) | MIT | `.c`/`.h` | pass / pass | Global level and callbacks; lock hook; idle since 2020 |
| [inih](https://github.com/benhoyt/inih) | BSD-3-Clause | `ini.c`/`.h` | pass / pass | INI parser; r63 (2026-11) |
| [tiny-regex-c](https://github.com/kokke/tiny-regex-c) | Unlicense (only) | `re.c`/`.h` | pass / pass | Small regex subset, no groups |
| [PCRE2](https://github.com/PCRE2Project/pcre2) | BSD-3-Clause WITH PCRE2-exception | ~30 `.c`; `config.h`/`pcre2.h` from shipped `.generic` files | pass\* / pass\* | Works without JIT when the `.generic`/`.dist` files are copied into place and `-DHAVE_CONFIG_H -DSUPPORT_UNICODE -DPCRE2_CODE_UNIT_WIDTH=8` are set. The JIT was not tried |
| [mpc](https://github.com/orangeduck/mpc) | BSD-2-Clause | `mpc.c`/`.h` | pass / pass | Parser combinators |

### Whole "stdlib replacement" projects

| Candidate | License | Status under mc |
| --- | --- | --- |
| zpl | Unlicense OR BSD-3-Clause | Linux pass; Windows fail (headers and intrinsics). Broadest single-header coverage, and the one tested library with correct UTF-16 file I/O; last release 2024 |
| gb.h | Public domain only (header comment; no LICENSE file) | Untested; idle since 2021 |
| nob.h | MIT OR Unlicense | Pass on both; build-script library, not UTF-8-correct on Windows |
| gnulib | Per module; most GPL-3.0-or-later, some LGPL | Avoid: copyleft, and it is designed around autoconf |
| GLib, APR, libcork | LGPL-2.1+ / Apache-2.0 / BSD-3-Clause | Untested. GLib is copyleft; APR needs configure; libcork has been idle since 2023 |

## Classification

These categories describe how each library could be used. None of them is a
recommendation to adopt it.

**Could adopt as-is.** Permissive license (or dual with a permissive one),
passes on both OSes without changes, maintained, does one job:

- cwalk (path), yyjson (JSON), zlib and miniz (compression; miniz needs the
  `miniz_export.h` shim or its release amalgamation), stb_sprintf or
  eyalroz/printf (CRT-independent formatting), stb_ds, STC, tidwall
  `hashmap.c` (containers), utf8proc (Unicode tables), inih, cofyc/argparse,
  sokol_time.h.
- They are "as-is" only in that the code needs no changes. Each still needs
  an `mc.toml` from somewhere (see [Mechanics](#how-adoption-would-work-in-mc)).

**Adopt with a wrapper.** Useful, but needs a workaround or a thin layer:

- xxHash: Windows needs `XXH_VECTOR=0` and a `_umul128` (better fixed once in
  mc's runtime), and the package must exclude the GPL `cli/`.
- subprocess.h, json.h: need `_alloca`/`strtoumax` until mc's runtime
  provides them; also Unlicense-only.
- tinycthread: works and fills the `<threads.h>` gap, but is unmaintained,
  so adopting it means taking it over.
- PCRE2: works without JIT, but needs generated config files and about 30
  sources; a wrapper repo would carry the config.
- Verstable: needs `-std=c11` or explicit hash functions.
- cJSON: works, but its CRT-dependent number output differs between
  Windows and Linux.

**Design reference only.** Good ideas, but the style or Windows behaviour is
wrong for std:

- sds (hidden-header strings, already rejected in 002), klib/khashl and
  M\*LIB (macro-generated code), nob.h (not UTF-8-correct on Windows; but a
  good model for "everything a build script needs"), tronkko dirent (ANSI
  conversion), zpl (its UTF-16 file layer is a good model), libuv (the
  authoritative portable fs/process semantics), rxi vec/map (archived),
  c-algorithms, the test frameworks (mc/test.h already covers them).

**Avoid:**

- GLib, Collections-C, gnulib: LGPL or GPL.
- CC, µnit, thread.h: do not build under tcc and would need tcc changes or
  patches.
- gb.h: public domain only, no fallback license, idle.
- libuv on Windows (header gaps) and APR (configure step), until mc's
  Windows headers or package model change.

## How adoption would work in mc

### What the package system does today

Findings from the scratch project (local `file://` repos, isolated cache via
`MC_PACKAGE_CACHE_DIR`), and from `src/packages/packages.zig`:

- **A dependency must have an `mc.toml` with `kind = "package"` at its
  root.** `mc add https://github.com/DaveGamble/cJSON#v1.7.19` cloned the
  repo and then failed with `mc add: FileNotFound`. The message does not
  say that the `mc.toml` is missing, which is worth improving whatever
  else is decided.
- **Fork plus `mc.toml` works.** A clone of cJSON at `v1.7.19` with one
  added `mc.toml` (`sources = ["cJSON.c"]`, `include_dirs = ["."]`) and a
  tag `mc-v1.7.19` was added, locked, built and run.
- **A repackaged header-only library works.** A repo with
  `include/stb/stb_ds.h`, upstream's `LICENSE`, and
  `src/stb_ds.c` containing `#define STB_DS_IMPLEMENTATION` +
  `#include <stb/stb_ds.h>` was added and used next to the cJSON fork in
  the same application. That `.c` file is the standard way to package a
  single-header library, because packages cannot set defines.
- **A git-submodule wrapper does not work.** `mc add` succeeded, but the
  checkout had no submodule contents, so the build failed (`upstream/cJSON.c
  not found`). `tree_hash` is computed from `git archive`, which excludes
  submodules anyway. `mc add` also does not check that the declared sources
  exist.
- **Source globs need care.** Upstream trees contain tests, fuzzers, CLIs
  and examples with `main()` (or GPL code, like xxHash's `cli/`). A glob
  such as `"*.c"` at an upstream root would compile all of them. The
  `main()` check only matches lines that start with `int main(`, so
  cJSON's `int CJSON_CDECL main(void)` would not be caught. Wrappers should
  list files explicitly.
- **One copy per program.** A single-header library is compiled once per
  `*_IMPLEMENTATION` file. If two packages each bundle stb_ds, the program
  gets duplicate symbols. This is 003's "one version per package" problem,
  plus the fact that a bundled copy is invisible to the resolver.
- **No per-package compile settings.** There is no `[package].defines` and
  no `c_standard`, so libraries that need `-std=c11` (Verstable) or config
  defines (PCRE2 `HAVE_CONFIG_H`, `UNITY_INCLUDE_DOUBLE`) need the defines
  baked into a wrapper `.c` or config header.

### Options

| Option | How | For | Against |
| --- | --- | --- | --- |
| A. Vendor into `std` | Copy chosen sources into `mc-std` (for example `src/third_party/yyjson.c`) behind std's API, or re-export them | One `mc add std`; std can patch tcc issues and wrap UTF-8 paths; one tested set | std inherits every upstream's update and security burden; licenses and notices go into std; std's API either wraps the library (more code) or exposes a second style; std's "permissive by default" then depends on each vendored license |
| B. Separate wrapper packages | One repo per library (`mc-yyjson`, `mc-cwalk`, ...): either a fork plus `mc.toml`, or a repackage with upstream files, `LICENSE` and an implementation `.c` | Upstream code unchanged; users choose; license stays per package; std stays small and first-party | Many repos to keep in sync with upstream tags; forks drift; someone must own each one |
| C. Upstream `mc.toml` | Send each upstream a PR adding a 10-line `mc.toml` | No forks; upstream tags become mc versions directly | Depends on upstream accepting it; mc must grow first; tag naming is theirs |
| D. Registry entries pointing at B or C | 003's index lists `json -> mc-yyjson`, and so on | `mc add json` with no new mechanism; yanks and review per entry | Needs 003; still needs B or C underneath |
| E. Recommend only | A docs page listing vetted libraries and how to compile them | Zero maintenance | Users fall back to manual vendoring; no `mc add` story |

These options can be combined. For example: std is first-party for the
parts nothing covers well (allocators, UTF-8-correct `fs`/`os`, `fmt`),
wrappers (B, ideally C) cover JSON, compression, hashing and Unicode, and
the registry (D) names them. Choosing is left to the maintainer.

### What a wrapper package needs

```toml
# mc.toml in a wrapper repo, e.g. mc-yyjson
[project]
name = "yyjson"
version = "0.13.0"            # upstream version; a wrapper-only fix needs a suffix scheme
kind = "package"
repository = "https://github.com/<owner>/mc-yyjson"

[package]
sources = ["src/yyjson.c"]    # explicit list: never tests, fuzzers, CLIs
include_dirs = ["include"]    # include/yyjson.h, or include/yyjson/ for a prefixed path
```

Plus: upstream's `LICENSE` file unchanged, a note of the upstream commit,
an implementation `.c` for single-header libraries, any config header or
tcc shim (`miniz_export.h`, PCRE2 `config.h`), and a CI job that runs
`mc test` on Windows, macOS and Linux with the released mc. Include paths
follow upstream (`"cJSON.h"`, `<yyjson.h>`). Moving them under a package
prefix (`<mc-yyjson/yyjson.h>`, as 001 asks) would break existing code that
uses the library, so wrappers would probably keep upstream paths.

## Licensing notes

- **Permissive candidates still carry notice duties.** MIT, BSD-2/3, ISC
  and Zlib (for altered source) require the copyright and license text to
  travel with copies. The BSD licenses say so explicitly for binary
  redistribution ("reproduce ... in the documentation and/or other
  materials"). Programs compiled with mc that include these libraries
  inherit the duty. Today `scripts/notices.py` only covers what the `mc`
  binary itself ships (TinyCC, zig-toml, Zig, mingw-w64). Nothing gathers
  notices for an application's dependencies. A future `mc notices` (or a
  `THIRD_PARTY_NOTICES` written by `mc build` from each locked package's
  `LICENSE` and a declared SPDX `license` key) would close that gap. 003's
  index already has a `license` field to build on.
- **If code is vendored into std,** std's own README and `LICENSE` must list
  each vendored component, and std's "MIT OR Apache-2.0" would only cover
  std's own files. Users then have notices to ship even if they use only std.
  With separate packages, the duty follows the dependency the user chose.
- **Public domain without a fallback.** sheredom's headers (utf8.h,
  subprocess.h, json.h, utest.h), wyhash, tiny-regex-c, skeeto/getopt and
  sj.h are Unlicense only; gb.h is public domain only. Some jurisdictions
  and corporate policies do not recognise a public-domain dedication. stb,
  nob.h, zpl and mattiasgustavsson's libraries avoid this by offering MIT
  (or BSD-3) as an alternative.
- **Mixed-license repositories.** xxHash (`cli/` is GPL-2.0), zstd and lz4
  (BSD for the library; GPL for some tools and as a dual option), libuv (MIT
  plus extra notices in `LICENSE-extra`), utf8proc (MIT plus the Unicode data
  license for its tables) and PCRE2 (BSD-3 with an exemption that limits the
  binary-notice condition to the first package in a chain). A wrapper must
  export only the permissive part and
  carry every notice the exported files need.
- **Copyleft:** GLib (LGPL-2.1+), Collections-C (LGPL-3.0) and gnulib (GPL or
  LGPL per module) cannot sit in a permissive-by-default std. Since
  packages are compiled into the application statically, LGPL would also put
  relinking duties on every user.
- **Provenance:** sheredom published a `pre-ai` release (2026-05-22) as an
  opt-out point, after starting to accept AI-assisted pull requests. If
  mc's maintainers care about provenance, a release like that is the
  version to pin. That is also relevant to mc's own clean-room records.

## Risks

- **Maintenance concentration.** Several of the best fits have one
  maintainer (cwalk, yyjson, stb, sheredom, tidwall) or none (tinycthread,
  rxi, jsmn). Wrappers or vendored copies make mc responsible for noticing
  upstream fixes, including security fixes; the stb README itself warns
  that fixes can be slow.
- **tcc gaps can turn into silent differences.** Libraries choose code paths
  by compiler macros. Under tcc they usually take the portable path, which
  was correct in every case checked (xxHash and wyhash matched clang). But
  a library that checks `_M_X64` or `_WIN32` alone can switch to
  MSVC-only code. Wrappers should have known-answer tests run under mc.
- **msvcrt behaviour leaks through.** Any library that formats numbers or
  opens files through the CRT behaves differently on Windows (cJSON
  exponents, `fopen` code pages). The "as-is" list above was chosen with
  this in mind, but it applies to any later addition.
- **Package model limits.** Without per-package defines or a C standard
  setting, and without submodules, some libraries can only be packaged as
  modified repackages, which is more drift.
- **macOS was not tested.** mc's tcc on macOS has its own gaps
  (`_Thread_local` is a compile error there). Every "pass" above is
  Windows and Linux only.
- **Upstream moves.** Within this survey stb_sprintf moved to a new repo and
  the `stb` copy was marked deprecated. Pins should name upstream commits,
  not just versions.

## Questions

1. **Adopt or write?** For areas where a library passes cleanly (path:
   cwalk; JSON: yyjson; compression: zlib/miniz; formatting: stb_sprintf),
   should std wrap or vendor it, should mc point users to a separate
   package, or should std write its own in std's style?
2. **Vendoring and notices.** If anything third-party goes into std, is it
   acceptable for std to carry notices beyond MIT OR Apache-2.0? And should
   mc grow a notices generator for applications (dependency licenses),
   not only for the mc binary?
3. **Public-domain-only code.** Is Unlicense-only (no MIT fallback)
   acceptable for anything mc recommends or vendors?
4. **Who owns wrappers?** If wrapper packages are the route, should they
   live under the mc organisation (`nightconcept/mc-yyjson`) with CI on all
   three OSes, or should mc only document how to write one and try for
   upstream `mc.toml` PRs?
5. **Fix the cheap gaps in mc?** Several failures could be fixed once for
   everyone: `_alloca` and `strtoumax` in the runtime, a portable
   `<intrin.h>` (`_umul128`, `_Interlocked*`), `#pragma comment(lib,
   "x.lib")`, `mmsystem.h`/`mswsock.h`, `__sync_*` builtins, a clearer
   `mc add` error for a repo without `mc.toml`, and `[package].defines`/
   `c_standard`. Should these go on the roadmap independently of std?
6. **Threads.** tinycthread passes on Windows and Linux and gives the C11
   `<threads.h>` API. Is adopting (and effectively maintaining) it an
   acceptable answer to 002's question 6, or should std write its own shim?

## Appendix: test log

Windows: `build/mc.exe` from this branch, Windows 11 x64, msvcrt. Linux:
the same source built in WSL Debian x64 (glibc). "WS" = with workaround
(see the gaps table); `-b` = also passed with bounds checking on Windows.

| Library | Commit tested (date) | Windows | Linux | Notes |
| --- | --- | --- | --- | --- |
| nothings/stb (stb_ds 0.98) | `6b5799bae8a1` (2026-11-19) | pass, `-b` | pass | lvalue keys |
| nothings/stb_sprintf | `d9d1bb3` (2026-11-01) | pass, `-b` | pass | |
| antirez/sds | `5347739b1581` (2025-04-18) | pass, `-b` | pass | |
| attractivechaos/klib | `97a0fcb790b4` (2025-12-21) | pass, `-b` | pass | khash, kvec, kstring |
| attractivechaos/khashl | `9e86261a6601` (2026-01-01) | pass | pass | |
| stclib/STC | `7928d53440aa` (2026-11-15) | pass, `-b` | pass (`-lm`) | needs all `src/*.c` it uses |
| P-p-H-d/mlib | `93cddfb56c32` (2026-10-18) | pass, `-b` | pass | |
| JacksonAllan/CC | `2d62942eb236` (2025-07-02) | fail | fail | C11; `u""` literals |
| JacksonAllan/Verstable | `dd83033fb727` (2025-05-06) | WS (`-std=c11`) | WS | |
| rurban/ctl | `ede5f455392f` (2026-09-25) | pass | pass | |
| tidwall/hashmap.c | `ad4dfbc9e13b` (2026-11-10) | pass, `-b` | pass | |
| fragglet/c-algorithms | `90c1c80a2907` (2026-11-11) | pass | pass | |
| tezc/sc | `0dc5fdf84983` (2026-07-18) | pass, `-b` | pass | str, map, array |
| rxi/vec + rxi/map | `20e84224ceb2` / `d6c355fcfb35` | pass | pass | archived |
| sheredom/utf8.h | `85d200e67b0d` (2026-11-24) | pass, `-b` | pass | |
| sheredom/subprocess.h | `dd21826d00b6` (2026-11-05) | WS (`-D_alloca=alloca`) | pass | child stdout read back |
| sheredom/json.h | `6da34a64b6f3` (2026-11-09) | WS (`-Dstrtoumax=_strtoui64`) | pass | |
| sheredom/utest.h | `fc4715da3b3e` (2026-11-04) | WS (`-D__MINGW32__`) | pass | |
| likle/cwalk | `e98d23f68807` (2024-11-07) | pass, `-b` | pass | |
| tronkko/dirent | `31db6474b523` (2025-07-15) | pass | n/a | ANSI conversion |
| tsoding/nob.h | `746f47daa577` (2026-10-28) | pass, `-b` | pass | UTF-8 file name corrupted on Windows |
| tsoding/arena | `ab625dd3ac0d` (2025-04-22) | pass | pass | |
| zpl-c/zpl | `4f4dcc2415cd` (2025-04-26) | fail (`intrin.h`, `timezoneapi.h`) | pass | |
| tinycthread/tinycthread | `6957fc8383d6` (2016-09-30) | pass, `-b` | pass | 4 threads, mutex |
| mattiasgustavsson/libs thread.h | `bd058c1f228c` (2026-11-03) | fail | fail (`__sync_*`) | |
| Pithikos/C-Thread-Pool | `2b56942a7347` (2025-05-18) | n/a (pthreads) | pass | |
| floooh/sokol sokol_time.h | `3201beb2134c` (2026-12-02) | pass | pass | |
| rxi/log.c | `f9ea34994bd5` (2020-06-20) | pass | pass | |
| DaveGamble/cJSON | `6d9f2443ab07` (2026-09-16) | pass, `-b` | pass (`-lm`) | `1e+020` on Windows |
| ibireme/yyjson | `be9bd74bb3c9` (2026-11-20) | pass, `-b` | pass | |
| kgabis/parson | `ec53fb6528b4` (2026-09-15) | pass, `-b` | pass (`-lm`) | |
| zserge/jsmn | `25647e692c79` (2021-10-14) | pass | pass | |
| rxi/sj.h | `5cb5df45c8c3` (2025-09-21) | pass | pass | |
| JuliaStrings/utf8proc | `f72a4023617e` (2026-10-14) | pass, `-b` | pass | Unicode 18.0.0 |
| Cyan4973/xxHash | `2ec67caeb18e` (2026-10-28) | WS (`XXH_VECTOR=0` + `_umul128`) | pass | matches clang |
| wangyi-fudan/wyhash | `e4764a0b637d` (2026-03-23) | pass | pass | matches clang |
| richgel999/miniz | `347653fb1b4d` (2026-11-26) | WS (`miniz_export.h`), `-b` | WS | ZIP writer too |
| madler/zlib | `a28e8d5acad5` (2026-11-26) | pass, `-b` | pass | |
| PCRE2Project/pcre2 | `094dc288259f` (2026-11-30) | WS (config from `.generic`) | WS | no JIT |
| kokke/tiny-regex-c | `f2632c6d9ed2` (2024-10-25) | pass | pass | |
| orangeduck/mpc | `1049534fc56b` (2025-08-10) | pass | pass | |
| benhoyt/inih | `18d8e283993c` (2026-11-18) | pass | pass | |
| skeeto/getopt | `4e618ef782dc` (2023-01-18) | pass | pass | |
| cofyc/argparse | `4e30aba50340` (2025-09-26) | pass | pass | |
| eyalroz/printf | `22318ed6bd87` (2026-06-27) | pass | pass | |
| silentbicycle/greatest | `11a6af191904` (2021-02-15) | pass | pass | |
| mity/acutest | `31751b4089c9` (2024-01-24) | pass | pass | |
| ThrowTheSwitch/Unity | `54f864cf6027` (2026-10-31) | pass (`UNITY_INCLUDE_DOUBLE`) | pass | |
| nemequ/munit | `fbbdf1467eb0` (2020-05-11) | fail | fail | VLA parameter |
| libuv/libuv | `38a2ba80088e` (2026-12-01) | fail (`mswsock.h`) | pass | timer + `uv_cwd` |
