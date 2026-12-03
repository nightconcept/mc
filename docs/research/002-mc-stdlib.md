# mc standard library (`std`)

Status: proposed design, 2026-12-01. Decisions needed are collected under
[Open questions](#open-questions).

## Goal

`mc` aims to feel like Bun or Deno for C: one executable, one `mc.toml`, and
the batteries a new project reaches for on day one. For C the missing battery
is not the compiler but the library: every project re-writes a growable
string, a vector, a hash map and a portable "read this file" helper, usually
badly on Windows. `std` is a small, boring, portable library that covers that
gap and is delivered through the package system from
[001](001-mc-packages.md) rather than baked into the compiler.

```sh
mc init hello && cd hello
mc add std
```

```c
#include <std/str.h>
#include <std/fs.h>

int main(void) {
    std_arena a = std_arena_make(0);
    std_str text;
    if (std_fs_read_all(&a.alloc, std_str_lit("notes.txt"), &text) != STD_OK)
        return 1;
    std_println("read {} bytes", std_fmt_usize(text.len));
    std_arena_free(&a);
    return 0;
}
```

## Current state

- The package system supports full Git URL dependencies, a committed
  `mc.lock` pinning URL + commit + `tree_hash`, and a shared immutable
  checkout cache. A package exports `[package].sources` and
  `include_dirs`; consumers compile its sources into their own build. See
  [packages.zig](../../src/packages/packages.zig).
- The repo's C standard default is **C99**: TinyCC defaults
  `cversion = 199901` and only `-std=c11`/`-std=gnu11` raise it to
  `201112` (there is no `c17`/`c23` switch in `libtcc.c`). `mc lsp` reads
  `build.c_standard` with a `c99` default, but project-mode `mc build` does
  not currently forward `c_standard` to tcc, so builds always compile as C99
  unless `build.defines`/raw flags intervene. That gap should be closed
  before `std` advertises C11-only conveniences.
- The 0.1.0 roadmap adds an **embedded** header-only test library at
  `<mc/test.h>`. The `mc/` include prefix is therefore "ships inside the
  executable"; `std` should not share it (see [Header layout](#header-layout)).

### What tcc gives us (checked against the pinned tinycc in the Zig cache)

| Feature | Status under mc's tcc | Implication for `std` |
| --- | --- | --- |
| C99 core, `//`, VLAs, designated initializers | default | Safe baseline. |
| `_Generic`, `_Static_assert`, `_Alignas`, `typeof`/`__typeof__` | parsed (tokens in `tcctok.h`) | `typeof` usable in macros; `_Generic` only behind `__STDC_VERSION__ >= 201112L`. |
| `_Thread_local` / `__thread` | parsed, PE has a TLS directory | Possible, but verify on all 3 OSes before depending on it. |
| `<stdatomic.h>` | header + `atomic.S`/`stdatomic.c` in libtcc1, **but** `tccdefs.h` defines `__STDC_NO_ATOMICS__` under C11 | Treat atomics as unsupported in the first cut. |
| `<threads.h>` | absent; `__STDC_NO_THREADS__` defined | No C11 threads. |
| `pthread.h` on Windows | absent from the tcc Windows runtime | Threads need a Win32 shim; defer. |
| Win32 API | XP-era subset (`winapi/winbase.h`, `kernel32.def`, `msvcrt.def`, `ws2_32.def`); no SRWLOCK/condition variables, no `GetSystemTimePreciseAsFileTime` | Declare newer APIs by hand or stick to old ones (`QueryPerformanceCounter`, `CreateProcessW`, `FindFirstFileW` are present). |
| Windows CRT | `msvcrt.dll` (not UCRT) | ANSI-codepage `fopen`, historically inconsistent `printf` for `%zu`/`%lld`; `std` must use wide Win32 APIs for paths and must not rely on CRT formatting for sizes. |
| macOS / Linux | system libc headers and libraries | pthreads, `clock_gettime`, `posix_spawn` available. |

## Scope for a first cut (std 0.1)

The rule: **include it if nearly every non-trivial C program hand-rolls it
and libc does it badly or not portably.** Anything libc already does well
(`memcpy`, `qsort`, `strtod`, `<math.h>`, `<ctype.h>`) stays in libc.

| Module | Header | Contents | Why |
| --- | --- | --- | --- |
| core | `std/core.h` | `std_err` codes, `std_usize`/`std_isize` aliases, `STD_ASSERT`, `std_panic`, `STD_ARRAY_LEN`, min/max | Shared vocabulary for everything else. |
| alloc | `std/alloc.h` | `std_alloc` interface, `std_heap` (malloc-backed), `std_arena`, `std_alloc_tracking` (debug leak counts) | Explicit allocation is the Zig lesson worth stealing. |
| str | `std/str.h` | `std_str` (ptr+len view), `std_strbuf` (growable, always NUL-terminated), split/trim/find/eq/starts_with, UTF-8 decode/validate | The single biggest C papercut. |
| vec | `std/vec.h` | typed dynamic array via macros (`STD_VEC(T)`), slices | Every program needs one. |
| map | `std/map.h` | open-addressing hash map, string and integer keys, insertion-order iteration optional | Second most re-written structure. |
| fmt | `std/fmt.h` | `std_print`/`std_println`/`std_strbuf_appendf` with `{}` placeholders and explicit typed args; integer/float formatting that does not go through msvcrt | Portable `%zu` and friends. |
| fs | `std/fs.h` | read/write whole file, open/close/read/write, stat, mkdir -p, remove, directory iteration, cwd | Win32 wide-char correctness is the value. |
| path | `std/path.h` | join, dirname, basename, extension, normalize; separator-agnostic | Pairs with fs. |
| os | `std/os.h` | env get/set, args as `std_str` (UTF-8 on Windows via `GetCommandLineW`), exit, process spawn + wait with captured output | "Run a tool" is the second thing scripts do. |
| time | `std/time.h` | monotonic clock (`QueryPerformanceCounter` / `clock_gettime`), wall clock, sleep, durations | Benchmarks and timeouts. |

**Deferred (std 0.2+):** `json` (parser + writer over `std_strbuf`; high
demand, but large and opinionated -- a good candidate to ship as a
separate registry package first), threads/mutex/atomics (blocked on the tcc
gaps above), sockets/http, random (needs `BCryptGenRandom`/`getrandom`
declarations), regex, sorting helpers beyond `qsort`, unicode tables.

**Explicitly out of scope:** replacing libc, a GC, exceptions via
`setjmp`, containers generic over arbitrary allocators at the type level.

## API style

### Naming prefix

| Option | Example | Pros | Cons |
| --- | --- | --- | --- |
| A. `std_` | `std_str_trim`, `std_vec`, `STD_OK` | Matches package name and include dir (`<std/str.h>`); one rule to remember | Generic word; some existing codebases use `std_` |
| B. `mc_` | `mc_str_trim`, `MC_OK` | Brand-clear; unlikely collisions | Blurs the line with embedded `<mc/...>` headers; implies it ships in the exe |
| C. Module-only | `str_trim`, `vec_push` | Shortest | Collides with user code and with libc's reserved `str*`/`mem*`/`is*`/`to*` prefixes |

**Recommendation: A.** Package name = include directory = symbol prefix is
the same rule 001 asks every package author to follow (`mc-json` ->
`<mc-json/json.h>`). Types are lowercase (`std_str`), macros and enum
constants are `STD_UPPER`. Internal symbols are `std__name` (double
underscore after the prefix) and `static` wherever possible so the
source-level build leaks nothing.

### Header layout

```
include/std/core.h  alloc.h  str.h  vec.h  map.h  fmt.h
            fs.h    path.h   os.h   time.h
include/std.h       # umbrella: includes everything above
src/*.c             # one translation unit per module
src/os_win32.c  src/os_posix.c   # platform files, whole-file #ifdef
```

Each header is self-contained (`#include`s what it needs) and compiles as
C99. The package is **not** header-only: 001's source-level build compiles
`src/**/*.c` into every consumer, so separate `.c` files cost nothing and
keep compile times and error messages sane. A single-header amalgamation can
be generated later for non-mc users (stb style).

### Error handling

Options considered: errno-style globals (thread-hostile, easy to ignore),
return `NULL`/`-1` (loses the reason), result structs per type
(`std_str_result`; verbose without generics), and **status code + out
parameter**.

**Recommendation:** fallible functions return `std_err` (an `int` enum;
`STD_OK == 0`) and write results through a trailing out-pointer. Infallible
functions return values directly. Allocation failure is a normal
`STD_ERR_NOMEM`, never an abort, except in the explicitly-named
`*_or_panic` convenience variants. `std_err_str(err)` gives a static message;
OS errors keep the native code available via `std_err_os_code()` (last
error, per thread once TLS is confirmed). Mark fallible functions with a
`STD_MUST_USE` macro that expands to `__attribute__((warn_unused_result))`
where supported, and to nothing elsewhere.

### Allocation

```c
typedef struct std_alloc {
    void *(*realloc)(void *ctx, void *ptr, std_usize old_size, std_usize new_size, std_usize align);
    void *ctx;
} std_alloc;  /* new_size == 0 frees */
```

A single function pointer (Lua's `lua_Alloc` shape) keeps the interface
tiny. Every allocating API takes `std_alloc *` explicitly; containers store
the allocator they were created with. `std_heap()` returns a process-wide
malloc-backed allocator so the simple case stays one argument.

### Containers and genericity

C99 has no generics; the realistic choices are stb_ds/klib-style macros or
`void *` + element size. **Recommendation:** typed macros over a `void *`
core. `STD_VEC(T)` declares `struct { T *items; std_usize len, cap; std_alloc *a; }`,
and `std_vec_push(&v, x)` is a macro that calls a non-generic
`std__vec_grow(&v, sizeof *v.items)` then assigns -- type-checked at the
assignment, one real function in the binary. `typeof` (supported by tcc,
GCC, Clang, and C23) is allowed inside macros where it removes a type
argument; anything needing `_Generic` is an optional C11 extra.

## Portability

- **Targets:** the same matrix `mc` ships for -- Windows, macOS, Linux on
  x86_64 and arm64 -- compiled by mc's tcc. CI for the `std` repo runs
  `mc test` on all three OSes with the released `mc`, plus a GCC/Clang job
  to keep it honest as plain C99.
- **Windows:** all paths cross the API boundary as UTF-8 `std_str` and are
  converted to UTF-16 for `CreateFileW`/`FindFirstFileW`/`CreateProcessW`.
  No `fopen` on Windows paths. Where tcc's XP-era winapi headers lack a
  declaration, `std` declares it privately in `src/win32_decls.h`; tcc links
  against system DLLs, but a missing `kernel32.def` export must be added
  upstream in the nightconcept/tinycc fork or resolved with
  `GetProcAddress`.
- **Feature detection:** compile-time only, on `_WIN32`, `__APPLE__`,
  `__linux__`. No configure step, which matches mc's "no build scripts".
- **Threads:** absent from the first cut. When added, `std/thread.h` wraps
  `CreateThread`/`CRITICAL_SECTION` and pthreads rather than C11
  `<threads.h>`, which tcc does not provide.

## Versioning and release coupling

| Option | Description | Trade-off |
| --- | --- | --- |
| A. Lockstep | `std` tag == `mc` version | Simple story, but forces a std release per mc patch and vice versa |
| B. Independent semver | `std` has its own `0.x` tags; each mc release records a *recommended* std version | Normal package behaviour; needs one compatibility rule |
| C. Embedded | `std` ships inside `mc` like `<mc/test.h>` | Most "all in one", but freezes std per mc release and bypasses the package model being dogfooded |

**Recommendation: B, with an offline seed from C.** `std` is an ordinary
package with its own semver tags and changelog; it is the first real
dogfood of `mc add`, `mc update`, and (after 003) the registry. Each `mc`
release:

1. Records `std`'s canonical URL and the recommended version range it was
   tested against (a constant in `mc`, updated by the release workflow).
2. Optionally embeds that std release's source archive (tens of KiB) and,
   on first use, seeds the shared package cache with it at exactly the
   `revision`/`tree_hash` the network would produce. `mc add std` then
   works offline and on first run without `git`, yet `mc.lock` is identical
   to one produced online.

`std` declares the oldest `mc` it supports in its README and checks it at
compile time once `mc` defines `__MC_VERSION__` (follow-up on the 0.1.0
"single source of truth for the mc version" item).

## `mc add std` and the "no aliases" principle

001 says the dependency declaration *is* the full Git URL. That principle is
about what gets **stored**: `mc.toml` and `mc.lock` never contain a short
name that must be resolved later. It does not forbid the CLI from accepting
a short name as **input** and writing the URL.

```console
$ mc add std
resolved std -> https://github.com/nightconcept/mc-std#^0.1.0
added https://github.com/nightconcept/mc-std#^0.1.0 (v0.1.3, 4e1c09a)
```

```toml
dependencies = ["https://github.com/nightconcept/mc-std#^0.1.0"]
```

So no revision of 001 is needed. Two ways to do the name -> URL step:

- **Built-in table** (0.2.0 minimum): `mc` knows exactly one name, `std`.
  Zero infrastructure.
- **Registry** ([003](003-mc-registry.md)): `std` is simply the first entry
  in the index. `mc add std` and `mc add json` follow the same code path; the
  built-in constant remains the offline fallback for `std` only.

**Recommendation:** ship the built-in table first, then fold it into the
registry path once 003 lands, keeping the constant as a fallback. The repo
name should be `mc-std` (unambiguous on a forge); the package's include
root stays `std/`. (The `#^0.1.0` fragment assumes 003's semver-range
proposal; with exact tags only it would be `#v0.1.3`.)

## Comparison

[005](005-existing-c-libraries.md) surveys existing C libraries that mc
could adopt instead, with license checks and hands-on TinyCC results.

- **Zig std:** ships with the compiler, explicit allocators everywhere,
  error unions, no hidden allocation. `std` copies the allocator discipline
  and "errors are values"; it does not copy lockstep shipping, because C has
  no comptime and a slower-moving library benefits from its own cadence.
  [Zig std docs](https://ziglang.org/documentation/master/std/)
- **Go std:** broad (net/http, json, crypto) and the reason Go programs
  rarely need dependencies. That breadth took a large team a decade; `std`
  takes Go's module *list* as a menu, not a first-cut target.
  [Go packages](https://pkg.go.dev/std)
- **stb (stb_ds, stb_sprintf):** single-header, public domain, beloved for
  zero integration cost. mc's package model already removes integration
  cost, so `std` can use normal `.c` files; stb_ds's macro vectors and
  stb_sprintf's CRT-independent formatting are direct design references.
  [nothings/stb](https://github.com/nothings/stb)
- **klib:** macro-generated, very fast containers (`khash`, `kvec`); the
  generated-code style produces hard tcc/LSP diagnostics, so `std` keeps
  macros thin over real functions. [attractivechaos/klib](https://github.com/attractivechaos/klib)
- **sds:** strings with a hidden header so they stay `char *`-compatible.
  Clever but easy to misuse (passing a plain `char *` to `sdslen`); `std`
  prefers an explicit `{ptr, len}` view plus a builder that is always
  NUL-terminated for libc interop. [antirez/sds](https://github.com/antirez/sds)

## Open questions

1. **Prefix:** `std_` (recommended) or `mc_`? This also decides whether the
   include root is `<std/...>` or something like `<mcstd/...>`.
2. **Embedded seed:** should `mc` embed the recommended `std` archive so
   `mc add std` works offline and without `git`, or stay network-only?
3. **C floor:** C99 everywhere (recommended), or require `-std=c11` and use
   `_Generic` for `std_print` argument typing? Either way, fix
   `mc build` ignoring `build.c_standard` first.
4. **json in 0.1 or as a separate package?** Recommendation is separate
   (`mc-json`) so the registry has a second real entry on day one.
5. **Repo home and license:** `nightconcept/mc-std`, MIT OR Apache-2.0 like
   `mc`? (A permissive license matters because consumers compile it in.)
6. **Threads timeline:** accept a hand-written Win32/pthreads shim in std
   0.2, or wait for the tinycc fork to grow `<threads.h>`?

## Implementation order

1. Fix `mc build` to pass `build.c_standard` (default `c99`) to tcc; add an
   `__MC_VERSION__` predefine.
2. Create `mc-std` with `core`, `alloc`, `str`, `vec` and tests run by
   `mc test` on all three OSes.
3. Add `map`, `fmt`, `path`, `fs`, `os`, `time`; Windows UTF-16 boundary
   tests with non-ASCII paths.
4. Built-in `std` name in `mc add`; tag `v0.1.0`.
5. After 003: register `std` in the index and route `mc add std` through it.
