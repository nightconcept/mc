# Implementer log: bcheck.o (cleanroom round 3)

Implementer: Claude (Opus 5.5) agent, worktree `D:/git/mc-wt/bcheck`, branch
`wip/bcheck` (based on `dev/0.1.0` at b010c17). Spec: `D:/git/mc-wt/cleanroom3/spec/`
00, 50, 51, 52, 60, plus 40/41 for the backtrace-engine interface.

## What I read

- The spec files above.
- mc first-party code: `src/runtime/lib/bt-exe.c`, `bt/engine.h`, `bt/posix.c`,
  `bt/windows.c`, `bt-log.c`, `win32/bt-dll.c`, `win32/ctors.h`,
  `win32/console-start.c`, `win32/console-wstart.c`, `runmain.c`,
  `stackalloc-bound.S`, `include/sys/cdefs.h`; `scripts/build.py`,
  `scripts/notices.py`, `scripts/_env.py`; `tests/test_runtime.py`,
  `tests/test_legacy.py`; docs (`licensing.md`, `architecture.md`,
  `testing.md`, `run.md`, `build.md`, `conventions.md`); the round-1/2
  READMEs and implementer logs.
- Public references: ISO C 7.24 (string functions, strncpy padding, strncat
  terminator), 7.22.3 (memory management: malloc(0), calloc, realloc), 7.13
  (setjmp/longjmp), 7.14 (signal); POSIX `sigaction`, `pthread_key_create`,
  `pthread_sigmask`, `fork`, `mmap`/`munmap`, `dlsym` with `RTLD_NEXT`/
  `RTLD_DEFAULT`; glibc manual (`__ctype_b_loc` etc. as documented ctype table
  accessors, `__libc_freeres` as documented for memory debuggers); Microsoft
  Learn (SRW locks, `GetCurrentThreadId`, Fls*, Get/SetLastError, `__wargv`,
  `atexit`, malloc's 16-byte alignment on x64); AVL trees (Adelson-Velsky and
  Landis; textbook rotations, written from scratch).

I did not open, list, grep or diff any TinyCC source, header, test or
Makefile, the staged runtime material, the runtime caches, review material
or similarity outputs. I did not disassemble TinyCC objects.

## Files and spec sections

| File | Spec | Notes |
| --- | --- | --- |
| `src/runtime/lib/bcheck.c` | 50 sec. 1-3 (entry points, data contracts, init/exit), 51 sec. 1-3, 5-8 (region model, pointer rules, stack regions, setjmp/longjmp, user API, env vars), 52 sec. 1, 2, 4-6 (report formats, frame hiding, env-var dumps, never-fatal) | one TU, includes the parts below |
| `src/runtime/lib/bcheck/map.c` | 51 sec. 1-3 (region lookup: floor + one-past-end rule, stale stack regions, VLA reuse) | AVL tree, slab records |
| `src/runtime/lib/bcheck/heap.c` | 50 sec. 2.4-2.6, 51 sec. 4 (heap hooks, quarantine, malloc(0), calloc overflow, realloc rules, mmap) | |
| `src/runtime/lib/bcheck/strings.c` | 50 sec. 2.8, 51 sec. 4.4, 52 sec. 3 (labels and check order) | |
| `src/runtime/lib/bcheck/posix.c` | 50 sec. 2.7, 2.9, 51 sec. 5, 9 (interposition, signals incl. SIG_IGN fix, fork, threads, libc data regions) | |
| `src/runtime/lib/bcheck/windows.c` | 50 sec. 2.7, 51 sec. 5.5 (Windows: no signal wrapper, wmain argv) | |
| `src/runtime/lib/win32/bt-dll.c` | 50 sec. 2 (entry points a DLL forwards) | added `__bound_calloc`, `__bound_memalign` |
| `scripts/build.py` | 00 (wiring) | bcheck.c no longer taken from TinyCC |
| `tests/test_runtime.py` | 60 sec. 2 rows C1-C17, C20-C26, C29-C31 | `bcheck_cases_test`, `bcheck_env_test`, `bcheck_module_test`; `btexe_bcheck_test` updated |
| `tests/test_legacy.py` | 60 sec. 3 | -b flags, EXE_RUN, 117 recipe, filter regex |

## Judgment calls

- Region store: AVL tree with a slab pool and a 4-entry per-thread lookup
  cache invalidated by a global epoch. Chosen for worst-case O(log n), no
  amortised surprises under threads.
- Stale stack regions: on every stack-kind insert, regions overlapping the
  new one are dropped (general sweep), plus same-frame BLOCKs whose 16-rounded
  extent overlaps (VLA reuse, 51 sec. 3).
- Re-entrant allocator calls (the checker's own lock already held by this
  thread, e.g. from a signal handler): `realloc` returns NULL/ENOMEM, `free`
  leaks the block. Both are safe and rare.
- Signals on POSIX are deferred: a per-thread busy count covers the
  region lock (from before `pthread_mutex_lock` to after unlock) and every
  call into the C library's allocator; a signal arriving then is queued (8
  slots per thread, a signal already queued is merged) and its handler runs,
  with that signal blocked and errno preserved, when the count drops to zero.
  The first version ran handlers immediately with checking off and
  deadlocked on Linux in legacy 114_bound_signal (a handler interrupting the
  window between `pthread_mutex_lock` returning and the holder being
  recorded, or glibc's malloc). Found black box: /proc thread states
  (all futex waits), then reproduced with my own program (a signal storm
  against a thread in malloc/VLA code); the same program passes on the
  baseline. Real-time signals lose queuing while deferred.
- Performance (after Linux measured up to 4x the baseline):
  - pointer checks probe the per-thread cache inline;
  - counters and AVL heights are macros, because tcc does not inline;
  - region records are chained in address order, and `bc_floor` starts
    within two steps of its last answer (a global hint kept live on
    removal);
  - insertion is iterative, and rebalancing stops at the first unchanged
    height;
  - stack sweeps walk `prev` links;
  - POSIX "solo" mode skips the mutex until a second thread exists. Our
    `pthread_create` ends it before the new thread starts; so does the first
    state made for a thread created some other way (best effort, a small
    race only for threads the C library starts itself).
- Quarantine: 256 entries, freed bytes poisoned with 0x5A.
- Bootstrap pool (POSIX): 8 KiB, used only while dlsym resolves the real
  allocator.
- longjmp restores the signal-handler depth recorded at setjmp.
- Mode 1 (in memory): real functions resolved with RTLD_DEFAULT; no
  `__libc_freeres`; `pthread_key_delete`/`FlsFree` at exit.
- Windows: `signal` is not interposed (msvcrt's is used; fixes the crash);
  memalign is refused (EINVAL) above 16 bytes of alignment; `atexit` hook so
  `exit()` runs the checker's exit; FLS for thread state with the last-error
  code preserved; the starting thread uses a plain variable.
- Windows wide arguments: detected with the CRT's `__wargv` from
  `<stdlib.h>` (`__p___wargv` is not exported to tcc-linked programs).
- bt-dll.c: added forwarders for `__bound_calloc` and `__bound_memalign`,
  which the spec lists as entry points a -b DLL may call.
- Frame hiding: reports pass ip = return address of the entry point,
  fp = caller's frame (52 sec. 2 option b), so no checker frame is printed.
- Added detections beyond the spec's minimum: strncpy padding range (dest n)
  and the strncat terminator byte.
- Never-fatal modes print the report (52 sec. 6).
- Dump formats (decision 6): `BCHECK: leak: <kind> <size> bytes at 0x<hex>`,
  `BCHECK: stat: <name> <count>`, PRINT_CALLS through the engine's single-line
  mode: `file:line: at func: BCHECK call: name(0x..)`.
- Test harness: the address filter regex in `test_legacy.py` lacked `x`
  compared with 60's filter; fixed. 117_builtins recipe (run in memory
  without and then with `-b`) is my reading of 60 sec. 3, not taken from
  TinyCC's Makefile. My first version compared each run with the whole
  expected file; the Linux failure diff showed the expected text is the two
  runs' output one after the other, so the recipe now concatenates them.

## Baseline vs new (black box, Windows unless noted)

| Behaviour | Baseline (TinyCC bcheck.o) | New |
| --- | --- | --- |
| report frames | first line `at ???` inside the checker | starts at the user's frame |
| `signal()` under -b on Windows | crash | works |
| `SIG_IGN` on POSIX | crash (per spec) | works (Linux verified) |
| `free(p+1)`, `free(&local)` on Windows | heap exception | `BCHECK: freeing invalid region`, 255 |
| `strncpy` padding overrun | not detected | `invalid pointer ..., in strncpy dest` |
| `__bound_never_fatal(1)` / `TCC_BOUNDS_NEVER_FATAL` | silent | report printed, continues |
| PRINT_HEAP | `<build path>/bcheck.c, __bound_exit(): malloc found size 10` | `BCHECK: leak: malloc 10 bytes at 0x...` |
| PRINT_STATISTIC, PRINT_CALLS | TinyCC formats | mc formats (above) |
| `calloc` overflow | (spec: wrong) | NULL, ENOMEM |
| `malloc(0)` | (spec) | one readable byte |
| boundtest.c cases 1-18 exit status | as expected | identical |

Throughput (Linux x86_64 under WSL, -b, seconds, baseline -> new, final
version): array loop 0.76 -> 1.48, 1M-node list 0.50 -> 0.87, qsort 1M
0.39 -> 0.55, memset calls 0.06 -> 0.09.

Throughput (Windows, x86_64, -b, seconds; plain build in brackets; first
version, before the lookup changes):
array loop 1.28 -> 2.12 (0.09), 1M-node list 1.34 -> 1.99 (0.05),
qsort 1M 0.61 -> 0.82 (0.12), memset calls 0.09 -> 0.12 (0.01);
boundtest case 3: 1.39 -> 1.59. All within 2x of the baseline.

## Disclosures

- Running TinyCC's tests is mechanical: `test_legacy.py` and boundtest.c
  were compiled and run, with output compared by script. When a legacy test
  failed, the harness printed the expected output (`.expect` text, i.e.
  program output) of 126_bound_global and 117_builtins into my terminal. I
  saw only program output, no source.
- To locate `boundtest.c` I used `tinycc_dir()/tests/boundtest.c` by its known
  path, without listing the directory. An attempt to build `tcctest.c` (60
  row C32) failed on missing include paths (`config.h`, `tcclib.h`); the
  compiler's error lines named those headers. I did not search for them, so
  C32 is untested.
- `.zig-cache` hash files listing TinyCC file paths appeared in one grep
  output over the worktree (paths and sizes only, no content).
- Debugging the 114 hang: I ran the compiled test under a timeout, read
  /proc/<pid>/task/*/{stat,wchan} and /proc/<pid>/status of the hung
  process, and sent it SIGSEGV. No source, disassembly or debugger symbols
  of the test were looked at (gdb is not installed).
- Linux: a dlopen-ed `-b` shared object needs the host linked with
  `-rdynamic` (the baseline fails the same way without it); the test does so.
- No other breaches.

## Results (HEAD 87a8c30, rebased on dev/0.1.0 66a8856)

- Windows: build ok; legacy 120/120 (25 skipped) before -> 125/125 (20
  skipped) after; test_runtime and test_toolchain pass.
- Linux (WSL Debian, fresh clone): build ok; legacy 127/127 (18 skipped)
  before -> 129/129 (16 skipped) after; test_runtime and test_toolchain pass.
- macOS: not built or run.

## Follow-up: macOS argv (commit 641cfb1, on dev/0.1.0 ec06816)

macOS arm64 CI: `bcheck_cases_test` case `argv` (`argv[0][strlen + 1]`) was not
reported. Diagnosis: spec 50 sec. 2.6 / 51 sec. 5.5. On macOS, `__bound_main_arg` is
not a constructor, because macOS initializers are not handed
`(argc, argv, envp)` the way glibc's `.init_array` and mc's Windows startup
code are. Nothing else registered the argument strings either, so they were
unknown memory and went unchecked. The checker itself was active (all other
cases passed).

Fix: `bc_platform_program_args()` (posix.c), called once from the first
`__bound_init` of a process. On macOS it calls `__bound_main_arg` with
libSystem's `*_NSGetArgc()`, `*_NSGetArgv()` and `*_NSGetEnviron()`
(Apple's `<crt_externs.h>`, a public interface; declared by hand so no SDK
header is needed). These are the arrays dyld passes to `main`. Each string
is registered on its own (strlen + 1), as on Linux. Judgment calls:
- It is skipped in mode 1 (in-memory run), where the process arguments
  belong to mc, not the program; macOS `-run` programs' arguments stay
  unchecked, as the spec allows ("optional on macOS").
- It is a no-op on Linux, where the glibc constructor path is unchanged,
  and on Windows.
- It is hooked into `__bound_init` rather than a constructor of its own,
  because `__bt_init` runs from the executable's initializers after
  libSystem is set up.

Verification: Windows build + test_runtime, Linux (WSL, fresh clone) build +
test_runtime/test_toolchain/test_legacy. macOS not run here (CI). Sources
read: only my own bcheck files and the spec; nothing new accessed.
