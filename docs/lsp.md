# Language server

`mc lsp` is a language server built into `mc`. It speaks LSP over stdio and
needs no external tools: diagnostics come from the same TinyCC that `mc build`
uses, linked in-process as libtcc, and navigation (symbols, go to definition,
hover, references, rename, signature help), completion, semantic tokens,
inlay hints, folding and quick fixes come from a small C indexer written in
Zig, and formatting from `mc fmt`'s built-in formatter (see
[Formatting](#formatting)).

```text
$ mc lsp --help
Usage:
  mc lsp [--stdio]

Run the language server over stdio, for editors: diagnostics, navigation,
completion, and formatting.

Options:
  --stdio      Accepted and ignored; stdio is the only transport
  -h, --help   Show this help

Examples:
  mc lsp
  mc lsp --stdio
```

`--stdio` is accepted and ignored (stdio is the only transport); any other
argument is a usage error (exit 2). Point an
editor's generic LSP client at `mc lsp` for C files; the server finds the
project by walking up from its working directory to the nearest `mc.toml`.

## Supported methods

| Method | Notes |
| --- | --- |
| `initialize` / `initialized` | Advertises `textDocumentSync` (open/close, full), `positionEncoding: utf-16` and the providers below. |
| `shutdown` / `exit` | Exit code 0 after `shutdown`, 1 if `exit` comes first or stdin closes before `exit`. |
| `textDocument/didOpen` | Stores the buffer and publishes diagnostics. |
| `textDocument/didChange` | Full-text sync only (the last change's `text` wins). |
| `textDocument/didClose` | Drops the buffer and publishes an empty list so the problems clear. |
| `textDocument/publishDiagnostics` | Sent by the server after open/change, with the document `version`: tcc's errors and warnings (up to 5 errors, see below), narrowed to the token a message names when it can be found, plus one faded hint per inactive preprocessor region (severity 4, `tags: [1]` = `Unnecessary`, message `inactive preprocessor region`), plus `mc lint`'s native findings (source `mc lint`, `code` = the check name, see [Lint findings](#lint-findings)). |
| `textDocument/documentSymbol` | Hierarchical `DocumentSymbol[]`: functions, globals, typedefs, macros, struct/union/enum tags with their members and enum constants as children. `detail` is the one-line declaration. |
| `workspace/symbol` | `SymbolInformation[]` over the project's files (see below), matched case-insensitively by exact name, prefix, substring, then subsequence; at most 500 results. A function or global with a definition is listed once, at the definition. |
| `textDocument/definition` | `Location[]` for the identifier under the cursor (see the lookup order below), or the header itself on an `#include` line. `null` when nothing matches. |
| `textDocument/hover` | Markdown: a `c` code block with the declaration (whole body for structs/enums, full text for macros), then its doc comment. Same lookup as definition. |
| `textDocument/completion` | `CompletionList` of identifiers in scope, struct/union members after `.`/`->`, tag names after `struct`/`union`/`enum`, header names in `#include`, and directive names after `#` (see below). Trigger characters: `.`, `>`, `"`, `<`, `/`. |
| `textDocument/references` | `Location[]` of every occurrence of the identifier under the cursor across the project, open buffers and the declaring files (see below). `context.includeDeclaration: false` drops the prototypes, definitions and declarations. |
| `textDocument/documentHighlight` | `DocumentHighlight[]`: the same occurrences, in the current document only. |
| `textDocument/prepareRename` | `{range, placeholder}` for the identifier, `null` when the cursor is not on one, or a `RequestFailed` (-32803) error saying why it can't be renamed (keyword, declared outside the project, no declaration). |
| `textDocument/rename` | `WorkspaceEdit` replacing every occurrence. `documentChanges` (with each open buffer's `version`, `null` for files on disk) when the client advertises `workspace.workspaceEdit.documentChanges`, else `changes`. Refused with `RequestFailed` for an invalid or keyword new name, or a name that would clash (see below). |
| `textDocument/signatureHelp` | One `SignatureInformation` for the call around the cursor: the function's declaration (or `NAME(a, b)` for a function-like macro), its parameters as label offsets, the doc comment, and `activeParameter`. Trigger characters `(` and `,`; retrigger `)`. `null` outside a call. |
| `textDocument/semanticTokens/full`, `/full/delta`, `/range` | Every identifier classified (see below). Token types `type` (typedefs), `struct` (also unions), `enum`, `enumMember`, `function`, `macro`, `variable`, `parameter`, `property` (members), `keyword` (only the `typeof` family, see below); modifiers `declaration`, `definition`, `readonly`, `static`, `defaultLibrary`. Other keywords, literals and comments are left to the editor's grammar. Nothing in inactive preprocessor regions. `full/delta` answers with one edit against the previous result, or full tokens when the client's `previousResultId` is not the last one sent. |
| `textDocument/inlayHint` | Parameter names before call arguments (`InlayHintKind.Parameter`, label `name:`, `paddingRight`) in the requested range, outside inactive regions (see below). |
| `workspace/semanticTokens/refresh`, `workspace/inlayHint/refresh` | Sent by the server (when the client advertises `refreshSupport`) after a check changes a document's inactive regions, or when tokens or hints were served without them between an edit and its check (see below). |
| `textDocument/foldingRange` | `{...}` blocks, multi-line `/* */` comments and runs of `//` lines, `#if`/`#ifdef` regions (each `#elif`/`#else` branch on its own) and runs of `#include` lines. With the client's `lineFoldingOnly`, a block ends on the line before its `}`. |
| `textDocument/selectionRange` | For each position: the token (or comment, or word in a preprocessor line), then each enclosing bracket pair's contents and the pair itself, the top-level declaration, the document. |
| `textDocument/formatting`, `/rangeFormatting` | `TextEdit[]` that format the open buffer with the project's `mc fmt` style, one edit per run of changed lines (see below). Always advertised (with `MC_FMT_ENGINE=clang-format`, only when clang-format was found at startup); `formattingOptions` are ignored. |
| `textDocument/codeAction` | `quickfix` actions for the server's own diagnostics in `context.diagnostics`: "Add #include" for a name declared in a project header that isn't included, "Insert missing ';'", and the fix-its of `mc lint` findings; `source.fixAll.mc-lint` applies every `mc lint` fix-it in the buffer (see below). |

Requests that arrive before `initialize` get `ServerNotInitialized` (-32002);
requests after `shutdown` get `InvalidRequest` (-32600). Other requests get
`MethodNotFound` (-32601). Notifications the server doesn't handle, including
`$/cancelRequest` and `$/setTrace`, are ignored. Invalid JSON gets a
`ParseError` (-32700) response. A broken `Content-Length` header ends the
session because the stream can't be resynchronized.

## Architecture

All code lives in `src/lsp/`:

- `lsp.zig`: entry point, argument parsing, and building the compile
  options from the project config.
- `project.zig`: finds the `mc.toml` root and reads `[build]`
  (`include_dirs`, `defines`, `sources`) plus the include roots and sources of
  locked URL packages (`src/packages`).
- `jsonrpc.zig`: `Content-Length` framing and response/notification writers.
- `server.zig`: lifecycle state machine, request/notification dispatch,
  document sync, and publishing diagnostics.
- `documents.zig`: open buffers, keyed by the client's URI string.
- `uri.zig`: `file://` URI ⇄ native path conversion. It handles percent
  encoding, Windows drive letters (`file:///d%3A/...` becomes `D:\...`) and
  UNC hosts.
- `diagnostics.zig`: runs libtcc, parses its messages, re-compiles with
  failing function bodies blanked for more errors, and narrows ranges to
  the named token.
- `inactive.zig`: the preprocessor probe for inactive `#if` regions and
  turning its result into line ranges.
- `src/cparse/ctoken.zig` (shared with `mc lint`): C tokenizer for the indexer, and offset ⇄ LSP position
  conversion.
- `src/cparse/csyntax.zig` (shared with `mc lint`): declaration recognizer (symbols, includes, doc comments,
  the local-scope scan).
- `index.zig`: the cached per-file index, project file discovery, include
  resolution and listing, and the definition lookup.
- `complete.zig`: completion: the context at the cursor, candidate ranking
  and receiver type resolution for members.
- `refs.zig`: references, document highlights and rename: what the cursor
  refers to, the occurrence scan, and the rename checks.
- `signature.zig`: signature help: the call around the cursor and the
  parameter split.
- `semantic.zig`: semantic tokens: the name table of a document and its
  headers, the identifier classifier and the LSP relative encoding.
- `inlay.zig`: parameter-name inlay hints and their suppression rules.
- `folding.zig`: folding ranges and selection ranges from the token list.
- `formatting.zig`: running the formatter (mc's native one, or
  clang-format with `MC_FMT_ENGINE=clang-format`, behind a small `Tool`
  union) and the line diff that turns its output into `TextEdit`s.
- `codeaction.zig`: matching diagnostics to quick fixes (the `mc lint`
  fix-its come with the findings, `src/lint/fix.zig`), the `#include`
  insertion point and spelling, the `;` position.

The server runs on one thread. It handles a single message at a time, and
diagnostics for changed buffers are computed once there is no more buffered
input. A burst of `didChange` notifications (fast typing) therefore triggers
one compile of the final text. This is a coalescing debounce, not a timer.

### Diagnostics via libtcc

`diagnostics.check` makes a fresh `TCCState` for each check. The steps:

1. Set the lib path to the extracted mc runtime (the same `-B` dir `mc build`
   uses, so system headers and `tccdefs.h` resolve) and an error callback.
2. Pass the document's own directory, `build.include_dirs`
   (resolved against the project root) and package include roots as include
   paths, and `build.defines`, plus `MC_TEST` so `TEST()` bodies compile
   (and get diagnostics) as they do under `mc test`.
3. Set `TCC_OUTPUT_OBJ` and call `tcc_compile_string` with
   `#line 1 "<path>"` prepended to the buffer. Nothing is linked and nothing
   is written to disk.

The libtcc API comes from the `tcc.c` unity build that is already linked into
`mc` (`tcc.c` includes `libtcc.c`), so no build change was needed. libtcc
guards its global parser state with an internal semaphore
(`CONFIG_TCC_SEMLOCK`, on by default), so compiles are serialized. The
server is single-threaded anyway.

Each message from tcc has the form `file:line: error|warning: text`. The line
is 1-based and tcc gives no column. The server converts it to a 0-based
`Diagnostic`. Severity is 1 (error) or 2 (warning), and `source` is `"mc"`.

**Ranges.** When the message names a token in quotes, and that token occurs
exactly once on the reported line, the range covers just that token: the
`X` of `... (got 'X')` (what tcc found where it expected something else),
otherwise the first `'X'` (`'foo' undeclared`,
`implicit declaration of function 'f'`, `include file 'x.h' not found`).
`'X' expected` without a `got` names a token that is missing, so it isn't
searched for. Comments and string literals on the line don't count as
occurrences; in a preprocessor line identifiers match as whole words.
Some messages quote C types, not tokens (`cannot convert 'char [4]' to
'double'`, `pointer type mismatch in comparison('int *' and 'double *')`,
`type mismatch in conditional expression (have ...)`,
`type 'int' does not match any association`); their quotes are never
searched for, so a one-word type such as `'int'` can't land on a
declaration's `int`. Two messages name no token but are about an
assignment, so the range comes from the line's tokens when the line holds
exactly one assignment (`=`, `+=`, `<<=`, ...) or increment (`++`, `--`):

| Message | Range |
| --- | --- |
| `assignment of read-only location` (warning) | the object written: `*a` in `*a = *b;`, `b` in `struct S b = a;`, `c` in `c++;` or `c += 2;`, `p->v[1]` in `p->v[1] = 0;` |
| `cannot convert 'T' to 'U'` (error) | the value: `buf` in `double d = buf;`, else (no assignment) the operand of the line's `return` |

Otherwise (no quoted token, not on the line, more than once, or no single
assignment) the range covers the trimmed text of the whole line.

**More than one error.** tcc stops at its first error: the error routine
`longjmp`s out of the parser, and this tinycc version has no option to
continue (`-Wno-error` only affects warnings; `nb_errors` merely counts).
So after an error the server compiles again with a copy of the buffer in
which the *function body* holding the error line is blanked: everything
between its `{` and `}` becomes spaces, newlines kept so line numbers don't
move. The prototype stays, so later calls still compile. It repeats until:

- 5 errors are collected;
- the extra passes have taken 100 ms (checked before each one, so the
  budget can be overshot by one pass);
- the error is not inside a top-level function body (a struct, a global,
  a header problem on an `#include` line, an unbalanced brace): blanking a
  declaration would make up errors wherever it is used, so the server
  stops instead;
- a pass finds nothing new.

A body is a `{` at file scope that follows a `)`, with no `=` earlier in
the statement (so compound literals don't count). That covers function
definitions and wrappers such as `TEST(name) {`; `extern "C" {` is
transparent. Warnings before the first error come back every pass and are
de-duplicated. A later pass reports nothing on the lines of a body it
blanked, braces included: those lines are blank, and on the brace lines it
could only add what blanking caused (`function might return no value`).

**Inactive regions.** After the compile, the server preprocesses the
document once more to find the lines that `#if`/`#ifdef`/`#ifndef`/`#elif`/
`#else` exclude, using tcc's own preprocessor with the same include paths,
defines, `MC_TEST` and predefined macros as the compile. The input is a
*probe* (`inactive.zig`):

- every preprocessor line is kept verbatim, so `#define`, `#undef`,
  `#include` and `#pragma push_macro` shape the macro table as in a real
  compile; `#error`, `#warning` and `#line` are blanked;
- everything else is blanked (spaces, newlines kept);
- right after each conditional directive the probe inserts
  `#warning mc-probe <k>` and a `#line` that restores the numbering.

libtcc runs it with `TCC_OUTPUT_PREPROCESS` and `-bench`, which makes tcc's
`-E` loop preprocess without printing anything (by default it would write
to stdout, which is the LSP pipe). Branches tcc skips never execute their
`#warning`, so the probes that are *not* reported mark the inactive
segments. A conditional directive nested in a skipped region (skipped on
both sides) is part of it; the directives that start and end a region are
not. If the run stops at an error (a missing header), only the segments
before the error line are trusted. `__TCC_PP__`, which tcc predefines only
in preprocess mode, is undefined first.

The probe's result depends only on the document's preprocessor lines (and
the headers and defines), so it is cached per document under a hash of
those lines: editing code doesn't re-run it, and moved lines are fine
because the result is kept per conditional, not per line. Any change to
another open document clears the cache (it may be a header). A header
edited outside the editor is noticed only when the document's
preprocessor lines change or it is reopened.

Each region is published as a hint with `DiagnosticTag.Unnecessary` from
column 0 of its first line to the end of its last, which VS Code renders
faded (there is no standard LSP inactive-region message, and this is what
several C servers do). Semantic tokens and inlay hints leave out
identifiers in these regions. A request that arrives between an edit and
its check uses the previous version's regions if the line count is
unchanged (typing within lines, so inactive code doesn't flash colored),
and none otherwise. The check then sends `workspace/semanticTokens/refresh`
and `workspace/inlayHint/refresh` (when the client supports them) if the
regions changed, or if a request went without them, so the editor asks
again. Folding already folds each `#if` branch.

Why tcc and not a `#if` evaluator in Zig: the answer depends on every macro
in effect at that point, and those come from tcc's predefined macros
(target, `_WIN32`, `__x86_64__`, ...), `tccdefs.h`, mc.toml defines and the
headers the document includes, which define and undefine macros
themselves (`tcc.h`'s `TCC_TARGET_*` logic, include guards, config
headers). An evaluator would have to reimplement include resolution, macro
expansion, `defined`, `__has_include` and tcc's predefines, and would drift
from what the compiler does. The probe reuses all of that and costs one
preprocess. A `-E` pass with line markers over the real buffer was the
other option, but `-E` writes to a `FILE*` that libtcc's API doesn't let
the caller set (it is stdout), and line markers only say which lines
produced tokens, so blank and comment lines inside branches would have to
be guessed.

**Cost**, on tcc's `tccgen.c` (9,000 lines; `tcc.h` pulls in `windows.h`;
Windows, release build), as the time from `didChange` to
`publishDiagnostics`: a clean compile takes about 27 ms. Re-running the
probe (a preprocessor line changed) adds about 18 ms. With errors injected
into separate functions: 1 error 48 ms (the second pass confirms there is
no other), 3 errors 85 ms, 6 injected errors 100 ms (capped at 5 errors,
5 passes). Before this, the same buffers took 23 to 30 ms with one error
reported.

**Warnings turned into errors** (`#pragma comment(option, "-Werror")` in
the file; the server passes no `-Werror` itself) are reported as errors,
and each one stops tcc like any error, so the next pass blanks that body
and continues: `assignment of read-only location` in two functions gives
two errors.

**What never shows up.** The server compiles to an object file
(`TCC_OUTPUT_OBJ`) and links nothing, so linker messages
(`linker symbol 'end' already defined`) never appear, and neither does
`thread-local storage not supported with -run`, which tcc raises only
when it loads a program into memory: `_Thread_local int x = 5;` and
`__thread` variables get no diagnostic, as `mc build` compiles them (see
[Run](run.md#thread-local-variables) for `mc run`).

**Problems inside headers** are attributed to the `#include` line in the open
document that pulled the header in (taken from tcc's
`In file included from` chain). The message is prefixed with
`In included file <header>:<line>:`. Messages with no usable location, such
as a bad `-D`, land on line 0.

### Lint findings

Each check also runs `mc lint`'s native checks on the buffer
(`lint_pkg.lintBuffer`, see [Lint](lint.md)) and publishes their findings
with tcc's diagnostics: source `mc lint`, `code` the check name
(`bugprone-macro-parentheses`), severity 2 (warning), or 1 when
`WarningsAsErrors` matches it, the range the token the finding points at.
The configuration is `mc lint`'s for the buffer's path (`.clang-tidy`,
`[lint]`), read on every check, so edits to either apply on the next
keystroke. `NOLINT` comments apply. Lines the inactive-region probe found
skipped get no findings, and uses there don't count, as in `mc lint`.
`clang-diagnostic-*` findings that come from tcc are not repeated: they
are the `mc` diagnostics (the editor compile runs without `-Wall`); the
native `clang-diagnostic-parentheses`, `-empty-body` and `-unused-*`
checks do publish as `mc lint`.

Cost: the checks run on the tokens the indexer already makes, with no
second compile. On `tccgen.c` (9.1k lines) they add about 30 ms to a
check, measured as `mc lint` against `mc lint --syntax-only` on the same
file; a typical file adds a few milliseconds. With
`MC_LINT_ENGINE=clang-tidy` the server publishes no lint findings.
Findings with a fix-it get a quick fix, and "fix all" applies them
together (see [Code actions](#code-actions)).

### Navigation via the C indexer

tcc compiles straight to code and keeps no source-level AST or locations
that navigation could use, so the server has its own indexer. It is not a C
parser and doesn't run the preprocessor. It is a tolerant scan for the
declarations that matter for navigation.

- **Tokenizer** (`ctoken.zig`): handles comments, string and character
  literals (with prefixes), and line continuations. A `#` that starts a line
  makes the whole logical line one directive token, so preprocessor lines
  never look like declarations.
- **Recognizer** (`csyntax.zig`): handles top-level statements, which end at
  a `;` or a balanced `{...}`. It finds:
  - functions, both prototypes and definitions, with their signature text;
  - globals (an `extern` global counts as a declaration);
  - struct, union and enum tags with bodies, their members (recursively)
    and enum constants;
  - typedefs, including function-pointer typedefs. `typedef struct {...} Name;`
    names the anonymous struct `Name`;
  - declarations whose type is a `typeof(...)`, `typeof_unqual(...)`
    (`__typeof__`, `__typeof_unqual__`, ...) or `_Atomic(...)` group, which
    is skipped like an attribute: `typeof_unqual(limit) counter;` declares
    `counter`, and inlay hints and signature help read
    `typeof_unqual(limit) a` as a parameter named `a`;
  - `#define` macros, both object-like and function-like;
  - `#include` lines.

  Each symbol also records its doc comment. That is the comment block
  directly above the declaration (a run of `//` lines or one `/* */` block,
  with at most one line break before the declaration), or else a comment
  that trails it on the same line. Syntax the recognizer doesn't know is
  skipped. `extern "C" {` wrappers are transparent. A specifier-like macro
  call such as `API(x) int f(void);` is skipped when its name is ALL_CAPS or
  starts with `__`.
- **Preprocessor conditionals are not evaluated.** Declarations in every
  `#if`/`#else` branch are indexed, so both variants of a conditionally
  declared function appear. The tradeoff is duplicates and code in disabled
  branches. In exchange the index doesn't depend on defines, and it never
  misses a declaration because of the configuration. Inside a `{...}` group,
  brace matching follows only the first branch. A function whose header
  differs per branch therefore still balances, but only its first variant is
  indexed.
- **Positions** are UTF-16 code units, as LSP requires. ASCII bytes and
  2- or 3-byte UTF-8 sequences count as one unit. 4-byte sequences count as
  two.

**Index and caching** (`index.zig`): nothing is indexed until the first
navigation request. Each file is parsed on demand and cached. An open buffer
is reused while its document `version` is unchanged, and it always takes
precedence over the disk copy. A file on disk is reused while its
modification time is unchanged; the time is checked at most every 2 seconds
per file, so completion doesn't stat every project file on each keystroke.
Edits made through `didChange` are therefore picked up on the next request,
and saved files within 2 seconds.

The project's files are:

- the `build.sources` files, using `mc build`'s pattern rules (default
  `src/**`), together with the `.h` files in the same directories;
- locked package sources;
- every `.h` under `build.include_dirs` and the package include roots.

The list is rediscovered at most every 2 seconds, and again after a
`didOpen`. The walk skips hidden directories, `build`, `bin`, `zig-out` and
`node_modules`.

**Definition and hover lookup**:

1. If the cursor follows `.` or `->`, only struct members match. After
   `struct`, `union` or `enum`, only tags match. Otherwise ordinary
   identifiers match. If nothing in the ordinary namespace matches, every
   kind is accepted.
2. Inside a function body, the server looks for a local declaration before
   the cursor, then a parameter. A local declaration is an identifier that
   has type-like words before it and is followed by `=`, `;`, `,` or `[`,
   or the name in a `(*name)` declarator (`int (*fp)(int a)`). A
   `typeof(...)`, `typeof_unqual(...)` (any spelling) or `_Atomic(...)`
   group counts as a type word, and `__attribute__((...))`/`_Alignas(...)`
   groups are skipped, so `typeof_unqual(limit) n = 0;` declares `n`.
   Block scopes are ignored, so the nearest earlier declaration with that
   name wins.
3. Next come the current file and the headers it includes, transitively,
   up to 64 headers. A quoted include is resolved against the including
   file's directory first. Both kinds then search `build.include_dirs`, the
   package include roots and the mc runtime's `include` directory (plus
   `include/winapi` on Windows, or `/usr/include` elsewhere).
4. If steps 2 and 3 found no definition, the server searches the rest of
   the project.

A definition always wins over a declaration. A call in `main.c` therefore
goes to the body in `lib.c`, not to the prototype in `lib.h`. When several
definitions match (for example, the same name in different `#if`
branches), all of them are returned. Hover uses the first target. If that
target has no doc comment, hover uses the doc comment of another match of
the same kind, which is usually the header prototype.

**Caps**: the server handles one message at a time. Navigation work runs only
when a request arrives and is cached, and diagnostics still run when the
input goes idle. Files over 2 MB are skipped. The project list stops at 5000
files. System (runtime) headers are reached only through `#include` lines and
are never listed by `workspace/symbol`.

### Completion

Completion runs on the same cached parses as navigation. The open buffer is
reparsed at most once per `version`, and completion never runs libtcc, so it
can answer every keystroke. What is offered depends on the text before the
cursor:

- **Identifiers**: the locals and parameters of the enclosing function
  (same scan as definition), then the current file, the headers it
  includes, the rest of the project, and tcc's keywords: every spelling in
  the pinned tcc's `tcctok.h` (C99, the C11 `_Alignas`, `_Atomic`,
  `_Generic`, `_Static_assert`, `_Thread_local`, ..., C23 `typeof` and
  `typeof_unqual`, and GNU spellings such as `__typeof_unqual__`,
  `__restrict` and `__thread`), plus `_Noreturn`. `restrict` is still a
  keyword (tcc parses and ignores it); `_Optional` is not, since upstream
  reverted it. `tests/test_toolchain.py` checks the list against
  `tcctok.h`. Macros, typedefs and enum constants are included; struct
  members and tags are not. Results are deduplicated by name: the nearest
  tier wins, and within a tier a definition beats a declaration. Inside
  `#if`, `#ifdef`, `#ifndef`, `#elif` and `#undef` lines only macros are
  offered.
- **Tags** after `struct`, `union` or `enum`: tag names of that kind.
- **Members** after `.` or `->`: the server walks back over the receiver
  (`a`, `a.b->c`, `a[i]`, `f()`) and takes the type from the base's
  declaration: a local, a parameter, a global, or a function's return type.
  It follows typedef chains (`typedef struct Node *NodeRef;`) and member
  types along the chain, ignoring pointers and array subscripts. Members of
  C11 anonymous structs/unions are included. If the type can't be resolved
  (a cast, `(*p).`, an anonymous struct variable), every member name in
  scope and in the project is offered instead, ranked last.
- **`#include "` / `<`**: `.h` files and subdirectories from the include
  search path. A quoted include lists the file's own directory first, then
  `build.include_dirs`, package include roots and the system headers; an
  angled one skips the file's directory. Typing `/` lists that
  subdirectory. A file item adds the closing `"`/`>` when the line doesn't
  have it yet.
- **Directives** after a `#` that starts a line: `define`, `include`, `if`,
  and the other directive names.

Nothing is offered inside comments, string literals and numbers. A trigger
character only counts in its own context: `>` that isn't part of `->`, or
`/` outside an `#include`, returns an empty list.

Candidates are filtered against the word before the cursor with the same
matcher as `workspace/symbol` (exact, prefix, substring, subsequence; case
insensitive). Prefix matches rank above fuzzy ones, then the tiers above
(locals, current file, headers, project, keywords), then the name. At most
200 items are returned, with `isIncomplete` set when the list was cut.

Each item has a `kind` (Function, Variable, Field, Struct, Enum,
EnumMember, Constant for object-like macros, TypeParameter for typedefs,
Keyword, File, Folder), `detail` (the one-line declaration), the doc
comment as Markdown `documentation` (from another declaration of the same
name if the chosen one has none, as hover does), and a `textEdit` that
replaces the typed word, computed from the buffer in UTF-16 columns. A
function or function-like macro inserts just its name, unless the client
advertises `snippetSupport`: then it inserts `name($1)`, or `name()` for a
`(void)` function, except when a `(` already follows the cursor.

### References and rename

References run on the same cached parses and never compile. The identifier
under the cursor is resolved first: a local or parameter (the local-scope
scan), else a file-scope symbol through the definition lookup, which also
fixes its name space (ordinary, tag or member). Keywords resolve to nothing.
Then every identifier token with that name is checked. Comments and string
literals are never tokens, so they never match. The rules:

- A **local** only matches inside its function, at tokens that resolve to
  the same declaration.
- An **ordinary symbol** (function, variable, typedef, macro, enum constant)
  matches tokens that don't follow `.`, `->`, `struct`, `union` or `enum`
  and aren't a member declaration. A token inside a function that has a
  local or parameter of the same name is shadowed and skipped.
- A **member** matches only after `.`/`->` (designated initializers
  included) and at member declarations. A **tag** matches only after
  `struct`/`union`/`enum`.
- Identifiers in preprocessor lines count: macro bodies, `#ifdef`, `#undef`,
  `#define` names. A function-like macro's own parameters don't, so a global
  named `count` doesn't match `#define TWICE(count) ...`.
- A `static` function or variable whose declarations are all in one `.c`
  file is searched in that file only.

Otherwise the search covers the project's files (the same list as
`workspace/symbol`), the open buffers, and the files that declare the
symbol. On tcc's own sources (357 files, 4.1 MB), with the index warm,
references to `vtop` (1086 occurrences) take about 30 ms and rename about
35 ms. The first request of a session also parses the whole project, about
0.9 s there.

`documentHighlight` is the same scan, limited to the current document.

**Rename** is built on references. It is refused, with a message, when:

- the cursor is on a keyword, or the name resolves to no declaration;
- any declaration of the symbol is outside the project: under the mc
  runtime's or the system's include directories (`printf`, macros from
  `<stdio.h>`), in a package cache, outside the `mc.toml` directory, or in a
  hidden directory such as `.mccache`;
- the new name isn't a C identifier (ASCII letters, digits and `_`, not
  starting with a digit) or is a keyword (C23 and common extensions such as
  `bool`, `typeof`, `asm`);
- the new name clashes: for a local, it already appears in the function; for
  a file-scope symbol, a symbol of the same name space with that name is
  declared in the searched files (for a member, in the same struct); or a
  local of that name would hide one of the renamed uses.

### Signature help

The server walks back from the cursor over the tokens to the innermost
unclosed `(` whose previous token is a name. Nested brackets are skipped
whole, and commas are counted only at the call's own level, which gives the
active argument. Parentheses that aren't calls (`(a + b)`, `if (`,
`sizeof(`) are stepped out of, so `f(a, (b + |` still finds `f`. The walk
stops at a `;` or an unclosed `{`, and nothing is shown inside comments or
preprocessor lines.

The callee is looked up like definition. Its declaration is split at the
top-level commas of its parameter list, so function-pointer parameters
(`int (*cmp)(const void *, const void *)`) stay whole and `(void)` has no
parameters. Calls through a function-pointer variable or member use the
pointer's declared parameter list. A function-like macro shows as
`NAME(a, b)`. Arguments past a `...` highlight the `...`.

### Semantic tokens

Semantic tokens run on the cached parse and never compile. Each request
builds a name table from the document and the headers it includes, by C
name space: ordinary names, macros, tags and members, the first
declaration of a name winning (the document first, then its headers in
include order). That is the translation unit as tcc sees it: a C name has
to be declared there before it is used, so, unlike definition, the rest of
the project is not searched. Then every identifier token, and the
identifiers inside preprocessor lines, is classified:

1. A declaration in this file (the recognizer's symbols, including struct
   members and enum constants) gets its kind plus `declaration`, and
   `definition` when it is one (a function body, a non-`extern` variable,
   an aggregate with a body, a typedef, a macro).
2. After `.` or `->`: `property`. After `struct`/`union`: `struct`, after
   `enum`: `enum`, even when nothing declares the tag.
3. Inside a function definition, a forward pass tracks the parameters and
   the locals declared so far (the local-scope scan's rules), so a local
   or parameter shadows a global of the same name. Parameter names in
   prototypes are `parameter` + `declaration`.
4. Otherwise a macro, then a function, variable, typedef or enum constant,
   then a member name (as definition falls back to any name space). A
   function-like macro only counts when a `(` follows, so
   `#define max(a, b) ...` next to a function `max` colors `max(1, 2)` as
   the macro and `&max` as the function.

The `typeof` family (`typeof`, `__typeof`, `__typeof__`, `typeof_unqual`,
`__typeof_unqual__`) is classified `keyword`: editors' C grammars predate
C23's `typeof_unqual` and often miss the GNU spellings, so the server
colors all five, in code and in `#define` bodies. A local or parameter
declared `typeof_unqual(...) x` is never `readonly`, whatever the
qualifiers inside the parentheses (`typeof(const int) x` is).

In a `#define` line the macro name is a `macro` declaration, its
parameters are `parameter`s (also where the body uses them) and the rest of
the body is classified with step 4. Names after `#ifdef`, `#ifndef`,
`#undef` and `defined` are `macro`s, and so are known macros in `#if` and
`#elif`; nothing in `#include`, `#pragma` or `#error` lines is.

Modifiers: `static` for `static` functions and variables (locals too),
`readonly` for objects that are themselves `const` (`const int n`,
`char *const p`, not `const char *p`) and for enum constants,
`defaultLibrary` for names declared under the system include directories
(the mc runtime's `include`, `/usr/include`).

`range` classifies only the identifiers that start in the range, but starts
its walk at the function around the range so the locals declared above it
are known. `full/delta` keeps the last `full` result per document and
answers with a single edit (common prefix and suffix kept).

On tcc's `tccgen.c` (9,000 lines, 267 KB, 14,300 tokens; Windows, the
release build), measured as round trips from a client: the first
`semanticTokens/full` takes about 60 ms, because it parses the 60-odd
headers `tcc.h` pulls in (`windows.h` included). After that `full` and
`full/delta` take 21 to 25 ms, `range` over 60 lines 16 ms, and
`foldingRange` under 1 ms. Most of the cost of a warm request is building
the name table (the include walk and hashing the headers' symbols), about
15 ms of it.

### Inlay hints

`textDocument/inlayHint` shows the parameter name before each argument of
a call inside a function body, using the same name table as semantic
tokens (locals first, so calls through a function-pointer local get hints
too, and members for `s.cb(1, 2)`). The callee's declaration is split by
the signature-help code, and the name is the declarator's identifier
(`const char *fmt` is `fmt`, `int (*cmp)(...)` is `cmp`). If the first
declaration found leaves the parameters unnamed (`int add(int, int);`),
another declaration of the function that names them is used. Leading and
trailing underscores are dropped, so the Windows CRT's
`memcpy(void *_Dst, ...)` shows `Dst:`.

No hint is shown:

- for a function with a single parameter (a variadic `...` doesn't count,
  so `printf` gets none),
- for the arguments that fill a variadic `...`,
- for unnamed parameters,
- when the argument is a name, optionally behind `&` or `*` and through
  `.`/`->`, that equals or ends with the parameter name, ignoring case
  (`len`, `&len`, `s->len` and `buf_len` for `len`),
- when a comment sits right before the argument (`f(/*len=*/ 3)`),
- for function-like macros and for declarations inside a body
  (`int f(int a);`).

Hints are computed for the requested range only. On `tccgen.c` a 60-line
range takes about 16 ms and the whole file (920 hints) about 19 ms.

### Folding and selection ranges

Both come straight from the token list and take under a millisecond on
`tccgen.c` (1,250 folds). Braces are matched with a stack, so a `{` that
only one `#if` branch closes leaves an outer fold open-ended instead of
failing. `#if` regions fold each branch from its directive to the line
before the next `#elif`, `#else` or `#endif`. A run of `//` comments folds
when each starts its own line on consecutive lines; `#include` runs need
consecutive lines too.

Selection ranges grow in strictly nested steps. There is no statement or
expression level between a token and its enclosing brackets (the indexer
has no expression parser).

### Formatting

`textDocument/formatting` and `rangeFormatting` format the text of the open
buffer, unsaved edits included, never the file on disk, with the formatter
and the style `mc fmt` uses for the document's path (`[fmt]` in `mc.toml`
over the nearest `.clang-format`, else mc's default; see
[Format](fmt.md#style-resolution)), read again on every request, so
`mc.toml` edits apply at once. A range request (1-based lines; a range
ending at column 0 of a line stops at the line before) reformats only the
lines in the range; the rest keep their text.

The output is compared with the buffer line by line, line breaks included
(so a CRLF buffer stays CRLF, and a line-ending change is an edit): lines
that are equal at the start and end are skipped, the rest is diffed
(longest common subsequence) and every run of changed lines becomes one
`TextEdit` from the start of its first line to the start of the line after
it. If the part left after skipping is over about 4 million line pairs
(roughly 2,000 changed lines against 2,000), it is one edit instead. An
already formatted buffer gets `[]`.

The formatter is built in, so formatting is always offered. If its safety
check fails (the output would change the code's tokens), the request gets a
`RequestFailed` (-32803) error and the buffer is left alone. Formatting runs
only when requested, on the server's one thread: diagnostics for edits that
arrive meanwhile are published after it.

With `MC_FMT_ENGINE=clang-format` in the server's environment, it pipes the
buffer into clang-format instead (`--assume-filename=<path>`, `--lines` for
a range, the same resolved style). clang-format is then found once, at
startup, the way `mc fmt` finds it (on `PATH`, then `.tools/` or
`vendor/tools/` next to `mc` or up to four directories above it); without
it, the formatting capabilities are left out and a request sent anyway gets
`RequestFailed`. A clang-format run is killed after 5 s; a run that fails
answers with `RequestFailed` and clang-format's first error line.

`textDocument/onTypeFormatting` is not implemented.

### Code actions

`textDocument/codeAction` returns quick fixes (`kind: "quickfix"`) for the
diagnostics the client passes in `context.diagnostics`: those of source
`mc` matched by message, those of source `mc lint` by check (`code`) and
position. Diagnostics with another `source` are skipped, and quick fixes
are left out when `context.only` lists neither `quickfix` nor a parent of
it. Nothing is compiled: the fixes come from the buffer and the index.

- **Add `#include "hdr.h"`** for `'X' undeclared` (an unknown identifier or
  type name) and `implicit declaration of function 'X'`. Offered for each
  project header (`.h`, not a system header) that declares `X` as a
  function, variable, typedef, macro or enum constant, isn't already
  included by the document directly or through another header, and can be
  reached by a quoted include: the spelling is the path relative to the
  document's directory or to an `include_dirs` entry (package include roots
  included), the shortest one. At most 5 per name; `isPreferred` when
  there is just one. Two diagnostics about one name share one action. The
  line goes after the last `#include` that isn't inside an `#if` block (an
  include guard doesn't count); without one, after the include guard or
  `#pragma once`, else before the first line of code. It uses the
  document's line breaks.
- **Insert missing `';'`** for `';' expected (got "X")`. tcc reports it at
  the token after the gap (often the next line), so the `;` goes right
  after the token before `X`. Not offered when the diagnostic's range
  doesn't start at `X` (it couldn't be narrowed), or the token before is
  already `;`, `{`, `,`, `(` or `[`.

The edit is a `WorkspaceEdit` with `documentChanges` (and the buffer's
version) when the client supports them, else `changes`, as for rename.

- **`mc lint` fix-its**: the buffer is linted again (native checks only,
  with the last inactive regions, a few milliseconds) and each fix of the
  finding at the diagnostic's position becomes an action with the fix's
  title ("Add braces", "Remove 'else' after 'return'", "Enclose the macro
  argument in parentheses", ...). `isPreferred` unless the fix guesses at
  the intent (removing a suspicious `;`) or is one of two alternatives
  (`clang-diagnostic-parentheses`: "Place parentheses around the
  assignment" or "Use '=='", clang's two notes). Which checks have fix-its
  and what they change: [Lint](lint.md#fix-its).
- **Fix all mc lint findings** (`kind: "source.fixAll.mc-lint"`): every
  fix `mc lint --fix` would apply to the buffer, in one edit (fixes that
  overlap an earlier one are left for the next run). Returned when
  `context.only` asks for it (`source`, `source.fixAll`), as
  `editor.codeActionsOnSave` does, and alongside the quick fixes of an
  `mc lint` diagnostic. The capability lists the kind, so clients can
  offer it on save:

  ```json
  "editor.codeActionsOnSave": { "source.fixAll.mc-lint": "explicit" }
  ```

## Limitations

- **Errors past the first** are found only inside function bodies, at
  most one per function and 5 in all, within the 100 ms budget (see
  above). An error in a declaration outside a function ends the search,
  and so does a body whose braces differ between `#if` branches. Blanking
  a body can, rarely, change later diagnostics in a way a real compile
  wouldn't: a function first called (implicitly declared) inside the
  blanked body warns again at its next call.
- **Columns are approximate.** tcc reports none; a range is narrowed only
  when the message quotes a token that occurs once on the line, or for the
  two assignment messages above when the line has one assignment. The error
  is often reported on the token *after* the mistake: a missing `;` is
  reported at the next token, often on the next line.
- Inactive regions: when the probe stops at an error (a missing header),
  regions after it are not reported. Regions of a header that changed on
  disk outside the editor are only re-evaluated when the document's own
  preprocessor lines change or it is reopened.
- Only tcc's default warnings are on; `-Wall` is not passed, matching
  `mc build`.
- Quoted includes are resolved by adding the document's directory as a
  normal include path. Because of that, `<x.h>` also finds headers that sit
  next to the file.
- Unsaved buffers that aren't `file:` URIs (`untitled:`) compile without a
  directory of their own.
- Each document is checked on its own. Other open buffers are not used as
  header overrides, so an unsaved edit to a header is not seen by the files
  that include it until it is saved.
- Definition and hover work on names, not types. `p->x` finds every member
  named `x` in the searched files, not just the members of `p`'s struct
  (completion does resolve `p`'s type). Macro expansion isn't followed: a
  name declared via a macro (`DECLARE(foo)`) is not found, but the macro
  itself is.
- Completion resolves receiver types from declaration text only: no casts,
  `(*p).x`, expressions, `typeof`, or members whose type comes from a
  macro. Those fall back to all member names. Locals declared in sibling
  blocks that have closed are still offered (see the local-scope scan
  below).
- Completion items never carry `additionalTextEdits` (no automatic
  `#include` insertion for project symbols from headers that aren't
  included yet); the "Add #include" quick fix does it after the fact.
- "Add #include" only knows project and package headers: a C library
  function such as `printf` gets no fix, since system headers are only
  indexed when something includes them.
- Formatting needs clang-format (see above) and replaces whole lines; the
  editor's tab size and spaces settings don't apply.
- The local-scope scan ignores block nesting: the nearest earlier
  declaration of the name in the function wins, even one in a sibling block
  that has already closed.
- Old-style K&R parameter declarations are not recognized.
- Only the first `#if` branch of a function whose braces differ per branch
  is indexed (see above).
- References and rename are name-based. Every member named `x` matches
  `p->x` whatever `p`'s type, and two unrelated non-`static` symbols with
  the same name in different files count as one symbol. A name produced by
  macro expansion or token pasting (`DECLARE(foo)`, `a##b`) is not seen.
- Rename computes edits for files that aren't open from their saved
  contents (the client applies them).
- Semantic tokens are name-based like the rest: every member named `x` is
  a `property` wherever it is accessed, and a name the recognizer doesn't
  declare (one made by a macro, `DECLARE(foo)`) is left unclassified.
  The name table is built from every `#if` branch (inactive regions are
  only left out of the result), so when two headers or branches declare
  the same name differently the first one wins.
- The local-scope scan treats `a * b;` as a declaration of `b`, so it is
  colored as a local.
- Signature help shows one signature (the first definition found; C has
  no overloads). An object-like macro that aliases a function
  (`#define f real_f`) is not followed, and neither are calls through
  `(*fp)(...)` or casts.

## Not yet supported

Features a full C language server offers that `mc lsp` still lacks:

- **Call hierarchy** (incoming calls from the references scan).
- **Type-aware navigation**: resolve `p->x` by `p`'s type for definition,
  hover and references, as completion already does.
- **Exact columns, and more than one error per function or outside
  function bodies.** The re-compile workaround and token narrowing above
  cover the common cases; the rest needs error recovery and column
  tracking in tcc itself.
- `textDocument/typeDefinition`, `implementation`-style jumps between a
  prototype and its definition, and `documentLink` for `#include` lines.
