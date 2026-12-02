# Run command

`mc run` (and bare `mc file.c`) compiles and JIT-executes C via tcc's
`-run`, without writing an artifact to disk — the immediate-execution
counterpart to `mc build` (see [Build command](build.md)). Inside an
`mc.toml` project, `mc run` with no file is the `npm start`/`bun run` of
mc: it builds the project exactly as `mc build` would and runs it.

## Usage

```sh
mc run                       # project mode: build the mc.toml project in memory, run it
mc run -- [args]             # ... passing args to the program
mc run <output> [-- args]    # ... one of build.outputs (needed when there are several)
mc run --locked [-- args]    # ... requiring the checked-in mc.lock, like mc build --locked
mc file.c [args]             # single file: implicit run
mc run file.c [--] [args]    # single file: explicit form
```

`mc run` picks its mode from its arguments: if any argument before `--`
ends in `.c` or names an existing file, it is single-file mode, exactly as
before project mode existed. Otherwise it is project mode.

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
`--` is passed to it; without `--`, a second positional argument is an
error (`mc run a b`), since the first one names an output. The program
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

## Single-file mode

- Bare invocation (`mc file.c`) and `mc run file.c` route to the same path
  in `route()` (`src/cli/mc.zig`): both prepend `-run <file>` before
  forwarding to tcc.
- The explicit form's `--` marks the end of `mc`-consumed arguments;
  everything after it is forwarded to the program being run, not to tcc.
  The shorthand form has no `--`: all args after the source file are
  forwarded as run-time arguments.
- `mc.toml` is not read, even inside a project.

## Notes

- Requires the embedded TinyCC runtime cache, extracted lazily on first
  use — see `prepareRuntime()` in `src/cli/mc.zig` and
  `docs/architecture.md`.
- `mc tcc [args]` bypasses this routing entirely and forwards straight to
  the raw tcc driver (still with `-B<cache>` prepended) — use it for flags
  `run`/`build` don't cover.
- `mc run` does not rebuild on change; there is no `--watch` yet.
