# Build command

`mc build` compiles a C source into an artifact — the ahead-of-time
counterpart to `mc run` (see [Run command](run.md)). This is the
`mc` CLI subcommand; for building the `mc` tool itself, see
[Development build](development.md).

## Usage

```text
$ mc build --help
Usage:
  mc build [--locked]
  mc build <tcc args...>

Build the mc.toml project into bin/ (or build.target), or compile files with
raw tcc flags (-c, -S, -o, -I, -D, -l, ...). Run 'mc tcc --help' for every tcc
flag.

Options:
  --locked     Fail if mc.lock is missing or stale
  -h, --help   Show this help

Examples:
  mc build
  mc build --locked
  mc build hello.c -o hello
  mc build -c util.c -o util.o
```

Two modes, chosen by whether any args follow `build`:

```sh
mc build                       # project mode: reads mc.toml, no args
mc build --locked              # project mode; require the checked-in lock
mc build [args]                # passthrough mode: raw tcc args
```

`-h`/`--help` anywhere after `build` shows the help above; `mc tcc --help`
lists every tcc flag. `--locked` with other arguments is a usage error
(exit 2): it applies to project mode only.

### Project mode (`mc build`, no args)

Reads `mc.toml` (found by walking up from cwd, same as `mc fmt`/`mc lint`)
and compiles a project without needing any tcc flags:

- `build.sources` — array of paths/patterns (default: recursively collect
  `*.c` under `src/`). A pattern containing `*` walks the directory before
  the first `*` recursively, keeping files that end with the text after the
  last `*` (usually `.c`) — this is not full glob syntax, just enough to let a
  project pick one source file over another explicitly (see "Notes" below).
- `build.main` — explicit path to the file that owns `main()`. Only needed
  when the resolved `sources` would otherwise contain more than one file
  defining `main()`; skips the auto-detection guard entirely.
- `build.target` — output binary path (default: `bin/<project.name>`,
  `.exe` appended on Windows).
- `build.include_dirs` / `build.defines` — `-I`/`-D` flags, same as the
  `[fmt]`/`[lint]` sections' use of `mc.toml`.
- `build.lib_dirs` / `build.libs` — `-L`/`-l` flags, for linking a vendored
  library (default `lib_dirs`: `lib/`, if that directory exists). On PE
  (Windows), tcc's `-l<name>` resolves directly against `<name>.dll`/
  `lib<name>.dll` (or a `.def`) in a `-L` dir — no import `.lib` needed;
  elsewhere it resolves the usual `lib<name>.a`/`.so`.

Test sources (`*.test.c`, see [Test command](test.md)) are never part of a
build: `mc build` drops them from the default `src/**/*.c` walk, from
explicit `build.sources` patterns and paths, from `main()` detection, and
from package source sets. Source walks also skip hidden directories (`.git`,
`.mccache`, ...), `node_modules`, and the root `bin/`. Inline `TEST()`
blocks in ordinary sources compile to nothing outside `mc test`.

`mc run` (no file) compiles exactly this set and runs it in memory instead
of writing `target`; see [Run command](run.md).

`mc init` scaffolds `src/main.c` (with an inline `TEST`, see
[Test command](test.md)) and a clean `mc.toml`.

## Applications and packages

Existing manifests are applications: `project.kind` defaults to
`"application"`. An application supplies the one `main()` and may declare
full Git URLs at the TOML root:

```toml
dependencies = ["https://github.com/acme/mc-json"]

[project]
name = "notes"
```

Run `mc add <git-url>` to validate and lock a dependency, or `mc update`
to refresh it. An optional `#tag` or `#commit` fragment is resolved by Git.
`mc.lock` is generated, must be committed, and pins an exact commit plus a
SHA-256 archive hash. Builds consume only this lock; they do not advance a
remote branch. `mc build` reports a missing or stale lock, and
`mc build --locked` is the CI spelling of the same reproducible contract.

A reusable package is initialized with:

```sh
mc init --package https://github.com/acme/mc-json
```

It writes `kind = "package"`, creates `src/` and
`include/mc-json/`, and does not create `src/main.c`. Packages cannot be
built alone and cannot define `main()`. Their configured C sources compile
with the consuming application. `include/` is the package's exported C
header root, not a `node_modules` directory: if the package contains
`include/mc-json/json.h`, consumers write `#include <mc-json/json.h>`.

GitHub and Forgejo need no special configuration: both are ordinary Git URL
hosts. Checkouts live in a disposable shared platform cache under
`mc/packages/` (or `MC_PACKAGE_CACHE_DIR` for an explicit override), never
in a project-local vendor directory. Each checkout is a directory named by
16 hex digits of a hash of its URL and revision (checkouts made by older
`mc` versions, named by the full 64-digit hash, are still used). The cache
layout is not part of `mc.lock`.

When Git fails, `mc add`/`mc update`/a build print the Git command and
Git's own error output under mc's message.

#### Long paths on Windows

Every Git command mc runs on Windows gets `-c core.longpaths=true`, so a
package whose files sit deep in the cache checks out past the 260-character
`MAX_PATH`. Checkouts are fetched with `git init` + `git fetch` rather than
`git clone` (clone hands its index-pack an explicit `GIT_DIR`, which Git for
Windows rejects past about 220 characters even with `core.longpaths`), and
the short directory names leave room for a cache path of about 210
characters. Past that, Git itself cannot enter the directory; mc then
suggests a shorter `MC_PACKAGE_CACHE_DIR`.

tcc opens sources and headers through the C runtime, which Windows limits
to `MAX_PATH` unless the process is marked long-path aware. `mc.exe`
carries an application manifest with `longPathAware` (see
`src/cli/mc.manifest`), so `mc build`, `mc run`, `mc test` and the other
commands compile files whose full path is over 260 characters, up to tcc's
own limit of about 1000. Windows only honours that manifest when long paths
are enabled system-wide, which needs administrator rights once per machine:

- registry: set `LongPathsEnabled` (DWORD) to `1` under
  `HKLM\SYSTEM\CurrentControlSet\Control\FileSystem`, or
- group policy: Computer Configuration > Administrative Templates >
  System > Filesystem > "Enable Win32 long paths".

Check it with
`reg query HKLM\SYSTEM\CurrentControlSet\Control\FileSystem /v LongPathsEnabled`.
Without it, files past 260 characters fail with tcc's "file not found".
The working directory itself must still be under 260 characters (Windows
cannot start a process in a deeper one), so keep the project root
shallow; only the files inside it can be deep. A program `mc run` runs in
memory shares mc's process and so is long-path aware too; the exe
`mc build` writes has no manifest, so a program that opens long paths
itself needs its own.

#### Non-ASCII paths on Windows

mc passes paths to tcc as UTF-8, and tcc opens them with the C runtime's
narrow (code-page) calls. `mc.exe`'s manifest therefore also sets the
process code page to UTF-8 (`activeCodePage`, Windows 10 1903 and later),
so sources, headers and `-I` directories with non-ASCII names compile.
A program `mc run` runs in memory shares that code page: `GetACP()`
returns 65001 there and narrow calls such as `fopen(argv[1], ...)` take
UTF-8, matching the UTF-8 arguments mc passes it. The exe `mc build`
writes uses the system code page as usual.

### Passthrough mode (`mc build <args>`)

`build` (like `tcc`) passes its arguments straight through to the tcc
driver unmodified — only the embedded runtime's `-B<cache>` flag is
prepended (see `route()` in `src/cli/mc.zig`). Standard tcc flags apply:

```sh
mc build -c file.c -o file.o   # compile to object
mc build -S file.c             # compile to assembly
mc build file.c -o file         # compile + link an executable
```

`-b` builds a bounds-checked executable; see
[Bounds checking](run.md#bounds-checking--b) for its reports and
`TCC_BOUNDS_*`/`MC_BOUNDS_*` variables.

## Notes

- Unlike `mc run`/bare invocation, `build` does not add `-run` — it
  produces an artifact on disk rather than JIT-executing.
- The embedded TinyCC runtime cache is extracted lazily on first use to
  `%LOCALAPPDATA%\mc\...` (Windows) or the XDG-equivalent elsewhere — see
  `prepareRuntime()` in `src/cli/mc.zig` and `docs/architecture.md`.
- Project mode hard-errors if more than one resolved source file defines a
  top-level `main()` (a real-world C tree often has an example/tool/test
  main alongside the primary one) — narrow `build.sources` or set
  `build.main` rather than letting tcc's linker report a duplicate symbol.
  Convention over configuration: the common single-`main()` case needs no
  `[build]` section at all.
