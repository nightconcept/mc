# Format

`mc fmt` (`src/fmt/`) formats `.c`/`.h` files with mc's own formatter,
written in Zig and built into `mc`. It reads `.clang-format` files and
aims to produce output byte-identical to clang-format 22 for the options it
supports, so a project that already uses clang-format keeps its style and
needs no extra tool. See [plan 002](exec-plans/active/002-native-fmt.md)
for the roadmap and the measured agreement with clang-format.

## Usage

```text
$ mc fmt --help
Usage:
  mc fmt [--check | --stdout] [file... | .]

Format .c/.h files with mc's built-in formatter, styled by mc.toml [fmt] laid
over the nearest .clang-format (or mc's default). With no files (or .),
formats every .c/.h file in the project. MC_FMT_ENGINE=clang-format runs
clang-format instead.

Options:
  --check      Change nothing; exit 1 if any file would change
  --stdout     Print the formatted text instead of writing files
  -h, --help   Show this help

Examples:
  mc fmt
  mc fmt src/main.c
  mc fmt --check
```

- `--check` prints `<file>: would be reformatted` for each file that would
  change and exits 1, without writing. `just gate`/`gate-fast` and CI use it.
- `--stdout` prints the formatted text and writes nothing.
- No files, or `.`, formats every `.c`/`.h` file under the project root
  (the nearest directory above with an `mc.toml`).
- An unknown flag is a usage error (exit 2).
- Files are only written when their content changes.

## Style resolution

The style for a file is built in three steps:

1. **Base.** The nearest `.clang-format` (or `_clang-format`), searching
   from the file's directory upward. Inside an mc project the search stops
   at the project root; outside one it goes up to the filesystem root. With
   no file, the base is mc's default style:

   ```yaml
   BasedOnStyle: LLVM
   ColumnLimit: 120
   IndentWidth: 4
   UseTab: Never
   PointerAlignment: Right
   BreakBeforeBraces: Attach
   AllowShortFunctionsOnASingleLine: Inline
   AlignConsecutiveMacros: Consecutive
   SortIncludes: Never
   IncludeBlocks: Preserve
   ```

2. **`.clang-format` semantics** are clang-format's: `BasedOnStyle` picks a
   preset, then the file's keys apply on top. A multi-document file
   (`---`) uses the document without `Language` plus the one for `C` (or
   `Cpp` when there is no `C` document). `InheritParentConfig: true`
   continues the search from the parent directory and applies this file on
   top of what it finds. `DisableFormat: true` leaves files untouched.

3. **`[fmt]` in `mc.toml` wins.** Its keys are laid over the result one by
   one, so a project can keep a shared `.clang-format` and override a
   single option for mc. `based_on_style` in `[fmt]` replaces the base
   instead.

Every `.c` file is treated as C (clang-format's `Language: C`).

### `[fmt]` keys

`[fmt]` takes the same options as `.clang-format`. mc's spelling is
snake_case; the clang-format spelling (`IndentWidth`) is accepted too, as
are enum values in either form (`"right"`, `"Right"`, `"for_indentation"`,
`"ForIndentation"`). Nested options are TOML sub-tables:

```toml
[fmt]
based_on_style = "llvm"       # replaces the base (.clang-format or mc's default)
indent_width = 2
column_limit = 100
pointer_alignment = "left"
break_before_braces = "custom"

[fmt.brace_wrapping]
after_function = true

[fmt.align_consecutive_macros]
enabled = true
across_empty_lines = true
```

`mc fmt` prints one note per run naming options it does not implement (see
below) and ignores them; it never fails because of the style.

## Supported options

**Presets:** LLVM, Google, Chromium, Mozilla, WebKit, GNU, Microsoft.

| Status | Options |
|---|---|
| Supported | `IndentWidth`, `TabWidth`, `UseTab` (all modes), `ContinuationIndentWidth`, `BreakBeforeBraces` (Attach, Linux, Mozilla, Stroustrup, Allman, Whitesmiths, GNU, WebKit, Custom) with `BraceWrapping` (`AfterCaseLabel`, `AfterControlStatement`, `AfterEnum`, `AfterExternBlock`, `AfterFunction`, `AfterStruct`, `AfterUnion`, `BeforeElse`, `BeforeWhile`, `SplitEmptyFunction`, `SplitEmptyRecord`), `PointerAlignment`, `DerivePointerAlignment`, `SpaceBeforeParens` (+ `SpaceBeforeParensOptions`), `SpacesInParens`/`SpacesInParentheses`, `SpacesInCStyleCastParentheses`, `SpaceInEmptyParentheses`, `SpacesInSquareBrackets`, `SpaceAfterCStyleCast`, `SpaceAfterLogicalNot`, `SpaceBeforeAssignmentOperators`, `SpaceBeforeCaseColon`, `SpaceBeforeSquareBrackets`, `SpaceInEmptyBraces`/`SpaceInEmptyBlock`, `SpacesBeforeTrailingComments`, `SpacesInLineCommentPrefix`, `BitFieldColonSpacing`, `Cpp11BracedListStyle`, `IndentCaseLabels`, `IndentGotoLabels`, `IndentPPDirectives`, `PPIndentWidth`, `IndentExternBlock`, `AllowShortFunctionsOnASingleLine`, `AllowShortIfStatementsOnASingleLine`, `AllowShortLoopsOnASingleLine`, `AllowShortBlocksOnASingleLine`, `AllowShortCaseLabelsOnASingleLine`, `AllowShortEnumsOnASingleLine`, `AlignConsecutiveMacros`, `AlignConsecutiveAssignments`/`AlignConsecutiveDeclarations` (with `AcrossEmptyLines`/`AcrossComments`, on one-row statements), `AlignTrailingComments`, `AlignEscapedNewlines`, `BreakAdjacentStringLiterals`, `SortIncludes`, `IncludeBlocks` (Preserve, Merge, Regroup with the preset's categories), `MaxEmptyLinesToKeep`, `KeepEmptyLines` (and the older `KeepEmptyLinesAtTheStartOfBlocks`, `KeepEmptyLinesAtEOF`), `InsertNewlineAtEOF`, `LineEnding`, `DisableFormat` |
| Line breaking | `ColumnLimit` (lines that do not fit are broken by a penalty-based line breaker modelled on clang-format's; with `0`, the author's breaks are kept where a break is allowed), `ContinuationIndentWidth`, `AlignAfterOpenBracket`, `AlignOperands`, `BinPackArguments`, `BinPackParameters`, `AllowAllArgumentsOnNextLine`, `AllowAllParametersOfDeclarationOnNextLine`, `BreakBeforeBinaryOperators`, `BreakBeforeTernaryOperators`, `BreakAfterReturnType` (and the older `AlwaysBreakAfterReturnType`/`AlwaysBreakAfterDefinitionReturnType`), `IndentWrappedFunctionNames`, `BracedInitializerIndentWidth`, `Cpp11BracedListStyle`, `BreakStringLiterals` (not inside directives or `#define` bodies), `ReflowComments` (`Always`, `IndentOnly`, `Never`, and `true`/`false`; see below), `BreakBeforeInlineASMColon` (`OnlyMultiline` only), `AlwaysBreakBeforeMultilineStrings`, `PenaltyBreakAssignment`, `PenaltyBreakBeforeFirstCallParameter`, `PenaltyBreakBeforeMemberAccess`, `PenaltyBreakComment`, `PenaltyBreakFirstLessLess`, `PenaltyBreakOpenParenthesis`, `PenaltyBreakScopeResolution`, `PenaltyBreakString`, `PenaltyBreakTemplateDeclaration`, `PenaltyExcessCharacter`, `PenaltyIndentedWhitespace`, `PenaltyReturnTypeOnItsOwnLine` |
| Partial | `AlignConsecutive*`: `AlignCompound`/`PadOperators` are accepted without effect, and statements broken over several rows are not aligned. `ReflowComments`: line comments are split but not re-joined with the next line of their section. Chained conditionals are lined up only with `BreakBeforeTernaryOperators: true`. A line the breaker gives up on (very deep nesting, or a statement a directive interrupts) keeps the author's breaks, re-indented; `mc fmt` says how many lines still exceed the limit. |
| Not supported (one note, then ignored) | `InsertBraces`, `RemoveBracesLLVM`, `RemoveParentheses`, `RemoveSemicolon`, `RemoveEmptyLinesInUnwrappedLines`, `SeparateDefinitionBlocks`, `QualifierAlignment`, `InsertTrailingCommas`, `EnumTrailingComma`, `IntegerLiteralSeparator`, `NumericLiteralCase`, `IndentCaseBlocks`, `BraceWrapping.IndentBraces`, `AlignArrayOfStructures`, `BreakBeforeInlineASMColon` other than `OnlyMultiline`, `AlignConsecutiveBitFields`, and any key mc doesn't know |
| No effect in C (silently ignored) | C++/ObjC/Java/JS-only options (`AccessModifierOffset`, `Namespace*`, `ObjC*`, `Java*`, ...), `IncludeCategories`/`IncludeIsMainRegex` (presets' categories are used), `Standard`, `Language` |

## Comments, directives and verbatim regions

- `// clang-format off` ... `// clang-format on` (and the `/* */` forms)
  keep a region byte-for-byte.
- Comment text is kept. Own-line comments take the indentation of the code
  that follows; the continuation lines of a block comment move with its
  first line; `//foo` becomes `// foo` as clang-format does.
- With `ReflowComments`, a line comment that runs past the column limit is
  split at a blank, each piece starting with the comment's `// ` at its
  column; the line breaker weighs that (`PenaltyBreakComment`) against
  breaking the code before a trailing comment. A block comment's
  continuation lines are re-indented (a `*` decoration under the `*` of
  `/*`); one that runs past the limit is broken at a blank and the lines
  after the break are reflowed into the space left, as clang-format does.
  In a directive its rows end in a `\` like the directive's own.
  `IndentOnly` re-indents without breaking; `Never` keeps the text as
  written.
- A trailing comment after a `}` that starts its line (also `};` and
  `} while (x);`) is not aligned with the comments around it.
- Directives stay at column 0 (unless `IndentPPDirectives`); their
  arguments get the same spacing as code. A comment written at the column
  of the line after it takes that line's level (column 0 before a
  directive), as clang-format does.
- A multi-line `#define` body is formatted like code one level in, its
  `\` lined up per `AlignEscapedNewlines`; it goes on one line when it
  fits. Other directives continued with `\` are joined when they fit.
- `#if 0` / `#if false` regions are kept as written (clang-format does not
  format unreachable code either).
- `#if`/`#elif` conditions that do not fit are broken like expressions,
  their `\` aligned per `AlignEscapedNewlines`.
- A statement that a directive interrupts is formatted up to the
  directive; the rest keeps its original text.

## Safety

After formatting, mc lexes the input and the output and compares the token
streams (comment text ignoring whitespace; in a block comment also the
`*` starting a line and a `\` ending one, so a reflowed comment passes; a
run of line comments by its words, so a split comment passes; adjacent string literals by their
concatenation, so a split literal passes). If they differ, the file is left
unchanged and `mc fmt` reports an internal error with the location. Set
`MC_FMT_DEBUG=1` with `--stdout` to see the rejected output.

## Escape hatch: clang-format

`MC_FMT_ENGINE=clang-format` makes `mc fmt` and `mc lsp` run clang-format
(found on `PATH` or in `.tools/`) instead, with the same resolved style:
the `[fmt]` overlay is serialized to a clang-format style string. It exists
for the transition and for options mc doesn't implement yet.

## In the editor

`mc lsp` answers `textDocument/formatting` and `rangeFormatting` with the
same formatter and style resolution, applied to the unsaved buffer. Range
formatting reformats only the lines in the range. See
[Language server](lsp.md#formatting).

## Differential testing

`tests/fmt_diff.py` formats a corpus (mc's C sources, TinyCC, the mc-mods
projects when cloned, and `MC_FMT_CORPUS` directories) with clang-format
and with `mc fmt` under several configs and reports how many files come out
byte-identical, with sample diffs:

```sh
python tests/fmt_diff.py                 # all configs
python tests/fmt_diff.py --config llvm --samples 5
```

## Zig source formatting

This is separate from `mc fmt` (which formats target C/H files). The
toolchain's own Zig sources are formatted via:

```sh
just fmt         # zig fmt src build.zig
just fmt-check   # same, --check mode
```
