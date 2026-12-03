# ModC (mc) for VS Code

Editor support for [mc](https://github.com/nightconcept/mc), the single-executable
C toolchain:

- Starts one `mc lsp` per `mc.toml` project, across all folders of a
  multi-root workspace, when a C file in that project first opens. With
  nested projects the innermost `mc.toml` owns a file.
- `mc: Build`, `mc: Run` (builds and runs the `mc.toml` project in memory
  with `mc run`), `mc: Run Current File`, `mc: Test`, `mc: Init Project`,
  `mc: Restart Language Server` (all servers, or just the active file's) and
  `mc: Show Commands`. Build/Run/Test act on the active editor's project.
- A status bar item with the active project and the mc version; click it
  for the mc commands.
- `mc` tasks (`Tasks: Run Task` → `mc`), per project, with a `$mc` problem
  matcher for `file:line: error|warning: message` output; the test task also
  uses `$mc-test`, which reports failed `EXPECT_*`/`ASSERT_*` checks and
  crashes. Relative paths resolve against the project, not the workspace
  folder. A `$mc-lint` matcher reads `mc lint` output (clang-tidy's format)
  with the check name as the problem's code, for a shell task running
  `mc lint`.
- `mc lint` findings with their fix-its as quick fixes, and **Fix all mc
  lint findings** (`source.fixAll.mc-lint`), which
  `"editor.codeActionsOnSave": { "source.fixAll.mc-lint": "explicit" }`
  runs on save.
- `mc.toml` validation and completion through a JSON schema, when the
  [Even Better TOML](https://marketplace.visualstudio.com/items?itemName=tamasfe.even-better-toml)
  extension is installed.

## Settings

| Setting | Default | Meaning |
| --- | --- | --- |
| `mc.path` | `mc` | `mc` executable; bare names are looked up on `PATH` (`mc.exe` on Windows) |
| `mc.lsp.enabled` | `true` | Start `mc lsp` (one per project) for C files |
| `mc.lsp.args` | `[]` | Extra arguments after `mc lsp` |
| `mc.trace.server` | `off` | Log LSP traffic to the `mc` output channel |

See [docs/editors.md](https://github.com/nightconcept/mc/blob/main/docs/editors.md)
for installation, conflicts with the Microsoft C/C++ and clangd extensions,
and other editors.

## License

MIT OR Apache-2.0 (see `LICENSE`). The bundled npm packages' licenses are in
`THIRD_PARTY_NOTICES.txt`; after changing dependencies, run `npm run bundle`
and `npm run notices` (`npm run check-notices` fails if it is stale).
