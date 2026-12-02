# ModC (mc) for VS Code

Editor support for [mc](https://github.com/nightconcept/mc), the single-executable
C toolchain:

- Starts `mc lsp` for C files in folders that contain `mc.toml`.
- `mc: Build`, `mc: Run` (builds and runs the `mc.toml` project in memory
  with `mc run`), `mc: Run Current File`, `mc: Test`, `mc: Init Project` and
  `mc: Restart Language Server` commands.
- `mc` tasks (`Tasks: Run Task` → `mc`) with a `$mc` problem matcher for
  `file:line: error|warning: message` output; the test task also uses
  `$mc-test`, which reports failed `EXPECT_*`/`ASSERT_*` checks and crashes.
- `mc.toml` validation and completion through a JSON schema, when the
  [Even Better TOML](https://marketplace.visualstudio.com/items?itemName=tamasfe.even-better-toml)
  extension is installed.

## Settings

| Setting | Default | Meaning |
| --- | --- | --- |
| `mc.path` | `mc` | `mc` executable; bare names are looked up on `PATH` (`mc.exe` on Windows) |
| `mc.lsp.enabled` | `true` | Start `mc lsp` for C files |
| `mc.lsp.args` | `[]` | Extra arguments after `mc lsp` |
| `mc.trace.server` | `off` | Log LSP traffic to the `mc` output channel |

See [docs/editors.md](https://github.com/nightconcept/mc/blob/main/docs/editors.md)
for installation, conflicts with the Microsoft C/C++ and clangd extensions,
and other editors.
