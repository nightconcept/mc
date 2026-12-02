# Conventions

## Commits

Follow [Conventional Commits](https://www.conventionalcommits.org/):
`feat:`, `fix:`, `docs:`, `refactor:`, `test:`, `chore:`, `style:`.

Keep TinyCC updates (`just update-tinycc`) as their own commit, separate
from `mc`-side changes — the two evolve independently and are easier to
review/bisect apart.

## Code style

- Match surrounding code; avoid unrelated formatting changes in the same
  diff as a functional change.
- Zig sources are formatted with `just fmt` (see `docs/fmt.md` for the
  distinction from `mc fmt`, which formats target C/H files).
- C sources under test fixtures/examples follow the `mc fmt` default style
  (LLVM-based, 120 columns, 4-space indent) unless a local `.clang-format`
  says otherwise.

## CLI help and errors

Every `mc` command's help lives in `src/cli/help.zig` (`commands`), which
renders all of it, so a new command or flag is added there:

- `mc`, `mc help`, `mc -h`/`--help` print the grouped command list to
  stdout and exit 0.
- `mc <command> -h`/`--help` and `mc help <command>` print `Usage:` lines,
  a description, an `Options:` table (always ending in `-h, --help`), and
  2-4 `Examples:`, to stdout, exit 0. The flag is mc's anywhere before
  `--`; for `mc run`/`mc file.c`, only before the source file (what follows
  is the program's). `mc tcc --help` is tcc's own help.
- A usage error (unknown flag, missing/extra/malformed argument) is
  `help.usageError`: `mc <command>: <message>` then
  `Run 'mc <command> --help' for usage.` on stderr, exit 2.
- `mc <word>` where the word is not a command and does not look like a file
  (no `.`, `/`, `\`, not an existing file) is `mc: unknown command`, with
  `Did you mean 'mc <command>'?` when it is one or two edits away.
- Exit codes: 0 success, 1 the command ran and failed (compile error, test
  failure, lint issue, missing `mc.toml`), 2 usage error. `mc run` exits
  with the program's own code.
- Terminal output always goes through the shared helper in
  `src/stdio/stdio.zig` (`stdio.stdout(io, &buf)`, `stdio.stderr(io, &buf)`,
  `stdio.stdin(io, &buf)`), never `std.Io.File.stdout()/stderr().writer(...)`.
  Its writers stream from the current offset; a positional `.writer` starts
  at offset 0 and, when the stream is redirected to a file (`2> err.txt`,
  `>> log`), overwrites what tcc, a child or an earlier writer put there.
  `tests/test_toolchain.py` checks the sources for direct use.

## Change impact

A change is finished only when every part of mc it touches is brought along
in the same piece of work, without waiting to be asked. Before calling
something done, check the parts below that it can reach:

- **CLI** (commands, flags, messages): `src/cli/help.zig` help text, usage
  errors, README and `docs/*.md` usage blocks, toolchain tests.
- **`mc.toml` keys**: the VS Code schema (`editors/vscode/schemas/mc.schema.json`),
  `src/cli/examples/mc.toml`, docs, the language server's project loading.
- **Compiler behaviour or TinyCC updates**: the language server
  (diagnostics, keywords, indexing), the native formatter's lexer, `mc run`/
  `mc test` (in-memory) vs `mc build`, the runtime — follow the checklist in
  [Updating TinyCC](tinycc-updates.md).
- **Language server capabilities**: the VS Code extension (middleware,
  settings) and editor docs.
- **Runtime files or headers**: clean-room rules ([record](cleanroom/runtime/README.md)),
  `docs/licensing.md`, `scripts/notices.py`.
- **Anything user-visible**: docs, ROADMAP/TASKS log line, and the report.

## Testing discipline

Run the smallest relevant test suite before committing — see
`docs/testing.md`. Legacy tests always gate before toolchain tests;
`just test` enforces that order.

## Branch workflow

`main` is the only integration branch. Start every change from current `main`
on a short-lived topic branch such as `feat/format-rules` or `fix/windows-lib`.
Make conventional commits, run the smallest relevant local check, then open a
pull request to `main`.

The pull request must pass the required Linux, macOS, and Windows CI checks
before it merges. Do not push directly to `main`. Delete the topic branch after
the pull request merges.

## Tool pins

Toolchain versions (`zig`, `python`, `just`, `lefthook`) are pinned in
`mise.toml`. Update pins deliberately, not as a side effect of an
unrelated change.
