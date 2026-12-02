# ModC Roadmap

`mc` aims to be an all-in-one C toolchain in a single executable, in the spirit
of Bun/Deno for JavaScript: one download gives you a compiler, runner,
package manager, test runner, formatter, linter and language server, with
`mc.toml` as the only config most projects ever need.

Versions are semver from here on. Work toward a release accumulates on a
`dev/<version>` branch (currently `dev/0.1.0`) and lands on `main` through one
reviewed PR. Status legend: `[ ]` planned, `[~]` in progress, `[x]` done.
Detailed per-item records stay in [docs/TASKS.md](docs/TASKS.md); design
write-ups live in `docs/research/` and plans in `docs/exec-plans/`.

## 0.1.0 — foundation, native LSP core, editor, tests

### Versioning and dev experience
- [x] Single source of truth for the mc version: `build.zig.zon` `.version`
      (`0.1.0`), reported by `mc --version` / `mc -V` with the tcc version.
- [x] Release workflow publishes `v<version>` from `build.zig.zon` when that
      tag doesn't exist yet, replacing scheduled date-based tags.
- [x] `just` recipes and lefthook hooks work on Windows without `python3`.
- [x] Housekeeping: reconciled `docs/TASKS.md` (bootstrap check already
      shipped), consolidated plans into `docs/exec-plans/` and archived the
      finished URL-packages plan.
- [ ] `mc build` honours `build.c_standard` (today only `mc lsp` reads it;
      builds always use tcc's default).

### Native language server (replaces the clangd bridge)
`mc lsp` is currently a clangd proxy. The goal is a Zig LSP server that runs
inside `mc`, uses the embedded libtcc for real-compiler diagnostics, and
needs no external tools. The clangd bridge stays available behind
`mc lsp --clangd` until the native server reaches parity, then is removed.

- [x] Phase 1 — protocol core: JSON-RPC framing over stdio, lifecycle
      (`initialize`/`shutdown`/`exit`), full-text document sync, project
      discovery from `mc.toml` (include dirs, defines, dependency headers).
- [x] Phase 2 — diagnostics: compile open buffers in-process with libtcc
      (`tcc_compile_string` + error callback), publish errors and warnings
      as `textDocument/publishDiagnostics` on open/change (coalesced).
      Limits: tcc stops at the first error and reports no columns; see
      [docs/lsp.md](docs/lsp.md).
- [ ] Phase 3 — navigation: a Zig C indexer (preprocessor-aware enough for
      top-level declarations) for `documentSymbol`, `workspace/symbol`,
      `definition` and `hover` (show the declaration).
- [ ] Phase 4 — completion: identifiers in scope, struct/union members,
      header names in `#include`.
- [ ] Phase 5 — formatting and code actions routed through `mc fmt` /
      `mc lint` once those no longer need clang tools (see Later).

### VS Code extension
- [ ] `editors/vscode/`: starts `mc lsp` for folders containing `mc.toml`,
      `mc.toml` syntax and validation, commands/tasks for build, run, test.
- [ ] Packaged `.vsix` built in CI; Marketplace publishing is a later,
      manual decision.

### Testing: `mc test` and a test library
- [ ] Embedded header-only test library (`#include <mc/test.h>`):
      `TEST(name)`, `EXPECT_*`/`ASSERT_*` with file:line reporting.
- [ ] `mc test`: discovers `tests/**/*.c` (convention over config), builds
      each against the project's non-`main` sources, JIT-runs them, prints
      a summary and exits non-zero on failure. Filters by name.

## 0.2.0 — packages for real: stdlib and registry

### Standard library (`std`)
- [x] Design doc: [research 002](docs/research/002-mc-stdlib.md) — proposal
      awaiting decisions (symbol prefix, embedding std in mc, json in or out).
- [ ] Lives in its own repo as an ordinary mc package fetched like any
      URL dependency; `mc add std` is sugar for its canonical URL.

### Registry
- [x] Design doc: [research 003](docs/research/003-mc-registry.md) — proposal
      awaiting decisions (semver ranges in URL fragments, flat vs scoped
      names, index review).
- [ ] One version per package URL: today `url#v1.1.0` and `url#v1.2.0` are
      locked as separate packages and collide at link time.
- [ ] `mc add <name>`, `mc search <query>`, `mc publish` (opens a PR
      against the index).

## Later

- Drop external clang-format/clang-tidy so `mc fmt` and `mc lint` work from
  the single executable.
- `mc lsp` parity features: rename, references, semantic tokens,
  signature help.
- Neovim/Helix/Zed configuration docs for `mc lsp`.
- Cross-compilation targets from `mc.toml`.
