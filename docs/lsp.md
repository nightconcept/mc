# Language server

`mc lsp` is a language server built into `mc`. It speaks LSP over stdio and
needs no external tools: diagnostics come from the same TinyCC that `mc build`
uses, linked in-process as libtcc, and navigation (symbols, go to definition,
hover) comes from a small C indexer written in Zig.

```sh
mc lsp            # native server (default)
mc lsp --clangd   # legacy clangd bridge (needs clangd on PATH or in .tools/)
```

`--stdio` is accepted and ignored (stdio is the only transport). Point an
editor's generic LSP client at `mc lsp` for C files; the server finds the
project by walking up from its working directory to the nearest `mc.toml`.

## Supported methods

| Method | Notes |
| --- | --- |
| `initialize` / `initialized` | Advertises `textDocumentSync` (open/close, full), `positionEncoding: utf-16` and the four navigation providers below. |
| `shutdown` / `exit` | Exit code 0 after `shutdown`, 1 if `exit` comes first or stdin closes before `exit`. |
| `textDocument/didOpen` | Stores the buffer and publishes diagnostics. |
| `textDocument/didChange` | Full-text sync only (the last change's `text` wins). |
| `textDocument/didClose` | Drops the buffer and publishes an empty list so the problems clear. |
| `textDocument/publishDiagnostics` | Sent by the server after open/change, with the document `version`. |
| `textDocument/documentSymbol` | Hierarchical `DocumentSymbol[]`: functions, globals, typedefs, macros, struct/union/enum tags with their members and enum constants as children. `detail` is the one-line declaration. |
| `workspace/symbol` | `SymbolInformation[]` over the project's files (see below), matched case-insensitively by exact name, prefix, substring, then subsequence; at most 500 results. A function or global with a definition is listed once, at the definition. |
| `textDocument/definition` | `Location[]` for the identifier under the cursor (see the lookup order below), or the header itself on an `#include` line. `null` when nothing matches. |
| `textDocument/hover` | Markdown: a `c` code block with the declaration (whole body for structs/enums, full text for macros), then its doc comment. Same lookup as definition. |

Requests that arrive before `initialize` get `ServerNotInitialized` (-32002);
requests after `shutdown` get `InvalidRequest` (-32600). Other requests get
`MethodNotFound` (-32601). Notifications the server doesn't handle, including
`$/cancelRequest` and `$/setTrace`, are ignored. Invalid JSON gets a
`ParseError` (-32700) response. A broken `Content-Length` header ends the
session because the stream can't be resynchronized.

## Architecture

All code lives in `src/lsp/`:

- `lsp.zig`: entry point, argument parsing (`--clangd`), and building the
  compile options from the project config.
- `project.zig`: finds the `mc.toml` root and reads `[build]`
  (`include_dirs`, `defines`, `sources`) plus the include roots and sources of
  locked URL packages (`src/packages`). Both the native server and the clangd
  bridge use it.
- `jsonrpc.zig`: `Content-Length` framing and response/notification writers.
- `server.zig`: lifecycle state machine, request/notification dispatch,
  document sync, and publishing diagnostics.
- `documents.zig`: open buffers, keyed by the client's URI string.
- `uri.zig`: `file://` URI ⇄ native path conversion. It handles percent
  encoding, Windows drive letters (`file:///d%3A/...` becomes `D:\...`) and
  UNC hosts.
- `diagnostics.zig`: runs libtcc and parses its messages.
- `ctoken.zig`: C tokenizer for the indexer, and offset ⇄ LSP position
  conversion.
- `csyntax.zig`: declaration recognizer (symbols, includes, doc comments,
  the local-scope scan).
- `index.zig`: the cached per-file index, project file discovery, include
  resolution and the definition lookup.
- `clangd.zig`: the legacy bridge. It writes `.mccache/compile_commands.json`
  and proxies stdio to clangd.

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
   paths, and `build.defines`.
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
`Diagnostic` whose range covers the trimmed text of that whole line. Severity
is 1 (error) or 2 (warning), and `source` is `"mc"`.

**Problems inside headers** are attributed to the `#include` line in the open
document that pulled the header in (taken from tcc's
`In file included from` chain). The message is prefixed with
`In included file <header>:<line>:`. Messages with no usable location, such
as a bad `-D`, land on line 0.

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
modification time is unchanged. Edits made through `didChange` are therefore
picked up on the next request, as are saved files.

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
   has type-like words before it and is followed by `=`, `;`, `,` or `[`.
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

## Limitations

- **One error per compile.** tcc stops at the first error, so a buffer with
  several errors shows them one at a time. Warnings that come before the
  first error are all reported.
- **No columns.** Ranges cover the whole line. The error is often reported
  on the token *after* the mistake. For example, a missing `;` is reported on
  the next line.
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
- `[lsp] clangd_args` in `mc.toml` only applies to `--clangd`.
- Navigation works on names, not types. `p->x` finds every member named `x`
  in the searched files, not just the members of `p`'s struct. Macro
  expansion isn't followed: a name declared via a macro (`DECLARE(foo)`) is
  not found, but the macro itself is.
- The local-scope scan ignores block nesting: the nearest earlier
  declaration of the name in the function wins, even one in a sibling block
  that has already closed.
- Old-style K&R parameter declarations are not recognized.
- Only the first `#if` branch of a function whose braces differ per branch
  is indexed (see above).

## Next: Phase 4 (completion)

`textDocument/completion` can reuse the index:

- **Identifiers in scope**: `Index.lookup` already walks the current file,
  its includes and the project. A prefix variant of `collect` over the same
  views, plus the locals and parameters from `csyntax.File.findLocal`'s scan,
  gives the candidates.
- **Members after `.`/`->`**: the index has every aggregate's fields (as
  children through `Symbol.parent`), but the receiver's type is not known.
  The cheapest useful step is to find the receiver's declaration (local,
  parameter or global signature) and take the `struct X`/typedef name from
  it.
- **`#include` names**: list files under the same directories
  `Index.resolveInclude` searches.

Completion fires on every keystroke. Keep it off the diagnostics path: the
cached parse of the open buffer is keyed by version, so it is reparsed at
most once per edit.
