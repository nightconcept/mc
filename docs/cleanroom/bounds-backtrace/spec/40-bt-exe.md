# `bt-exe.o`: the backtrace engine linked into `-bt` executables

(replaces `lib/bt-exe.c`, which compiles TinyCC's `tccrun.c` backtrace code
into the program)

Line-table decoding (stabs and DWARF) is specified separately in
[41-line-info.md](41-line-info.md). This file covers the interface, the
registration of modules, the fatal-error handlers, the frame walk and the
output format.

## 1. Purpose and when it is linked

A program built with `-bt[N]` (and every program built with `-b`, which
implies `-bt`) prints a source-level backtrace when it crashes, and can print
one on demand through `tcc_backtrace()`. In an in-memory run (`-run`, so `mc
run` and `mc test`) the engine is the one inside mc's own copy of TinyCC and
`bt-exe.o` is **not** used. In a built executable the engine has to live in
the program itself: that is `bt-exe.o`.

The compiler requests the loose object `bt-exe.o` by exact file name from its
library path:

| Output | `bt-exe.o` | `bt-log.o` | `bt-dll.o` | `bcheck.o` (if `-b`) | generated stub |
| --- | --- | --- | --- | --- | --- |
| executable (ELF, Mach-O, PE) | yes | yes | no | yes | constructor + destructor |
| shared object (ELF, Mach-O) | no | no | no | no | constructor + destructor |
| DLL (PE) | no | no | yes | no | constructor + destructor |
| memory (`-run`) | no | yes | no | yes | data record only |

`bt-log.o` and `bt-dll.o` are already first-party (see
`docs/cleanroom/runtime/spec/28-backtrace.md`). `bcheck.o` is specified in
50-52. On ELF targets `-bt` also makes the compiler add `-lpthread`, and
`-b` adds `-ldl` and `-lpthread`, so `bt-exe.o` may use pthreads.

Exactly one `bt-exe.o` exists per process: shared objects and DLLs built with
`-bt` register their debug data with the executable's engine (through
dynamic symbol resolution on ELF/Mach-O and through `bt-dll.o` on Windows).
If the executable was not built with `-bt`, a `-bt` shared object fails on
ELF with an unresolved `__bt_init` (at load or when its constructor runs),
and a `-bt` DLL terminates the process from `bt-dll.o` with a message.

## 2. Data contract with the compiler: the debug context record

For every linked module (executable, shared object, DLL; and the in-memory
image) the linker emits one data object, the *debug context record*,
object-level name `__rt_info` with **local** binding (so each module has its
own), pointer-aligned, in the module's writable data section. Pointer size P
is 8 on every mc target. Layout, in order:

| Offset | Field | Contents as emitted |
| --- | --- | --- |
| 0 | line table start | stabs: address of the stab entry array (`.stab`); DWARF: start of `.debug_line` |
| P | line table end | one past the end of that same section |
| 2P | string table | stabs: `.stabstr`; DWARF 5: `.debug_line_str`; DWARF 2-4: `.debug_str` |
| 3P | ELF symbol table start | 0 in executables/DLLs/shared objects (filled by the host only for `-run`) |
| 4P | ELF symbol table end | 0 (idem) |
| 5P | ELF string table | 0 (idem) |
| 6P | base address | see section 2.1 |
| 7P | bounds table | with `-b`: address of the module's global-bounds table (`.bounds` section, see 50 §3.1); otherwise 0 |
| 8P | top function | 0 in the image; set by the runtime |
| 9P | next | 0 in the image; free for the runtime's own use (the original used it as a list link) |
| 10P | caller count | 32-bit int: the N of `-bt<N>`; 0 means "default" (6) |
| 10P+4 | debug format | 32-bit int: 0 = stabs, otherwise the DWARF version (2, 3, 4 or 5) |

Total size 10P + 8 bytes. The runtime may write fields 6P, 8P and 9P; it must
not assume any other field is writable (the sections are in RELRO on ELF only
for `.bounds`, but treat the line data as read-only).

With mc's configuration `-bt` and `-b` produce **stabs** (format 0) unless the
user also passes `-gdwarf[-N]`; plain `-gdwarf` gives DWARF 5 (DWARF 2 when
targeting Mach-O). `-gstabs` forces stabs. When the debug sections are needed
at run time (`-bt`), the compiler marks them allocated, so they are loaded
with the image and the pointers above are valid run-time addresses.

### 2.1 The base address field

Stabs entries carry 32-bit address values, and on Mach-O the DWARF addresses
are image-relative; the base address field supplies the rest. What the linker
writes there:

- **ELF, stabs or DWARF:** the address of an absolute symbol with value 0,
  as a pointer-sized data relocation. In a non-PIE executable this is 0; in a
  shared object (or PIE) it is relocated to the module's load base.
- **PE:** the same absolute-0 pointer, covered by a base relocation, so it
  holds the image base the module was linked at, adjusted by the loader.
- **Mach-O executable with stabs:** the constant 2^32 (the size of
  `__PAGEZERO`), written by the linker directly.
- **Mach-O with DWARF:** the absolute-0 pointer.

Required run-time fix-up, Windows x64 only, done once in `__bt_init` before
the record is used: if the field is non-zero, let A be the allocation base of
the memory region that contains the record (the `AllocationBase` reported by
`VirtualQuery` for the record's address). Replace the field with
A − ((A − field) mod 2^32). This keeps the high 32 bits of the actual load
address and the low 32 bits implied by the link, which is what the 32-bit
stabs values need under ASLR (high-entropy image bases above 4 GiB).

How the field is used to rebuild addresses is part of 41.

## 3. External interface

Object-level names (on macOS add the leading underscore; C code compiled by
tcc gets it automatically).

### 3.1 Exports

```
void __bt_init(void *ctx, int is_exe);
void __bt_exit(void *ctx);
int  _tcc_backtrace(void *frame, const char *fmt, va_list ap);
```

- `ctx` points at a debug context record (section 2).
- `frame` points at a frame descriptor: three pointer-sized values, in order
  *ip* (a code address), *fp* (a frame-pointer value), *sp* (unused, may be
  0). This is the layout `bt-log.o` and the host (`-run`) use.
- `__bt_init` and `__bt_exit` must be **exported from the executable on
  Windows** (dllexport), because `bt-dll.o` in a `-bt` DLL looks them up by
  name with `GetProcAddress` on the main module. `_tcc_backtrace` only has to
  be a global symbol (it is referenced weakly by `bt-log.o` in the same
  executable). On ELF the executable must make `__bt_init`/`__bt_exit`
  resolvable by `-bt` shared objects linked against it; the 113_btdll
  recipe shows that an ordinary global definition is enough with tcc's
  linker (verify the same for shared objects loaded with `dlopen`).
- Calling convention: the platform C ABI (SysV x86_64, Microsoft x64,
  AAPCS64). `_tcc_backtrace` receives a `va_list` by value as the C ABI
  passes it.

### 3.2 Callers (all dictated)

- The generated stub of each module calls `__bt_init(&record, is_exe)` from a
  constructor, with `is_exe` = 1 in an executable and 0 in a shared
  object/DLL. In a PE DLL the stub first calls `__bt_init_dll(bcheck)`
  (bt-dll.o), which binds the forwarders.
- The stub's destructor calls `__bt_exit(&record)`.
- `bt-log.o`'s `tcc_backtrace(fmt, ...)` calls `_tcc_backtrace` with
  ip = its own return address and fp = its caller's frame pointer.
- `bcheck.o` reports through `tcc_backtrace` (or, at the implementer's
  choice, directly through `_tcc_backtrace`; see 52 §2).

### 3.3 Imports

- Weak: `main` (to know where to stop a walk), `__bound_init(void *table,
  int mode)` and `__bound_exit_dll(void *table)` (from `bcheck.o`, present
  only with `-b`). All must be weak so that a `-bt` program without `-b`
  links. (The new `bcheck.o` and `bt-exe.o` are replaced together, but
  `__bound_init`'s signature and its mode argument are also dictated by the
  host side, see 50 §2.6, so keep them.)
- C library: formatted output to `stderr`, `exit`, string functions.
- POSIX: `sigaction`, `sigemptyset`, `sigaddset`, `sigprocmask` (or
  `pthread_sigmask`), and the `ucontext_t` layout of the target. Note that
  with `-b` on Linux/macOS the program's `sigaction` is the bounds checker's
  interposer (51 §8), which is why the checker must be initialised first.
- Windows: `AddVectoredExceptionHandler`, `VirtualQuery`, a lock primitive.

## 4. Required behavior

### 4.1 Module registration

`__bt_init(ctx, is_exe)` must have these effects, in this order:

1. If the record's bounds-table field is non-zero, the bounds checker has
   been initialised and this module's global objects registered, by calling
   `__bound_init(table, -1)`, before anything else below (the handler
   installation in step 4 must go through an initialised checker).
2. On Windows x64, the base-address field has been fixed up (section 2.1).
3. The record is in the engine's set of registered modules. Lookups must
   consult the most recently registered module first (the original kept a
   list with newest first); within the contract, any order gives the same
   result because modules do not share code addresses.
4. If `is_exe` is non-zero: the record's top-function field is the address
   of `main` (null if the weak reference is unresolved), and the fatal-error
   handlers (section 4.4) are installed. They are installed only by the
   executable's call, never by a shared object's.

`__bt_exit(ctx)`: if the bounds-table field is non-zero, the module's global
objects are unregistered by `__bound_exit_dll(table)`; then the record is
removed from the registered set (a shared object being unloaded must not
leave a dangling record). Unknown records are ignored.

Registration and removal must be safe against concurrent use from other
threads (a shared object may be loaded or unloaded on one thread while
another thread prints a backtrace), so guard the set with a lock. The same
lock (or an equivalent mechanism) must serialise complete backtraces so that
the lines of two concurrent backtraces do not interleave.

Ordering facts the implementer must cope with:

- `__bt_init` runs from a constructor; other constructors (the user's, and
  `bcheck.o`'s own) may run before or after it. Handlers are not installed
  while earlier constructors run, and `_tcc_backtrace` may be called (via
  `tcc_backtrace` from a user constructor) before any record is registered:
  it must then still print the message, with unresolved frames.
- `__bt_exit` runs from a destructor and can run before or after other
  destructors, including `bcheck.o`'s exit processing.

### 4.2 `_tcc_backtrace(frame, fmt, ap)`

Formats a message and prints it with a backtrace to `stderr`. Returns 0.

Message:

- If `fmt` begins with `^` and contains a second `^`, the text between the
  two is a *skip token* and formatting starts after the second `^`. Frames
  whose source file name contains the skip token as a substring are not
  printed and do not count toward the frame limit (section 4.3).
  `bcheck.o` relies on this to hide its own frames (see 52 §2). The original
  limits the token to 39 bytes; supporting at least that is required.
- If (after the skip prefix) `fmt` begins with byte 0x01, that byte is
  dropped and *single-line mode* is on: only the first printed frame line is
  output, without a trailing newline, and the walk stops there. (Used by the
  bounds checker's call tracing.)
- The message is the `printf`-style formatting of the remaining `fmt` with
  `ap`. The original formats into a 200-byte buffer (so messages are
  truncated to 199 bytes); a larger limit is allowed, a smaller one is not.

### 4.3 The frame walk

- Frame 0's code address is `frame->ip`.
- Frame k (k >= 1) is found through the frame-pointer chain starting at
  `frame->fp`. All mc targets keep a frame record at the frame pointer:
  x86_64 (SysV and Microsoft x64, as tcc generates code with `rbp` frames)
  and AArch64 both store the previous frame pointer at [fp + 0] and the
  return address at [fp + 8]. Frame 1's address is the return address in the
  record at `frame->fp`; frame 2's is the return address in the record
  at the previous-fp stored there; and so on.
- The walk ends when a frame pointer below 0x1000 is reached (this includes
  0, the conventional end of the chain), when the frame limit is reached, or
  after printing the top frame (below).
- The original does no other validation of the chain. The replacement
  should additionally stop when the next frame pointer is not strictly
  greater than the current one or is not pointer-aligned (stacks grow down
  on all targets), so that a corrupt chain ends the walk instead of
  faulting inside the handler. This must not cut off valid traces.
- Frame limit: the caller-count field of the **first record consulted** (the
  most recently registered), or 6 when it is 0 or when no record is
  registered. It limits the number of printed lines, including the first.
  (The original takes both the limit and the debug format from that first
  record and uses them for every module; the replacement should decode each
  module with its own format field. The limit may stay global.)
- For each frame address, find source file, line, function name and function
  start address by consulting the registered modules in order (41). The
  first module that places the address inside one of its functions supplies
  the answer. Frames for which no module knows the function are still
  printed (as unknown).

Line attribution:

- For frame 0 (a faulting or current instruction) the line is the one whose
  code contains that address.
- For frames k >= 1 the address is a return address, which may already be
  the first instruction of the next line. The reported line must be the line
  of the call. The original achieves both with one rule, see 41 §1: an
  address equal to the end of a line-table row is attributed to that row.
  The replacement must give the same results for return addresses; for
  frame 0 it may either use the same rule or attribute an address equal to
  a row boundary to the following row (differs only when a fault happens on
  the first instruction of a line).

Stopping at the top: after printing a frame whose function start address
equals the top-function field of the record that resolved it (that is,
`main` of the executable), the walk ends. No frames below `main` (C runtime
startup) are printed. The replacement may also stop at `wmain`, `WinMain`
and `wWinMain` (weak references) on Windows, which the original does not
(today a `-bt` `wmain` program prints a few unresolved startup frames after
`wmain`); see open questions in 00.

### 4.4 Output format (dictated by compatibility; tests compare it)

One line per printed frame, written to `stderr`:

- Location: `<file>:<line>` when the frame's source file is known; otherwise
  the code address printed as `0x` followed by at least 8 lowercase hex
  digits, zero-padded (C `printf` `"0x%08llx"` of the address).
- Then `: at <func>` for the first printed frame, `: by <func>` for every
  later one. `<func>` is the function name, or `???` when unknown.
- The first printed frame then has `: <message>`.
- Then a newline (except in single-line mode).

`<file>` is the file name exactly as recorded in the debug information (41
§1.3 and §2.4): for stabs the path as given to the compiler (relative or
absolute, as typed), for DWARF the file-entry name. The original truncates
file and function names to 99 bytes; keeping at least that is required.

Examples (from the TinyCC tests; addresses vary):

```
112_backtrace.c:9: at f3: RUNTIME ERROR: invalid memory access
112_backtrace.c:14: by f2
112_backtrace.c:19: by f1
112_backtrace.c:24: by main
```

```
113_btdll.c:12: at f_1: hello from f_1() / 113_btdll.c:12
113_btdll.c:37: by main
```

```
0x7ff8f758569a: at ???: RUNTIME ERROR: caught exception 40010006
```

The original issues several separate writes per line and flushes after each.
The replacement may build each line (or the whole backtrace) in a buffer and
write it at once, which is preferable inside a signal handler; it must flush
`stderr` before returning or exiting. The bytes on `stderr` must be the same.

### 4.5 Fatal-error handlers

Installed once by the executable's `__bt_init`.

POSIX (Linux, macOS):

- Handlers with `SA_SIGINFO` for SIGFPE, SIGILL, SIGSEGV, SIGBUS and SIGABRT.
  Do not use `SA_RESETHAND`; the original also does not use `SA_NODEFER` or
  an alternate stack.
- On a signal: take ip and fp from the interrupted context (`ucontext_t`):
  Linux x86_64 `uc_mcontext.gregs[REG_RIP]` / `[REG_RBP]`; Linux AArch64
  `uc_mcontext.pc` / `uc_mcontext.regs[29]`; macOS AArch64
  `uc_mcontext->__ss.__pc` / `__ss.__fp`; macOS x86_64
  `uc_mcontext->__ss.__rip` / `__ss.__rbp` (public system headers).
- Print a backtrace from that frame with the message
  `RUNTIME ERROR: <reason>`, reasons:

  | Signal | Condition | Reason |
  | --- | --- | --- |
  | SIGFPE | `si_code` is `FPE_INTDIV` or `FPE_FLTDIV` | `division by zero` |
  | SIGFPE | any other code | `floating point exception` |
  | SIGSEGV, SIGBUS | | `invalid memory access` |
  | SIGILL | | `illegal instruction` |
  | SIGABRT | | `abort() called` |
  | other | | `caught signal <n>` (decimal) |

- Then unblock that signal for the thread and terminate with `exit(255)`
  (status 255; `exit`, so `atexit` handlers and destructors run and stdio is
  flushed: the expected outputs in the tests rely on earlier `printf` output
  appearing).
- Recommended (behavior change, see open questions): run the handler on an
  alternate signal stack so that stack overflow (which today kills the
  process silently on Linux) prints `RUNTIME ERROR: invalid memory access`
  (or a dedicated `stack overflow` reason).

Windows x64:

- A vectored exception handler registered first in the chain
  (`AddVectoredExceptionHandler` with First = 1).
- ip and fp from the `CONTEXT` record (`Rip`, `Rbp`; sp = `Rsp`).
- Exception codes and reasons:

  | Code | Reason | Then |
  | --- | --- | --- |
  | `EXCEPTION_ACCESS_VIOLATION` (0xC0000005) | `invalid memory access` | exit(255) |
  | `EXCEPTION_STACK_OVERFLOW` (0xC00000FD) | `stack overflow` | exit(255) |
  | `EXCEPTION_INT_DIVIDE_BY_ZERO` (0xC0000094) | `division by zero` | exit(255) |
  | `EXCEPTION_BREAKPOINT` (0x80000003), `EXCEPTION_SINGLE_STEP` (0x80000004) | `breakpoint/single-step exception:` printed with ip taken from the value at [Rsp] | return `EXCEPTION_CONTINUE_SEARCH` (no exit) |
  | any other | `caught exception <code>` with code as 8 lowercase hex digits (`%08x`) | exit(255) |

- Observed defect in the original (do not replicate without deciding, see
  open questions in 00): because the handler is first-chance and treats
  every other code as fatal, benign exceptions that Windows raises and
  handles internally kill the program. Confirmed: a `-bt` program calling
  `OutputDebugStringA` with no debugger attached dies with
  `RUNTIME ERROR: caught exception 40010006` and status 255. The same
  applies to C++ exceptions, `RaiseException`-based protocols and
  `__try/__except` blocks in third-party DLLs. Recommended replacement
  behavior: treat only codes with severity "error" (top two bits 11, codes
  0xCxxxxxxx) as fatal, report the breakpoint/single-step pair as today,
  and return `EXCEPTION_CONTINUE_SEARCH` for everything else without
  printing.
- Stack overflow: the original handler runs on the nearly exhausted stack
  and, in practice, the process dies with no output (observed: status
  0xC00000FD reported by the shell as 139 under Git Bash). A replacement
  that prints the message must keep its stack use small or switch stacks
  (`SetThreadStackGuarantee` is a public option).
- Note: `abort()` and `assert()` failures in msvcrt do not raise an
  exception (msvcrt prints its own message and exits with status 3), so no
  backtrace appears on Windows for them. That is current behavior and fine.

Both platforms: a fault while the engine's lock is held (for example a
fault inside the frame walk) must not deadlock the process forever. Use a
lock that the handler can give up on, or a recursion guard that makes a
nested fault terminate immediately with status 255.

## 5. Edge cases

- `tcc_backtrace` called before any module is registered, or with an empty
  frame chain (fp = 0): print the message line, location unknown.
- Frames in code without debug info (libc, system DLLs, objects built
  without `-g`/`-bt`): printed as `0x........: by ???`; the walk continues
  through them as long as they keep the frame-pointer chain (system code
  compiled without frame pointers breaks the chain; that is accepted).
- A fault inside a leaf C library function (e.g. `memcpy` given a bad
  pointer): frame 0 is the library address (unknown), and frame 1 comes
  from the frame-pointer register, which still holds the *calling user
  function's* frame, so the user function itself is skipped and its caller
  printed. Same as the original; acceptable.
- Several modules (exe + DLLs/shared objects): each module's addresses are
  resolved with its own record; `main` is the top only for the exe.
- `-bt1`: exactly one line. `-bt0` / `-bt`: 6.
- Recursion deeper than the limit: the limit cuts the output (the original
  prints six identical `by rec` lines for deep recursion).
- Very long messages: truncated, never overflowing.
- Programs that install their own SIGSEGV handler after startup replace the
  engine's handler; that is the program's choice.

## 6. Test ideas

Programs below are built with `mc tcc -bt prog.c -o prog` (stabs) and again
with `-bt -gdwarf` (DWARF), then run as executables, on each target. The
expected outputs are the original's; compare black-box (60).

1. Null dereference three calls deep (`main` -> `f1` -> `f2` -> `f3`): four
   lines exactly as the 112_backtrace example above, status 255, and
   `printf` output that was flushed before the crash still appears.
2. Line numbers: put each call on its own line and a statement after each
   call on the next line; check every `by` line names the call's line, not
   the following one. Repeat with the call as the last statement of a block
   and inside `if (...) f();` one-liners.
3. `tcc_backtrace("hello %d", 5)` from a function called by `main`: two
   lines, status 0, program continues.
4. Skip token: a helper in `helper_skipme.c` calling
   `tcc_backtrace("^skipme^msg")`: the first printed line is the helper's
   caller with `at` and the message. Single-line mode:
   `tcc_backtrace("\001one")` prints exactly `file:line: at f: one` with no
   newline.
5. `-bt1`, `-bt2`, `-bt10` with 12-deep recursion: 1, 2, 10 lines.
6. Integer division by zero: `division by zero` (all targets; on AArch64
   integer division does not trap, so expect normal completion there:
   check what the original does and match it).
7. `abort()` and a failing `assert` on Linux/macOS: `RUNTIME ERROR: abort()
   called`, status 255; first lines are libc frames (`0x...: at ???`), user
   frames follow.
8. `raise(SIGILL)` / `__builtin_trap()`: `illegal instruction`.
9. Windows: `RaiseException(0xE0000001, 0, 0, 0)`: original prints `caught
   exception e0000001` and exits 255; `OutputDebugStringA("x")`: original
   dies (see 4.5); record the chosen behavior.
10. Windows: `DebugBreak()` with no debugger: the breakpoint line is
    printed, then the process ends with the system's unhandled-exception
    behavior.
11. Stack overflow by unbounded recursion: record current behavior (no
    message on Windows; on Linux, killed by SIGSEGV), and the new behavior
    if an alternate stack is used.
12. DLL/shared object: 113_btdll recipe (exe + two shared objects all built
    with `-bt`, each calling `tcc_backtrace`): exactly the six lines of the
    113 expect. On Windows also the existing `windows_btdll_test` in
    `tests/test_runtime.py`.
13. Crash inside a function with a large frame (`__chkstk` on Windows,
    existing `BT_CRASH_C` in test_runtime.py) built as an executable: all
    three function names appear.
14. `#line 100 "virtual.c"` before a crashing function: location
    `virtual.c:10x`. A crash inside a `static inline` function from an
    included header: header file name and line.
15. File name forms: compile as `mc tcc -bt sub/dir/x.c`: stabs prints
    `sub/dir/x.c:N`; DWARF prints the file-entry name (41 §2.4). Absolute
    path on the command line.
16. Threads: two threads crash/print concurrently (`tcc_backtrace` in a loop
    from 4 threads): lines of different backtraces never interleave.
17. Constructor calling `tcc_backtrace` (runs possibly before `__bt_init`):
    message printed, no crash.
18. With `-b`: 126_bound_global built as an executable and run: exactly
    the two lines of its expect (after address filtering).
19. ASLR on Windows: run the same `-bt` exe several times (image base
    randomized, high-entropy); line numbers stay correct (exercises the
    base fix-up with stabs).
20. macOS: same as 1 and 2 with stabs and with `-gdwarf` (DWARF 2 and the
    base-address addition).
