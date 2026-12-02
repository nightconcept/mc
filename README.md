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

Or route to an explicit subcommand:

```sh
mc run file.c -- [args]       # compile and run (JIT via tcc)
mc run [output] [-- args]     # build the mc.toml project in memory and run it
mc build                      # build the mc.toml project (reads [build])
mc build [args]               # build artifact (-c/-S/-o, ...)
mc test [-w] [-j N] [filter]  # run *.test.c files and inline TEST()s (<mc/test.h>)
mc test --timeout <seconds>   # per-test time limit (default 10; 0: none)
mc lint [--syntax-only] file  # lint (syntax gate + clang-tidy)
mc fmt [--check] [files|.]    # format with clang-format
mc lsp                        # language server on stdio (libtcc diagnostics, symbols, definition, hover)
mc lsp --clangd               # legacy clangd bridge
mc init                       # scaffold mc.toml in current directory
mc tcc [args...]              # pass args straight through to tcc driver
mc --version                  # print mc and tcc versions (also -V)
```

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
