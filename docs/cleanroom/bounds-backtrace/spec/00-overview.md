# Clean-room round 2: `bt-exe.o` and `bcheck.o`: overview

This directory specifies first-party (MIT OR Apache-2.0) replacements for
the last TinyCC LGPL code that can end up inside a user's program:

| Original | Object | Linked into | Spec |
| --- | --- | --- | --- |
| `lib/bt-exe.c`, which compiles the backtrace part of `tccrun.c` (LGPL-2.1 header) | `bt-exe.o` | executables built with `-bt` or `-b` | 40, 41 |
| `lib/bcheck.c` (LGPL-2.1 header) | `bcheck.o` | executables and in-memory runs built with `-b` | 50, 51, 52 |

It continues the completed first round recorded in
`docs/cleanroom/runtime/` (README, spec/, REVIEW.md). The same process
applies: this spec (written with access to the originals) → an implementer
who never sees TinyCC sources or the staged original objects → an independent
similarity review. The first round's ground rules for runtime sources
(`docs/cleanroom/runtime/spec/00-overview.md` §1: compiled by tcc itself,
C99 plus GNU extensions accepted by tcc, leading underscores on macOS, loose
objects requested by exact file name, no identifiers from TinyCC other than
the public/ABI names) hold here too. The implementer may read the whole
first-round spec set and mc's own first-party runtime (`src/runtime/**`),
which are MIT.

Documents:

- [40-bt-exe.md](40-bt-exe.md): engine interface, module registration,
  fatal-error handlers, frame walk, output format.
- [41-line-info.md](41-line-info.md): stabs and DWARF line-table decoding
  as tcc emits them.
- [50-bcheck-interface.md](50-bcheck-interface.md): every entry point and
  data table the compiler, the host and users dictate.
- [51-bcheck-semantics.md](51-bcheck-semantics.md): regions, checks, heap,
  stack objects, setjmp/longjmp, signals, threads, fork, lifecycle.
- [52-bcheck-reporting.md](52-bcheck-reporting.md): messages, fatality,
  environment variables.
- [60-testing.md](60-testing.md): baseline comparison method, test matrix,
  current coverage and its gaps.

Requirement keywords: "must" = required; "should"/"recommended" = deliberate
change from the original that this spec asks for (the implementer records
old and new behavior); "may" = free choice. Facts about the original are
given only where they define compatible behavior or motivate a change.

## 1. Source provenance of this spec

TinyCC as pinned by `build.zig.zon` (`.tinycc`, archive of
`nightconcept/tinycc` commit `08476b73a6e9`, package hash
`N-V-__8AANoGRwB4awCmbNdi5TmUYl1HDxsF_78sYwNtGnrd`). That hash is not in
`zig-pkg/`; the spec author read it from the package tarball in Zig's global
cache. `lib/bcheck.c`, `lib/bt-exe.c` and `tccrun.c` are byte-identical in
all 13 TinyCC copies in `zig-pkg/`. In this version `lib/bt-exe.c` defines
`ONE_SOURCE` as **1** (not 0) before including `tccrun.c`; nothing in these
specs depends on that.

## 2. Per-target objects and staging

`scripts/build.py` builds the runtime for the host only. Both objects are in
`COMMON_LOOSE` and in `TINYCC_RUNTIME_SOURCES` (taken from TinyCC's `lib/`
today), on every target:

| Target | CI/release | `bt-exe.o` | `bcheck.o` | Notes |
| --- | --- | --- | --- | --- |
| windows x86_64 | yes | yes | yes | PE; staged as `.obj` renamed to `.o` under `mc-runtime/lib/`; also `bt-dll.o` (first-party) |
| linux x86_64 | yes | yes | yes | ELF, glibc; staged in `mc-runtime/` |
| macos arm64 | yes | yes | yes | Mach-O, libSystem; leading underscore. `-b` is not exercised by mc's tests on arm64 today; establish the baseline first |
| linux arm64 | no (build.py supports it) | yes | yes | ELF, glibc |

Each source is compiled by the freshly built plain `tcc` with
`tcc -c <src> -o <obj> -B <tinycc> -I <first-party include> -I <tinycc>
-I <tcc-config> [-I win32/include -I win32/include/winapi]`, no `-g`, no
`-bt`, no `-b`. `self_compile` derives the object name from the source stem,
so the new sources must have the stems `bt-exe` and `bcheck` (or be renamed
when staged): tcc requests them as `bt-exe.o` and `bcheck.o`.

Integration steps for the implementer:

1. Put the new sources under `src/runtime/lib/` (e.g. `bt-exe.c`,
   `bcheck.c`, plus any `static` helpers they `#include`; one translation
   unit per object is simplest because each is one loose object).
2. Remove `bt-exe.c` and `bcheck.c` from `TINYCC_RUNTIME_SOURCES` in
   `scripts/build.py`. If 52 §2 option (a) is chosen, add a per-file flag
   (line info) for `bcheck.c` to `self_compile`.
3. Update `docs/licensing.md` (tables and the `-b`/`-bt` review notes),
   `THIRD_PARTY_NOTICES`/`licenses/` if they mention these files, and the
   ROADMAP item.
4. If `__bound_calloc`/`__bound_memalign` become DLL-forwardable (50 §2.5),
   extend the first-party `src/runtime/lib/win32/bt-dll.c` group.
5. Extend the test harnesses (60 §3).

When each is linked (from the compiler, dictated):

- `bt-exe.o`: executables (not DLLs/shared objects, not `-run`) whenever
  `-bt` or `-b` is given. See 40 §1.
- `bcheck.o`: every output except DLLs/shared objects whenever `-b` is
  given, including in-memory runs (`mc tcc -b -run`, `mc run` with `-b`).
- `mc test` passes `-bt` and runs in memory: it uses neither object (its
  crash backtraces come from the engine compiled into mc). `mc test`'s output
  parsing (drop lines containing `mc/test_main.c:`) therefore does not
  depend on these objects, but the replacement's line format must stay
  identical to the in-memory engine's so that executables and `mc run`
  agree (40 §4.4).

## 3. Public references the implementer may use

- ISO C (N1256, N1570): `setjmp`/`longjmp` (7.13), signal handling (7.14),
  string functions (7.21 / 7.24: exact access semantics of `strncpy`,
  `strncat`, `memcmp` ...), memory management functions (7.20.3 / 7.22.3).
- POSIX.1-2017: `sigaction`, `SA_SIGINFO`, `siginfo_t` codes (`FPE_INTDIV`,
  `FPE_FLTDIV`), `sigprocmask`/`pthread_sigmask`, `sigsetjmp`/`siglongjmp`,
  `sigaltstack`, `pthread_create`, `pthread_key_create`, `fork` and
  `pthread_atfork` semantics, `mmap`/`munmap`, `dlsym` with `RTLD_NEXT` /
  `RTLD_DEFAULT` (GNU and Apple man pages).
- Linux man pages: `getcontext`/`ucontext_t`, `gettid`, `proc(5)`; glibc
  manual (`__libc_freeres`, malloc interposition: "Replacing malloc").
- Apple: `<sys/ucontext.h>` / `<mach/arm/_structs.h>` (`__ss.__pc`,
  `__ss.__fp`), `pthread_threadid_np`, dyld two-level namespace docs.
- Microsoft Learn: Vectored Exception Handling (`AddVectoredExceptionHandler`),
  `EXCEPTION_POINTERS`/`EXCEPTION_RECORD`/`CONTEXT` (x64), exception codes
  (`EXCEPTION_ACCESS_VIOLATION`, `EXCEPTION_STACK_OVERFLOW`, ...),
  `VirtualQuery`/`MEMORY_BASIC_INFORMATION`, `SetThreadStackGuarantee`,
  `GetCurrentThreadId`, TLS (`TlsAlloc`...), critical sections / SRW locks,
  CRT `signal`, `__argv`/`__wargv`, `_aligned_malloc`; "x64 calling
  convention" and "x64 stack usage" (RBP frame chains).
- System V AMD64 psABI (frame pointer and return address layout), AAPCS64
  (frame records: X29 points at {previous X29, X30}).
- ELF gABI (sections, relocations, dynamic symbol preemption), PE/COFF
  specification (base relocations, image base, ASLR), Mach-O docs
  (`__PAGEZERO`).
- "The 'stabs' debug format" (GNU), DWARF 2, 4 and 5 standards (section 6.2,
  line number information; section 7 encodings).
- R. W. M. Jones and P. H. J. Kelly, "Backwards-compatible bounds checking
  for arrays and pointers in C programs", AADEBUG 1997 (the method).
- General data-structure literature for an ordered interval map (for
  example balanced search trees, skip lists, or page-indexed tables). Do not
  consult TinyCC's sources or documentation (`tcc-doc.texi`); everything
  needed from them is in these specs.
- mc's sources and tests, the first-round specs, and black-box runs of the
  baseline build (60 §1).

## 4. Size estimate

Original sizes for orientation: `bcheck.c` 2261 lines; the part of
`tccrun.c` compiled into `bt-exe.o` about 900 lines plus 90 in `bt-exe.c`.

| Piece | Estimate (new code, C) |
| --- | --- |
| bt-exe: registration, handlers (POSIX + Windows), frame walk, output | 350-450 lines |
| bt-exe: stabs decoder | 120-180 lines |
| bt-exe: DWARF line decoder (v2-5) | 250-350 lines |
| bcheck: region map (ordered interval structure, locking, per-thread state) | 300-450 lines |
| bcheck: pointer checks, locals, alloca, setjmp/longjmp | 250-350 lines |
| bcheck: heap wrappers, bootstrap, quarantine, strdup, mmap | 250-350 lines |
| bcheck: string/memory wrappers | 200-300 lines |
| bcheck: interposers (signal, sigaction, fork, pthread_create), init/exit, env vars, reports | 250-350 lines |
| Tests (Python harness additions + C programs) | 600-900 lines |

Total roughly 2000-2800 lines of runtime C plus tests; one implementer
session per object is realistic.

## 5. Recommended scope

Two implementation rounds, **bt-exe first**:

1. **Round A, `bt-exe.o`** (40, 41). Smaller, self-contained, every `-bt`
   and every `-b` executable contains it, and it is fully testable without
   the checker. The contract with `bcheck.o` is only the two weak calls.
   After round A, a `-bt` executable is LGPL-free.
2. **Round B, `bcheck.o`** (50-52). Larger, with more platform-specific
   risk (interposition, threads, fork, signals). Its reports go through
   `bt-log.o` and the engine, so having the new engine first lets the
   round-B tests compare against a stable reporter. After round B, `-b`
   executables are LGPL-free.

Each round gets its own implementer and its own review, as in round 1. The
review's similarity tooling (`docs/cleanroom/runtime/similarity.py`) needs the
original file list extended with `lib/bcheck.c`, `lib/bt-exe.c` and
`tccrun.c`.

## 6. Open questions for the user (decide before implementation)

1. **Output format.** Keep TinyCC's exact backtrace and BCHECK formats
   (recommended: the legacy tests compare them, `mc test`/`mc run` print the
   same format from the in-memory engine, and users' scripts may grep
   `RUNTIME ERROR:`), or define mc's own clearer format? A new format would
   have to be changed in the in-memory engine too (mc's copy of `tccrun.c`,
   which stays TinyCC code), and the legacy `.expect` files would diverge.
   Suggested middle ground: keep the line format, but print addresses in
   BCHECK messages uniformly as `0x%016llx` on every platform (today it is
   the C library's `%p`, which differs between glibc and msvcrt, and region
   bounds are truncated to 32 bits on Windows).
2. **Windows first-chance handler.** Keep the original's "every unknown
   exception code is fatal" (kills programs that use `OutputDebugString`,
   C++ exceptions or SEH internally), or only treat 0xC-severity codes as
   fatal (recommended)?
3. **Behavior fixes in the checker** (each detects more or crashes less;
   none changes a 112_backtrace expected line): `SIG_IGN` pass-through,
   Windows `signal` not crashing, wide `argv` not registered as bytes,
   `calloc` overflow check, the extra `strncpy`/`strncat` padding and
   terminator checks (52 §3), invalid-free
   detection for interior pointers, realloc of a quarantined block,
   macOS thread identity, `mmap` failure. Accept all (recommended) or keep
   bug-compatibility for some?
4. **`malloc(0)`**: keep registering 1 accessible byte (original) or 0?
5. **Environment variable names**: keep `TCC_BOUNDS_*` only (recommended,
   documented TinyCC interface), or also accept `MC_BOUNDS_*` aliases?
6. **Formats of `TCC_BOUNDS_PRINT_HEAP` / `PRINT_STATISTIC` /
   `PRINT_CALLS`**: free for mc to define (the originals embed build paths
   and internal names). Proposal: `BCHECK: leak: <kind> <size> bytes at
   0x...` per block.
7. **Stack overflow reporting**: add an alternate signal stack (POSIX) /
   stack guarantee (Windows) so stack overflow prints a backtrace (new
   behavior), or keep silent death?
8. **Top frame on Windows**: also stop the walk at `wmain`/`WinMain`/
   `wWinMain` (today only `main`)?
9. **Reporting route** (52 §2): option (b) (pass the user frame directly to
   the engine) is recommended; confirm that changing nothing in `build.py`
   flags is preferred.

## 7. Concerns

- **The in-memory engine stays TinyCC.** `mc run`/`mc test` backtraces keep
  coming from mc's statically linked TinyCC (`tccrun.c`), which is LGPL and
  is covered by mc's existing relinking compliance. This round only removes
  LGPL code from *user* binaries. The host also calls `__bound_init(…, 1)`
  and `__bound_exit()` by name: those signatures are frozen by kept code.
- **Spec-to-code distance.** The checker's observable behavior is tightly
  specified (message strings, check order, spans), which is required for
  compatibility but will make some short wrapper functions look alike.
  Reviewers should treat label strings, check order and the region rules
  as dictated (52 §3, 51 §2-3).
- **Training-data exposure.** `bcheck.c` and `tccrun.c` are widely
  mirrored; the implementer (a language model) may recall their structure.
  The spec deliberately does not describe the original's data structures or
  code organisation; the review should check that the region map and the
  decoders are independent designs.
- **Platform risk.** macOS arm64 `-b` has no test coverage in mc today; the
  baseline may itself be broken there. Establish it first and document.
  Interposing `malloc` and friends on macOS only affects the program's own
  calls (two-level namespace); that is current behavior.
- **Stabs address reconstruction** under PIE/ASLR is defined by the
  compiler's data (40 §2.1, 41 §1.2) and works today on the CI targets;
  the implementer must verify on each target rather than reason from first
  principles.
- **Gaps in mc's harness** (60 §3): most upstream `-b` tests currently run
  without `-b` or are skipped, so today's green CI says little about the
  original checker. Fixing the harness is part of the work and may expose
  baseline failures that are not regressions.
- **Signal-handler safety**: both the original engine and checker call
  `vfprintf`/`exit` from signal handlers (not async-signal-safe). The
  replacement may reduce this (pre-formatted single writes) but cannot fully
  avoid it while keeping `exit(255)` semantics that flush stdio.

## Decisions applied (orchestrator, 2026-12-02)

Project has no users yet; the recommended answers to §6 are adopted unless
the user overrides them:

1. Keep TinyCC's backtrace and BCHECK output formats (mc run/test and the
   legacy expected files depend on them).
2. Windows: only severe exception codes (0xC…) are fatal.
3. Fix the listed defects instead of staying bug-compatible.
4. `malloc(0)` keeps one readable byte.
5. Accept `MC_BOUNDS_*` aliases alongside `TCC_BOUNDS_*`.
6. The implementer defines the heap/statistics/call-trace dump formats.
7. Add an alternate signal stack so stack overflow prints a backtrace.
8. Windows: also stop the walk at `wmain`/`WinMain`.
9. Use the recommended way of starting reports at the user's code (no
   build.py flag change).

Round 1 implements bt-exe only (`40-bt-exe.md`, `41-line-info.md`); bcheck
follows in round 2 with a fresh implementer.

## Provenance note (review, 2026-12-02)

This spec was written from fork commit `08476b73`. The pin moved to
`e54ac521` during round 1; `lib/bt-exe.c` and `tccrun.c` changed only outside
the backtrace code (verified byte-identical in that range by the reviewer),
so the spec still describes the pinned sources.
