# Lint

`mc lint` (`src/lint/`) checks C files with checks built into mc: no
clang-tidy download, mc stays one executable. It reads `.clang-tidy` files,
names its checks after clang-tidy's, and prints findings in clang-tidy's
format, so editors, CI matchers and existing configurations keep working.
`[lint]` in `mc.toml` is mc's own configuration and wins over
`.clang-tidy`. The plan and the measurements against clang-tidy are in
`docs/exec-plans/active/003-native-lint.md`.

## Usage

```text
$ mc lint --help
Usage:
  mc lint [--syntax-only] [file...]
  mc lint --list-checks [file]

Compile each file with tcc (-Wall, the project's flags) and run mc's built-in checks, configured by mc.toml [lint] laid over the nearest .clang-tidy. Findings print as file:line:col: warning: message [check]; exits 1 when one is an error (WarningsAsErrors) or a file does not compile. With no files, lints the project's sources, tests and headers. // NOLINT, NOLINTNEXTLINE and NOLINTBEGIN/END silence findings. MC_LINT_ENGINE=clang-tidy runs clang-tidy instead.

Options:
  --syntax-only   Only compile: report tcc's errors and warnings
  --list-checks   Print the checks enabled for a file, and the configuration
  -h, --help      Show this help

Examples:
  mc lint
  mc lint src/main.c src/util.c
  mc lint --list-checks
```

For each file, `mc lint`:

1. compiles it with libtcc and `-Wall`, with the project's `[build]`
   `include_dirs` and `defines` and the include roots of locked packages
   (the language server's diagnostics code). Errors become
   `clang-diagnostic-error` findings, warnings `clang-diagnostic-<flag>`
   (tcc's message mapped to clang's flag name, for example
   `implicit declaration of function` →
   `clang-diagnostic-implicit-function-declaration`; an unmapped warning is
   `clang-diagnostic-warning`). Warnings that tcc reports inside included
   headers are left out: each file reports its own.
2. runs the enabled native checks on its tokens, statements and
   declarations (below). Findings on lines the preprocessor skips (`#if 0`,
   a false `#ifdef`) are dropped, and uses on those lines don't count, as
   for clang-tidy, which only sees the compiled branch.
3. applies `NOLINT` comments and `WarningsAsErrors`.

Output, as clang-tidy prints it:

```text
src/main.c:5:11: warning: using the result of an assignment as a condition without parentheses [clang-diagnostic-parentheses]
    5 |     if (a = 3) a++;
      |           ^
src/main.c:9:5: error: function 'gets' is insecure, was deprecated and removed in C11 and C++14; 'fgets' should be used instead [bugprone-unsafe-functions,-warnings-as-errors]
    9 |     gets(buf);
      |     ^
```

Findings go to stdout; the summary (`3 warnings and 1 error generated.`,
`Suppressed 2 warnings (2 NOLINT).`) and notes go to stderr.

- **Exit code** `0` when no finding is an error, `1` when one is (a compile
  error, a `WarningsAsErrors` match, an unmatched `NOLINTBEGIN`/`END`), a
  file can't be read, or `mc lint` without files runs outside a project;
  `2` on a usage error. Warnings alone exit 0, as in clang-tidy.
- **No files** lints the project's own C: the `[build]` sources, the tests
  (`[test] sources`, else every `*.test.c`) and every `*.h` in the project
  (hidden directories, `node_modules` and the root `bin/` skipped), from
  anywhere inside the project. Outside a project it fails with `no mc.toml
  found`.
- `--fix` applies the fix-its of the reported findings to the files in
  place (see [Fix-its](#fix-its)).
- `--syntax-only` reports only the compile step (`clang-diagnostic-*`).
- `--list-checks` prints the checks enabled for a file (default: one in
  the current directory), which `.clang-tidy` applies and the effective
  `Checks`/`WarningsAsErrors`.
- Via `just`: `just lint <file>` (requires `just build` first).

## Checks

| Check | Default | What it reports |
|---|---|---|
| `clang-diagnostic-*` (tcc) | on | tcc's errors and `-Wall` warnings (implicit declarations, discarded qualifiers, incompatible pointers, ...) |
| `clang-diagnostic-parentheses` | on | `if (a = b)`: an assignment used as a condition without extra parentheses |
| `clang-diagnostic-empty-body` | on | `if (x);` and `while (x);`/`for (...);` whose `;` sits on the same line |
| `clang-diagnostic-unused-function` | on | a `static` function in a source file that nothing uses |
| `clang-diagnostic-unused-variable` | on | a local or file-scope `static` variable that nothing uses |
| `clang-diagnostic-unused-const-variable` | on | a file-scope `static const` variable that nothing uses |
| `bugprone-macro-parentheses` | on | macro arguments and replacement lists that need parentheses |
| `bugprone-sizeof-expression` | on | `sizeof(sizeof(...))` and `sizeof(<integer literal>)` |
| `bugprone-suspicious-semicolon` | on | a `;` right after `if (...)` or a loop header that ends the body by mistake |
| `bugprone-suspicious-string-compare` | on | `strcmp`-family results used as booleans or compared to odd constants |
| `bugprone-unsafe-functions` | on | `gets`, `asctime`, `setbuf`, `rewind`, `bzero`, `bcopy`, `vfork`, ... |
| `readability-duplicate-include` | on | the same header included twice (between `#define`/`#undef`s) |
| `bugprone-assignment-in-if-condition` | off | any assignment inside an `if` condition, parenthesized or not |
| `bugprone-switch-missing-default-case` | off | a `switch` over integer labels without `default` |
| `cert-err33-c` | off | dropped results of standard functions that report errors (`fclose`, `malloc`, `fputs`, ...) |
| `misc-unused-parameters` | off | a named parameter the body never uses |
| `readability-braces-around-statements` | off | `if`/`else`/loop bodies without braces |
| `readability-else-after-return` | off | `else` after a branch that returns, breaks or continues |

The default list is `clang-diagnostic-*` plus the bug-finding checks with
full precision on the corpus (see the plan) and few findings on code that
is fine. Style checks and noisy ones are opt-in. Every check has clang-tidy's
name and message and reports at clang-tidy's column, so a configuration
written for clang-tidy selects the same checks. A check named outright in
`Checks` that mc doesn't implement gets a note on stderr (`check 'x' is not
implemented natively`); globs (`bugprone-*`) select what exists.

Check options read from `CheckOptions` (or `[lint.check_options]`):
`readability-braces-around-statements.ShortStatementLines`,
`misc-unused-parameters.StrictMode`, `cert-err33-c.CheckedFunctions`,
`bugprone-suspicious-string-compare.StringCompareLikeFunctions`,
`.WarnOnImplicitComparison`, `.WarnOnLogicalNotComparison`,
`bugprone-unsafe-functions.ReportDefaultFunctions`,
`.ReportMoreUnsafeFunctions`, `bugprone-sizeof-expression.WarnOnSizeOfConstant`.

What the native checks can't see: they work on tokens, statements and the
file's declarations, without macro expansion or types. A finding inside a
macro's expansion (an assignment in `luaV_fastget(...)`, a body that a
macro turns into a block) is missed or reported where clang wouldn't.
Header-only code is linted when the header itself is given.

## Fix-its

Where the change is unambiguous and keeps the code compiling, a finding
carries a fix-it, as in clang-tidy. `mc lint --fix` applies them in place
and `mc lsp` offers them as quick fixes ([Language server](lsp.md#code-actions)).

| Check | Fix-it | Compared with clang-tidy's |
|---|---|---|
| `bugprone-macro-parentheses` | `(` `)` around the argument, or the replacement list; none when the list is code (`{`, `;`) | same edits |
| `readability-braces-around-statements` | ` {` after the condition; ` }` after a body on the condition's line, `} ` before a following `else`/`while`, else `}` on its own line, indented as the statement's first line; none when a preprocessor line is in the body or before the `else`, the body ends in a macro that may hold the `;`, or calls a macro of the file whose body is several statements (macros from headers are not looked into) | same tokens; clang-tidy puts every `}` on a new line at column 1 and leaves the layout to a formatter |
| `readability-else-after-return` | remove the `else` (and a block's braces), moving its lines to the `if`'s indentation; none when the block declares a name that could clash, or a comment would be lost | same tokens; clang-tidy keeps the old indentation, and needs a second run for an `else if` inside a removed `else` block |
| `readability-duplicate-include` | remove the line | same result |
| `bugprone-suspicious-semicolon` | remove the `;` (the next statement becomes the body: not the preferred quick fix); none when no statement follows | same edit |
| `bugprone-suspicious-string-compare` | ` != 0` after the call; `!` removed and ` == 0` for `WarnOnLogicalNotComparison` | same edits |
| `clang-diagnostic-parentheses` | two alternatives, in the editor only: parentheses around the assignment, or `==` | clang's two notes, which clang-tidy's `--fix` doesn't apply either |

No fix-it, as in clang-tidy: `misc-unused-parameters` (clang-tidy comments out
or removes the name only in C++; for C, even C23, it offers nothing),
`cert-err33-c` (the `(void)` cast is the documented way to silence it,
not a fix clang-tidy makes), `bugprone-switch-missing-default-case`,
`clang-diagnostic-empty-body`, `bugprone-assignment-in-if-condition`,
`bugprone-unsafe-functions`, `bugprone-sizeof-expression` and the
`clang-diagnostic-unused-*` checks.

`mc lint --fix` follows clang-tidy's `--fix`:

- Only the reported findings are fixed: `NOLINT` comments and disabled
  checks keep theirs. Each applied fix gets a note under its finding
  (`note: FIX-IT applied suggested code changes`), and stderr ends with
  `mc lint: applied N of M suggested fixes.`
- A fix that overlaps an earlier one in the file is left out (`note: this
  fix will not be applied because it overlaps with another fix`); the next
  run applies it. Insertions at one place go in finding order, so nested
  bodies get both closing braces.
- A file with compile errors is not changed (clang-tidy's `-fix-errors`
  is not offered).
- The fixed file is compiled again; when it no longer compiles (a macro
  whose body only works without the parentheses), the file is left as it
  was, with an error naming the line, and `mc lint` exits 1.
- One pass: a fix can expose a new finding (a parenthesized macro list
  whose arguments now need parentheses), which the next run fixes.

`python tests/lint_diff.py --fixes` compares the results with
`clang-tidy --fix` on the corpus (the plan has the numbers).

## Configuration

Precedence, per key: `[lint]` in `mc.toml` > the nearest `.clang-tidy` >
mc's defaults.

1. **Defaults:** `Checks` above, `WarningsAsErrors` empty (findings are
   warnings, as in clang-tidy).
2. **`.clang-tidy`:** the nearest one, searching upward from the linted
   file's directory; inside an mc project the search stops at the project
   root (the directory with `mc.toml`), outside one at the filesystem root.
   Its `Checks` is appended to the defaults (clang-tidy's semantics: the
   last glob that matches a name wins, so `-*` first turns the defaults
   off). `InheritParentConfig: true` first applies the next `.clang-tidy`
   up and appends to its `Checks` and `WarningsAsErrors`. Keys read:
   `Checks` (a string or a list), `WarningsAsErrors`, `HeaderFilterRegex`,
   `ExcludeHeaderFilterRegex`, `SystemHeaders`, `CheckOptions` (a map or
   the older `- key:/value:` list), `InheritParentConfig`. Other keys are
   ignored.
3. **`[lint]` in `mc.toml`:** each key it sets replaces the `.clang-tidy`
   value; keys it leaves out keep it. `checks` still appends to mc's
   defaults, like a `.clang-tidy` `Checks`.

```toml
[lint]
checks = "-*,clang-diagnostic-*,bugprone-*,cert-err33-c"   # or an array of globs
warnings_as_errors = true        # true = "*", false = "", or globs
header_filter_regex = "src/.*"   # MC_LINT_ENGINE=clang-tidy only
exclude_header_filter_regex = ""
system_headers = false

[lint.check_options]
"readability-braces-around-statements.ShortStatementLines" = 2
"cert-err33-c.CheckedFunctions" = "^::fclose$;^::fwrite$"
```

| `[lint]` key | `.clang-tidy` key | Type |
|---|---|---|
| `checks` | `Checks` | string or array of globs |
| `warnings_as_errors` | `WarningsAsErrors` | `true`, `false`, string or array |
| `header_filter_regex` | `HeaderFilterRegex` | string |
| `exclude_header_filter_regex` | `ExcludeHeaderFilterRegex` | string |
| `system_headers` | `SystemHeaders` | bool |
| `[lint.check_options]` | `CheckOptions` | table of `"check.Option" = value` |

An unknown key or a wrong type is a note on stderr, not an error. The
header filter keys only matter to clang-tidy: the native engine reports
findings in the files it lints, never in headers they include.

## Suppressing findings

As in clang-tidy, comments silence findings, optionally for listed checks
(globs allowed):

```c
if (x = next()) { }            // NOLINT(clang-diagnostic-parentheses)
// NOLINTNEXTLINE(bugprone-*)
gets(buf);
// NOLINTBEGIN(misc-unused-parameters)
void cb(int unused) {}
// NOLINTEND(misc-unused-parameters)
```

`NOLINT` without a list silences every check on the line. A `NOLINTEND`
closes the innermost `NOLINTBEGIN` with the same list; an unmatched one is
a `clang-tidy-nolint` error. Compile errors can't be silenced.

## MC_LINT_ENGINE=clang-tidy

`MC_LINT_ENGINE=clang-tidy` runs the external clang-tidy (PATH or
`.tools/`, `just fetch-tools`) instead of the native checks, with the same
resolved configuration passed as `--config` (so `[lint]` applies), and its
output passed through. It is the transition's escape hatch, for checks mc
doesn't have (`clang-analyzer-*`, type-based ones), and is removed in a
later phase of the plan.

Inside a project it writes `.mccache/compile_commands.json`
(`src/lint/compdb.zig`) first and runs clang-tidy with `-p .mccache`, so
each file is parsed with the project's flags: `-std=c99`, `[build]`
`include_dirs` and `defines`, and the include roots of locked packages.
The database lists the linted files plus the `[build]` sources and locked
package sources. Outside a project clang-tidy runs with no flags (`--`).

## Editors

`mc lsp` publishes the native findings with tcc's diagnostics, as source
`mc lint` with the check name as `code` (see `docs/lsp.md`), with their
fix-its as quick fixes and a `source.fixAll.mc-lint` action. VS Code's
`$mc-lint` problem matcher reads `mc lint` output in tasks.

## Layout

- `lint.zig`: `mc lint` (`run`), `--list-checks`, the LSP entry
  (`lintBuffer`) and the clang-tidy escape hatch.
- `config.zig`: `.clang-tidy` discovery and parsing, the `[lint]` overlay,
  glob lists.
- YAML: `src/fmt/yaml.zig`, shared with `mc fmt` (imported as
  `fmt.yaml`).
- `nolint.zig`: `NOLINT` comment scanning.
- `source.zig`: the analysed file: tokens (`src/cparse`), bracket matches,
  joined operators, function bodies and their statement tree.
- `rules.zig`: the check registry and the defaults; `bugprone.zig`,
  `readability.zig`, `misc.zig`, `diagnostics.zig`: the checks.
- `engine.zig`: one file's findings: checks, compiler diagnostics, NOLINT,
  `WarningsAsErrors`.
- `fix.zig`: fix-its (edits attached to findings), overlap rules and
  applying them; `lint.zig` plans `--fix` (`planFixes`).
- `compdb.zig`: the compile database for the escape hatch.
- `tests/lint_diff.py`: the differential test against clang-tidy.
