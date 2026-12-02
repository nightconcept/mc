# ⚠ This file is hard-limited to ≤100 lines. Update spokes, not the hub.

# ModC (mc) Agent Guide

## Intent

Maintain the ModC compiler toolchain with small, reviewable changes. The
compiler is a thin `mc` frontend (Zig) around TinyCC; first-party packages
(cli, fmt, lint, lsp, toml) live under `src/`.

## Stack

- Monorepo: `src/<name>/` holds each first-party package; root is workspace
  tooling only (`justfile`, `mise.toml`, `scripts/`)
- `src/cli/mc.zig` — the `mc` CLI frontend
- `build.zig.zon` — declares the TinyCC dep (nightconcept/tinycc `mc`
  branch, pinned to a commit/ref; update with `just update-tinycc`)
- TinyCC sources live in the Zig global package cache (not in the repo);
  its runtime library (`libtcc1.a` + headers) is self-hosted-compiled and
  embedded into `mc` — see `scripts/build.py`
- `scripts/` — build/test/package CLI, driven via `just` (tools pinned in `mise.toml`)

## Documentation Hub (Spokes)

- [Architecture](docs/architecture.md) — layout, TinyCC dependency, runtime
  embedding, package boundaries
- [Development Build](docs/development.md) — `just build`/`clean`/`package`/
  `ci`, building the `mc` tool itself
- [Build command](docs/build.md) — the `mc build` CLI subcommand (compile a
  user's C file to an artifact)
- [Run command](docs/run.md) — the `mc run` CLI subcommand and bare
  `mc file.c` shorthand (JIT compile + execute)
- [Test command](docs/test.md) — `mc test` and the built-in `<mc/test.h>`
  C test library
- [Format](docs/fmt.md) — `mc fmt` style resolution and `just fmt` (Zig
  sources)
- [Lint](docs/lint.md) — `mc lint` checks and usage
- [Language server](docs/lsp.md) — native `mc lsp` (libtcc diagnostics),
  supported methods, limitations; `--clangd` bridge
- [Editors](docs/editors.md) — VS Code extension (`editors/vscode/`), `mc lsp`
  in Neovim/Helix
- [Testing](docs/testing.md) — legacy/toolchain suites, quality gates
- [Conventions](docs/conventions.md) — commit style, code style, tool pins
- [PR Workflow](docs/conventions.md#branch-workflow) — topic branches, PR-only
  integration, and required CI checks on `main`
- [Roadmap](ROADMAP.md) — versioned plan (0.1.0, 0.2.0, later); work
  accumulates on `dev/<version>` branches
- [Tasks](docs/TASKS.md) — ongoing task tracker; check items off and log a
  one-line summary here when done (see below)

## Essential Commands

- **Tools**: `mise install` (zig, python, just, lefthook), then `just hooks-install`
- **Gate**: `just gate-fast` (fmt + zig unit tests, runs pre-commit — needs one
  prior `just build` since `mc.zig` embeds the compiled tcc runtime archive)
  or `just gate` (adds build + legacy + toolchain tests, runs pre-push)
- **Build the tool**: `just build` — out-of-tree build into `build/`
  (objects, libs, `tcc`, `mc`); repo root and `src/` stay clean. Not to be
  confused with the `mc build` CLI subcommand (see `docs/build.md`).
- **Test legacy (vendored upstream TinyCC tests2 suite)**: `just test-legacy`
- **Test toolchain (mc CLI, not compilation)**: `just test-toolchain`
- **Test both, legacy first**: `just test`
- **Stress test project-mode `mc build`**: `just test-stress` (clones
  nightconcept/mc-mods, needs network; see `docs/testing.md`)
- **Package**: `just package` — copies `build/mc` into `dist/`
- **Format Zig**: `just fmt`
- **Lint C**: `./build/mc lint <file.c>` after `just build`
- **Update TinyCC**: push to nightconcept/tinycc `mc` branch, then
  `just update-tinycc`

## Progress Log

One line per completed `docs/TASKS.md` item, most recent first. Prune old
entries to keep this file ≤100 lines; the detailed record lives in
`docs/TASKS.md`.

- Added native `mc lsp` completion: ranked identifiers in scope, members after `.`/`->` via declared-type resolution, `#include` header names and directives.
- Fixed macOS shared-library loading (dyld rejects unsigned dylibs) by building tcc with `CONFIG_CODESIGN`; CI is green on Linux, macOS, Windows and the VS Code job.
- Added native `mc lsp` navigation: a Zig C indexer serving documentSymbol, workspace/symbol, definition and hover, with lazy per-file caching.
- Added the VS Code extension in `editors/vscode/` (starts `mc lsp`, build/run/test tasks with a tcc problem matcher, `mc.toml` JSON schema) with a CI job that packages the `.vsix`.
- Added `mc test` with an embedded `<mc/test.h>` library (TEST/EXPECT/ASSERT, one JIT runner per test file, name filter) and scaffolded `tests/main_test.c` in `mc init`.
- Replaced the clangd bridge as the default `mc lsp` with a native Zig language server (JSON-RPC lifecycle, document sync, in-process libtcc diagnostics); the bridge remains as `mc lsp --clangd`.
- Added a single mc version source (`build.zig.zon` 0.1.0) with `mc --version`, switched releases to `v<version>` tags, made `just`/lefthook work on Windows without `python3`, and consolidated plans into `docs/exec-plans/`.

## Engineering Standards

- Convention over configuration: `mc.toml` sections should have sensible
  defaults that need zero config for the common case; add keys for
  overriding the exception, not the rule.
- Match surrounding code and avoid unrelated formatting changes.
- Keep TinyCC updates (via `just update-tinycc`) as their own commit,
  separate from `mc`-side changes.
- Commits **must** follow [Conventional Commits](https://www.conventionalcommits.org/) (`feat:`, `fix:`, `docs:`, `refactor:`, `test:`, `chore:`).
- Start all work from `main` on a topic branch and merge it through a passing
  pull request; never push directly to `main`.
- Run the smallest relevant test before committing; use `just test-legacy` for
  compiler changes and `just test-toolchain` for `mc` CLI changes. Legacy
  tests always gate before toolchain tests — `just test` enforces that order.

See `docs/conventions.md` and `docs/testing.md` for detail.
