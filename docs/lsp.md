# Language server

`mc lsp` is a language server built into `mc`. It speaks LSP over stdio and
needs no external tools: diagnostics come from the same TinyCC that `mc build`
uses, linked in-process as libtcc.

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
| `initialize` / `initialized` | Advertises only `textDocumentSync` (open/close, full) and `positionEncoding: utf-16`. |
| `shutdown` / `exit` | Exit code 0 after `shutdown`, 1 if `exit` comes first or stdin closes before `exit`. |
| `textDocument/didOpen` | Stores the buffer and publishes diagnostics. |
| `textDocument/didChange` | Full-text sync only (the last change's `text` wins). |
| `textDocument/didClose` | Drops the buffer and publishes an empty list so the problems clear. |
| `textDocument/publishDiagnostics` | Sent by the server after open/change, with the document `version`. |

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
- `project.zig`: finds the `mc.toml` root and reads `[build]` (`c_standard`,
  `include_dirs`, `defines`, `sources`) plus the include roots and sources of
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
2. Pass `-std=<c_standard>`, the document's own directory, `build.include_dirs`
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

## Next: Phase 3 (navigation)

Add each feature as a capability in `server.zig`'s `InitializeResult` and as a
case in `dispatchRequest`. Put the indexer in its own file (for example
`src/lsp/index.zig`) that reads `documents.Store` buffers. Use
`uri.fromPath` to build `Location` URIs for files that are not open.
