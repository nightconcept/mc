# Testing and black-box comparison

## 1. Baseline

Before swapping anything, keep a copy of the current build as the baseline:
`build/tcc[.exe]` and `build/mc-runtime/` (the staged `bt-exe.o` and
`bcheck.o` there are the originals). Run each test program with both
toolchains:

```
baseline/tcc -B baseline/mc-runtime <flags> prog.c -o prog_old
build/tcc    -B build/mc-runtime    <flags> prog.c -o prog_new
```

and compare exit status, stdout and stderr after normalising addresses with
the TinyCC filter (any run of 5+ characters from `[0-9A-Fa-fx]` becomes
`........`, then `0x<hex>` becomes `0x?`). Also run in memory
(`tcc -run`, `mc run`) where noted: there `bcheck.o` is used but the engine is
mc's, so it checks the checker independently of `bt-exe.o`.

Running the baseline binaries is ordinary black-box testing and is allowed
for the implementer. Reading the baseline objects' code (disassembly, symbol
dumps beyond what these specs state) is not.

Where this spec asks for a deliberate change (marked "should"/"recommended"
or listed in 00 §6), record the old and new outputs in the implementation
log instead of matching.

## 2. Test matrix

Run on Windows x64, Linux x86_64 and macOS arm64 (Linux arm64 when
available). E = executable built with the flags; R = `-run`.

### bt-exe (40, 41)

| # | Program | Flags | Mode | Expected |
| --- | --- | --- | --- | --- |
| B1 | 112_backtrace `test_backtrace_1` (null store 3 calls deep) | `-bt` | E | 4 lines as in its expect, status 255 |
| B2 | same | `-bt -gdwarf` | E | same lines (file name may differ only by directory, 41 §2.4) |
| B3 | 112 `test_tcc_backtrace_2` (`tcc_backtrace` then `exit(34)`) | `-bt` | E | its expect, status 34 |
| B4 | 113_btdll recipe (exe + 2 shared objects/DLLs) | `-bt` | E | its 6 lines |
| B5 | Windows `windows_btdll_test` (tests/test_runtime.py) | `-bt` | E | passes |
| B6 | `backtrace_test` (tests/test_runtime.py) | `-bt` | E, R | passes |
| B7 | recursion 12 deep then crash | `-bt1`, `-bt3`, `-bt`, `-bt40` | E | 1, 3 and 6 lines; with 40 every frame down to `main` and nothing below it |
| B8 | integer `/0`, `abort()`, `assert`, `__builtin_trap`, `raise(SIGBUS)` | `-bt` | E | reasons per 40 §4.5 |
| B9 | Windows: `RaiseException(0xE0000001,...)`, `OutputDebugStringA`, `DebugBreak()` | `-bt` | E | per decision in 00 §6 |
| B10 | stack overflow | `-bt` | E | record |
| B11 | 4 threads x 1000 `tcc_backtrace` calls | `-bt` | E | no interleaved lines |
| B12 | crash in `#include`d inline function; `#line` | `-bt`, `-bt -gdwarf` | E | header/virtual file names |
| B13 | crash in a function with a 20 KB frame | `-bt` | E | all callers |
| B14 | `wmain` program crashing | `-bt` | E | record (original continues past `wmain`) |
| B15 | user constructor calling `tcc_backtrace` | `-bt` | E | message printed |
| B16 | random/corrupt frame chain: `tcc_backtrace` after overwriting the saved frame pointer of the caller with garbage (via a volatile pointer to its own frame) | `-bt` | E | no hang; exits 255 or prints fewer frames |
| B17 | same exe run 20 times (Windows ASLR) | `-bt` | E | identical normalised output |

### bcheck (50-52)

Out-of-bounds on every kind of object, reads and writes, each as a separate
run (status 255 and one BCHECK report followed by the RUNTIME ERROR line,
unless stated):

| # | Case | Expected |
| --- | --- | --- |
| C1 | global `int g[10]`, read/write `g[10]` | outside-of-region report (size 4), then invalid memory access |
| C2 | local array, address-taken local scalar `(&x)[1]` | same |
| C3 | heap `malloc(16)`, `p[4]` as int | same |
| C4 | `alloca(n)` then `p[n]`; VLA `v[n]` | same (existing `alloca_test`) |
| C5 | struct member through pointer past the end (`ps[3] = ps[2]` of 112 `test_bcheck_1`) | `invalid pointer ..., size 0x? in memmove dest`, status 255 |
| C6 | use after free (read and write) | outside-of-region report |
| C7 | double free | `freeing invalid region` |
| C8 | `free(p + 1)`, `free(&local)` | record original (passes to libc); new per decision |
| C9 | every `test_bcheck_100`..`132` of 112_backtrace | its expected line |
| C10 | `strncpy(dst10, "ab", 100)` | original: no report (dest checked for 3); new: `strncpy dest` |
| C11 | realloc shrink 16 -> 8 then `q[2]` as int; grow 8 -> 64 then `q[15]` | report; no report |
| C12 | `realloc(p, 0)` then `p[0]` | freed-region report |
| C13 | `calloc(SIZE_MAX/2, 4)` | NULL, no crash (new; original overflows) |
| C14 | `malloc(0)` then `p[0]` | original: no report; new per decision |
| C15 | `int a[10]; int *p = a + 10; p[-1]` | no report |
| C16 | `int *p = a + 11; p -= 5; *p` | only `RUNTIME ERROR: invalid memory access` (with `TCC_BOUNDS_WARN_POINTER_ADD`: a BCHECK line first) |
| C17 | `offsetof`-style `&((T *)0)->m` | no report |
| C18 | `boundtest.c` cases 1-18 (TinyCC `tests/boundtest.c`) | ok: 1 4 8 10 14 16 exit 0; fail: 2 5 6 7 9 11 12 13 15 17 18 non-zero |
| C19 | 115_bound_setjmp, 116_bound_setjmp2, 114_bound_signal (Linux, macOS), 121_struct_return, 122_vla_reuse, 132_bound_test, 117_builtins | built with `-b` (E and R): expected output, no reports |
| C20 | `signal(SIGPIPE, SIG_IGN); raise(SIGPIPE); puts("ok")` (Linux/macOS) | `ok` (original crashes) |
| C21 | Windows: `signal(SIGINT, h); raise(SIGINT)` | handler runs (original crashes at `signal`) |
| C22 | Windows `wmain` reading `argv[1][2]` | no report (original: false positive) |
| C23 | `argv` overrun: read `argv[0][strlen+1]` (Linux, Windows narrow) | report |
| C24 | 8 threads x (malloc/write/free loops + VLA + setjmp/longjmp) for 2 s | no report, no deadlock |
| C25 | fork in a multithreaded program, child allocates | child exits 0 |
| C26 | `__bounds_checking(1)` around an overrun | no report |
| C27 | env vars: each of the five, set to empty string | effect present |
| C28 | `TCC_BOUNDS_PRINT_HEAP` with one leaked malloc(10) | one leak line naming size 10 |
| C29 | DLL/shared object built with `-b` doing an overrun on its own global, exe with `-b` | report with DLL file:line; after unload no stale regions (load, unload, load again at same base, access) |
| C30 | `__builtin_memcpy` with overlap (non-Windows renames builtins too) | overlap report |
| C31 | `mmap` 4096 then access byte 4096 via `char *` | report (non-Windows) |
| C32 | TinyCC `tests/tcctest.c` built with `-b` (and `-b -bt1 -run`) | same output as without `-b` |
| C33 | tcc itself built with `-b` compiling `tcc.c` (`tccb` target of TinyCC's tests/Makefile) | succeeds (heavy stress test; optional, Linux) |

### Throughput (51 §2)

- `boundtest.c` case 3 (10^8 checked reads of a global array).
- A linked list of 10^6 heap nodes traversed 10 times.
- `qsort` of 10^6 ints in a malloc'd array with a checked comparator.

Compare run time against the baseline (target within about 2x).

## 3. What the current suites exercise (and gaps)

TinyCC's legacy suite (`tests/tests2`, driven by `tests/test_legacy.py`):

| Test | Upstream flags | In mc's harness today |
| --- | --- | --- |
| 112_backtrace | `-dt -b` (all sections via `-run`) | skipped (`KNOWN_SELFHOST_GAPS`: checker frames shown, 52 §2) |
| 113_btdll | `-bt` exe + 2 shared objects | skipped (custom recipe; not ported) |
| 114_bound_signal | `-b`, built as an executable | run with `-run` **without** `-b`; skipped on Windows |
| 115_bound_setjmp | `-b` | run **without** `-b` |
| 116_bound_setjmp2 | `-b` | run **without** `-b` |
| 117_builtins | `-run` then `-b -run` | skipped (custom recipe) |
| 121_struct_return, 122_vla_reuse | `-b` when bcheck is configured | run **without** `-b` |
| 126_bound_global | `-b`, built as an executable and run | only compiled with `-c` (never run) |
| 132_bound_test | `-b` | run **without** `-b` |

TinyCC's `tests/Makefile` targets `btest` (boundtest.c), `test1b`/`test3b`
(tcctest with `-b -bt1`), `test4` ("BCheck Auto Test": tcctest built with
`-b` into an executable) and `tccb` are not run by mc.

mc's own suites:

- `tests/test_runtime.py`: `alloca_test` (`-b -run`, x86_64 only, needs
  `BCHECK` in stderr), `backtrace_test` (`-bt -run` and a `-bt` executable,
  i.e. bt-exe), `windows_btdll_test` (`-bt` exe + DLL).
- `tests/test_toolchain.py`: `mc test` crash reporting (`-bt -run`, in-memory
  engine, not bt-exe).

Recommendation (part of the implementation round): add the upstream flags
for 114/115/116/121/122/132 to `EXTRA_FLAGS`, run 126 as an executable,
port the 113 and 117 recipes, take 112 out of `KNOWN_SELFHOST_GAPS` once
52 §2 is satisfied, and add the C and B rows above to
`tests/test_runtime.py`.
