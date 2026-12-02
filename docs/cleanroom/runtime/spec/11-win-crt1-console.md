# Windows: console startup (replaces `win32/lib/crt1.c` and `crt1w.c`)

Target: windows x86_64 (PE32+, Microsoft x64 calling convention, msvcrt.dll).

## 1. Purpose and when it is linked

`pe_add_runtime` in tccpe.c picks the entry symbol for every EXE that is not a
GUI program, forces that symbol undefined (`set_global_sym(..., NULL, 0)`) and
then adds `libtcc1.a`, so exactly one startup member gets pulled in:

| User program defines | Output kind | Entry symbol pulled from libtcc1.a | Subsystem |
| --- | --- | --- | --- |
| `wmain` (and not `WinMain`/`wWinMain`) | EXE | `_wstart` | console |
| none of `WinMain`, `wWinMain`, `wmain` | EXE | `_start` | console, or GUI if `-Wl,-subsystem=gui`/`windows` |
| same, compiled for `-run` (in memory) | memory | `_runwmain` / `_runmain` | n/a |

For EXE output the chosen symbol becomes the PE `AddressOfEntryPoint`. For
`-run`, tcc calls the chosen symbol as a C function `int f(int argc, char
**argv, char **envp)` (tccrun.c `tcc_run`), on the host thread, with `argv` as
tcc received it for the program (`argv[0]` is the source file name).

GUI programs (`WinMain`/`wWinMain`) are in 12-win-wincrt1-gui.md; DLLs in
13-win-dll.md.

The compiler hard-codes the four names `_start`, `_wstart`, `_runmain`,
`_runwmain` (no leading underscore is added on Windows x86_64). Note that
`_runmain` is also the run entry name on Linux/macOS, where it is defined by
`runmain.o` instead (26-runmain.md); on Windows `runmain.o` does not define it.

## 2. Interface

### Exports

| Symbol | Prototype | Member |
| --- | --- | --- |
| `_start` | `void _start(void)`; never returns | narrow console member |
| `_runmain` | `int _runmain(int argc, char **argv, char **envp)` | narrow `-run` member (may share the member with `_start`, see 2.3) |
| `_wstart` | `void _wstart(void)`; never returns | wide console member |
| `_runwmain` | `int _runwmain(int argc, char **argv, char **envp)` (note: narrow `argv` from tcc) | wide `-run` member |
| `_dowildcard` | `int _dowildcard;` overridable data, default 0 | see 3.1 step 4 |

`_dowildcard` must be defined so that a user program may define its own
`int _dowildcard = 1;` without a duplicate-symbol error: use a common
(tentative, uninitialized) definition or a weak definition. It is a
mingw-compatible, documented knob ("int _dowildcard = 1;" enables
command-line wildcard expansion).

### Imports

From the user program: `main` as `int main(int, char **, char **)` (narrow) or
`wmain` as `int wmain(int, wchar_t **, wchar_t **)` (wide). User code may
declare fewer parameters; always pass three.

From msvcrt.dll (documented Microsoft CRT entry points; the declarations in
TinyCC's shipped `win32/include` headers, which are mingw-w64 public-domain
headers, may be used):

- `int __getmainargs(int *argc, char ***argv, char ***envp, int expand_wildcards, _startupinfo *si)`
- `int __wgetmainargs(int *argc, wchar_t ***argv, wchar_t ***envp, int expand_wildcards, _startupinfo *si)`
  where `_startupinfo` is a struct containing a single `int` (the "new mode"
  for `_set_new_mode`), which must be zero-initialized.
- `void __set_app_type(int)`: values 0 unknown, 1 console, 2 GUI.
- `unsigned int _controlfp(unsigned int new_value, unsigned int mask)`;
  precision-control mask `_MCW_PC` = 0x00030000, 53-bit precision
  `_PC_53` = 0x00010000.
- `int _XcptFilter(unsigned long exception_code, EXCEPTION_POINTERS *info)`:
  the msvcrt filter that translates SEH exceptions to `signal()` handlers.
- `void exit(int)`, `int fflush(FILE *)`, `stdout`, `stderr`.
- The msvcrt data exports `__argc`, `__argv`, `__wargv`, `_environ`,
  `_wenviron`. In TinyCC's `win32/include/stdlib.h` these are macros that
  dereference the import-table pointers (`_imp____argc` etc.); writing through
  them updates msvcrt's own globals.

From kernel32.dll: `SetUnhandledExceptionFilter`.

Weak import: `__run_on_exit` as `void __run_on_exit(int)`, provided by
`runmain.o` only in `-run` mode (26-runmain.md). Only the `-run` entry points
call it. An EXE link never contains `runmain.o`, so the reference from
`_runmain`/`_runwmain` must not make an EXE link fail: either declare it weak
(and it resolves to null in an EXE, where `_runmain` is never executed), or put
the `-run` entry points in archive members separate from `_start`/`_wstart` so
they are never pulled into an EXE. The second option is preferred.

### 2.3 Member layout

Minimum: one member for narrow (`_start` [+ `_runmain`]), one for wide
(`_wstart` [+ `_runwmain`]). Preferred: four members, one per entry symbol.
Each member that needs constructor/destructor running contains its own private
copy of the 10-win-crtinit.md logic (or references a shared internal helper
member).

## 3. Required behavior

### 3.1 `_start` (narrow console EXE entry)

1. Install a top-level unhandled-exception filter
   (`SetUnhandledExceptionFilter`) whose callback returns
   `_XcptFilter(info->ExceptionRecord->ExceptionCode, info)`. This makes
   msvcrt `signal(SIGSEGV/SIGFPE/SIGILL, handler)` work in tcc programs.
2. Call `__set_app_type(1)` (console).
3. Call `_controlfp(0x00010000, 0x00030000)` (53-bit x87 precision, the
   documented msvcrt default; kept for parity with existing behavior).
4. Call `__getmainargs(&__argc, &__argv, &_environ, _dowildcard, &si)` with
   `si` zero-initialized, so msvcrt's own globals receive the values. The
   wildcard flag is the current value of `_dowildcard` (0 unless the user
   defined it non-zero).
5. Run constructors with `(__argc, __argv, _environ)` (10-win-crtinit.md).
6. Call `main(__argc, __argv, _environ)`; keep its return value `r`.
7. Run destructors.
8. Call `exit(r)` (msvcrt `exit`, which runs `atexit` handlers, flushes and
   closes streams and terminates the process). Never return.

Observable ordering this produces (must be preserved): constructors, `main`,
destructors, then `atexit` handlers (in reverse registration order, by
msvcrt), then stream flush. If the program calls `exit()` itself, msvcrt
handles it directly and destructors are **not** run (existing behavior;
see section 5 for an optional improvement that needs a maintainer decision).

### 3.2 `_wstart` (wide console EXE entry)

Same as 3.1 with the wide counterparts: `__wgetmainargs` into `__argc`,
`__wargv`, `_wenviron`; constructors called with the wide values; calls
`wmain(__argc, __wargv, _wenviron)`.

### 3.3 `_runmain(argc, argv, envp)` (narrow, `-run`)

1. Set msvcrt's `__argc = argc` and `__argv = argv` (the values tcc passes;
   `envp` is ignored).
2. Call `_controlfp(0x00010000, 0x00030000)`.
3. Run constructors with `(__argc, __argv, _environ)`.
4. `r = main(__argc, __argv, _environ)`.
5. `fflush(stdout)`, `fflush(stderr)` (the program's msvcrt streams are not
   necessarily the host's, so flush before returning to mc).
6. Run destructors.
7. Call `__run_on_exit(r)` (runs the program's `atexit`/`on_exit` handlers
   that `runmain.o` collected).
8. Return `r`. Do not call `exit` (that would terminate mc).

No exception filter and no `__set_app_type` call in `-run` mode (mc owns the
process).

### 3.4 `_runwmain(argc, argv, envp)` (wide, `-run`)

1. Call `__wgetmainargs(&__argc, &__wargv, &_wenviron, 0, &si)` to obtain
   the wide command line of the whole host process (for example
   `mc run prog.c a b` yields more entries than the program should see).
2. If `argc < __argc`, keep only the last `argc` entries: advance `__wargv` by
   `__argc - argc` elements and set `__argc = argc`. (The program's arguments
   are the tail of the process command line. This is a heuristic: it can be
   wrong if the host expanded wildcards; that is accepted.)
3. Continue as 3.3 steps 2 to 8, but with the wide globals and `wmain`.

## 4. Edge cases

- `main` returning without a value (C99 allows for `main`): treat whatever
  is in the return register as the exit code; C99 5.1.2.2.3 requires 0 when
  control reaches the end of `main`, which is the compiler's job, not the
  startup's.
- `-Wl,-subsystem=gui` with a plain `main`: the entry is still `_start`, and
  it still calls `__set_app_type(1)`; standard streams may be invalid, but
  nothing in the startup code may crash because of that.
- `_controlfp` with `_MCW_PC` has no effect on SSE arithmetic (tcc uses SSE
  for float/double and `long double` is `double` on Windows); keep the call
  only for parity. If testing shows msvcrt rejects it on x64, it may be
  dropped; note that in the change description.

## 5. Optional behavior change (needs maintainer decision, not required)

Run destructors also when the program calls `exit()`: register a single
`atexit` handler (before running constructors) that runs the destructors, and
do not run them explicitly after `main`. Effect: destructors then run after
any `atexit` handlers registered later (matches glibc/ELF behavior) and also
on `exit()`. This changes the observable order relative to today (today:
destructors before `atexit` handlers). Keep the default as specified in 3.1
unless the maintainers choose otherwise.

## 6. Test ideas

- `int main(int c, char **v, char **e)`: print `c`, each `v[i]`, check
  `v[c] == NULL`, print the first `e[0]`; run with `a "b c" d`. Expect 4 args,
  quoting handled by msvcrt.
- Exit status: `return 42;` gives process exit code 42; `exit(7)` gives 7.
- Wide: `int wmain(int c, wchar_t **v)` printing `v[1]` with `%ls`, run with a
  non-ASCII argument (for example `é`); expect the exact UTF-16 code units.
  Check that the PE subsystem is console and the entry is the wide one (for
  example `wmain` gets called, `main` absent).
- `_dowildcard`: program with `int _dowildcard = 1;` and an argument `*.c` in
  a directory with two `.c` files: `argc` grows to include both names. Without
  the definition: `argv[1]` is literally `*.c`.
- Constructors/destructors/atexit order: constructor prints "C", main prints
  "M", `atexit` handler prints "A", destructor prints "D": expected output
  `C M D A`.
- `signal(SIGSEGV, h)` where `h` prints and calls `exit(3)`, then dereference a
  null pointer: process exits 3 after printing (proves the `_XcptFilter`
  filter is installed). Same for `SIGFPE` after an integer divide by zero.
- `-run` (`mc run`): program printing argv shows `argv[0]` = source name and
  the user arguments; output printed with `printf` without trailing newline is
  still visible after the run (flush). `atexit` handler output appears, and mc
  keeps running afterwards (e.g. `mc test` continues to the next test).
- `-run` wide: `wmain` printing its arguments under `mc run prog.c x y` sees
  exactly `prog.c x y`.
- EXE link without `runmain.o` succeeds (no unresolved `__run_on_exit`).
