# Plan: Native `mc lint` that reads `.clang-tidy`

**ID:** 003  
**Created:** 2026-12-02  
**Research:** `docs/research/004-native-fmt-lint.md` (part 2; its own rule
names, all-on defaults and `[lint] disable`-only config are superseded by
this plan)  
**Issue/Ref:** User decisions, 2026-12-02: the linter is native, written in
Zig, with no external clang-tidy (mc stays one exe); it reads
`.clang-tidy` (`Checks` globs, `WarningsAsErrors`, `HeaderFilterRegex`,
`CheckOptions`); `[lint]` in `mc.toml` is preferred and overrides
`.clang-tidy` per key, with snake_case keys mapping onto the clang-tidy
model; `// NOLINT`, `NOLINTNEXTLINE` and `NOLINTBEGIN/END` with optional
check lists work. Same precedence as plan 002 for `mc fmt`.  
**Status:** in progress (phase 1 shipped as the default engine; phases 2-4
open)

## Goal

`mc lint` checks C with checks written in Zig and built into `mc`. It reads
`.clang-tidy`, uses clang-tidy's check names, messages, columns and output
format, and for each check it implements aims at clang-tidy 22.x's results
(the version `scripts/fetch_tools.py` pins; local oracle 22.1.8).
Differential testing against the real clang-tidy, with precision and recall
per check, is the oracle for "correct". `[lint]` in `mc.toml` is mc's own
configuration and wins over `.clang-tidy`.

## Completion checklist

- [x] `.clang-tidy` discovery (up to the project root) and parsing
  (`Checks` string or list, `WarningsAsErrors`, header filters,
  `CheckOptions` map or list, `InheritParentConfig`), glob lists with
  clang-tidy's last-match-wins semantics.
- [x] `[lint]` overlay with snake_case keys; precedence `[lint]` >
  `.clang-tidy` > mc defaults, per key.
- [x] `NOLINT`, `NOLINTNEXTLINE`, `NOLINTBEGIN/END` with check lists;
  unmatched markers are `clang-tidy-nolint` errors.
- [x] Rule framework on the token stream, `src/cparse` declarations and
  per-function statement trees; tcc `-Wall` diagnostics as
  `clang-diagnostic-*`; inactive preprocessor lines skipped.
- [x] 17 checks (12 native + tcc's warnings), table below.
- [x] clang-tidy's output format and summary; exit 1 on an error finding.
- [x] `mc lint` with no files lints the project's sources, tests and
  headers; `--list-checks`.
- [x] `MC_LINT_ENGINE=clang-tidy` escape hatch with the resolved config.
- [x] `tests/lint_diff.py`: corpus and unit-snippet comparison with
  clang-tidy; numbers below.
- [x] LSP: native findings published as source `mc lint`.
- [x] Fix-its (phase 2 item, done early): `mc lint --fix` and LSP quick
  fixes plus `source.fixAll.mc-lint` for six checks; compared with
  `clang-tidy --fix` by `lint_diff.py --fixes` (numbers below).
- [ ] Phase 2: more token/index checks; macro bodies from included
  project headers.
- [ ] Phase 3: type-aware checks through a tcc hook in the fork.
- [ ] Phase 4: retire the escape hatch and clang-tidy from
  `fetch_tools.py`.

## Decisions

### Architecture

- `src/lint/` holds the engine; `src/cparse/` (moved out of `src/lsp/`)
  provides the tokenizer and declaration recognizer shared with the
  language server. `src/lint/source.zig` adds bracket matching, joined
  operators (`==`, `<<=`, `->`), and a statement tree per function body
  (`if`/`else`, loops, `switch`/`case`, `return`/`break`/`continue`,
  compound statements, macro blocks such as `FOREACH(x) { ... }`).
- The compile step is the language server's libtcc code
  (`src/lsp/diagnostics.zig`, now with `warn_all` for `-Wall`). The lint
  package does not link libtcc: `mc.zig` passes a `Compiler` callback.
  That keeps one compiler as the source of truth (what lint reports is what
  `mc build` compiles) and gives the inactive-region probe for free.
- Each check is a function over `Source` registered in `rules.zig` with
  its clang-tidy name; `engine.zig` combines checks, compiler diagnostics,
  NOLINT and `WarningsAsErrors` for one file.
- Native findings on lines the compiler skipped (`#if 0`, false `#ifdef`)
  are dropped, and uses on those lines don't count for the unused checks.
  This matches clang-tidy, which only sees the active branch, and was the
  largest single precision gain on the corpus (`#if ORIGCODE` blocks in
  doomgeneric, `#if defined(LUA_USE_POSIX)` in lua).

### Configuration and precedence

1. **Defaults:** `Checks` = `rules.default_checks` (below);
   `WarningsAsErrors` empty.
2. **`.clang-tidy`:** nearest file upward from the linted file, stopping at
   the project root inside a project (filesystem root outside one), as
   plan 002 does for `.clang-format`. clang-tidy's semantics: `Checks` is
   appended to the defaults (last matching glob wins);
   `InheritParentConfig: true` concatenates with the parent's `Checks` and
   `WarningsAsErrors`; `CheckOptions` local (`check.Option`) before global
   (`Option`).
3. **`[lint]`:** each key it sets replaces the `.clang-tidy` value; keys it
   leaves out keep it. `checks` (string or array), `warnings_as_errors`
   (bool, string or array), `header_filter_regex`,
   `exclude_header_filter_regex`, `system_headers`,
   `[lint.check_options]`. The clang-tidy-era `header_filter` and the
   string `"true"`/`"false"` for `warnings_as_errors` still work (with a
   note for the former). Unknown keys and wrong types are notes, not
   errors.
4. The header filter keys only matter to the escape hatch: the native
   engine reports findings in the files it lints, never in included
   headers (clang-tidy's default header filter also shows none).

The YAML parser is `src/fmt/yaml.zig`, shared with the formatter (`lint`
imports it as `fmt.yaml`); it has block scalars and multi-line
quoted/plain scalars (`.clang-tidy` files use `Checks: >` or `|` blocks
often).

### Output and exit codes

- clang-tidy's format on stdout: `file:line:col: warning: message [check]`,
  the source line and a caret; a promoted finding is
  `error: ... [check,-warnings-as-errors]`. Summary on stderr: `N warnings
  (and M errors) generated.`, `Suppressed N warnings (N NOLINT).`, notes.
- Exit 1 when any finding is an error (compile error,
  `WarningsAsErrors`, unmatched NOLINT marker), a file can't be read, or a
  whole-project run happens outside a project; 2 on usage errors
  (conventions.md). Warnings alone exit 0, as clang-tidy does.
- `mc lint` with no files lints the project's own C: `[build]` sources,
  tests (`[test] sources`, else `*.test.c`), every project `*.h`.
  Dependencies are not linted. Outside a project: `no mc.toml found`,
  exit 1, like the other project commands.

### Default enabled set

`clang-diagnostic-*` (tcc's `-Wall` warnings plus the native
`clang-diagnostic-parentheses`, `-empty-body`, `-unused-function`,
`-unused-variable`, `-unused-const-variable`, which clang reports by
default under `-Wall`), plus `bugprone-macro-parentheses`,
`bugprone-sizeof-expression`, `bugprone-suspicious-semicolon`,
`bugprone-suspicious-string-compare`, `bugprone-unsafe-functions`,
`readability-duplicate-include`.

Criteria: 100% precision against clang-tidy on the corpus (or exact unit
agreement where the corpus has no instance) and a finding is a likely bug
or dead code, not a style choice. Opt-in: `cert-err33-c` (100% precision
but 110 findings on 297 files, mostly ignored `fprintf`/`fclose`),
`readability-braces-around-statements` and `-else-after-return` (style),
`misc-unused-parameters` (callbacks), `bugprone-switch-missing-default-case`
(style for exhaustive `switch`es), `bugprone-assignment-in-if-condition`
(flags the deliberate `if ((x = f()))` too).

This differs from clang-tidy's own default (`clang-diagnostic-*,
clang-analyzer-*`): the analyzer can't be done natively, and the bugprone
set above replaces it as the "likely bug" tier.

### Escape hatch

`MC_LINT_ENGINE=clang-tidy` runs clang-tidy (PATH or `.tools/`) with the
resolved configuration serialized into `--config` (`Checks`,
`WarningsAsErrors`, `CheckOptions`) plus `--header-filter`, and the
project's compile database (`.mccache/compile_commands.json`). Its output
passes through; exit 1 when clang-tidy fails. In `mc lsp` it turns the
native findings off. Removed in phase 4.

### LSP integration

- Cadence: with every diagnostics publish (open, change; the server already
  coalesces changes per message batch). The checks reuse the buffer's
  tokens and the inactive regions of the same check, with no second
  compile.
- Budget: under 30 ms per 10k lines for the native checks (research 004).
  Measured on `tccgen.c` (9.1k lines): `mc lint` 106-131 ms, `mc lint
  --syntax-only` 82-85 ms, so the checks cost about 30 ms there; typical
  files cost a few milliseconds. Within budget, so phase 1 ships it.
- Diagnostics: source `mc lint`, `code` = check name, severity 2 (1 when
  `WarningsAsErrors` matches), range = the token at the finding. tcc's
  `clang-diagnostic-*` stay under source `mc` (the editor compile has no
  `-Wall`; `[lint]`/`.clang-tidy` don't change it).
- Fix-its: only where a token-level edit is safe and clang-tidy offers one
  (the table and the skipped checks: `docs/lint.md#fix-its`). Edits hang
  off `Finding.fixes` (`src/lint/fix.zig`), so the CLI and the LSP share
  them. `--fix` follows clang-tidy: only reported findings, overlapping
  fixes left for the next run, insertions at one point not a conflict
  (nested bodies get both braces), no fixes in a file with compile errors.
  Unlike clang-tidy it compiles the fixed text and leaves the file alone
  when that fails (clang-tidy writes broken code for macros like
  `#define A(a, b) a ## b`). `clang-diagnostic-parentheses` has two
  alternatives, offered in the editor only (clang-tidy's `--fix` applies
  neither note). Layout: mc indents moved lines and places `}` by the
  statement's indentation; clang-tidy leaves that to a formatter.

  `lint_diff.py --fixes` on the corpus (292 files clang compiles; a file
  counts once per check when either tool changes it; "tokens" = same
  tokens, comments and whitespace aside):

  | Check | Changed | Same bytes | Same tokens | Only clang-tidy | Differ |
  |---|---|---|---|---|---|
  | `bugprone-macro-parentheses` | 35 | 31 | 31 | 3 | 1 |
  | `bugprone-suspicious-string-compare` | 2 | 2 | 2 | 0 | 0 |
  | `readability-braces-around-statements` | 150 | 0 | 139 | 1 | 10 |
  | `readability-else-after-return` | 57 | 9 | 39 | 2 | 16 |

  The rest are deliberate: the fixed file wouldn't compile (`bcheck.c`,
  `55_lshift_type.c`, `67_macro_concat.c`, `bt-dll.c` define macros that
  only work unparenthesized); braces around bodies ending in a macro call
  clang-tidy skips (mc adds them; macros from headers aren't checked for
  several statements) and statement expressions mc doesn't parse; for
  else-after-return, a comment after `else {` (mc keeps the `else` rather
  than drop the comment), a block declaring a name used earlier, and an
  `else if` inside a removed block (clang-tidy needs a second run).
  `bugprone-suspicious-semicolon` and `readability-duplicate-include` have
  no findings in the corpus; the unit snippets agree byte for byte.

  Remaining: fix-its for checks phase 2 adds, macro bodies from project
  headers for the braces fix, keeping a comment after `else {`.

## Rule set

By value and feasibility. "Needs": T = tokens and statement tree,
I = declaration index (`csyntax`), C = tcc diagnostics or inactive
regions, Y = types (tcc hook).

| # | Check (clang-tidy name) | Needs | Phase | Default |
|---|---|---|---|---|
| 1 | `clang-diagnostic-*` from tcc `-Wall` (implicit declarations, incompatible pointers, discarded qualifiers, ...) | C | 1 | on |
| 2 | `clang-diagnostic-parentheses` (assignment as condition) | T | 1 | on |
| 3 | `clang-diagnostic-empty-body` | T | 1 | on |
| 4 | `clang-diagnostic-unused-function`, `-unused-variable`, `-unused-const-variable` | T I C | 1 | on |
| 5 | `bugprone-macro-parentheses` (port of MacroParenthesesCheck) | T | 1 | on |
| 6 | `bugprone-suspicious-semicolon` | T | 1 | on |
| 7 | `bugprone-suspicious-string-compare` | T | 1 | on |
| 8 | `bugprone-unsafe-functions` (default + "more" lists) | T | 1 | on |
| 9 | `bugprone-sizeof-expression` (`sizeof(sizeof)`, `sizeof(K)`) | T | 1 | on |
| 10 | `readability-duplicate-include` | T | 1 | on |
| 11 | `bugprone-switch-missing-default-case` | T | 1 | off |
| 12 | `bugprone-assignment-in-if-condition` | T | 1 | off |
| 13 | `cert-err33-c` (CheckedFunctions) | T | 1 | off |
| 14 | `misc-unused-parameters` | T I C | 1 | off |
| 15 | `readability-braces-around-statements` | T | 1 | off |
| 16 | `readability-else-after-return` | T | 1 | off |
| 17 | `clang-diagnostic-misleading-indentation` | T | 2 | on |
| 18 | `bugprone-branch-clone` (identical branches) | T | 2 | on |
| 19 | `bugprone-suspicious-memset-usage` (`memset(p, n, 0)`, `'0'`) | T | 2 | on |
| 20 | `clang-diagnostic-format` / `-format-extra-args` (literal format vs argument count) | T I | 2 | on |
| 21 | `bugprone-sizeof-expression` (`sizeof(p)` of a pointer parameter as a `mem*` size) | T I | 2 | on |
| 22 | `readability-inconsistent-declaration-parameter-name` | I | 2 | off |
| 23 | `misc-use-internal-linkage` (non-static function without a prototype elsewhere) | I | 2 | off |
| 24 | `bugprone-suspicious-include` (`#include "x.c"`) | T | 2 | on |
| 25 | `clang-diagnostic-format` (argument types) | Y | 3 | on |
| 26 | `clang-diagnostic-switch` (enum `switch` missing enumerators) | Y | 3 | on |
| 27 | `bugprone-implicit-widening-of-multiplication-result` | Y | 3 | off |
| 28 | `bugprone-signed-char-misuse`, `bugprone-narrowing-conversions` | Y | 3 | off |
| 29 | `clang-diagnostic-unused-result` (`warn_unused_result`) | Y | 3 | on |
| - | `clang-analyzer-*` (path-sensitive) | - | never | escape hatch only |

What phase 1 can't see without macro expansion: a finding inside a
macro's expansion (clang reports `if (luaV_fastget(...))` because the
macro assigns), a macro whose body is a `{...}` block used as a statement
(clang then sees a compound statement), and checks that need
`#include`d macros. Phase 2 adds macro expansion for macros defined in the
file and in project headers (the LSP index already has their text).

### Type information: a tcc hook in the fork

Evaluated as research 004 proposed, and the plan for phase 3:
`tcc_set_lint_hook(s, ctx, fn)` in the tinycc fork, with events from
`tccgen.c`: *declaration* (Sym, CType, scope, line), *implicit conversion*
(from/to CType, line; in `gen_cast`/`gen_assign_cast`), *call* (callee Sym,
argument CTypes, a constant format string). Events in unevaluated code
(`sizeof`, `nocode_wanted`) are flagged.

- For: one compiler (lint sees what `mc build` compiles), already run per
  file by `mc lint` and the LSP, active branch only (as clang), small
  surface (three callbacks).
- Against: a diff to carry on every TinyCC rebase (`docs/tinycc-updates.md`
  gets a section); lines only, no columns, so findings point at the first
  matching token on the line (the LSP's `narrow` does this today).
- Spike first (one week): format argument types, `switch` over enums,
  implicit widening. Go to Aro only if the hook is invasive.

## Differential testing

`tests/lint_diff.py` runs clang-tidy (16 threads) and `mc lint` (one
thread, one process per batch) with the same `-*,<check>` list over the
corpus and compares findings by file, line and column, per check:
precision = share of mc's findings clang-tidy also reports, recall = share
of clang-tidy's that mc reports. Corpus, as `tests/fmt_diff.py`: mc's own
C sources, the pinned TinyCC sources and tests, and the mc-mods projects in
`tests/.cache/mc-mods` (lua 5.4.8, sqlite 3.53.3, doomgeneric-sdl,
tinycc), only `.c` files up to 1 MiB (the sqlite amalgamation is skipped).
clang-tidy runs `-std=c99 -Wall` with implicit-declaration and pointer
errors downgraded; files where clang still reports errors are left out,
because clang-tidy skips several checks after a compile error.

`--unit` extracts every `expect(...)` snippet from the `src/lint/*.zig`
unit tests, runs clang-tidy on it, and compares with the expected
findings. All 17 oracle-comparable snippets agree; the cases that differ
on purpose (a check across `#ifdef` branches, a `case` label from an
unknown header) are marked "Not oracle-comparable" in the tests.

### Results

Run on 2026-12-02 (`python tests/lint_diff.py`, oracle clang-tidy 22.1.8,
411 files, 297 compared, 114 left out for clang errors; clang-tidy
10.5 s on 16 threads, `mc lint` 3.1 s on one, compile step included):

| check | mc | clang-tidy | both | precision | recall |
|---|---|---|---|---|---|
| `bugprone-assignment-in-if-condition` | 40 | 101 | 40 | 100.0% | 39.6% |
| `bugprone-macro-parentheses` | 175 | 175 | 175 | 100.0% | 100.0% |
| `bugprone-sizeof-expression` | 0 | 0 | 0 | - | - |
| `bugprone-suspicious-semicolon` | 0 | 0 | 0 | - | - |
| `bugprone-suspicious-string-compare` | 4 | 4 | 4 | 100.0% | 100.0% |
| `bugprone-switch-missing-default-case` | 37 | 39 | 37 | 100.0% | 94.9% |
| `bugprone-unsafe-functions` | 1 | 1 | 1 | 100.0% | 100.0% |
| `cert-err33-c` | 110 | 149 | 110 | 100.0% | 73.8% |
| `clang-diagnostic-empty-body` | 0 | 0 | 0 | - | - |
| `clang-diagnostic-parentheses` | 5 | 5 | 5 | 100.0% | 100.0% |
| `clang-diagnostic-unused-function` | 9 | 8 | 8 | 88.9% | 100.0% |
| `clang-diagnostic-unused-variable` | 26 | 30 | 25 | 96.2% | 83.3% |
| `clang-diagnostic-unused-const-variable` | 5 | 5 | 5 | 100.0% | 100.0% |
| `misc-unused-parameters` | 79 | 79 | 79 | 100.0% | 100.0% |
| `readability-braces-around-statements` | 2930 | 2948 | 2907 | 99.2% | 98.6% |
| `readability-duplicate-include` | 0 | 0 | 0 | - | - |
| `readability-else-after-return` | 230 | 236 | 230 | 100.0% | 97.5% |

Checks with no instance in the corpus (`bugprone-sizeof-expression`,
`bugprone-suspicious-semicolon`, `clang-diagnostic-empty-body`,
`readability-duplicate-include`) agree with clang-tidy on every unit
snippet. Remaining disagreements, by cause:

- **Macro expansion** (most of the recall gap): assignments inside
  `luaV_fastget(...)` (`bugprone-assignment-in-if-condition`, 61 of 101),
  `DEH_snprintf` wrapping `snprintf` (`cert-err33-c`), lua's `{...}` macro
  statements (`readability-braces-around-statements`), `switch` on a
  macro-built expression, functions defined by a `def(n)` macro
  (`readability-else-after-return`).
- **Token pasting and attributes behind macros**: `CAT(x,y)` using a local
  (`unused-variable`), `__USED` hiding `__attribute__((used))`
  (`unused-function`).
- **Heuristics that err towards silence**: a local whose name appears in
  any `#define` of the file counts as used (a macro may use it), which
  hides two `long double f;` in tinycc's `lib-arm64.c`; and a few
  declarations the local scan doesn't recognize (`struct xx7 y = {0,0}`
  after a nested block, a `struct` defined in the declaration).

## Phases

### Phase 1: Configuration, framework, first checks (done)

Everything in the checklist above marked done.

### Phase 2: More token checks, macros, fix-its

- Checks 17-24.
- Expand function-like macros defined in the file and in project headers
  before the statement checks (the LSP index holds their text), to close
  the macro rows above.
- Done: LSP code actions and `mc lint --fix` (see "LSP integration").
- Parallelize `mc lint` per file.

### Phase 3: Types via the tcc hook

- The fork hook and checks 25-29, after the one-week spike.

### Phase 4: Retire clang-tidy

- When the native set covers what users enable (from `--list-checks` notes
  and issues), drop `MC_LINT_ENGINE=clang-tidy`, `compdb.zig` and
  clang-tidy from `scripts/fetch_tools.py` (with clang-format gone after
  plan 002's phase 4, no LLVM download remains).

## Verification

- `python scripts/build.py` (zig unit tests for `src/lint`, `src/cparse`,
  `src/lsp`), `python tests/test_toolchain.py` (`lint_test`,
  `lint_compile_db_test`, the `mc lint` source in `lsp_test`),
  `python tests/test_legacy.py`.
- `python tests/lint_diff.py --unit` and `python tests/lint_diff.py` when a
  check changes; update the table above.
- `python tests/lint_diff.py --unit --fixes` and `--fixes` when a fix-it
  changes; update the fix-its table.
- `cd editors/vscode && npm ci && npm test && npx tsc --noEmit` for the
  schema and `$mc-lint` matcher.

## Open questions

1. Should warnings fail `mc lint` by default (research 004: "every finding
   fails")? Phase 1 follows clang-tidy (`WarningsAsErrors` empty, exit 0
   on warnings). `[lint] warnings_as_errors = true` gives the strict mode.
2. Is the default set right? It is precision-driven; `cert-err33-c` and
   `misc-unused-parameters` are the closest calls.
3. `mc lint` with no files lints headers on their own too (a static
   function in a header is not "unused"); is that wanted, or only sources?
