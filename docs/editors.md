# Editors

`mc lsp` is a standard Language Server Protocol server over stdio: any LSP
client can run it. It must be started inside a project (it walks up from its
working directory to the nearest `mc.toml`), so point the client's root /
working directory at the folder that contains `mc.toml`.

## VS Code

The extension lives in `editors/vscode/` (TypeScript, bundled with esbuild).
It is not on the Marketplace yet; CI builds a `.vsix` on Linux and uploads it
as the `mc-vscode` workflow artifact.

### Install from a .vsix

```sh
just vscode-package            # or: cd editors/vscode && npm ci && npm run package
code --install-extension editors/vscode/modc-0.1.0.vsix
```

Or in VS Code: Extensions view → `...` → **Install from VSIX...**.

### What it does

- Activates when the workspace contains an `mc.toml` (and checks again when
  a C file opens). Starts `mc lsp` for `c` documents, plus `*.h` files that
  VS Code labels C++ (its default). If you would rather VS Code treat headers
  as C everywhere, add `"files.associations": { "*.h": "c" }`.
- Commands (`Ctrl+Shift+P`, prefix `mc:`): **Build** (`mc build`), **Run**
  (project-mode `mc run`: builds the `mc.toml` project in memory and runs it
  in the task terminal, where it can read input; without an `mc.toml` it
  runs the active C file), **Run Current File** (`mc run <active file>`,
  ignoring `mc.toml`), **Test** (`mc test`), **Init Project** (`mc init`, or
  `mc init --package <git-url>`) and **Restart Language Server**.
- Tasks of type `mc` (**Tasks: Run Task** → `mc`), with the `$mc` problem
  matcher for `file:line: error: msg` / `file:line: warning: msg` output.
  The test task adds `$mc-test`, which turns `mc test`'s failed checks
  (`file:line: EXPECT_EQ(...)`) and crash locations into problems.
  In `tasks.json`:

  ```json
  {
    "version": "2.0.0",
    "tasks": [
      { "type": "mc", "command": "build", "args": ["--locked"], "problemMatcher": ["$mc"] },
      { "type": "mc", "command": "run", "args": ["arg1"] },
      { "type": "mc", "command": "run", "output": "server", "args": ["--port", "8080"] },
      { "type": "mc", "command": "run", "file": "${file}" },
      { "type": "mc", "command": "test", "args": ["--timeout", "30"] }
    ]
  }
  ```

  `run` without `file` runs the project (`mc run [output] -- args`; set
  `output` when `build.outputs` has several); with `file` it runs that one
  file. Either way `args` go to the program after `--`. `cwd` overrides the
  folder mc runs in (default: the folder containing `mc.toml`).
- `mc.toml` completion and validation through a JSON schema
  (`editors/vscode/schemas/mc.schema.json`), contributed via the
  `tomlValidation` point of the
  [Even Better TOML](https://marketplace.visualstudio.com/items?itemName=tamasfe.even-better-toml)
  extension, which must be installed for it. Even Better TOML loads the schema
  from its URL on `main`, so it needs network access the first time.

### Settings

| Setting | Default | Meaning |
| --- | --- | --- |
| `mc.path` | `mc` | `mc` executable. A bare name is looked up on `PATH` (`mc.exe` on Windows); a relative path resolves against the workspace folder; `~` expands to home. |
| `mc.lsp.enabled` | `true` | Start `mc lsp`. Turn off to leave C features to another extension. |
| `mc.lsp.args` | `[]` | Extra arguments after `mc lsp`. |
| `mc.trace.server` | `off` | Log LSP traffic (`messages`/`verbose`) to the `mc` output channel. |

If `mc` cannot be found, the extension shows an error with an **Open
Settings** button; fix `mc.path` (or `PATH`) and run **mc: Restart Language
Server**.

### Microsoft C/C++ and clangd extensions

`mc lsp` provides the same features as the Microsoft C/C++ (`ms-vscode.cpptools`)
and clangd (`llvm-vs-code-extensions.vscode-clangd`) extensions, so running
them together gives duplicate diagnostics, completions and hovers. The mc
extension does not disable them; it shows a one-time notice instead. Pick one
per workspace:

- keep mc: disable the other extension for the workspace (Extensions view →
  **Disable (Workspace)**), or for C/C++ set
  `"C_Cpp.intelliSenseEngine": "disabled"`;
- keep the other extension: set `"mc.lsp.enabled": false` (mc tasks,
  commands and the `mc.toml` schema keep working).

### Developing the extension

```sh
cd editors/vscode
npm ci
npm run build      # tsc --noEmit + esbuild bundle into dist/
npm test           # node:test unit tests for the pure helpers
npm run package    # modc-<version>.vsix via @vscode/vsce
```

From the repo root, `just vscode-build` and `just vscode-package` wrap the
same steps. Press F5 with `editors/vscode` open to launch an Extension
Development Host.

## Neovim

Neovim 0.11+:

```lua
vim.lsp.config("mc", {
  cmd = { "mc", "lsp" },
  filetypes = { "c" },
  root_markers = { "mc.toml" },
})
vim.lsp.enable("mc")
```

Neovim runs `cmd` in the detected root, which is what `mc lsp` needs. Disable
any `clangd` config for the same buffers to avoid duplicate diagnostics.

## Helix

`.helix/languages.toml` in the project (or `~/.config/helix/languages.toml`):

```toml
[language-server.mc]
command = "mc"
args = ["lsp"]

[[language]]
name = "c"
roots = ["mc.toml"]
language-servers = ["mc"]
```
