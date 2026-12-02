# Clean-room round 2, part A: `bt-exe.o` implementation log (implementer)

Worktree: `D:/git/mc-wt/btexe`, branch `wip/btexe` (based on `dev/0.1.0`).
Scope: `bt-exe.o` only (spec 40, 41; test matrix 60 §2 "bt-exe").
`bcheck.o` is still built from TinyCC's `lib/bcheck.c`.

## Inputs

- Spec: `D:/git/mc-wt/cleanroom2/spec/00-overview.md` (incl. "Decisions
  applied"), `40-bt-exe.md`, `41-line-info.md`, `60-testing.md`, read in
  full. `50-52` (bcheck) were not needed and not read beyond the file list.
- First round: `D:/git/mc/docs/cleanroom/runtime/README.md`,
  `impl-log.md`, `spec/28-backtrace.md`. Not opened: `REVIEW.md`,
  `similarity.py` outputs, any similarity report.
- mc first-party code: `scripts/build.py`, `scripts/_env.py`,
  `tests/test_runtime.py`, `tests/test_legacy.py`,
  `src/runtime/lib/bt-log.c`, `src/runtime/lib/win32/bt-dll.c`,
  `src/runtime/lib/win32/crt.h`, `src/cli/mc.zig` (runtime cache stamp
  only), `docs/*.md`.
- Public references (from knowledge; no web pages were fetched): GNU "The
  'stabs' debug format" (stab entry layout, N_SO/N_SOL/N_BINCL/N_EINCL/
  N_FUN/N_SLINE values); DWARF 2/4/5 §6.2 (line-number state machine,
  header layouts, VLIW op_index formula) and §7 (DW_LNS/DW_LNE/DW_FORM/
  DW_LNCT values); POSIX sigaction/SA_SIGINFO/SA_ONSTACK, sigaltstack,
  pthread_sigmask, pthread mutexes; Linux and BSD `mincore` man pages;
  glibc `<sys/ucontext.h>` register names (REG_RIP/REG_RBP, AArch64
  `uc_mcontext.pc/regs[29]`); Apple `__ss.__pc/__fp/__rip/__rbp`;
  Microsoft Learn: AddVectoredExceptionHandler, EXCEPTION_POINTERS,
  EXCEPTION_RECORD, x64 CONTEXT field offsets, NTSTATUS severity bits,
  VirtualQuery/MEMORY_BASIC_INFORMATION, SetThreadStackGuarantee, SRW
  locks, GetCurrentThreadId, `_vsnprintf` (no terminator on truncation),
  `_exit`; SysV AMD64 psABI / Microsoft x64 / AAPCS64 frame records.

## Method

- No TinyCC source, header, test file, Makefile or document was opened,
  listed or grepped. Build and test tools read them mechanically; I looked
  only at pass/fail and at diagnostics about my own files.
- Compiler-output inspection, all of my own programs: Python scripts I
  wrote dumped `.stab`/`.stabstr`, the DWARF line program, and function
  symbols of objects compiled with `mc tcc -bt [-gdwarf] -c probe.c`, and
  the PE section table / stab entry 0 of a linked `-bt` exe. Findings used:
  entry 0 is all zero (no string-table size, so string reads cannot be
  bounded by the record); stab values are absolute (PE: link-time image
  base, so the base field is a load delta); tcc emits the function's first
  DWARF row *before* the 0xfe marker; the closing N_SO carries the unit's
  end address; DWARF line advances come after address advances.
- Baseline: a separate clone of `dev/0.1.0` (`D:/git/mc-wt/btbase/mc`, WSL
  `/tmp/btbase`) built with `scripts/build.py`; only its `mc` was run (black
  box) on my test programs. Its build tree was never opened.

## Per-file record

### `src/runtime/lib/bt-exe.c` (spec 40 §2, §3, §4.1-4.4)

Registry, walk, output, entry points. Judgment calls:

- **Lookup rule (40 §4.3, 41 §1.3/§2.4).** Rows are half-open
  `[start, next start)`. A return address is looked up at `address - 1`
  (inside the call instruction), a faulting instruction at its own address.
  For return addresses this gives exactly the call-line results the spec
  requires (identical to the inclusive-end rule except for zero-length
  rows); for a fault on the first instruction of a line or function it
  names that line/function (the spec permits this for frame 0). It also
  makes stack-overflow faults in a prologue name the right function.
  `_tcc_backtrace`'s frame 0 is treated as a return address (bt-log.o
  passes its own return address); the signal/exception path passes the
  faulting pc as exact, except the Windows breakpoint case (ip from [Rsp],
  a return address).
- Registry: intrusive list through the record's `next` field (40 §2 allows
  it), newest first, duplicate registration ignored; the executable's
  record remembered separately for the Windows entry-name check.
- Frame limit from the newest record (40 §4.3, "may stay global"); each
  module decoded with its own format field (the recommended change).
- Walk checks: frame pointer >= 0x1000, pointer-aligned, strictly above
  the previous one (recommended), **and readable** (`mincore` on POSIX,
  `VirtualQuery` on Windows). The last is my addition: constructors and
  threads are called from C-library code without frame pointers, so the
  chain beyond them can hold any value; this keeps the handler from
  faulting there. Verified it does not cut off valid traces (all line
  tests).
- Output: each line built in a fixed buffer and written with one `fputs`
  plus `fflush` (40 §4.4 allows). Names truncated at 255 bytes, messages at
  511 (spec minimum 99 / 199). Empty skip token (`"^^msg"`) means no skip
  (my choice; the spec does not cover it).
- Message formatting happens before the lock, so a bad user argument
  faults as a user fault, not as an engine fault.
- `__bt_exit` calls `__bound_exit_dll` before unlinking, as listed.

### `src/runtime/lib/bt/engine.h` (40 §2, 41 §3)

Record struct (field order from 40 §2's table), lookup result, a bounded
little-endian reader (ULEB/SLEB per DWARF §7.6) that sets a sticky error
flag instead of reading past its end.

### `src/runtime/lib/bt/stabs.c` (41 §1)

Single pass, no allocation, file stack of 64 names (deeper levels counted,
not named). Every address-bearing entry closes the range of the last
N_SLINE; N_FUN and N_SO also clear it so a range never spans into another
function/unit or into code without debug info between units. Code outside
a function is not attributed (41 §1.3). Accepts the GNU empty N_FUN.
String reads are bounded only by a 4096-byte scan limit when looking for
`:` or a trailing `/`; the string table itself has no size in the record.

### `src/runtime/lib/bt/dwarf.c` (41 §2, §3)

Standard state machine over all units; v2-5 headers; v5 entry formats
with the forms listed in 41 §2.2 plus sdata/flag/block forms, unknown form
→ unit skipped; 64-bit DWARF escape; VLIW op_index arithmetic; 0xfe
function marker. Design: rows are kept one behind (the pending row is
closed when the next row or end_sequence arrives); file names are looked
up lazily in the header only for the matching row (no tables copied);
`DW_LNE_define_file` names (v2-4) kept in a 16-entry array; out-of-range
`set_file` ignored. Because tcc emits the first row of a function just
before its marker, a marker at the pending row's address renames that row.
Mach-O: `set_address` operand plus the base field (`#ifdef __APPLE__`).
v5 `DW_FORM_strp` paths (they would need `.debug_str`, not in the record)
resolve to "unknown". A null string-table pointer yields unknown names.

### `src/runtime/lib/bt/posix.c` (40 §3.3, §4.5)

pthread mutex plus holder id; a fatal signal on the thread that holds the
lock `_exit(255)`s (40 §4.5 last paragraph). Handlers with
`SA_SIGINFO | SA_ONSTACK` on a 64 KiB static alternate stack, installed
only if the program has none (decision 7). Stack overflow on Linux keeps
the reason `invalid memory access` (one of the two the spec allows); only
the main thread gets the alternate stack (other threads still die silently
on overflow). Unblock + `exit(255)` as specified.

### `src/runtime/lib/bt/windows.c` (40 §2.1, §4.5)

Win32 declarations written out (no `<windows.h>`); CONTEXT struct written
from the documented x64 field list (Rsp 0x98, Rbp 0xa0, Rip 0xf8). SRW
lock (zero-initialised) plus holder thread id. Base fix-up formula as
given. Vectored handler first in chain; **decision 2 applied as
`(code & 0xf0000000) == 0xc0000000`**: the spec text says both "top two
bits 11" and "codes 0xCxxxxxxx"; I took the literal 0xC prefix (system
error codes) because the top-two-bits reading would still make C++
exceptions (0xE06D7363) and other customer codes fatal, which the spec
names as the defect to fix. `SetThreadStackGuarantee(64 KiB)` on the
main thread (decision 7). Decision 8: walk also ends after `wmain`,
`WinMain`, `wWinMain`, matched by name in the executable's record (no weak
symbol references, so a console program cannot be misdetected as GUI).

### `scripts/build.py`

`bt-exe.c` removed from `TINYCC_RUNTIME_SOURCES`; the name in
`COMMON_LOOSE` now resolves to `src/runtime/lib/bt-exe.c` (stem unchanged).

## Baseline vs new (black-box, normalised as in 60 §1)

| Case | Baseline (dev/0.1.0) | New |
| --- | --- | --- |
| null store 3 deep, stabs and DWARF (B1/B2) | 4 lines, 255 | identical |
| tcc_backtrace, -bt1/-bt3/-bt10/-bt40 recursion, skip token, `\001`, call-line cases, #line, inline header, 2nd unit, sub/dir and absolute names, 4-thread test, -b exe reports (B3, B6, B7, B11, B12, B13, B15) | (passes the new tests unchanged) | identical |
| Windows integer /0, AV, `RaiseException(0xC0001234)`, `DebugBreak` | lines as listed, 255 / 3 | identical |
| Windows `OutputDebugStringA` | `caught exception 40010006`, 255 | continues, 0 |
| Windows `RaiseException(0xE0000001)` unhandled | `caught exception e0000001`, 255 | no engine output; process ends with status 0xE0000001 (system default) |
| Windows software exception handled by a later VEH | killed, 255 | continues |
| Windows stack overflow | silent, 0xC00000FD | `RUNTIME ERROR: stack overflow` + frames, 255 |
| Windows `RaiseException(0xE0000002)` with the program's own later VEH resuming it | `caught exception e0000002`, 255 | continues, 0 |
| Linux stack overflow | silent SIGSEGV death (shell 139) | `invalid memory access` + 5 `by overflow`, 255 |
| Linux `assert` failure | glibc message, `abort() called` line, then **hangs** (engine faults on the glibc frame chain and deadlocks on its own lock; killed by `timeout`) | glibc message, `abort() called` line, 255 |
| Linux `abort`, `raise(SIGILL)`, `raise(SIGBUS)` | 2 lines (`at ???`, `by ???`), 255 | identical |
| corrupt saved frame pointer (B16) | Windows: engine faults, second report, 255; Linux: hangs | walk ends, program continues, 0 |
| `wmain` crash (B14) | `by wmain` then 2 unresolved startup frames | ends at `by wmain` |
| DWARF 2/3/4 (`-gdwarf-N`) | | identical to baseline |
| Windows DLL relocated by the loader (same preferred base as another DLL), stabs and DWARF | correct lines | identical |
| `126_bound_global` built with `-b` as an executable (legacy expect) | fails: bcheck's own frame shown as `0x...: at ???` and `%p` addresses | fails identically: needs the round-2 checker (52 §2); harness left unchanged |

Method of comparison: the new tests in `tests/test_runtime.py` were also run
with the baseline `mc` (Windows and Linux). All format tests (crash, depth,
lines, skip, threads, bcheck, shared objects) pass unchanged on the
baseline; only the deliberate changes above fail there.

## Tests added (`tests/test_runtime.py`)

`btexe_crash_test` (B1-B3, B13, /0, long message), `btexe_depth_test` (B7:
default, -bt1/2/10/40), `btexe_lines_test` (41 §4: call-line cases, #line,
inline header, two units, stabs and DWARF 5/4/2, `sub/dir` and absolute
file names), `btexe_skip_test` (40 §6 item 4), `btexe_threads_test` (B11,
B15), `btexe_fatal_test` (B8 POSIX signals, B10 stack overflow),
`btexe_robust_test` (B16 three corruption kinds, 41 §4 fuzz: 3000 random
stabs/DWARF records registered through `__bt_init`), `btexe_bcheck_test`
(B6/-b interplay), `linux_btexe_shared_test` (B4-like: two linked `.so`, one
`dlopen`ed, dlclose removes its record, crash in the `.so`),
`windows_btexe_test` (B9, B14, DLL crash, relocated DLL).

Not ported: TinyCC's `113_btdll` recipe (its build steps are in TinyCC's
Makefile, which I may not read; `linux_btexe_shared_test` and
`windows_btdll_test` cover the same shape). `112_backtrace` stays in
`KNOWN_SELFHOST_GAPS` (needs the round-2 checker, 60 §3).

## Untested

- macOS (arm64 and x86_64): nothing was run. `bt-exe.c` was compiled with
  `zig cc -target aarch64-macos` / `x86_64-macos` / `aarch64-linux-gnu`
  (clang, `-Wall -Wextra`, Zig's bundled libc headers) to check the
  ucontext field names, `mincore` prototype and the rest; it was not
  compiled by tcc for those targets. The Mach-O-specific parts (stabs base
  2^32, DWARF `set_address` plus base) follow the spec without
  verification.
- Linux arm64: compile check only (same as above).
- Windows high-entropy ASLR above 4 GiB: tcc images are not marked
  DYNAMIC_BASE; only a below-4 GiB relocation (DLL base collision) was
  exercised.
- Stack overflow in threads other than the main thread still dies silently
  (alternate stack / stack guarantee are set for the main thread only).

## Disclosures

- No rule breach that I am aware of. I did not open TinyCC sources,
  headers, tests, Makefiles or docs; did not inspect the staged runtime,
  `build/runtime/**`, `build/tcc-config/**` or the runtime caches; did not
  run `readelf`/`objdump`/`nm` on any object.
- Black-box only: the legacy harness and pytest-style assertion output
  showed the *expected output* text of `126_bound_global.expect` (two
  lines) in a failure diff; that is program output, not code, and it did
  not inform the engine.
- The DWARF/stabs dumps and PE section listings were of my own probe
  programs (`probe.c`), compiled and linked by mc. The linked exe also
  contained the original `bt-exe.o`; only its `.stab`/`.stabstr` section
  headers and entry 0 were read (that object has no debug info).

## Final results (branch rebased onto `dev/0.1.0` 03840e0, TinyCC pin e54ac521)

| Platform | build.py | test_runtime.py | test_legacy.py | test_toolchain.py |
| --- | --- | --- | --- | --- |
| Windows 11 x64 | ok | 23/23 ok | 120/120 (25 skipped) | ok |
| Linux x86_64 (WSL Debian, fresh clone) | ok | all ok (incl. `linux_btexe_shared_test`) | 127/127 (18 skipped) | ok |
| macOS arm64/x86_64, Linux arm64 | not run (clang syntax/compile check only) | | | |

## Follow-up: macOS arm64 CI failure (worktree `D:/git/mc-wt/btexe-mac`, branch `wip/btexe-mac` from `dev/0.1.0` fe60c02)

Symptom (CI log relayed by the orchestrator): `btexe_robust_test` printed
the two expected lines for modes 0 and 1, then the process ended with
status 255, no third report and no "survived". Diagnosis from the output
alone: status 255 with stdout lost is the engine's own nested-fault guard
(`_exit(255)` while holding the lock). So the walk of mode 1 (saved frame
pointer `0x7ffffffff000`) read the junk record. On macOS arm64 the stack
sits low (around 0x16f000000), so that pointer is aligned and above the
current frame, and `mincore` evidently did not reject the unmapped page the
way Linux does (ENOMEM).

Change (`src/runtime/lib/bt/posix.c`, `mcbt_frame_readable`): on macOS a
frame record is accepted only inside the current thread's stack,
`[top - size, top - 16]` with `top = pthread_get_stackaddr_np(self)`,
`size = pthread_get_stacksize_np(self)` (Apple `<pthread.h>`; plain field
reads, no allocation, fine in a signal handler). Every frame the walk
follows is on that stack (the handler runs on the faulting thread and walks
the interrupted frames, not the alternate stack). Linux keeps the `mincore`
probe: the orchestrator's suggestion `pthread_getattr_np` reads
`/proc/self/maps` through stdio for the main thread, which is not safe in a
signal handler and could allocate under the bounds checker. Known
limitation: on macOS, code running on a custom stack (coroutines, fibers)
gets its walk cut at the first frame record outside the pthread stack.

Verification: compiled for aarch64/x86_64 macOS and Linux with `zig cc`
(`-Wall -Wextra`, clean). Run: Windows `test_runtime.py` 23/23; Linux
(fresh WSL clone) `test_runtime.py` all ok (21 tests). macOS still not run here.
Access: same rules; nothing outside my own sources, tests and the CI text
quoted by the orchestrator was consulted.
