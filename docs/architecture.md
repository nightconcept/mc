# Architecture

## Layout

- Root — workspace tooling only: `justfile`, `mise.toml`, `build.zig`,
  `build.zig.zon`, `scripts/`, `tests/`
- `src/cli/mc.zig` — the `mc` frontend: parses the subcommand and dispatches
  to the matching package, or falls through to the raw `tcc` driver
- `src/cli/help.zig` — every command's help text and the shared help,
  usage-error, and unknown-command output (see `docs/conventions.md`)
- `src/cli/test_cmd.zig` — `mc test` (reuses `mc build`'s source/flag
  resolution from `mc.zig`)
- `src/cli/watch.zig` — the portable polling file watcher behind
  `mc test --watch` and `mc run --watch`
- `src/cli/run_watch.zig` — `mc run --watch`: supervises an `mc run` child
  process, restarting it on change
- `src/runtime/include/` — mc's own C headers (`<mc/test.h>`), staged into
  the embedded runtime's `include/` by `scripts/build.py`; `sys/cdefs.h`
  there wraps the C library's, undoing glibc < 2.43 defining
  `__attribute__` to nothing for tcc (which dropped every attribute after
  the first system `#include`)
- `src/fmt/format.zig` — `mc fmt` (clang-format wrapper)
- `src/lint/` — `mc lint`: native checks named and configured like
  clang-tidy's (`lint.zig` entry, `config.zig` `.clang-tidy` + `[lint]`,
  `engine.zig`, the checks in `bugprone.zig` etc.; compiles through the
  LSP's libtcc diagnostics, passed in by `mc.zig`); `compdb.zig` writes the
  compile database for the `MC_LINT_ENGINE=clang-tidy` escape hatch — see
  `docs/lint.md`
- `src/lsp/` — `mc lsp`: native language server (`lsp.zig` entry,
  `server.zig`, `jsonrpc.zig`, `diagnostics.zig` via in-process libtcc, ...)
  — see `docs/lsp.md`
- `src/cparse/` — tolerant C analysis shared by `mc lsp` and `mc lint`:
  `ctoken.zig` (a tokenizer that never fails) and `csyntax.zig` (the
  declaration recognizer and local-scope scan)
- `src/toml/toml.zig` — `mc.toml` config parsing, shared by fmt/lint
- `src/stdio/stdio.zig` — the streaming stdout/stderr writers (and stdin
  reader) every command's terminal output goes through
- `src/packages/packages.zig` — package manifests, URL Git resolution,
  shared immutable checkout cache, `mc.lock`, and resolved C source graphs
- `editors/vscode/` — VS Code extension (TypeScript/npm, independent of the
  Zig build; talks to `mc lsp` over standard LSP) — see `docs/editors.md`
- `build/` — out-of-tree build output (objects, libs, `tcc`, `mc`); repo
  root and `src/` stay clean
- `dist/` — packaged output from `just package`

## TinyCC dependency

TinyCC is not vendored in this repo. `build.zig.zon` pins a commit on
nightconcept/tinycc's `mc` branch, fetched into the Zig global package
cache. `just update-tinycc` pushes local tcc changes to that branch and
re-pins the fetched revision.

TinyCC is LGPL-2.1 and is statically linked into `mc`. See
[Licensing](licensing.md) for the license audit (mc binary, embedded runtime,
user programs), the notices and TinyCC source each release ships, and how to
relink mc against a modified TinyCC. Re-check that audit after every
`just update-tinycc`.

## In-process libtcc

`tcc.c` is a unity build that `#include`s `libtcc.c`, so the object linked
into `mc` (with `main` renamed to `tcc_main`) also exports the libtcc API
(`tcc_new`, `tcc_compile_string`, ...). `mc lsp` uses it directly to
compile open buffers without spawning a process; libtcc serializes
compilations with its own internal lock.

## Runtime embedding

`mc` statically embeds a compiled tcc runtime (`libtcc1.a`, the loose
`runmain.o`/`bt-*.o`/`bcheck.o` objects and headers, tarred as
`mc-runtime.tar`) so a plain `mc` binary can compile/run C without a
separate install step. Most of it is mc's own code: the support objects in
`src/runtime/lib/` (Windows startup in `win32/`; the `-bt` backtrace engine
`bt-exe.c`, one translation unit with its parts in `bt/`; the `-b` bounds
checker `bcheck.c`, likewise with `bcheck/`) and the standard headers in
`src/runtime/include/`, which replace TinyCC's files of the same name; only
the files in `TINYCC_RUNTIME_SOURCES` (`scripts/build.py`) and `tccdefs.h`,
`stdatomic.h` and the Windows CRT headers still come from TinyCC.
`scripts/build.py` self-compiles this runtime per-target
(Linux/macOS/Windows, x86_64/arm64) with the freshly built tcc before
building `mc.zig`, which is why every build path needs one `just build`
before Zig unit tests can link (`mc.zig` imports the runtime archive as a
Zig module). The runtime is exercised by `tests/test_runtime.py`.

At runtime, `mc` extracts the embedded tarball to a per-version/arch/os
cache directory (`%LOCALAPPDATA%\mc\...` on Windows, XDG-equivalent
elsewhere), gated by a `.complete` marker that records the tcc version plus
a hash of the embedded archive; a mismatched marker wipes and re-extracts
the cache, so a new mc never runs against stale runtime headers.

Windows (PE) has several build-time pitfalls that don't apply on
Linux/macOS (headers, lib layout, missing libm) — see the Windows-specific
comments in `scripts/build.py` if you're touching that path.

## Package boundaries

Each `src/<name>/` package is a separate Zig module wired together via
`--dep`/`-M` flags in `build.zig`, `scripts/build.py` and in
`tests/test_toolchain.py`'s `zig_unit_tests()`. When adding a new package,
wire it in all three places.

## URL packages

`src/packages/` keeps package acquisition outside the CLI and compiler. It
accepts full Git URLs for any host, resolves mutable refs only for `mc add`
and `mc update`, and records commit IDs plus SHA-256 source-archive hashes in
the committed `mc.lock`. Builds read that lock and use immutable checkouts in
the platform cache (`MC_PACKAGE_CACHE_DIR` overrides it). The resolver returns
only source files and exported include roots to `mc build` and `mc lsp`.
