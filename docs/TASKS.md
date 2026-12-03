# Tasks

Ongoing task list for the `tests/` stress-test effort (mc.toml-driven
project builds, exercised against real-world C codebases). Each item is
checked off and rewritten as a one-sentence, past-tense summary of what was
actually done; that same sentence is mirrored into `AGENTS.md`'s progress
log as one line. Don't rewrite the sentence again later — it's a record of
what happened, not a living description.

## Done

- [x] Native fmt phase 3, second part (wip/fmt3b): block-comment reflow incl. `ReflowComments: IndentOnly`, K&R parameter lines (pp/20.c), `}` comment rule, cast/declarator guesses, inline asm and `_Generic` colons, chained `?:`, APIENTRYP typedefs, comments in directives, harness crash/idempotence reporting; llvm 538→619/782 identical files. Exit (≥95%) not met: `#if` branch passes and statement expressions are the structural items left.
- [x] Native `mc fmt` line breaker (phase 3, first part): ColumnLimit with penalty search, bin-packing, return-type breaks, string and line-comment splitting, `#if` breaking; byte-identical files vs clang-format 22 rose to 67-73% (from 41-58%), still ~7x faster.
- [x] Added lint fix-its: `mc lint --fix` and LSP quick fixes/fix-all for macro-parentheses, braces-around-statements, else-after-return, suspicious-string-compare, suspicious-semicolon, duplicate-include and parentheses; token-identical to clang-tidy's fixes in most cases, re-compiled before writing.
- [x] Replaced TinyCC's `bcheck.o` (-b) with a clean-room first-party bounds checker (fixes signal()/SIG_IGN crashes, invalid free, calloc overflow, never-fatal modes; MC_BOUNDS_* aliases; 5 more legacy -b tests on Windows, 2 on Linux); independent review clean.
- [x] Native `mc fmt` phase 2: macro bodies, continued directives, #pragma, comment levels, AlignConsecutiveAssignments/Declarations, string-literal chains; no-break-subset identity vs clang-format 22 rose from 60-79% to 86-92%; one YAML parser shared by fmt and lint.
- [x] Replaced TinyCC's `bt-exe.o` (-bt backtraces) with a clean-room first-party engine (stabs/DWARF, stack-overflow backtraces, Windows only 0xC… exceptions fatal, no assert deadlock on Linux); independent review clean; record in docs/cleanroom/bounds-backtrace.
- [x] Added native `mc lint` (phase 1): checks named after clang-tidy's (precision 89-100% vs clang-tidy 22), `.clang-tidy` with `[lint]` overriding per key, NOLINT, findings published by `mc lsp`; shared C parser moved to src/cparse.
- [x] Fixed mc output overwriting earlier text when stdout/stderr is redirected to a file: all terminal I/O goes through the new streaming `stdio` module, enforced by a source check.
- [x] Brought `mc lsp` and the CLI along with the TinyCC update: one keyword list checked against tcctok.h (typeof_unqual, typeof/_Atomic locals), narrowed read-only/conversion diagnostics, and a thread-local note for `mc run`/`mc test`.
- [x] Merged 48 upstream TinyCC commits into the fork (upstream PT_GNU_STACK replaces ours; typeof_unqual, stricter qualifier checks, Windows TLS and linker-symbol fixes); legacy suite now 120 (Windows) / 127 (Linux).
- [x] Added the native `mc fmt` engine (phase 1): reads `.clang-format` with `[fmt]` overriding per key, token-equivalence safety check, also used by `mc lsp`.
- [x] Fixed attributes being dropped after glibc < 2.43 system headers (sys/cdefs.h shim), aarch64 strong CAS running relaxed (fork atomic.S), and macOS SDK headers shadowing tcc's (fork include order).
- [x] Replaced TinyCC's unlicensed runtime objects and standard headers with clean-room MIT code (spec, isolated implementer, independent similarity review; record in docs/cleanroom/runtime).
- [x] Polished the CLI: one shared help format for every command, grouped `mc --help`, `mc help <cmd>`, usage errors exit 2 with a hint, and "did you mean" for misspelled commands.
- [x] Removed the `mc lsp --clangd` bridge; `mc lint` now generates `.mccache/compile_commands.json` itself (and a freed `-p` argument bug is fixed).
- [x] Added LGPL change notices to the tinycc fork's modified files (re-pinned) and generated, CI-checked third-party notices in the `.vsix`.
- [x] Added native `mc lsp` document/range formatting and quick fixes (add missing project #include, insert missing ';').
- [x] Embedded a Windows manifest in `mc.exe`: long-path aware (>260-char sources compile when LongPathsEnabled=1) and UTF-8 active code page for non-ASCII paths.
- [x] Added `mc run --watch` (shared watcher with `mc test`), and fixed `mc add` on deep Windows cache paths with Git's error output in failures.
- [x] Added native `mc lsp` inactive `#if` regions (via a tcc preprocessor probe), multiple errors per check and token-narrowed error ranges.
- [x] Fixed tcc-built shared libraries failing to load on glibc >= 2.41 by emitting PT_GNU_STACK (tinycc fork `dev/0.1.0`, pinned by commit).
- [x] Added VS Code multi-root support: one `mc lsp` per `mc.toml` project, per-project tasks with project-relative problem paths, and a status bar item.
- [x] Added native `mc lsp` semantic tokens (full/delta/range), parameter inlay hints, folding and selection ranges.
- [x] Added project-mode `mc run` (build and JIT-run the `mc.toml` project, output selection, args, deps, vendored libs) and a per-test timeout for `mc test`.
- [x] Fixed `mc lsp` treating 8.3 short and long spellings of a path as different files (Windows CI duplicate references) by canonicalizing the project root and document paths.
- [x] Audited third-party licenses (docs/licensing.md) and made releases ship LICENSE-MIT/APACHE, THIRD_PARTY_NOTICES and the exact tinycc source for LGPL-2.1 compliance.
- [x] Added native `mc lsp` references, documentHighlight, rename (with clash checks) and signatureHelp.
- [x] Redesigned `mc test`: `*.test.c` anywhere plus inline `TEST` blocks in sources, type-generic checks, ASSERT from helpers, labelled failure output, per-test crash isolation, `--watch`, `-j` and a JUnit reporter.
- [x] Added native `mc lsp` completion: ranked identifiers in scope, members after `.`/`->` via declared-type resolution, `#include` header names and directives.
- [x] Fixed macOS shared-library loading (dyld rejects unsigned dylibs) by building tcc with `CONFIG_CODESIGN`; CI is green on Linux, macOS, Windows and the VS Code job.
- [x] Added native `mc lsp` navigation: a Zig C indexer serving documentSymbol, workspace/symbol, definition and hover, with lazy per-file caching.
- [x] Added the VS Code extension in `editors/vscode/` (starts `mc lsp`, build/run/test tasks with a tcc problem matcher, `mc.toml` JSON schema) with a CI job that packages the `.vsix`.
- [x] Added `mc test` with an embedded `<mc/test.h>` library (TEST/EXPECT/ASSERT, one JIT runner per test file, name filter) and scaffolded `tests/main_test.c` in `mc init`.
- [x] Replaced the clangd bridge as the default `mc lsp` with a native Zig language server (JSON-RPC lifecycle, document sync, in-process libtcc diagnostics); the bridge remains as `mc lsp --clangd`.
- [x] Wrote proposal docs for the std library (research 002) and package registry (research 003), each with a recommendation and open decisions.
- [x] Added a single mc version source (`build.zig.zon` 0.1.0) with `mc --version`, switched releases to `v<version>` tags, made `just`/lefthook work on Windows without `python3`, and consolidated plans into `docs/exec-plans/`.
- [x] Confirmed the tcc 3-stage bootstrap stress target (mc -> tcc#1 -> tcc#2
      -> tcc#3, #2 and #3 byte-identical) already ships as
      `smoke_tcc_bootstrap()` in `tests/test_stress.py`; verified
      `tests/test_stress.py` passes on Windows.
- [x] Fixed released binaries crashing with SIGILL on CPUs older than the CI
      runner: `scripts/build.py` gained `--cpu` (default `native`), `just ci`
      now builds via the new `just build-portable` (`--cpu baseline`), and
      `just package` refuses a native-CPU build unless
      `MC_PACKAGE_ALLOW_NATIVE=1`.
- [x] Ported custom multi-step T1 build recipes in test_legacy.py for tests 148-151 (linker symbols, copy relocations, linker boundaries, DSO symbols) and fixed tool PATH resolution in src/fmt/format.zig.
- [x] Added 2x weekly scheduled and force-dispatch release workflow on main targeting yyyy.mm.dd-mc-<hash> releases, and removed legacy edge pre-releases.
- [x] Adopted a PR-gated `main` workflow: added a no-bypass GitHub ruleset
      requiring Linux/macOS/Windows CI, moved `edge` publishing to `main`,
      removed `scripts/dev.py`, and deleted the retired `dev` branch.
- [x] Added URL-sourced C packages: package/application manifests, full Git URL
      dependencies, shared immutable checkout caching, committed `mc.lock`,
      `mc add`/`mc update`/`mc build --locked`, source/header graph integration,
      and local-Git end-to-end coverage.
- [x] Updated `mc init` to scaffold `src/main.c` (Hello World) and a clean `mc.toml`, changed default LSP `c_standard` to `c99`, and added end-to-end `mc init` test coverage in `test_toolchain.py`.
- [x] Verified `mc fmt`, `mc lint`, and `mc lsp` subcommands end-to-end in `tests/test_toolchain.py`: fixed a memory lifetime bug in `mc lsp` string array parsing, improved `mc lint` diagnostic line rendering and relative path formatting, and added comprehensive smoke tests covering style overrides, clang-tidy diagnostics, and JSON-RPC LSP compile database generation.
- [x] Enabled sound effects and music for `mc-mods/doomgeneric-sdl` with
      SDL2_mixer 2.8.1, added the `_WIN32` `<strings.h>` compatibility fix,
      updated the pinned stress fixture, and smoke-tested dummy video/audio.
- [x] Move test scripts into `tests/`: relocated `test_legacy.py`/
      `test_toolchain.py` from `scripts/` to `tests/`, updated `justfile`,
      `scripts/gate.py`, `scripts/dev.py`, and docs to match.
- [x] Project-mode `mc build`: `mc build` with no args now reads `mc.toml`
      (`[project]`/`[build]`: `sources`, `main`, `target`, `include_dirs`,
      `defines`), resolves sources (default `src/**/*.c`), and compiles to
      `target` (default `bin/<name>`); passthrough mode (`mc build <args>`)
      is unchanged.
- [x] Multi-`main()` guard: project-mode build hard-errors listing files
      when more than one resolved source defines a top-level `main()`,
      pointing at `build.sources`/`build.main` instead of surfacing tcc's
      raw linker error.
- [x] Cloned `mc-mods` (https://github.com/nightconcept/mc-mods.git,
      already existed empty) to `../mc-mods` and vendored sqlite-3.53.3
      (amalgamation + shell) with an mc.toml; needed one tcc-compat patch
      to `shell.c`'s Windows `fsdir` dirent shim (rewritten on plain
      Win32 `FindFirstFileW`/`FindNextFileW` since tcc's `msvcrt.def`
      doesn't export the CRT wide find-file symbols `<io.h>` expands to)
      plus `SQLITE_DISABLE_INTRINSIC` (tcc lacks MSVC's `__umulh`);
      verified `mc build` produces a working `sqlite3.exe` (create/
      insert/select smoke-tested). See `mc-mods/sqlite-3.53.3/PATCHES.md`.
- [x] Vendored Lua 5.4.8 in `mc-mods` as sibling `lua/`/`luac/` mc.toml
      projects sharing one `src/` (each listing the shared core+library
      sources explicitly, matching upstream `src/Makefile`'s
      `CORE_O`/`LIB_O`, plus their own main()-owning file) — a single
      mc.toml can't build both `lua.c` and `luac.c`'s binaries at once.
      No source patches needed; both set `LUA_USE_JUMPTABLE=0` via
      `build.defines` since tcc defines `__GNUC__` but not the GNU
      computed-goto extension lvm.c's default dispatch wants. Verified
      `mc build` for both and a `lua`/`luac` round-trip (`luac -o` then
      `lua` running the compiled chunk). See `mc-mods/lua-5.4.8/PATCHES.md`.
- [x] Pushed the `mc-mods` commits (sqlite-3.53.3, lua-5.4.8) to
      `nightconcept/mc-mods` `main`, with the user's explicit go-ahead.
- [x] `tests/stress/run_stress.py`: clones `mc-mods` pinned to commit
      `5156ca046bc47c8021b6b58bd3f49f7d8eee87f1` into the gitignored
      `tests/stress/.cache/`, runs `mc build` for sqlite3 and lua/luac,
      and smoke-tests each binary (sqlite create/insert/select; a
      luac-compiled chunk run by lua); wired as `just test-stress` and
      documented in `docs/testing.md`'s "Suites" section. Verified
      passing end-to-end from a clean cache.

## Next up

Forward-looking work is tracked in [ROADMAP.md](../ROADMAP.md); items move
here as they are completed.
