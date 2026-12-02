# Plan: Native `mc fmt` that reads `.clang-format`

**ID:** 002  
**Created:** 2026-12-02  
**Research:** `docs/research/004-native-fmt-lint.md` (its zero-config
recommendation is superseded by this plan)  
**Issue/Ref:** User decision, 2026-12-02: "We should follow established fmt
and lint patterns and still support the clang-format feature." Config
precedence: "We should support the clang files but prefer our formatter and
linter settings in the mc toml file."  
**Status:** in progress (phase 1 shipped behind the default engine; phases
2-4 open)

## Goal

`mc fmt` formats C with a formatter written in Zig and built into `mc`, so
mc stays one executable with no clang-format download. It reads
`.clang-format` files (a supported subset of options, chosen by how often C
projects use them) and, for those options, produces output byte-identical
to clang-format 22.x, the version `scripts/fetch_tools.py` pins (local
oracle: 22.1.8). Differential testing against the real clang-format is the
oracle for "correct". `[fmt]` in `mc.toml` is mc's own configuration and
wins over `.clang-format`.

## Completion checklist

- [x] YAML-subset parser and `.clang-format` loader (presets, discovery,
  multi-document, `InheritParentConfig`, `DisableFormat`).
- [x] `[fmt]` overlay with snake_case keys; precedence `[fmt]` >
  `.clang-format` > mc default.
- [x] Phase 1 engine: indentation, braces, spacing, pointers, empty lines,
  comments, directives, `clang-format off/on`, short-construct merging,
  macro and trailing-comment alignment, include sorting, no line breaking.
- [x] Token-equivalence safety check on every file.
- [x] `mc fmt` and `mc lsp` use the native engine by default;
  `MC_FMT_ENGINE=clang-format` escape hatch.
- [x] `tests/fmt_diff.py` differential harness; numbers recorded below.
- [ ] Phase 2: close the remaining non-breaking diff categories.
- [ ] Phase 3 (phase B of line breaking): penalty-based line breaker.
- [ ] Phase 4: drop the escape hatch and clang-format from `fetch_tools.py`
  for `fmt` (keep it only while `mc lint` needs clang-tidy).
- [ ] Native lint (separate plan), with the same `[lint]` over
  `.clang-tidy` precedence.

## Decisions

### Configuration and precedence

1. **Base:** the nearest `.clang-format` or `_clang-format`, searching
   upward from the file's directory; inside an mc project the search stops
   at the project root (the directory with `mc.toml`), outside one at the
   filesystem root. Without one, mc's default style (LLVM, `ColumnLimit:
   120`, `IndentWidth: 4`, `AllowShortFunctionsOnASingleLine: Inline`,
   `AlignConsecutiveMacros: Consecutive`, `SortIncludes: Never`,
   `IncludeBlocks: Preserve`).
2. **`.clang-format` semantics** are clang-format's: `BasedOnStyle` preset
   then the file's keys; `---` multi-document files use the document
   without `Language` and then the `C` document (`Cpp` if there is no `C`
   one); `InheritParentConfig: true` resolves the parent directory's
   configuration first; `DisableFormat: true` leaves files untouched.
3. **`[fmt]` wins, per key.** `[fmt]` keys are laid one by one over the
   result. `based_on_style` in `[fmt]` replaces the base. This changes the
   old behaviour, where `.clang-format` was read first and `[fmt]` started
   from plain LLVM, contrary to the docs.
4. **Key names.** mc's documented spelling is snake_case
   (`indent_width`, `[fmt.brace_wrapping] after_function`); option names
   and enum values are compared case- and underscore-insensitively, so the
   clang-format spelling (`IndentWidth = 2`, the only form so far) keeps
   working. TOML booleans are accepted (`src/toml` gained a boolean value).
   The VS Code schema lists the supported keys.
5. **Unsupported keys** get one note per run naming them (only when set to
   a value other than the no-op default) and are ignored; C++/ObjC/Java
   options and `Penalty*` are ignored silently. A bad value is reported the
   same way. Formatting never fails because of the style.
6. **Lint later:** the native linter follows the same rule: `[lint]` in
   `mc.toml` wins over `.clang-tidy`, which is read as a fallback.

### Supported option subset (in priority order)

| # | Options | Phase 1 state |
|---|---|---|
| 1 | Presets: LLVM, Google, Chromium, Mozilla, WebKit, GNU, Microsoft (values from `clang-format --dump-config` 22) | done |
| 2 | `IndentWidth`, `TabWidth`, `UseTab` (all modes), `ContinuationIndentWidth` | done |
| 3 | `BreakBeforeBraces` (all), `BraceWrapping` (all but `IndentBraces`) | done (`IndentBraces`: unsupported note) |
| 4 | `PointerAlignment`, `DerivePointerAlignment` | done |
| 5 | `SpaceBeforeParens` (+ options), `SpacesInParens`/`SpacesInParentheses`, cast/bracket/empty-paren spacing, `SpaceAfterCStyleCast`, `SpaceAfterLogicalNot`, `SpaceBeforeAssignmentOperators`, `SpaceBeforeCaseColon`, `SpacesBeforeTrailingComments`, `SpacesInLineCommentPrefix`, `BitFieldColonSpacing`, `Cpp11BracedListStyle` | done |
| 6 | `IndentCaseLabels`, `IndentGotoLabels`, `IndentPPDirectives`, `PPIndentWidth`, `IndentExternBlock` | done |
| 7 | `AllowShortFunctions/If/Loops/Blocks/CaseLabels/EnumsOnASingleLine` | done (when the result fits `ColumnLimit`) |
| 8 | `AlignConsecutiveMacros`, `AlignTrailingComments` | done |
| 9 | `SortIncludes`, `IncludeBlocks` (Preserve/Merge/Regroup with the preset's categories) | done; custom `IncludeCategories` ignored |
| 10 | `MaxEmptyLinesToKeep`, `KeepEmptyLines*`, `InsertNewlineAtEOF`, `LineEnding` | done |
| 11 | `ColumnLimit` | partial: used for merging decisions and `\` alignment, no breaking |
| 12 | `AlignConsecutiveAssignments/Declarations`, `AlignEscapedNewlines` | phase 2 |
| 13 | `BinPackArguments/Parameters`, `AlignAfterOpenBracket`, `BreakAfterReturnType`, `AlwaysBreakBeforeMultilineStrings`, `ReflowComments` | phase 3 (needs the line breaker) |
| — | `InsertBraces`, `RemoveBracesLLVM`, `RemoveParentheses`, `RemoveSemicolon`, `QualifierAlignment`, `SeparateDefinitionBlocks`, `IntegerLiteralSeparator`, `IndentCaseBlocks`, `AlignConsecutiveBitFields` | unsupported (note, ignored) |

**`InsertBraces`:** not supported. It changes tokens, which the safety
check forbids by design, and mc's linter is the better place to require
braces. Revisit only if users ask.

### Engine architecture (mirrors clang-format's)

`src/fmt/`: `yaml.zig` (YAML subset), `style.zig` (option model, presets,
`applyMap`), `config.zig` (discovery, `[fmt]` overlay, serializing a style
for the escape hatch), `lex.zig` (tokens with whitespace/newline info,
directives, headers), `engine.zig` (unwrapped lines with levels → line
joiner for short constructs → token annotation and spacing → layout →
macro and trailing-comment alignment → printer), `includes.zig`,
`verify.zig`, `format.zig` (CLI and the entry points `mc lsp` uses).

### Line breaking, staged

- **Phase A (phase 1, shipped):** no rewrapping. A line that fits stays on
  one line; one that doesn't keeps the author's line breaks, with
  continuation lines re-indented by the same delta as the first line.
  `mc fmt` reports how many lines exceed `ColumnLimit`.
- **Phase B (phase 3):** a penalty-based breaker like clang-format's
  `ContinuationIndenter` + `UnwrappedLineFormatter` (Dijkstra over
  break/no-break states, the `Penalty*` options, bin-packing and
  `AlignAfterOpenBracket`).

### Verbatim regions

`// clang-format off` … `on` (and `/* */` forms), a statement interrupted
by a directive, multi-line `#define`s (until macro bodies are formatted),
and lines outside an LSP range keep their original bytes.

### Safety

Every result is lexed again and compared with the input's tokens (comments
and `#error`/`#pragma` text compared ignoring whitespace). A mismatch
leaves the file untouched and reports an internal error with the location
(`MC_FMT_DEBUG=1 mc fmt --stdout` prints the rejected output). Golden tests
also check idempotence.

### Escape hatch

`MC_FMT_ENGINE=clang-format` runs clang-format (PATH or `.tools/`) in
`mc fmt` and `mc lsp`, with the resolved style serialized (`[fmt]` overlay
included). Kept during the transition, removed in phase 4.

### Performance target

At least 5x faster than clang-format on the corpus and under 50 ms for a
10k-line file, so `mc lsp` can format on save. Phase 1 measures about 30x
faster than clang-format on the whole corpus (see below).

## Corpus and differential testing

`tests/fmt_diff.py` copies the corpus into two trees per config, formats
one with clang-format and one with `mc fmt`, and reports byte-identical
files, refusals by the safety check, timings and sample diffs. Corpus: mc's
own C sources, the pinned TinyCC, and the mc-mods projects (lua 5.4.8,
sqlite 3.53.3 (amalgamation skipped by `--max-size`), doomgeneric-sdl,
raylib 6.0, tinycc) via `tests/.cache/mc-mods` or `MC_FMT_CORPUS`. Configs:
`mc-default` (no `.clang-format`), `llvm`, `google`, `llvm-allman-4`
(IndentWidth 4, Allman, ColumnLimit 100, PointerAlignment Left,
IndentCaseLabels), `microsoft`.

### Results

Run on 2026-12-02 (`python tests/fmt_diff.py`, oracle clang-format 22.1.8,
930 files: mc 2, pinned TinyCC 361, mc-mods 567, which repeats TinyCC at
another commit). "% lines" counts the oracle's lines that the native output
matches (difflib), so it shows how close the files that differ are.

| config | identical files | % files | % lines | refused by safety check | clang-format | native |
|---|---|---|---|---|---|---|
| mc-default | 358 / 930 | 38.5 | 88.7 | 0 | 196.9 s | 6.2 s |
| llvm | 301 / 930 | 32.4 | 78.9 | 0 | 200.9 s | 6.7 s |
| google | 225 / 930 | 24.2 | 76.5 | 0 | 192.8 s | 5.7 s |
| llvm-allman-4 | 272 / 930 | 29.2 | 71.1 | 0 | 192.2 s | 6.2 s |
| microsoft | 328 / 930 | 35.3 | 74.6 | 0 | 189.6 s | 6.6 s |

Almost every remaining diff is a line that exceeds `ColumnLimit` (phase
A by design) or a hand-wrapped line clang-format would rejoin. The files
that are identical are those that already fit. Other recorded categories:

- Multi-line `#define` bodies (kept verbatim; clang-format re-indents them
  and aligns the `\`).
- Statements interrupted by `#if` (kept verbatim).
- Braced initializer lists that need bin-packing or column layout.
- Comment reflow past the column limit.
- `AlignConsecutiveAssignments/Declarations` (not implemented).
- Line-comment prefix rule edge cases and some cast-vs-parenthesized-
  expression ambiguities.

## Phases

### Phase 1: Configuration and non-breaking engine

**Objective:** Native engine with everything but line breaking; default
for `mc fmt` and `mc lsp`.

**Status:** [x] complete

**Exit criteria:** unit and golden tests pass (`src/fmt/*.zig`); toolchain
tests cover `mc fmt`, `--check`, `--stdout`, `.clang-format` discovery,
`[fmt]` precedence and snake_case keys, the escape hatch, and LSP
formatting; no file in the corpus is refused by the safety check for the
`llvm` config; diff numbers recorded above.

---

### Phase 2: Close the non-breaking gaps

**Objective:** Every diff category that does not need line breaking is
fixed.

- Format multi-line macro bodies (`\` alignment, `AlignEscapedNewlines`).
- `AlignConsecutiveAssignments`/`Declarations` (port `AlignTokens`).
- Rejoin hand-wrapped lines that fit (needs the fits-check of phase B's
  state machine but not its penalties).
- Directive-interrupted statements: format each branch like clang-format's
  `#if` branch passes.
- Golden tests for each fixed category from the corpus.

**Exit criteria:** ≥ 90% byte-identical for files with no line over the
column limit in clang-format's output, in every config; no refusals.

---

### Phase 3: Line breaker (phase B)

**Objective:** Port the penalty-based breaker so long lines match.

- `ContinuationIndenter` state (indent stack, `BreakBeforeParameter`,
  `NoLineBreak`), Dijkstra over break decisions, the `Penalty*` options.
- `BinPackArguments/Parameters`, `AlignAfterOpenBracket`,
  `BreakAfterReturnType`, string literal breaking, `ReflowComments`.

**Exit criteria:** ≥ 95% byte-identical on the whole corpus for `llvm`,
`google` and `mc-default`; under the performance target.

---

### Phase 4: Retire clang-format for fmt

**Objective:** Remove `MC_FMT_ENGINE=clang-format` and the clang-format
download when nothing else needs it.

**Exit criteria:** one release with the escape hatch documented as
deprecated and no reported regressions.

## Verification

```bash
python scripts/build.py
python tests/test_toolchain.py
python tests/fmt_diff.py            # numbers above
```
