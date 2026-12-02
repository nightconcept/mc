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

- Replaced the clangd bridge as the default `mc lsp` with a native Zig language server (JSON-RPC lifecycle, document sync, in-process libtcc diagnostics); the bridge remains as `mc lsp --clangd`.
- Wrote proposal docs for the std library (research 002) and package registry (research 003), each with a recommendation and open decisions.
- Added a single mc version source (`build.zig.zon` 0.1.0) with `mc --version`, switched releases to `v<version>` tags, made `just`/lefthook work on Windows without `python3`, and consolidated plans into `docs/exec-plans/`.
- Confirmed the tcc 3-stage bootstrap stress target already ships in `tests/test_stress.py` and passes on Windows.
- Fixed released binaries crashing with SIGILL on CPUs older than the CI runner: added `scripts/build.py --cpu` (default `native`), pointed `just ci` at the new `just build-portable` (`--cpu baseline`), and made `just package` refuse a native-CPU build.
- Ported custom multi-step T1 build recipes in test_legacy.py for tests 148-151 (linker symbols, copy relocations, linker boundaries, DSO symbols) and fixed tool PATH resolution in src/fmt/format.zig.
- Added 2x weekly scheduled and force-dispatch release workflow on main targeting yyyy.mm.dd-mc-<hash> releases, and removed legacy edge pre-releases.
- Adopted a PR-gated `main` workflow with no bypass, required platform CI, and no `dev` branch.
- Added URL-sourced C packages: package/application manifests, full Git URL dependencies, shared immutable checkout caching, committed `mc.lock`, `mc add`/`mc update`/`mc build --locked`, source/header graph integration, and local-Git end-to-end coverage.
- Updated `mc init` to scaffold `src/main.c` (Hello World) and a clean `mc.toml`, changed default LSP `c_standard` to `c99`, and added `mc init` test coverage in `test_toolchain.py`.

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
