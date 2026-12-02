# Run command

`mc run` (and bare `mc file.c`) compiles and JIT-executes C via tcc's
`-run`, without writing an artifact to disk — the immediate-execution
counterpart to `mc build` (see [Build command](build.md)). Inside an
`mc.toml` project, `mc run` with no file is the `npm start`/`bun run` of
mc: it builds the project exactly as `mc build` would and runs it.

## Usage

```text
$ mc run --help
Usage:
  mc run [--locked] [--watch] [output] [-- args...]
  mc run [--watch] [tcc flags] file.c [args...]
  mc file.c [args...]

Build the mc.toml project in memory and run it, or compile and run one C file.
Arguments after file.c or -- go to the program.

Options:
  --locked     Fail if mc.lock is missing or stale (project mode)
  --watch      Rebuild and rerun on every change
  -h, --help   Show this help

Examples:
  mc run
  mc run server -- --port 8080
  mc run hello.c one two
  mc run --watch
```

In detail:

```sh
mc run                       # project mode: build the mc.toml project in memory, run it
mc run -- [args]             # ... passing args to the program
mc run <output> [-- args]    # ... one of build.outputs (needed when there are several)
mc run --locked [-- args]    # ... requiring the checked-in mc.lock, like mc build --locked
mc run --watch [...]         # either mode: rebuild and rerun on every change
mc file.c [args]             # single file: implicit run
mc run file.c [--] [args]    # single file: explicit form
```

`mc run` picks its mode from its arguments: if any argument before `--`
ends in `.c` or names an existing file, it is single-file mode, exactly as
before project mode existed. Otherwise it is project mode.

Only arguments before the source file (or `--`) are mc's: `mc run --help`
prints the help above, but `mc run hello.c --help` and `mc hello.c --help`
run `hello.c` with `--help` as its argument.

## Project mode

`mc run` reads `mc.toml` (found by walking up from the current directory,
like `mc build`) and compiles the same thing project-mode `mc build` does,
through the same code (`compileArgs()` in `src/cli/mc.zig`):

- `build.sources` (default `src/**/*.c`), never `*.test.c`; `build.main`
  and the one-`main()` check; inline `TEST()` blocks compile away;
- `include_dirs`, `defines`, `lib_dirs` (default `lib/`), and `libs`;
- dependency sources and include roots from `mc.lock` (`--locked` makes a
  missing or stale lock an error, as for `mc build --locked`).

Instead of `-o <target>`, the program is run in memory. Everything after
`--` is passed to it; without `--`, a second positional argument is a
usage error (`mc run a b`, exit 2), since the first one names an output. The program
runs inside the `mc` process, so it uses the terminal's stdin, stdout, and
stderr directly (interactive programs work), and `mc run` exits with the
program's exit code. A compile error exits 1 without running anything.

`argv[0]` is the name of the binary `mc build` would write (`build.target`,
default `bin/<name>[.exe]`), as a path in the runtime cache: tcc's `-run`
uses the file after it as `argv[0]`, and that file has to come after every
source and `-l` library (a static library only resolves symbols referenced
by the files ahead of it), so `mc run` points `-run` at an empty stub,
`<runtime cache>/run/<binary name>`.

### Several outputs

With `build.outputs` (see [Build command](build.md)), name the output:
`mc run server -- --port 8080`. A project with exactly one output runs it
without a name. With several and no name, `mc run` lists them and exits 1;
an unknown name does the same.

### Vendored shared libraries

A shared library in a `lib_dirs` directory (a `.dll` on Windows, `.so` on
Linux, `.dylib` on macOS) is found without copying it anywhere:

- **Windows**: tcc's `-run` loads a DLL with `LoadLibrary("<name>.dll")`, so
  `mc run` puts the resolved `lib_dirs` at the front of `PATH` before
  running. The program, and any process it starts, sees that `PATH`.
- **Linux/macOS**: tcc `dlopen`s each `-l` library by the full path it found
  in a `-L` directory, so nothing is needed. The `$ORIGIN`/
  `@executable_path` rpath that `mc build` adds does not apply to an
  in-memory program. A library that itself depends on another vendored
  library is resolved by the loader's normal rules (that library's own
  rpath, the system paths, or an `LD_LIBRARY_PATH`/`DYLD_LIBRARY_PATH` set
  before starting `mc`).

## Watch mode

`mc run --watch` rebuilds and reruns on every change, like `bun --watch` or
`node --watch`. It works in both modes; `--watch` goes before `--` (and, in
single-file mode, before the file, since everything after the file is the
program's):

```sh
mc run --watch                     # the mc.toml project
mc run --watch server -- --port 8080
mc run --watch file.c -- args      # one file
```

```text
$ mc run --watch
listening on :8080
[mc] restarting (src/routes.c changed)
listening on :8080
[mc] restarting (src/routes.c changed)
src/routes.c:12: error: ';' expected (got '}')
[mc] exited with code 1; waiting for changes...
```

- **What is watched.** Project mode: every `.c`/`.h` file under the
  project root (skipping hidden directories, `node_modules`, and the root
  `bin/`, like source discovery), `mc.toml` and `mc.lock`, and any
  `include_dirs` (of `[build]` or a `[build.<output>]`) outside the root.
  Single-file mode: the file and every header it reaches through
  `#include "..."` (resolved next to the including file; `<...>` system
  headers are not watched). The set is recomputed after each restart, so a
  new `#include` or a changed `include_dirs` is picked up.
- **Restarts.** The watcher polls every 300 ms and waits for writes to
  settle (150 ms of quiet) before acting. A program that is still running,
  such as a server, is killed and started again; one that already exited
  just runs again. The `[mc] ...` lines go to stderr; the screen is cleared
  before each restart only when stdout is a terminal.
- **Exits and compile errors** do not end the watch: it prints
  `[mc] exited with code N; waiting for changes...` and waits.
- **Stopping.** Ctrl+C kills the program and exits with code 130 (as does
  SIGTERM/SIGHUP on Linux/macOS). On Windows the program runs in a job
  object that is killed with `mc`, so it cannot outlive the watch, even if
  `mc` itself is killed.
- **How.** `mc run` runs the program inside the `mc` process (tcc's
  `-run`), so a watch cannot restart it in place: `mc run --watch` runs
  `mc run <same arguments>` as a child process with the terminal's stdin,
  stdout, and stderr, and restarts that. Without `--watch` nothing changes:
  the program still runs inside `mc` itself.

## Single-file mode

- Bare invocation (`mc file.c`) and `mc run file.c` route to the same path
  in `route()` (`src/cli/mc.zig`): both prepend `-run <file>` before
  forwarding to tcc.
- The explicit form's `--` marks the end of `mc`-consumed arguments;
  everything after it is forwarded to the program being run, not to tcc.
  The shorthand form has no `--`: all args after the source file are
  forwarded as run-time arguments.
- `mc.toml` is not read, even inside a project.

## Thread-local variables

tcc's `-run` can't load a program that defines a thread-local variable
(`_Thread_local`, `thread_local`, `__thread`), initialized or not: it stops
before `main` with `tcc: error: thread-local storage not supported with
-run` and exit code 1. `mc build` compiles and links such programs
normally, so build and run the binary instead. Because tcc's message
doesn't say that, `mc run` adds a note when the run failed and one of the
compiled `.c` files defines a thread-local variable (`extern` declarations
don't count):

```text
$ mc run tls.c
tcc: error: thread-local storage not supported with -run
mc run: note: thread-local variables can't run in memory (tcc -run); build with `mc build tls.c` and run the binary
```

In project mode the note says `mc build`. tcc prints its error straight to
the terminal, so mc can't see it and looks at the sources instead. `mc test`
runners use `-run` too: a test file whose runner fails with that message
gets `note: mc test runs tests in memory (tcc -run), which can't load
thread-local variables; ...` under it. The language server compiles to an
object file and shows nothing for these variables (see
[Language server](lsp.md)).

**macOS:** tcc has no support for Mach-O thread-local variables yet, so on
macOS any thread-local variable is a compile error (`thread-local variables
are not supported on macOS yet`) for `mc run`, `mc build`, `mc test` and in
the editor. Proper support is on the roadmap.

## Bounds checking (`-b`)

`-b` compiles a program with run-time bounds checking: every pointer
dereference, pointer arithmetic step and `mem*`/`str*` call is checked
against the object the pointer came from (global, local, `alloca`/VLA,
`malloc`ed block, `argv`/`environ` strings, `mmap`ed area). It works the
same in memory (`mc run -b file.c`, `mc tcc -b -run file.c`) and in a
built executable (`mc build -b file.c -o file`, which also links the
`-bt` backtrace engine). The checker, `bcheck.o`, is mc's own runtime code
(see [Licensing](licensing.md)).

An error prints a report at the line that caused it and stops the program
with exit status 255:

```text
$ mc run -b over.c
over.c:5: at over: BCHECK: 0x4c9e28 (size 4) is outside of the region (0x4c9e00..0x4c9e27)
over.c:9: by main
over.c:5: at over: RUNTIME ERROR: invalid memory access
over.c:9: by main
```

Other reports: `invalid pointer P, size 0xN in memcpy dest` (a library
call's span leaves its object), `overlapping regions ... in memcpy`,
`freeing invalid region` (double free, freeing an interior pointer or a
local). Freed blocks are poisoned and kept in a quarantine for a while, so
a use after `free` is reported as an access outside the region.
`malloc(0)` returns a one-byte block.

Environment variables change the checker's behaviour. Each is on when set,
even to an empty value; `TCC_BOUNDS_<NAME>` and `MC_BOUNDS_<NAME>` are the
same switch:

| Variable | Effect |
| --- | --- |
| `TCC_BOUNDS_WARN_POINTER_ADD` | also report pointer arithmetic that leaves an object (normally only the later dereference is) |
| `TCC_BOUNDS_NEVER_FATAL` | report errors but keep running (exit status unchanged) |
| `TCC_BOUNDS_PRINT_HEAP` | at exit, print blocks never freed: `BCHECK: leak: malloc 10 bytes at 0x...` |
| `TCC_BOUNDS_PRINT_STATISTIC` | at exit, print call counts: `BCHECK: stat: <name> <count>` |
| `TCC_BOUNDS_PRINT_CALLS` | print each checker call as it happens: `file.c:12: at main: BCHECK call: __bound_malloc(0x10)` |

A program can switch checking off and on around code (`void
__bounds_checking(int delta)`, off while the sum is positive) and make
errors non-fatal (`void __bound_never_fatal(int delta)`: positive reports
and continues, negative also skips the overlapping copy that was reported).

Limits: a `siglongjmp` out of a signal handler leaves
the checker's handler depth raised, so checking stays off on that thread
afterwards; a `-b` DLL or shared object uses the checker of the
executable that loads it, which must be built with `-b` too (on Linux and
macOS also with `-rdynamic` when the library is loaded with `dlopen`).
Signal handlers run with checking off for their thread; a signal that
arrives while its thread is inside the checker or the allocator runs its
handler as soon as the thread leaves it.

## Notes

- Requires the embedded TinyCC runtime cache, extracted lazily on first
  use — see `prepareRuntime()` in `src/cli/mc.zig` and
  `docs/architecture.md`.
- `mc tcc [args]` bypasses this routing entirely and forwards straight to
  the raw tcc driver (still with `-B<cache>` prepended) — use it for flags
  `run`/`build` don't cover.
- On Linux/macOS, if `mc run --watch` itself is killed with SIGKILL, the
  program it was running is not killed with it (Windows uses a job object).
- On Windows the program runs inside `mc.exe`, so it inherits mc's
  manifest settings: long-path awareness and the UTF-8 active code page
  (`GetACP()` is 65001). The exe `mc build` writes has neither; see
  [Build command](build.md#non-ascii-paths-on-windows).
