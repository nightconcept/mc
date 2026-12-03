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
- [x] Dropped the `build.c_standard` key: tcc's language level is fixed
      (C99 plus the C11 keywords it accepts), so there is nothing to choose.

### `mc run`
- [x] Project-mode `mc run` (`npm start` feel): builds the `mc.toml` project
      in memory and runs it; `mc run <output>`, `-- args`, `--locked`, deps
      and vendored libraries. Single-file `mc run file.c` unchanged.
- [x] `mc run --watch` (restart on change, kills long-running programs).

### Native language server (replaced the clangd bridge)
`mc lsp` is a Zig LSP server that runs inside `mc`, uses the embedded libtcc
for real-compiler diagnostics, and needs no external tools. The old clangd
bridge (`mc lsp --clangd`) has been removed.

- [x] Phase 1 — protocol core: JSON-RPC framing over stdio, lifecycle
      (`initialize`/`shutdown`/`exit`), full-text document sync, project
      discovery from `mc.toml` (include dirs, defines, dependency headers).
- [x] Phase 2 — diagnostics: compile open buffers in-process with libtcc
      (`tcc_compile_string` + error callback), publish errors and warnings
      as `textDocument/publishDiagnostics` on open/change (coalesced).
      Limits: tcc stops at the first error and reports no columns; see
      [docs/lsp.md](docs/lsp.md).
- [x] Removed the `mc lsp --clangd` bridge (it hung on Windows); `mc lint`
      now writes the compile database clang-tidy reads.
- [x] Phase 3 — navigation: a Zig C indexer (tokenizer + top-level
      declaration recognizer, all `#if` branches) serving `documentSymbol`,
      `workspace/symbol`, `definition` (prefers definitions over prototypes,
      locals, members, `#include` targets) and `hover` (declaration + doc
      comment). Name-based, not type-aware; see [docs/lsp.md](docs/lsp.md).
- [x] Phase 4 — completion: ranked identifiers in scope (locals, file,
      included headers, project, keywords), struct/union members after
      `.`/`->` via declared-type resolution, `#include` header names,
      directive names; never compiles. See [docs/lsp.md](docs/lsp.md).
- [x] Phase 5a — references, documentHighlight, prepareRename/rename
      (with clash checks; refuses symbols outside the project) and
      signatureHelp. Warm references on tcc's own sources: ~20-30 ms.
- [x] Phase 5b (part 1) — semantic tokens (full/delta/range), parameter
      inlay hints, folding and selection ranges (~20-25 ms warm on tccgen.c).
- [x] Phase 5b (part 2) — inactive `#if` regions greyed out (probe through
      tcc's own preprocessor), up to 5 errors per check (re-compiles with the
      failing function blanked), token-narrowed error ranges.
- [x] Formatting/range formatting (native formatter; clang-format only via `MC_FMT_ENGINE`)
      and quick fixes (add missing project `#include`, insert missing `;`).
- [x] Lint fix-its as quick-fix code actions (plus `source.fixAll.mc-lint`)
      and `mc lint --fix`; fixed files are re-compiled before writing.

### VS Code extension
- [x] `editors/vscode/`: starts `mc lsp` for folders containing `mc.toml`,
      `mc.toml` schema validation, commands/tasks for build, run, test.
- [x] Packaged `.vsix` built in CI (Linux job, `mc-vscode` artifact);
      Marketplace publishing is a later, manual decision.
- [x] Project-mode run: "mc: Run" runs the `mc.toml` project via `mc run`.
- [x] Multi-root workspaces: one `mc lsp` per `mc.toml` (nested projects:
      innermost wins), per-project tasks with correct problem paths, status
      bar with project and mc version.

### Testing: `mc test` and a test library
- [x] Embedded header-only test library (`#include <mc/test.h>`):
      `TEST(name)`, `EXPECT_*`/`ASSERT_*` with file:line reporting.
- [x] `mc test`: discovers `tests/**/*.c` (convention over config), builds
      each against the project's non-`main` sources, JIT-runs them, prints
      a summary and exits non-zero on failure. Filters by name. See
      [docs/test.md](docs/test.md).
- [x] `mc test` verified on Linux, macOS and Windows CI.
- [x] Test ergonomics v2: `*.test.c` files anywhere (never built by
      `mc build`), inline `TEST` blocks in source files (compiled away outside
      `mc test`), type-generic `EXPECT_*`/`ASSERT_*`, `ASSERT` from helpers,
      labelled actual/expected output with a failures summary and timing,
      per-test crash isolation, `--watch`, parallel `-j`, JUnit reporter.
- [x] Per-test timeout (default 10 s, `--timeout`/`[test] timeout`).

- [x] `mc add` works from deep cache paths on Windows (init+fetch, shorter
      cache dirs, `core.longpaths`) and shows Git's error output.
- [x] `mc.exe` manifest: long-path aware (needs `LongPathsEnabled=1`) and
      UTF-8 active code page (non-ASCII paths; `mc run` programs see ACP
      65001 — user to confirm that trade-off).

### Formatter
- [ ] Native `mc fmt` phase 3: the line breaker (ColumnLimit, penalties,
      bin-packing, joining short blocks) — see
      [plan 002](docs/exec-plans/active/002-native-fmt.md). Now 76-79% of
      corpus files byte-identical with clang-format (97%+ of lines), 0
      refusals, ~55 ms on tccgen.c vs 680 ms. Left for the ≥95% exit:
      formatting each `#if` branch separately (comment alignment and
      if/else chains split by directives), statement expressions `({ })`,
      re-joining line comments, strings in `#define` bodies, braced lists
      with comments, `AlignArrayOfStructures`, flow-style `.clang-format`.

### Shipping 0.1.0
- [x] Consistent CLI help (`mc help <cmd>`, `-h/--help` everywhere), grouped
      top-level help, one usage-error style (exit 2) with "did you mean".
- [x] Removed the pre-semver dated releases (`yyyy.mm.dd-mc-<hash>`) and
      `edge` tags from GitHub; `v0.1.0` will be the first release.
- [ ] Merge `dev/0.1.0` into `main` via one reviewed PR, then re-enable the
      Release workflow (GitHub disabled it for inactivity) so its first run
      publishes `v0.1.0`.

- [x] Merged upstream TinyCC `mob` (48 commits, to 79ba9908) into the fork's
      `dev/0.1.0`; pull upstream again before each mc release.
- [ ] Merge tinycc fork branch `dev/0.1.0` into the fork's `mc` branch;
      `build.zig.zon` pins it by commit meanwhile.

### Licensing
- [x] First-party code (cli, lsp, packages, runtime `mc/` headers, VS Code
      extension) is `MIT OR Apache-2.0`; the `.vsix` ships the license.
- [x] TinyCC LGPL-2.1 compliance for releases: license audit in
      [docs/licensing.md](docs/licensing.md); each zip ships `LICENSE-MIT`,
      `LICENSE-APACHE` and `THIRD_PARTY_NOTICES`; the exact tinycc source is
      attached as `tinycc-src-<commit>.tar.gz`; relinking is documented.
- [x] Replaced the unlicensed (so LGPL-2.1) tcc runtime objects and headers
      linked into user programs (Windows startup, `__chkstk`, `alloca`,
      `va_list`, builtins, atomics, tcov, backtrace helpers, standard
      headers) with first-party MIT code, built clean-room — record in
      [docs/cleanroom/runtime](docs/cleanroom/runtime/README.md).
- [x] Clean-room replacement of `bt-exe.c` (backtraces in built executables,
      `-bt`): first-party engine with stabs/DWARF line lookup, stack-overflow
      backtraces, fixed Windows exception handling — record in
      [docs/cleanroom/bounds-backtrace](docs/cleanroom/bounds-backtrace/README.md).
- [x] Clean-room replacement of `bcheck.c` (bounds checking, `-b`): first-party
      checker (AVL region map, fixed signal/free/calloc defects,
      `MC_BOUNDS_*` aliases), same record. No TinyCC runtime code is linked
      into `-b`/`-bt` programs any more; `tccdefs.h` stays (macros only,
      LGPL §5).
- [x] The tinycc fork's modified files carry LGPL §2(a) change notices;
      its own build glue (`ztcc.zig`, scripts, bench) is MIT OR Apache-2.0.
- [x] The `.vsix` ships generated third-party notices, checked in CI.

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

- [ ] C library compatibility gaps found by the library survey
      ([research 005](docs/research/005-existing-c-libraries.md)), independent
      of `std`: `_alloca` and `strtoumax` in the runtime; a portable
      `<intrin.h>` subset (`_umul128`, `_Interlocked*`); `#pragma comment(lib,
      "x.lib")` resolving to the import library; missing Win32 headers
      (`mmsystem.h`, `mswsock.h`, `timezoneapi.h`); `__sync_*` builtins;
      `u""`/`U""` literals; the tcc bug rejecting `char *p[*n]` parameters; a
      clear `mc add` error for repos without `mc.toml`, and checking that
      `[package].sources` exist.
- [ ] Native `mc fmt` phase 4 — see
      [plan 002](docs/exec-plans/active/002-native-fmt.md). Phase 1 is done.
      Phase 2 (non-breaking layout: macro bodies, directives, comments,
      alignment) reaches 86-92% byte-identical with clang-format on files
      that need no line breaks (91.6% llvm, 91.7% google, 85.8% mc
      default); the remaining gaps mostly need the phase 3 line breaker.
      Phase 3 (the line breaker, ColumnLimit) is pulled into 0.1.0 above.
- [ ] Language server: type-aware member lookup; errors outside function
      bodies and more than one per function (see [docs/lsp.md](docs/lsp.md)).

- [ ] Thread-local variables on macOS: tcc emits ELF local-exec TLS on arm64
      and has no Mach-O TLV descriptors (`__thread_vars`, `tlv_bootstrap`),
      so the fork currently makes them a compile error there. Implement TLV
      in the fork's arm64 code generator and Mach-O writer.

- [ ] Native `mc lint` phases 2+ (macro-aware checks, type-aware
      checks) — see [plan 003](docs/exec-plans/active/003-native-lint.md).
      Phase 1 is done: native checks named after clang-tidy's, `.clang-tidy`
      with `[lint]` overriding per key, findings in `mc lsp`.
- Sign Mach-O output in-process instead of shelling out to `codesign`
  (tcc's `CONFIG_CODESIGN`), so macOS builds need no external tool.
- Neovim/Helix/Zed configuration docs for `mc lsp`.
- Cross-compilation targets from `mc.toml`.
