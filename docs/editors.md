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
  a C file opens). Serves `c` documents, plus `*.h` files that VS Code
  labels C++ (its default). If you would rather VS Code treat headers as C
  everywhere, add `"files.associations": { "*.h": "c" }`.
- `mc lint` findings in the Problems view (source `mc lint`), with their
  fix-its as quick fixes (`Ctrl+.`) and **Fix all mc lint findings** under
  **Source Action...**. To apply the fixes on save:
  `"editor.codeActionsOnSave": { "source.fixAll.mc-lint": "explicit" }`
  (see [Language server](lsp.md#code-actions)).
- One `mc lsp` per project (see [Projects and multi-root
  workspaces](#projects-and-multi-root-workspaces)), started the first time a
  C file or header of that project opens.
- Commands (`Ctrl+Shift+P`, prefix `mc:`): **Build** (`mc build`), **Run**
  (project-mode `mc run`: builds the `mc.toml` project in memory and runs it
  in the task terminal, where it can read input; without an `mc.toml` it
  runs the active C file), **Run Current File** (`mc run <active file>`,
  ignoring `mc.toml`), **Test** (`mc test`), **Init Project** (`mc init`, or
  `mc init --package <git-url>`), **Restart Language Server**, **Show
  Commands** and **Show Output**. Build, Run and Test act on the active
  editor's project; with no project for the active editor and several in the
  workspace, they ask which one.
- A status bar item with the active project's name and the mc version
  (from `mc --version`), e.g. `calc · mc 0.1.0`; its tooltip shows the tcc
  version and the executable. Click it for a quick pick of the mc commands.
  It reads `mc not found` when `mc.path` does not resolve.
- Tasks of type `mc` (**Tasks: Run Task** → `mc`): build, test, run and
  run current file for every project, named after the project when there
  are several (`build (calc)`). They use the `$mc` problem matcher for
  `file:line: error: msg` / `file:line: warning: msg` output; the test task
  adds `$mc-test`, which turns `mc test`'s failed checks
  (`file:line: EXPECT_EQ(...)`) and crash locations into problems.
  `$mc-lint` reads `mc lint`'s findings
  (`file:line:col: warning: msg [check]`, clang-tidy's format) with the
  check as the problem's code, for a shell task:
  `{ "type": "shell", "command": "mc lint", "problemMatcher": ["$mc-lint"] }`.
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
  folder mc runs in (default: the `mc.toml` folder at the task's workspace
  folder root, else the shallowest project inside that folder).
- `mc.toml` completion and validation through a JSON schema
  (`editors/vscode/schemas/mc.schema.json`), contributed via the
  `tomlValidation` point of the
  [Even Better TOML](https://marketplace.visualstudio.com/items?itemName=tamasfe.even-better-toml)
  extension, which must be installed for it. Even Better TOML loads the schema
  from its URL on `main`, so it needs network access the first time.

### Settings

| Setting | Default | Meaning |
| --- | --- | --- |
| `mc.path` | `mc` | `mc` executable. A bare name is looked up on `PATH` (`mc.exe` on Windows); a relative path resolves against the workspace folder containing the project; `~` expands to home. |
| `mc.lsp.enabled` | `true` | Start `mc lsp` (one per project). Turn off to leave C features to another extension. |
| `mc.lsp.args` | `[]` | Extra arguments after `mc lsp`. |
| `mc.trace.server` | `off` | Log LSP traffic (`messages`/`verbose`) to the `mc` output channel. |

If `mc` cannot be found, the extension shows an error with an **Open
Settings** button; fix `mc.path` (or `PATH`) and run **mc: Restart Language
Server**. Changing `mc.path` or any `mc.lsp.*` setting restarts every server.

### Projects and multi-root workspaces

A project is a folder containing `mc.toml`. The extension finds every
project in every workspace folder (multi-root workspaces included) and
runs a separate `mc lsp` for each, with the project folder as its working
directory, since `mc lsp` reads the nearest `mc.toml` from there.

- Discovery skips hidden directories (`.git`, `.mccache`, ...),
  `node_modules`, `bin`, `build`, `dist`, `out`, `zig-out`, `zig-pkg`,
  `target`, `MC_PACKAGE_CACHE_DIR`, and directory names switched on in
  `files.exclude` / `search.exclude` as plain `**/name` globs. It searches 8
  levels deep and stops at 50 projects.
- Servers start lazily: a project's server starts when the first C file or
  header inside it opens, and stops when its `mc.toml` is deleted (or its
  workspace folder is removed). Creating an `mc.toml` picks up files that are
  already open.
- Nested projects: the innermost `mc.toml` owns a file. Its server gets the
  file; the outer project's server never sees it, so there are no duplicate
  diagnostics or completions.
- **mc: Restart Language Server** restarts every server; when several run and
  the active file belongs to one of them, it asks whether to restart all or
  just that project's.
- Problems from build and test tasks land on the right files even for a
  project below the workspace folder root: those tasks run mc through a
  small terminal wrapper that rewrites relative `file:line:` paths to
  absolute ones before the `$mc` / `$mc-test` matchers read them. `run`
  tasks keep a real terminal so the program can read input; project-mode
  `mc run` prints absolute paths for compile errors already.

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
