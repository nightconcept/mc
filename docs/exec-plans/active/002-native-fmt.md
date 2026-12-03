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
- [ ] Phase 2: close the remaining non-breaking diff categories (in
  progress: 86-92% of no-break files identical per config; `llvm` and
  `google` past the 90% target, the others not yet).
- [ ] Phase 3 (phase B of line breaking): penalty-based line breaker (in
  progress: the breaker, string and line comment breaking are in; 67-73% of
  all files identical per config against a 95% target).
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
| 11 | `ColumnLimit` | phase 3: lines that do not fit are broken |
| 12 | `AlignConsecutiveAssignments/Declarations`, `AlignEscapedNewlines` | done in phase 2 (one-row statements; `AlignCompound`/`PadOperators` with phase 3) |
| 13 | `BinPackArguments/Parameters`, `AlignAfterOpenBracket`, `BreakAfterReturnType`, `AlwaysBreakBeforeMultilineStrings`, `ReflowComments` | phase 3: in (`ReflowComments` for line comments only) |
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
- **Phase B (phase 3, in):** `src/fmt/breaker.zig`, a penalty-based
  breaker modelled on clang-format's `TokenAnnotator` (split penalties,
  must/can-break rules, fake parentheses from its `ExpressionParser`,
  comma-separated-list column formats), `ContinuationIndenter` (the indent
  stack, `BreakBeforeParameter`, `NoLineBreak`, the new-line column rules)
  and `UnwrappedLineFormatter` (best-first search over break/no-break
  states, deduplicated, with clang-format's 50 000-state cutoff for the
  paren stack; we give up and keep the author's breaks past 2 million).
  `src/fmt/comment.zig` splits line comments and string literals like its
  `BreakableToken`. clang-format's sources (Apache-2.0 WITH
  LLVM-exception) were the behavioural reference; the code is our own.
  The engine still builds unwrapped lines, joins short constructs and
  aligns; it hands each line that does not fit (or has a must-break) to
  the breaker.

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
IndentCaseLabels), `microsoft`, `llvm-align` (LLVM with
`AlignConsecutiveAssignments`/`Declarations: Consecutive`).

The harness also checks idempotency (`mc fmt --check` on its own output)
and, with `--subset`, reports the **no-break subset**: files whose
clang-format output needs no line breaking, i.e. clang-format with
`ColumnLimit: 10000` (otherwise the same style) gives the same output. That
subset is what phase 2 is measured on. `--dump DIR` writes one `.diff` per
differing file for bucketing.

### Results

**Phase 3** (2026-12-02, `python tests/fmt_diff.py --subset`, same
oracle and corpus, 782 files; "before" is the phase 2 engine on the same
corpus).

| config | identical files (before) | % files (before) | % lines (before) | no-break % (before) | refused | not idempotent (before) |
|---|---|---|---|---|---|---|
| mc-default | 567 / 782 (452) | **72.5** (57.8) | 96.1 (93.6) | 89.9 (85.9) | 0 | 0 (0) |
| llvm | 538 / 782 (323) | **68.8** (41.3) | 95.1 (87.8) | 92.8 (91.6) | 0 | 2 (1) |
| google | 523 / 782 (322) | **66.9** (41.2) | 95.0 (87.4) | 93.0 (91.7) | 0 | 2 (1) |
| llvm-allman-4 | 544 / 782 (378) | 69.6 (48.3) | 95.5 (91.5) | 91.6 (88.9) | 0 | 2 (2) |
| microsoft | 554 / 782 (453) | 70.8 (57.9) | 96.0 (92.6) | 89.4 (85.7) | 0 | 2 (0) |
| llvm-align | 459 / 782 (309) | 58.7 (39.5) | 93.8 (87.2) | 90.9 (89.3) | 0 | 2 (1) |

The exit criterion (95% of all files for llvm, google, mc-default) is not
met. The files that are not idempotent are TinyCC's `testfp.c` (a stray
`\` line splice, as before) and line comment sections clang-format itself
changes on a second pass (`//STRIFE-FIXME` in doomgeneric's `d_iwad.c`
gains a space; a comment after an Allman `{` in `arm-asm.c` becomes a
section once the brace moves): our first pass matches clang-format's
output in both.

Speed: `mc fmt --stdout` on TinyCC's `tccgen.c` (8988 lines) takes about
80 ms per run, against about 550 ms for clang-format; the phase 2 binary
measures the same 80 ms on this machine today (the earlier 55 ms was a
quieter run). The engine itself (no process start or style lookup)
formats it in 30 ms against 20 ms for phase 2.

Remaining buckets (files that differ for `llvm`, a file can be in
several): comments 134, code 127, macro bodies 63, string literals 48,
directives 41, braced lists 17. In detail:

- Block comments are kept as written (clang-format reflows them past the
  limit, re-joining lines); line comment sections are split but not
  re-joined with the next line (clang-format's reflow).
- Phase 2 annotation guesses that matter more now that lines break:
  casts before a parenthesis or unary minus (`(time_t)(l_timet) t`,
  `(DWORD) - 4`), `*` after an unknown macro type outside parameter lists,
  function pointer typedefs with a calling-convention macro.
- Statement expressions `({ ... })` and directive-split `if`/`else` chains
  (the part after a directive keeps its original layout).
- String literals inside `#define` bodies are not broken (they would need
  a `\` per piece), and macro bodies with several statements are joined
  differently.
- TinyCC's preprocessor tests (macro-call lines without `;`).
- Braced lists with comments, nested braces or a trailing comma split by
  a directive still use the phase 2 one-per-line layout.

**Phase 2** (2026-12-02, `python tests/fmt_diff.py --subset`, oracle
clang-format 22.1.8, 776 files: the corpus above without files over
`--max-size`). "% lines" counts the oracle's lines the native output
matches (`git diff --numstat`). "no-break" columns are the subset defined
above; "before" is the same harness on the phase 1 engine.

| config | identical files | % files | % lines | no-break identical | % no-break (before) | % no-break lines | refused | not idempotent |
|---|---|---|---|---|---|---|---|---|
| mc-default | 450 / 776 | 58.0 | 93.5 | 430 / 501 | 85.8 (65.9) | 97.9 | 0 | 0 |
| llvm | 323 / 776 | 41.6 | 87.7 | 294 / 321 | **91.6** (78.5) | 98.2 | 0 | 1 |
| google | 322 / 776 | 41.5 | 87.4 | 289 / 315 | **91.7** (60.0) | 98.1 | 0 | 1 |
| llvm-allman-4 | 378 / 776 | 48.7 | 91.5 | 362 / 407 | 88.9 (62.1) | 97.3 | 0 | 2 |
| microsoft | 451 / 776 | 58.1 | 92.6 | 434 / 507 | 85.6 (60.8) | 97.5 | 0 | 0 |
| llvm-align | 309 / 776 | 39.8 | 87.2 | 283 / 317 | 89.3 (new) | 98.1 | 0 | 1 |

Speed is unchanged from phase 1: `--bench` (sequential batches, both
tools) gives clang-format 32.7 s vs native 4.4 s for `llvm` and 31.6 s vs
4.8 s for `mc-default` on the 776 files; on TinyCC's `tccgen.c` (9118
lines) `mc fmt --stdout` takes about 55 ms per run against clang-format's
600 ms, and the same as the phase 1 build. (Phase 1's "about 30x" came from
an older harness that started clang-format once per file.)

Fixed in phase 2: multi-line `#define` bodies (parsed like code one level
in, `\` aligned per `AlignEscapedNewlines`, joined when they fit); other
`\`-continued directives joined; `#if 0` regions kept verbatim; block
comment decoration; `__has_include(<...>)`; `IndentExternBlock:
AfterExternBlock`; short functions with a wrapped brace; main include only
in the first block; empty lines inside a statement keep their break; case
blocks and `} break;`; function pointer casts and declarators, `&&label`,
`goto *p`, asm colons, `#x` after a comma; braced lists with a trailing
comma (one per line or columns); `= {` across a directive and the first
part of a directive-split statement formatted; clang-format's comment line
levels (`setCommentLineLevels`); the argument after a broken string
literal chain and `AlwaysBreakBeforeMultilineStrings`; adjacent string
literals always break (`BreakAdjacentStringLiterals`); `#pragma` arguments
spaced like code; `AlignConsecutiveAssignments`/`Declarations`.

Remaining no-break buckets, largest first (each a handful of files):

- Braced initializer lists that need clang-format's column layout or
  bin-packing (`{"a", b},` rows, lists with comments): phase 3 work.
- Pointer/multiplication guesses clang-format makes from context: the
  first parameter of `char *(name)(T * p, ...)`, `T(MACRO *name)` and
  `x *(a)` in macro bodies.
- Line comments inside braced lists (`{// fist` rows).
- Macro bodies whose `\` lines hold comments spanning lines (elf.h);
  adjacent string literals in macro bodies (clang-format breaks them).
- TinyCC's preprocessor tests (`tests/pp/*`): macro-call lines without
  `;` that clang-format joins or splits by its own heuristics.
- K&R function definitions, statement expressions, `_Generic` colons.
- Idempotency: TinyCC's `testfp.c` (a stray `\` line splice outside a
  macro) and `c67-gen.c` with Allman (a trailing comment on a line over
  the column limit) change on a second pass.
- Multi-line statements whose continuation lines clang-format re-indents
  (`return a ||` / `       b`): that is the line breaker's job.

**Phase 1** run on 2026-12-02 (`python tests/fmt_diff.py`, oracle clang-format 22.1.8,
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

**Status:** [ ] in progress. All items above are in; the no-break subset
is at 86-92% per config (see Results) with 0 refusals: `llvm` and
`google` meet the exit criterion, `mc-default`, `microsoft`,
`llvm-allman-4` and `llvm-align` do not yet. The rest is the
bucket list under Results; several of its items (column-layout braced
lists, comments inside braced lists) are better done with phase 3's
breaker than as special cases. Phase 3 is in progress (see below).

---

### Phase 3: Line breaker (phase B)

**Objective:** Port the penalty-based breaker so long lines match.

- `ContinuationIndenter` state (indent stack, `BreakBeforeParameter`,
  `NoLineBreak`), Dijkstra over break decisions, the `Penalty*` options.
- `BinPackArguments/Parameters`, `AlignAfterOpenBracket`,
  `BreakAfterReturnType`, string literal breaking, `ReflowComments`.

**Exit criteria:** ≥ 95% byte-identical on the whole corpus for `llvm`,
`google` and `mc-default`; under the performance target.

**Status:** [ ] in progress. In: the breaker (`breaker.zig`) with
`ColumnLimit`, every `Penalty*` option, `BinPackArguments`/`Parameters`,
`AlignAfterOpenBracket`, `AlignOperands`, `AllowAllArgumentsOnNextLine`,
`AllowAllParametersOfDeclarationOnNextLine`, `BreakBeforeBinaryOperators`,
`BreakBeforeTernaryOperators`, `ContinuationIndentWidth`,
`BreakAfterReturnType`, `IndentWrappedFunctionNames`,
`Cpp11BracedListStyle`/`BracedInitializerIndentWidth` and comma-separated
list columns; `#if`/`#elif` conditions broken with aligned `\`;
`BreakStringLiterals`; `ReflowComments` for line comments (split, and
sections moved with their trailing comment); the short-construct joiner
respecting forced breaks and `ColumnLimit: 0`; the safety check comparing
split comments by their words and split literals by their concatenation.
Reached: 72.5% / 68.8% / 66.9% of all files for mc-default / llvm /
google (from 57.8 / 41.3 / 41.2), 95-96% of lines; the buckets left are
under Results. `AlignArrayOfStructures` is not implemented. Speed is
unchanged from phase 2 on a real run (about 80 ms for `tccgen.c` against
clang-format's 550 ms), short of the 50 ms target set in phase 1.

Phase 4 (below) starts once this criterion is met.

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
