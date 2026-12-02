# Native `mc fmt` and `mc lint`

Status: proposed design, 2026-12-02. Decisions needed are collected under
[Open questions](#open-questions).

> **Superseded in part (2026-12-02).** The formatter recommendation below,
> "(a), zero config", was not taken. The user chose a native Zig formatter
> that reads `.clang-format` (a supported subset) and matches clang-format's
> output byte for byte, with `[fmt]` in `mc.toml` laid over it. See
> [plan 002](../exec-plans/active/002-native-fmt.md). The analysis of the
> hard parts and the linter part still apply.

## Goal

`mc` should feel like Bun or Deno for C: one executable that also formats
and lints. Today `mc fmt` shells out to clang-format and `mc lint` to
clang-tidy. Both are LLVM binaries, fetched separately (`just fetch-tools`),
so on a fresh machine they print "not found" and fail. This note proposes
how to replace both with Zig code inside `mc`, reusing what the native
language server already has: a C tokenizer, a declaration recognizer, an
index, and in-process libtcc.

## Current state

- `mc fmt` (`src/fmt/format.zig`) builds a clang-format `--style` string.
  It checks a project `.clang-format` first, then `[fmt]` in `mc.toml`
  (every key passed through as a clang-format option, `BasedOnStyle: LLVM`
  implied), then a built-in default: LLVM base, 4-space indent, 120
  columns, `int *p`, attached braces, aligned consecutive macros, includes
  never sorted. `docs/fmt.md` gives `[fmt]` first; the code does the
  opposite. With no arguments, or `.`, it walks every `.c`/`.h` under the
  root, vendored code included.
- `mc lint` runs a tcc syntax gate (`tcc -c` to a discarded object, in
  `src/cli/mc.zig`) and then clang-tidy with
  `bugprone-*, clang-analyzer-*, readability-*` minus two noisy checks.
  `[lint]` takes `checks`, `header_filter` and `warnings_as_errors` (the
  last one only as the string `"true"`). The output is reformatted in the
  zlint style.
- `src/lsp/ctoken.zig` never fails. It emits identifiers, numbers,
  string and char literals, whole preprocessor lines (continuations
  included) and comments, as byte ranges. Punctuators are deliberately
  split into single characters (`==` is two `=` tokens) except `...` and
  `->`. Whitespace is implied by the gaps between offsets.
- `src/lsp/csyntax.zig` is a tolerant declaration recognizer, not a
  parser. It finds top-level functions, globals, aggregates, typedefs and
  macros across all `#if` branches, and does a local-scope scan inside
  function bodies. `refs.zig` adds a name-based occurrence scan, and
  `semantic.zig` classifies identifiers.
- libtcc is linked in. It stops at the first error and reports no column.
  mc never passes `-Wall`.
- Nothing has shipped: `v0.1.0` is not released, and "drop external
  clang-format/clang-tidy" sits under ROADMAP "Later".

## Principles

1. **One style, no knobs** (gofmt, zig fmt). The point of a formatter is
   that nobody argues about style. Every option is a fork in the
   ecosystem, and a test-matrix dimension for us.
2. **Never change meaning.** Before writing a file, the formatter checks
   that its output lexes to the same tokens as the input. If it doesn't,
   the file is left alone and the bug is reported.
3. **When unsure, keep what the author wrote.** C without a preprocessor
   pass is ambiguous (`a * b;`, `(T) * p`, `FOO(x) {`). An unsure decision
   keeps the original spacing or line break. That stays idempotent,
   because the output of a kept decision is its input.
4. **Lint rules earn their place.** Few rules, near-zero false positives,
   on by default, and every finding fails `mc lint`. A rule that is noisy
   on tcc, sqlite or Lua gets fixed or cut, not made optional.

## Part 1: formatter

### Options

**(a) Opinionated Zig formatter on the existing tokenizer.** A
formatter-grade lexer (ctoken plus full punctuators and newline counts), a
tolerant structural pass (braces, parens, statements, `if/for/while/do/
switch/case`, labels, initializers), a spacing table and a printer. Around
3-5k lines of Zig.

- \+ No dependencies, small (estimate: under 150 KB added to a ~4 MB
  `mc.exe`), MIT OR Apache-2.0 like the rest of mc.
- \+ The same code serves LSP formatting, and the same structural pass
  serves lint (misleading indentation, empty bodies, fallthrough).
- \+ There is no config surface to keep compatible.
- \- We own every bug, and C formatting has a long tail (see
  [Hard parts](#hard-parts)).

**(b) A configurable clang-format-compatible subset.** Parse
`.clang-format` and `[fmt]` and implement the 15-20 most-used options.

- \- It is worse than either end. It looks like clang-format but diffs
  against it the moment a project uses an option we skip, and every
  option multiplies the test matrix. Each option we take we'd have to
  keep forever.
- \- It goes against "convention over configuration" (AGENTS.md) and the
  user's "why even have this flag?".

**(c) Embed or vendor an existing formatter.**

| Tool | Language | License | Fit |
|---|---|---|---|
| clang-format | C++ (LLVM libFormat + clang Lex/Basic/Tooling + LLVM Support) | Apache-2.0 WITH LLVM-exception | Best output. Buildable with `zig c++`, but means hundreds of kLOC of C++, 10-20+ min of CI per target, libc++ linked into mc, and an estimated +3-6 MB, more than doubling `mc.exe`. It also keeps the whole option surface. |
| GNU indent | C, ~15k lines | GPL-3.0-or-later | Linking it would make mc's distribution GPL-3. Weak on C99 (designated initializers, compound literals), and historically not idempotent. No. |
| uncrustify | C++ | GPL-2.0-or-later | GPL again, plus ~800 options. No. |
| Artistic Style (astyle) | C++, ~20k lines | MIT (since 3.x; verify before use) | License works. Line-oriented re-indenter with weak wrapping, C++ runtime, configurable by design. Mediocre output for the cost. |
| tree-sitter + tree-sitter-c | C runtime + generated C parser | MIT | Not a formatter, but an error-tolerant CST that `zig cc` builds trivially. `#if` that splits a construct becomes `ERROR` nodes, so we'd still need our own fallbacks, plus ~0.5 MB of parse tables. It would add a third C grammar next to tcc and csyntax. |

Every embed option either fails on license (indent, uncrustify), costs
more in size and build time than the whole of mc (clang-format), or
brings a configurable tool we'd then have to hide (astyle).

### Recommendation: (a), zero config

Write the formatter in Zig with exactly one style. Choose that style to be
**as close as practical to mc's current default clang-format style**, so
existing projects see a small one-time diff, not a rewrite. Drop `[fmt]`
and `.clang-format` support (see [Migration](#migration)).

### The style

| Aspect | Rule |
|---|---|
| Indent | 4 spaces; tabs in leading whitespace become spaces. Continuation lines get one extra indent level (+4), not alignment to the open paren, so renames don't re-indent neighbours (zig fmt's rule). |
| Braces | Attached everywhere, functions included: `int main(void) {`, `} else {`, `struct s {`. Matches the current default. |
| One statement per line | `a = 1; b = 2;` is split. `case X:` and labels sit on their own line. Labels are outdented one level, `case` is indented inside `switch`. |
| Unbraced bodies | Kept as written, on the same line (`if (!p) return;`) or the next. The formatter never adds braces, since that changes tokens. |
| Spaces | Around binary and assignment operators and `?:`; after `,` and `;` in `for`; after keywords (`if (`, `sizeof(x)` without a space as now, `return (x)` as written). None inside `()`/`[]`, none between a function name and `(`, none for unary operators, `->`, `.`, `++`/`--`. Casts: `(int)x`. |
| Pointers | `int *p`, `char **argv`, `const char *const *p`, `T *f(void)`. Where `*` could be multiplication or a declarator (`a * b;`), the original spacing is kept. |
| Line width | **No automatic wrapping.** The formatter never joins or splits lines inside a statement or expression. It only normalizes indentation and spacing (gofmt's model). This makes it idempotent by construction and removes clang-format's hardest component, the penalty-based line breaker. Width-based wrapping can come in a later version if it's missed. |
| Long argument lists | Breaks are the author's. A line that ends with `(` or `,` puts the following lines at +4; a closing `)` that begins a line goes back to the statement's indent. |
| Initializers, enums | Line breaks kept. One element per line gets +4 and keeps a trailing comma if one was there. Multi-element rows (lookup tables) keep their spacing after commas, so hand-aligned tables survive. No other alignment. |
| Comments | Text is byte-for-byte, except that trailing whitespace is removed and the continuation lines of a re-indented block comment shift by the same amount as its first line. Comments on their own line follow the code's indent. For trailing comments, the author's gap is kept (minimum one space). |
| Preprocessor | Lines stay at column 0 with `#` followed directly by the directive (`#  define` becomes `#define`). Nested `#if` is not indented. **The rest of the line is not touched**: macro bodies, aligned `#define` values, `\` continuations. Directives don't change brace depth (see Hard parts). |
| Includes | Never sorted or regrouped, because order can matter. Duplicates are a lint finding, not a format change. |
| Blank lines | At most one blank line in a row. None right after `{` or right before `}`. Exactly one newline at end of file, no trailing whitespace. |
| File encoding | A UTF-8 BOM is kept. The line ending is taken from the file's first newline (CRLF stays CRLF). |
| Escape hatch | `// mc fmt: off` ... `// mc fmt: on` keeps a region verbatim. `// clang-format off/on` is honoured too, so existing code migrates unchanged. |

### Architecture

1. **Lex.** Extend ctoken with an opt-in maximal-munch mode for all C
   punctuators (`<<=`, `##`, `%:` digraphs), and record for each token the
   number of newlines before it and whether it started a line. Comments
   stay in a side list and are re-attached by offset. The indexer keeps
   using the default mode, so this doesn't affect it.
2. **Structure.** A single tolerant pass assigns every `{`, `(` and `[` a
   role: function body, aggregate body, initializer, compound statement,
   `extern "C"`, statement expression `({`, call, control header, cast or
   parenthesized expression, declarator. It reuses csyntax's heuristics
   (`looksLikeMacro`, the keyword table, typedef names from the index for
   cast detection) and its "first `#if` branch counts" brace rule.
3. **Decide.** Per token pair, a spacing table answers "space / no space /
   keep original". Per line, the indent is the brace depth plus the
   continuation level.
4. **Print** and **verify** (next section).
5. **Fall back per top-level declaration.** If the structural pass can't
   place a declaration (unbalanced braces across `#if`, a macro that opens
   a scope), that declaration goes out verbatim, minus trailing whitespace,
   and the rest of the file is still formatted. gofmt and zig fmt refuse
   files with syntax errors. In C, macros make "syntax error" common, so
   failing per declaration instead of per file is the pragmatic choice.

### Safety and idempotency

- **Token equivalence (always on, also in release builds):** re-lex the
  output and compare it with the input: kinds and texts equal. Comments
  are compared with whitespace collapsed. Directives are compared after
  collapsing whitespace outside literals, but a space between the macro
  name and `(` in `#define` counts as significant (it is the difference
  between a function-like and an object-like macro). This catches tokens
  that get glued together (`a - -b` becoming `a--b`, `/ *`), code pulled
  onto a line ending in `//`, and dropped or duplicated text. On mismatch
  the file is not written and `mc fmt` exits 2 with "internal error,
  please report". Re-lexing ~100 KB takes about a millisecond.
- **Idempotency:** `fmt(fmt(x)) == fmt(x)`. Not checked on every run, but
  a hard invariant over the whole test corpus and under fuzzing.
- What whitespace can mean in C, and how each case is covered: in
  directives (left alone), in string literals (left alone), in token
  separation (equivalence check), in `\` line splices (outside directives
  they are kept as they are, and the region's line breaks are frozen).

### Hard parts

- **Macros that are not syntax.** `TEST(name) {`, `FOREACH(x, list) {`,
  `BEGIN_DECLS`/`END_DECLS`, `DECLARE(foo);`, statement macros with no `;`
  (`ASSERT(x)` then a newline). Rule: an identifier call followed by `{`
  at statement level is treated like a control header. A macro line with
  no `;` ends the statement at the newline (the line break is kept).
  Unknown all-caps macros at file scope are treated as opaque. csyntax
  handles these cases already, and the formatter shares its tests.
- **`#if` splitting a construct.** For example `if (a\n#if X\n && b\n#endif\n)`,
  or a function header that differs per branch. Brace depth follows the
  first branch, like the indexer. If the depth doesn't balance at the
  end of the conditional, the enclosing declaration falls back to
  verbatim.
- **X-macros**, `#include` inside an enum or array: the directive stays at
  column 0 and the surrounding initializer keeps its indent.
- **K&R definitions** (`int f(a, b) int a; char *b; {`): the declarations
  between `)` and `{` are indented +4, one per line, otherwise verbatim.
  They are rare, but tcc's own tests use them.
- **GNU extensions:** `__attribute__((...))`, `__asm__` blocks (contents
  verbatim), statement expressions, `typeof`, case ranges
  `case 1 ... 5:`, `&&label`/`goto *p`, `__extension__`, `_Pragma`. All
  can be lexed. The structural pass needs specific cases for `({` and
  `asm`.
- **Trigraphs and digraphs:** digraphs are lexed. A `??/` trigraph
  continuation sends the declaration to verbatim fallback.
- **Ambiguity without types:** `(T) * p`, `(a) - b`, `a * b;`, `T(x);`.
  Typedef names known to the index settle some cases. Everything else
  keeps its original spacing (principle 3).

### Migration

- `[fmt]` in `mc.toml`: for one release `mc fmt` prints
  `mc fmt: [fmt] options are ignored; mc has one style (see docs/fmt.md)`
  once per run; the release after, a `[fmt]` section is an error. The
  VS Code schema marks `fmt` deprecated straight away.
- `.clang-format` is ignored silently: it is a clang-format file, and
  projects that want clang-format can still run it themselves.
- The only config we'd consider is the exception-not-the-rule kind:
  which files are formatted. Proposal: with no arguments, `mc fmt` formats
  the project's own files (`build.sources`, test files and headers under
  `build.include_dirs`/`include/`), never `.mccache/`, the package cache or
  paths in `.gitignore`. Vendored code in a project then needs either
  `// mc fmt: off` or an `exclude = [...]` glob list (open question).
- `--check` stays. It exits 1 when any file would change and prints the
  file names, plus a unified diff with `--check --diff` (or always; open
  question).

## Part 2: linter

### What can be done natively

Native rules fall into three tiers by what they need. Mapping the clang-tidy
families mc enables today:

| Need | Feasible rules (clang-tidy analogue) |
|---|---|
| **Tokens + structure** | assignment in condition (`bugprone-assignment-in-if-condition`); empty body `if (x);` (`bugprone-suspicious-semicolon`); `switch` without `default`; implicit fallthrough between non-empty `case`s; `if (strcmp(...))` without a comparison (`bugprone-suspicious-string-compare`); `memset(p, v, 0)`-style swapped args (`bugprone-suspicious-memset-usage`); `sizeof(sizeof x)`, `sizeof(int *)` passed as an element size; identical `if`/`else` branches (`bugprone-branch-clone`); unparenthesized macro parameters and bodies (`bugprone-macro-parentheses`); `gets`/`tmpnam` (`bugprone-unsafe-functions`); duplicate `#include` (`readability-duplicate-include`); header without a guard or `#pragma once`; `else` after `return` (`readability-else-after-return`, probably not: it is style). |
| **+ declaration index / local scan** | unused `static` functions and file-scope variables (`misc-unused-*`, `-Wunused-function`); unused locals; locals shadowing a parameter or outer local (`-Wshadow`); `sizeof(p)` where `p` is declared as a pointer or array parameter, passed to `mem*`/`str*n*` (`bugprone-sizeof-expression`); printf/scanf family with a literal format: conversion count vs argument count, including functions whose index signature carries `__attribute__((format(printf, m, n)))`; inconsistent parameter names between prototype and definition (`readability-inconsistent-declaration-parameter-name`); non-static function with no prior prototype (`misc-use-internal-linkage`); include-what-you-use-lite: a project header none of whose symbols or macros are referenced. |
| **+ real types** | format argument *types* (`%d` with a `long`); signed/unsigned comparison; narrowing and implicit widening of `a * b` (`bugprone-implicit-widening-of-multiplication-result`); `char` vs `EOF` (`bugprone-signed-char-misuse`); integer-to-pointer casts; discarded `warn_unused_result`; `switch` over an enum missing enumerators. |
| **Path-sensitive analysis** | `clang-analyzer-*`: null dereference, use-after-free, leaks, uninitialized reads, divide by zero. This needs a symbolic-execution engine; a native one is not realistic. "Unchecked `malloc`" (dereference before any test of the pointer) can be approximated on tokens, but the false positives make it a later rule. |

The tcc pass is the free first rule: the syntax gate should run with
`-Wall`, which adds tcc's implicit-declaration and discarded-qualifier
warnings and others mc currently drops. `mc build` stays as it is.

### Getting type information

tcc computes every type while it compiles, then throws it away. Two ways
to get at it:

- **A hook in the tinycc fork.** Add something like
  `tcc_set_lint_hook(s, ctx, fn)` and fire a few events from `tccgen.c`:
  *declaration* (Sym, CType, scope level, line); *implicit conversion*
  (from/to CType, line, set inside `gen_cast`/`gen_assign_cast`);
  *call* (callee Sym, argument CTypes, constant format string if any).
  Events inside unevaluated code (`sizeof`, `nocode_wanted`) are flagged.
  Cost: a small diff to `tccgen.c`, but one we carry on every rebase.
  Lines only, no columns, unless the fork also tracks columns (which would
  help the LSP too). Only the active preprocessor branch is seen, which is
  fine for lint. One compiler is the single source of truth: what lint
  sees is what `mc build` compiles.
- **Aro** (arocc), a C compiler frontend written in Zig (MIT), which Zig
  uses for translate-c. It gives a real AST with types and columns and
  needs no fork changes. Cons: a second C frontend that can disagree with
  tcc on extensions and headers (tcc's win32 headers), it has to track
  Zig versions, and an estimated +1-2 MB.

Recommendation: ship v1 without types. Then do a one-week spike of the
tcc hook with three type-aware rules (format argument types, sign compare,
implicit widening). Go to Aro only if the hook turns out invasive. Accept
that `clang-analyzer-*` coverage is lost; anyone who needs it can run
clang-tidy themselves (see Rollout).

### Recommended v1 rule set

Rules are on by default and every finding fails `mc lint`. Rule names are
kebab-case and appear in output and LSP `code`:

1. `tcc` — tcc's own `-Wall` warnings
2. `assign-in-condition` — `if (a = b)` unless double-parenthesized
3. `empty-body` — `if (x);`, `while (x);`, `for (...);` with the `;` on
   the same line
4. `switch-default` — `switch` without `default:`
5. `fallthrough` — a non-empty `case` that reaches the next one without
   `break`/`return`/`goto`/`continue`, a known noreturn call (`exit`,
   `abort`, `longjmp`), a `/* fallthrough */` comment or
   `__attribute__((fallthrough))`
6. `unused-static` — static function or file-scope variable never
   referenced in its file (`static inline` in headers exempt)
7. `unused-local` — local never referenced (`(void)x` counts as a use)
8. `shadow` — local shadowing a parameter or an outer local
9. `sizeof-pointer` — `sizeof` of a pointer or array parameter as a
   `mem*`/`str*n*` size
10. `format-args` — conversion/argument count mismatch for literal
    printf/scanf formats
11. `string-compare` — `strcmp`-family result used as a boolean without
    `!`/comparison
12. `macro-parens` — function-like macro parameter used unparenthesized in
    an arithmetic body
13. `duplicate-include`, `include-guard`
14. `unsafe-function` — `gets`, `tmpnam`, `mktemp` (the `strcpy` family
    stays allowed: sqlite and Lua use it correctly everywhere)

Rules held back for v1.1 after corpus review: `missing-prototype`, IWYU-lite,
`branch-clone`, unchecked `malloc`.

Config shrinks to `[lint] disable = ["rule", ...]`. Suppressing one line
uses `// mc lint: ignore <rule>` on the line or the line above, and
`// NOLINT` is honoured for migration. `checks`, `header_filter` and
`warnings_as_errors` go away: mc lints the files it is given (or the
project's own sources), never dependency headers, and every finding
fails.

## Testing

- **Focused goldens:** `tests/fmt/<case>.in.c` -> `<case>.out.c`, one
  construct per file (each Hard parts bullet, each style row). Lint gets
  fixtures with `// expect: <rule>` on the offending lines; unannotated
  lines must stay silent. Both run under `just test-toolchain`.
- **Real-world corpus**, checked for invariants rather than goldens:
  tcc's own sources (already in the Zig package cache), mc's runtime
  headers and `mc/test.h`, and sqlite3 (the amalgamation: ~260k lines,
  the size test) plus Lua 5.4 from the mc-mods stress fixtures. For every
  file: no crash, token equivalence, idempotency, and a count of
  per-declaration fallbacks. That count is tracked and should go down;
  any increase fails.
- **Compiles the same:** formatted copies of the corpus must compile with
  `mc build`. Translation units that don't use `__LINE__`/`assert` must
  produce byte-identical objects without `-g`. The stress suite's tcc
  three-stage bootstrap and sqlite/Lua smoke tests run on formatted
  copies (`just test-stress`, which has network access).
- **Lint false-positive budget:** run v1 rules over the corpus and review
  every hit. Target is zero false positives on tcc/sqlite/Lua for the
  default set; a rule that can't reach it ships in v1.1 or not at all.
- **Fuzzing:** Zig's built-in fuzzer (`std.testing.fuzz`) on
  `format(bytes)` with three properties: never panics, token-equivalent
  or explicit fallback, idempotent. Seeds are the corpus, plus a mutator
  that deletes tokens and inserts `#if`/`#endif` and `\` splices at random
  lines.
- **Differential (dev-only):** diff against clang-format with the closest
  config to find spacing bugs. Not a CI gate, since the styles differ on
  purpose.

## Rollout

- **Drop clang tools immediately; no fallback.** Nothing has been released
  and there are no users to break, and a fallback would mean keeping
  `findTool`, `fetch-tools` and two config dialects for another cycle.
  clang-tidy/clangd users still have a path: keep generating
  `.mccache/compile_commands.json` (today only the `--clangd` bridge
  writes it) via `mc build`, so `clang-tidy -p .mccache` works with no
  mc involvement. `fetch_tools.py` shrinks to clangd until the bridge is
  retired.
- **Order:** native `mc fmt` first (well-defined, visible). Then lint v1.
  Then the LSP integration, which closes the "Phase 5b (rest)" item:
  - `textDocument/formatting` returns whole-document edits (one
    replace, or a minimal line diff).
  - `rangeFormatting` formats the top-level declarations that overlap the
    range and returns only edits inside it.
  - Lint diagnostics are published with tcc's, `source: "mc lint"`.
    Token-tier rules run on every change, since they're cheap.
  - Code actions: quick fixes for mechanical rules (wrap the assignment in
    parens, add `default: break;`, add `/* fallthrough */`, remove an
    unused static) and "ignore `<rule>` on this line".
- **Performance targets** (release build, one thread): format `tccgen.c`
  (9k lines) in under 15 ms including verification; the whole tcc tree in
  under 0.5 s; `sqlite3.c` in under 1.5 s. LSP formatting of a 10k-line
  buffer in under 50 ms. Lint token+index rules under 30 ms per 10k lines,
  so they fit the existing diagnostics pass (~27 ms compile on
  `tccgen.c`). `mc fmt .` and `mc lint` parallelize per file later.

## Effort

Focused days, one developer working with an agent. Corpus hardening is
the uncertain part.

| Stage | Work | Estimate |
|---|---|---|
| F0 | ctoken full-punct mode and newline info, token-equivalence checker, corpus harness | 2-3 d |
| F1 | structural pass, spacing table, printer, comments, directives, blank lines, fmt off/on, per-declaration fallback | 8-12 d |
| F2 | hard cases, corpus to zero equivalence/idempotency failures, fuzzing | 5-8 d |
| F3 | CLI swap, migration notice, docs and schema, remove the clang-format path | 2 d |
| F4 | LSP formatting and range formatting | 2 d |
| L0 | rule framework, renderer reuse, suppression comments, `disable`, tcc `-Wall` | 3-4 d |
| L1 | v1 rules 2-14 with false-positive review | 8-12 d |
| L2 | LSP lint diagnostics and code actions | 3 d |
| L3 | tcc type-hook spike and 3 type-aware rules (or Aro evaluation) | 2-3 wk |

Formatter: about 4-5 weeks. Lint v1: about 3 weeks. Types: later and
separate.

## Open questions

1. **No automatic line wrapping (gofmt model, recommended) vs wrapping
   at 120 columns like today's clang-format?** Not wrapping makes the
   formatter idempotent by construction and about half the size. The
   downside: long lines stay long.
2. **Zero config:** OK to ignore `[fmt]` (one release of warnings) and
   `.clang-format`, with no style options at all? Is the only allowed key
   `[fmt] exclude = [...]`, or none (rely on `// mc fmt: off`)?
3. **The style itself:** confirm 4 spaces, attached braces including
   function bodies, `int *p`, no alignment except what the author wrote,
   includes never sorted. The alternatives most likely to be asked for are
   tabs, and function braces on their own line (K&R/Linux).
4. **Drop clang-format/clang-tidy outright** in the release that ships
   native fmt (recommended), or keep them as a fallback for one release?
5. **Lint scope and strictness:** the v1 list above, all on, every
   finding fails, `[lint] disable` as the only knob. And drop `checks`,
   `header_filter` and `warnings_as_errors`?
6. **Type-aware lint:** a hook in the tinycc fork (recommended spike), Aro,
   or stay token-only? And is losing `clang-analyzer-*` acceptable?
7. **`mc fmt` with no arguments:** format only the project's own sources
   (recommended), or keep walking every `.c`/`.h` under the root as
   today?
8. **Milestone:** 0.2.0 alongside std/registry, or 0.3.0?

## Implementation order

1. F0-F3: native `mc fmt`, the corpus harness and fuzzing, docs; remove
   the clang-format path and the `[fmt]` passthrough.
2. L0-L1: native `mc lint` v1; remove clang-tidy and `findTool`, shrink
   `fetch-tools` to clangd.
3. F4 + L2: LSP formatting, lint diagnostics and code actions; tick
   ROADMAP "Phase 5b (rest)".
4. L3: type-aware rules after the hook spike decision.
