# Backtrace support objects: `bt-log.o`, `bt-dll.o`, `bt-exe.o`

(replaces `lib/bt-log.c`, `lib/bt-dll.c`; documents the interface of
`lib/bt-exe.c`, which is recommended to be deferred)

All three are loose objects requested by exact name when a program is built
with `-bt` (backtraces on fatal errors; also implied by `-b`). `mc test`
passes `-bt` but runs in memory (`-run`), so in mc's own workflows only
`bt-log.o` is used, and the backtrace engine is mc's built-in copy of tccrun.c.
User executables built with `-bt` additionally get `bt-exe.o`.

## 1. When each object is linked

From `tcc_add_runtime` (tccelf.c, ELF/Mach-O) and `pe_add_runtime` (tccpe.c):

| Output | bt-exe.o | bt-log.o | bt-dll.o (PE only) | generated stub |
| --- | --- | --- | --- | --- |
| executable | yes | yes | no | yes |
| shared object / DLL | no | no | yes (PE) | yes |
| memory (`-run`) | no | yes | no | data only, no stub code |

The "generated stub" (`tcc_add_btstub` in tccelf.c) is:

1. A data object named `__rt_info` (object-level; local binding) laid out as
   the `rt_context` header in section 4.1, filled by the linker with pointers
   to the program's debug sections.
2. For non-memory output, compiled C equivalent to:
   - a constructor that, for a PE DLL only, first calls
     `__bt_init_dll(<1 if -b else 0>)`, and then (all outputs) calls
     `__bt_init(&__rt_info, <1 for an executable, 0 for a shared object/DLL>)`;
   - a destructor that calls `__bt_exit(&__rt_info)`.
3. For `-run`, tcc itself registers `_tcc_backtrace` (its own engine) as a
   symbol for the program and links `__rt_info` directly into its list.

Hard-coded names: `__bt_init`, `__bt_exit`, `__bt_init_dll`, `tcc_backtrace`,
`_tcc_backtrace`, `__rt_info`, and the `__bound_*` names listed in 3.2.

## 2. `bt-log.o` (replace)

### 2.1 Interface

| Symbol | Prototype | Notes |
| --- | --- | --- |
| `tcc_backtrace` | `int tcc_backtrace(const char *fmt, ...)` | public API for user code (TinyCC documents it as a function a program may declare and call to print a backtrace with a message). On Windows it must be exported from the EXE (`__declspec(dllexport)`), because `bt-dll.o` in DLLs looks it up with `GetProcAddress`. |

Weak import: `_tcc_backtrace`:

```
struct rt_frame { void *ip; void *fp; void *sp; };   /* three pointers */
int _tcc_backtrace(struct rt_frame *f, const char *fmt, va_list ap);
```

provided by `bt-exe.o` (executables) or by tcc in the host (`-run`). Must be a
weak reference: in a DLL link `bt-log.o` is not used, but in any link where
nothing provides it the program must still link and run.

### 2.2 Required behavior

1. If `_tcc_backtrace` is available (non-null weak reference):
   - Build a frame: `ip` = the return address of `tcc_backtrace` (a code
     address in the caller), `fp` = the caller's frame pointer (the frame
     address one level up, i.e. what `__builtin_frame_address(1)` gives inside
     `tcc_backtrace`), `sp` unused.
   - Call `_tcc_backtrace(&frame, fmt, ap)` with the variadic arguments and
     return its result.
2. Otherwise (fallback, print the message without a backtrace):
   - If `fmt` starts with `^` and contains a second `^`, skip everything up to
     and including the second `^` (that prefix is a "skip frames from this
     file" directive for the engine).
   - If (then) `fmt` starts with the byte `\001`, skip it and do not print a
     trailing newline.
   - Print the formatted message to `stderr` (`vfprintf`), then the newline
     unless suppressed, flush `stderr`, and return the `vfprintf` result.
3. The function itself must be compiled with frame pointers (TinyCC always
   uses them), so that `fp` is meaningful.

### 2.3 Tests

- Program built with `-bt` calling `tcc_backtrace("hello %d", 5)` from a
  function called by `main`: stderr shows `hello 5` on the first frame line and
  file:line of the call, then `by main`.
- Same under `mc run -bt` (in-memory engine).
- Fallback path: build a program *without* `-bt` and pass the staged
  `bt-log.o` explicitly on the command line (`mc tcc prog.c <runtime>/bt-log.o`),
  so nothing defines `_tcc_backtrace`. Expect `hello 5\n` on stderr; with
  `fmt = "^x.c^msg"` it prints `msg`; with `"\001msg"` it prints `msg` without
  a newline. The link must succeed (weak reference).

## 3. `bt-dll.o` (replace; Windows only)

### 3.1 Purpose

A DLL built with `-bt`/`-b` cannot carry its own copy of the backtrace engine
and bounds checker: it must use the ones in the main executable (which must
itself be built with `-bt` or `-b`). `bt-dll.o` provides, inside the DLL,
forwarding stubs for those functions, and `__bt_init_dll`, which binds the
stubs to the executable's exports at DLL load.

### 3.2 Interface

Exports:

```
void __bt_init_dll(int bcheck);
```

plus one forwarding stub per name, in exactly this grouping:

- Group A (always bound): `__bt_init`, `__bt_exit`, `tcc_backtrace`.
- Group B (bound only when `bcheck != 0`): `__bound_ptr_add`,
  `__bound_ptr_indir1`, `__bound_ptr_indir2`, `__bound_ptr_indir4`,
  `__bound_ptr_indir8`, `__bound_ptr_indir12`, `__bound_ptr_indir16`,
  `__bound_local_new`, `__bound_local_delete`, `__bound_new_region`,
  `__bound_free`, `__bound_malloc`, `__bound_realloc`, `__bound_memcpy`,
  `__bound_memcmp`, `__bound_memmove`, `__bound_memset`, `__bound_strlen`,
  `__bound_strcpy`, `__bound_strncpy`, `__bound_strcmp`, `__bound_strncmp`,
  `__bound_strcat`, `__bound_strchr`, `__bound_strdup`, `__bound_strncat`,
  `__bound_strrchr`, `__bound_setjmp`, `__bound_longjmp`.

(These are the names that compiled code and `tccdefs.h` renames make a DLL
reference; they are defined in `bcheck.o`/`bt-exe.o`/`bt-log.o` of the
executable. If the compiler or bcheck gains new `__bound_*` entry points,
this list must follow.)

Imports: kernel32 `GetModuleHandleA`/`W(NULL)`, `GetProcAddress`,
`GetStdHandle`, `ExitProcess`; user32 `MessageBoxA` (DLL links already import
user32); msvcrt `fprintf`/`fflush`/`stderr` or equivalent.

### 3.3 Required behavior

1. Each stub, when called, must transfer control to the bound target with all
   argument registers, the stack (including the caller's 32-byte home area and
   stack arguments) and the return address untouched, so the target returns
   directly to the stub's caller (a tail jump through a per-name pointer slot,
   e.g. `jmp *slot(%rip)` on x86_64). The stubs must work for any signature,
   including variadic `tcc_backtrace` and `__bound_setjmp`/`__bound_longjmp`.
2. `__bt_init_dll(bcheck)` looks up each Group A name, and if `bcheck` is
   non-zero also each Group B name, with `GetProcAddress` on the module handle
   of the main executable (`GetModuleHandle(NULL)`), storing the addresses in
   the stubs' slots.
3. If any looked-up name is missing: build a message naming the missing
   function and saying that the executable must be linked with `-bt` or `-b`;
   if the process has a standard error handle print it to stderr prefixed by
   a short tag and flush; otherwise show it in a message box (error icon);
   then terminate the process with exit code 1 (`ExitProcess(1)`).
4. When `bcheck == 0`, Group B slots stay unbound (calling them would crash;
   compiled code never calls them without `-b`).

### 3.4 Tests

- EXE and DLL both built with `-bt`: a null dereference inside a DLL function
  called from the EXE prints a backtrace with the DLL function's file:line
  (proves `__bt_init` was forwarded and the DLL's `rt_context` registered).
- DLL calling `tcc_backtrace("x")`: output appears via the EXE's engine.
- DLL built with `-bt` loaded by an EXE built without `-bt`: process exits
  with code 1 and the stderr message names `__bt_init`.
- With `-b` on both: an out-of-bounds write in the DLL is reported.

## 4. `bt-exe.o` (interface only; recommended to defer)

The original is a thin wrapper that compiles TinyCC's entire runtime
backtrace engine (`tccrun.c`, explicitly LGPL) into the program. A
replacement must re-implement that engine. Feasible but large; see
00-overview section 6. This section records the contract so a later
clean-room effort can start from it.

### 4.1 `rt_context` layout (written by the compiler/linker; must match)

Pointer-sized fields (P = 8 on all mc targets), in this order:

| # | Field | Content |
| --- | --- | --- |
| 0 | debug_line_begin | stabs: start of the `.stab` symbol table; DWARF: start of `.debug_line` |
| 1 | debug_line_end | end of the same section |
| 2 | debug_str | stabs: the `.stabstr` string table; DWARF 5: `.debug_line_str`; DWARF 2-4: `.debug_str` |
| 3 | esym_start | ELF symbol table start: 0 in executables (filled only for `-run`) |
| 4 | esym_end | idem |
| 5 | elf_str | idem, string table |
| 6 | prog_base | base address to add to addresses in the debug info (see note) |
| 7 | bounds_start | with `-b`: pointer to the bounds-checking region table; else 0 |
| 8 | top_func | 0 in the image; the runtime sets it (see 4.3) |
| 9 | next | 0 in the image; runtime list link |

followed by two `int`s: `num_callers` (the `-bt<N>` value, 0 meaning default
6) and `dwarf` (0 = stabs, else the DWARF version). mc's build of tcc uses
stabs for `-bt` unless `-gdwarf` is given (then DWARF 5; DWARF 2 on macOS).

Note on `prog_base`: it is a linker-resolved absolute address of the image
base for stabs and the in-memory case; on Win64 with ASLR the runtime must
recompute it from the actual load address of the module (the base of the
allocation containing `__rt_info`, e.g. via `VirtualQuery`).

### 4.2 Exports

| Symbol | Prototype |
| --- | --- |
| `__bt_init` | `void __bt_init(struct rt_context *ctx, int is_exe)` (exported from the EXE on Windows) |
| `__bt_exit` | `void __bt_exit(struct rt_context *ctx)` (exported on Windows) |
| `_tcc_backtrace` | `int _tcc_backtrace(struct rt_frame *f, const char *fmt, va_list ap)` (global; used by bt-log) |

Weak imports: `main` (for `top_func`), `__bound_init(void *, int)`,
`__bound_exit_dll(void *)` (from bcheck.o).

### 4.3 Behavior summary

1. `__bt_init`: if `bounds_start` is set, call `__bound_init(bounds_start, -1)`;
   fix `prog_base` on Win64; insert `ctx` at the head of a global, lock-protected
   list; if `is_exe`, set `top_func = main` and install fatal-error handlers
   (POSIX: `sigaction` with `SA_SIGINFO` for SIGFPE, SIGILL, SIGSEGV, SIGBUS,
   SIGABRT; Win64: a first-chance vectored exception handler).
2. `__bt_exit`: if `bounds_start` is set, call `__bound_exit_dll(bounds_start)`;
   remove `ctx` from the list.
3. `_tcc_backtrace(f, fmt, ap)`: format the message (at most ~200 bytes); handle
   the `^file^` skip prefix and `\001` one-line flag as in 2.2; walk up to
   `num_callers` frames (default 6) using the frame-pointer chain (level 0 is
   `f->ip`; each next level reads the saved frame pointer and return address
   from the frame record: x86_64 `[fp]`/`[fp+8]`; AArch64 `[fp]`/`[fp+8]`;
   stop when fp < 0x1000); for each pc find file, line and function from the
   contexts in the list (stabs or DWARF line program; DWARF spec section 6.2);
   print one line per frame to stderr:
   `<file>:<line>: at <func>: <message>` for level 0 and
   `<file>:<line>: by <func>` for the others (`0x%08llx`-style address instead
   of file:line when unknown, `???` when the function is unknown); skip frames
   whose file contains the skip string; stop after the frame whose function
   start equals `top_func`. Return 0.
4. Fatal handlers: compute ip and fp from the signal/exception context, print
   via `_tcc_backtrace` with message `RUNTIME ERROR: <reason>`, reasons:
   SIGFPE "division by zero" (integer or float divide codes) or
   "floating point exception"; SIGSEGV/SIGBUS "invalid memory access";
   SIGILL "illegal instruction"; SIGABRT "abort() called"; other
   "caught signal <n>"; Windows: access violation "invalid memory access",
   stack overflow "stack overflow", integer divide by zero
   "division by zero", other "caught exception <hex code>"; breakpoint and
   single-step exceptions print "breakpoint/single-step exception:" and
   continue the search (do not exit). Then unblock the signal (POSIX) and
   `exit(255)`.
