# ModC (mc)

ModC is a monorepo for a modern C toolchain. `mc` is a Zig-built CLI
frontend (`src/cli/mc.zig`) backed by [TinyCC](https://github.com/nightconcept/tinycc)
(configured via `build.zig.zon`) and first-party toolchain subpackages
(`fmt`, `lint`, `lsp`, `toml`) located in `src/`.

## Quick start

```sh
mise install
just hooks-install
just build
./build/mc hello.c
```

## Usage

Run a C file directly:

```sh
mc hello.c
```

`mc --help` lists every command:

```text
$ mc --help
mc 0.1.0 - the all-in-one C toolchain

Usage:
  mc <command> [arguments]
  mc file.c [args...]

Run & build:
  run                Build and run the project, or run one C file
  build              Build the project into bin/
  test               Run *.test.c files and inline TEST()s

Project:
  init               Create mc.toml and src/main.c here
  add                Add a Git package dependency and lock it
  update             Refresh dependency revisions in mc.lock

Code quality:
  fmt                Format C files with clang-format
  lint               Check C files (syntax gate + clang-tidy)

Editor:
  lsp                Start the language server on stdio

Advanced:
  build <tcc args>   Compile with raw tcc flags (-c, -S, -o, ...)
  tcc                Run the embedded tcc driver ('mc tcc --help')

Flags:
  -h, --help         Show help ('mc help <command>' for one command)
  -V, --version      Print mc and tcc versions

Run 'mc <command> --help' for details.
Docs: https://github.com/nightconcept/mc/tree/main/docs
```

`mc <command> --help` (or `mc help <command>`) prints one command's usage,
options, and examples. A usage error (an unknown flag, a missing or extra
argument) prints `mc <command>: <problem>` and `Run 'mc <command> --help' for
usage.` on stderr and exits 2; a mistyped command (`mc biuld`) gets a
suggestion. See [Conventions](docs/conventions.md#cli-help-and-errors).

See [docs/lsp.md](docs/lsp.md) for what the language server supports.

## Editor support

A VS Code extension (`mc lsp`, build/run/test tasks, `mc.toml` schema) lives
in `editors/vscode/`; see [docs/editors.md](docs/editors.md) for installing
it and for Neovim/Helix setup.

## Development

All repository tasks go through `just` (see `justfile`):

```sh
just build           # out-of-tree build into build/
just test-legacy     # vendored upstream TinyCC tests2 suite
just test-toolchain  # mc CLI tests (not compilation)
just test            # both, legacy first
just package         # copy build/mc into dist/
just gate-fast       # fmt + zig unit tests (pre-commit; needs a prior `just build`)
just gate            # gate-fast + build + full test suite (pre-push)
```

To update the TinyCC dependency to the latest commit on its `mc` branch:

```sh
just update-tinycc
```

## License

The mc project is dual-licensed under [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE), at your option.

The `mc` binary statically links [TinyCC](https://github.com/nightconcept/tinycc),
which is LGPL-2.1. Each release zip includes `THIRD_PARTY_NOTICES`, and the
exact TinyCC source is attached to the release as `tinycc-src-<commit>.tar.gz`.
Programs you compile with mc link small TinyCC runtime objects (`libtcc1.a`).
Some of those objects have no license header of their own, so they fall
under TinyCC's LGPL-2.1 (on Windows this includes the startup code in every
executable). See [docs/licensing.md](docs/licensing.md) for the full audit
and what this means for programs you distribute.
