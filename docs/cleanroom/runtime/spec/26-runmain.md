# `-run` support object `runmain.o` (replaces `lib/runmain.c`)

Targets: all (loose object, staged as `runmain.o`; on Windows under `lib/`).

## 1. Purpose and when it is linked

`tcc_run` (tccrun.c), used by `mc run`, `mc test` and `tcc -run`, compiles the
user program into memory inside the mc process and runs it there. Before
relocation it:

1. registers the host function `__rt_exit` as a symbol available to the
   program (`tcc_add_symbol`),
2. sets the run entry name to `_runmain` (or the `-Wl,-e` name if given),
3. loads `runmain.o` by that file name (`tcc_add_support`),
4. calls the entry as `int entry(int argc, char **argv, char **envp)` after
   arming a `setjmp` so that `__rt_exit` can unwind back into tcc.

On Windows the PE linker replaces the entry with the startup object's
`_runmain`/`_runwmain`/`_runwinmain`/`_runwwinmain` (11 and 12), so on Windows
`runmain.o` must **not** define `_runmain`; it only provides the exit
machinery below, which those entries call.

Because the program is linked into memory with `runmain.o` before the host C
library, the `exit`, `atexit` and `on_exit` defined here take precedence over
libc's for the program: the program's `exit()` must not terminate mc.

Nothing built this way is ever written to disk or distributed.

Hard-coded names: `_runmain` (non-Windows definition; called by tccrun.c),
`__rt_exit` (import; provided by tcc), `__run_on_exit` (called by the
Windows `-run` entries), `main` (import), the four array-bracket symbols.

## 2. Interface

### Exports

| Symbol | Prototype | Targets |
| --- | --- | --- |
| `_runmain` | `int _runmain(int argc, char **argv, char **envp)` | non-Windows only |
| `exit` | `void exit(int status)` (does not return) | all |
| `atexit` | `int atexit(void (*fn)(void))` | all |
| `on_exit` | `int on_exit(void (*fn)(int status, void *arg), void *arg)` (glibc/BSD signature; the original declares the first parameter as `void *`) | all |
| `__run_on_exit` | `void __run_on_exit(int status)` | all |

### Imports

- `main`: called as `int main(int, char **, char **)` (non-Windows).
- Array brackets `__init_array_start`, `__init_array_end` (non-Windows only,
  for constructors) and `__fini_array_start`, `__fini_array_end` (all
  targets, for destructors in `exit`). These are object-level names; on macOS
  (`__leading_underscore` defined) the C identifiers are `_init_array_start`
  etc. (one underscore fewer). See 10-win-crtinit.md for their semantics.
- `__rt_exit`, provided by tcc in the host process:

  ```
  struct rt_frame { void *ip; void *fp; void *sp; };   /* three pointers */
  void __rt_exit(struct rt_frame *f, int status);       /* does not return */
  ```

  tcc uses `f->ip` (with `f->fp` as a frame chain to walk, 0 meaning none) to
  find which in-memory program called it when several are loaded; then it
  `longjmp`s back into `tcc_run`, which returns `status` as the program's
  result. `f->ip` must be an address inside the program's code (for example
  the address of the `exit` function itself); `f->fp` must be 0 (a non-zero
  `fp` tells tcc the call came from a signal handler); `f->sp` is unused. If
  tcc cannot find the program, it calls the host's real `exit(status)`.

## 3. Required behavior

### 3.1 Handler registry

1. A registry of at least 32 entries (C requires at least 32 `atexit`
   registrations; the original allows exactly 32 combined `atexit` and
   `on_exit` registrations). More is fine.
2. `atexit(fn)` and `on_exit(fn, arg)` append an entry and return 0; when the
   registry is full they return non-zero and register nothing.
3. `__run_on_exit(status)` calls all registered handlers in reverse order of
   registration: `atexit` handlers with no arguments, `on_exit` handlers with
   `(status, arg)`. (The original calls `atexit` handlers through the
   `on_exit` signature with a null `arg`; the replacement should record the
   kind and call each with its real signature.)
4. Recommended: remove each entry from the registry before calling it, so that
   a handler that calls `exit` (undefined behavior in C) cannot cause infinite
   recursion, and a second call to `__run_on_exit` runs nothing twice.
5. Each `-run` invocation loads a fresh copy of `runmain.o`, so the registry
   starts empty for every program run. No locking is required (single
   program thread at exit; concurrent `atexit` from threads is not supported
   in the original either; a simple lock-free append is fine).

### 3.2 `exit(status)`

1. Run destructors (`.fini_array` in reverse order).
2. `__run_on_exit(status)`.
3. Optional (recommended, behavior improvement): `fflush(NULL)` is **not**
   required (the host process flushes shared stdio at its own exit), but on
   Windows the program may use a different C runtime instance than mc, so the
   Windows `-run` entries flush `stdout`/`stderr` on normal return. Mirroring
   that here (flush stdout and stderr) is allowed.
4. Build an `rt_frame` with `ip` = an address inside this object's code (the
   address of `exit` itself is conventional), `fp` = 0, and call
   `__rt_exit(&frame, status)`. Never return (declare noreturn; if
   `__rt_exit` ever returns, loop or abort).

Note the ordering produced: destructors before `atexit`/`on_exit` handlers.
This is the existing behavior (and matches the Windows startup objects);
keep it.

### 3.3 `_runmain(argc, argv, envp)` (not on Windows)

1. Run constructors (`.init_array` in order) with `(argc, argv, envp)`.
2. `r = main(argc, argv, envp)`.
3. Run destructors.
4. `__run_on_exit(r)`.
5. Return `r` (tcc then returns it as the program's exit status).

`.preinit_array` is not run (existing behavior).

## 4. Test ideas (all through `mc run` / `mc test`)

- `int main(){ return 3; }` gives exit status 3; mc reports it.
- `exit(5)` from a nested function: status 5, and mc itself continues (for
  example in `mc test`, the next test runs and the summary is printed).
- `exit(0)` gives status 0 (tcc internally maps 0 to a sentinel; must still
  come out as 0).
- Two `atexit` handlers printing "1" and "2" registered in that order, plus a
  destructor printing "D": on `return 0` from main the output is `D21`; on
  `exit(0)` the output is the same.
- `on_exit(h, (void*)0x1234)` where `h` prints its `status` and `arg`:
  `exit(9)` prints `9 0x1234`.
- 32 `atexit` registrations succeed; the 33rd returns non-zero if the
  registry is exactly 32 (or succeeds if larger); none run twice.
- Constructor sees the same `argc`/`argv` as `main` (non-Windows).
- Running the same program twice in one mc process (e.g. two tests in one
  `mc test` run that share code) does not run the first run's handlers in the
  second run.
- A handler that calls `exit(1)` does not hang.
