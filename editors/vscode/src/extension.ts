// Entry point: starts `mc lsp` (standard LSP over stdio) for C files in
// folders that contain mc.toml, and registers the mc commands and tasks.

import { execFile } from "node:child_process";
import * as fs from "node:fs";
import * as path from "node:path";
import * as vscode from "vscode";
import {
  LanguageClient,
  type LanguageClientOptions,
  type ServerOptions,
  TransportKind,
} from "vscode-languageclient/node";
import { notFoundMessage } from "./mcPath.ts";
import { configuredMcPath, findMcRoots, pickMcRoot, resolveMc, rootForFile } from "./project.ts";
import { CURRENT_FILE, type McTaskCommand } from "./taskArgs.ts";
import { createMcTask, MC_TASK_TYPE, McTaskProvider } from "./tasks.ts";

const DOCS_URL = "https://github.com/nightconcept/mc/blob/main/docs/editors.md";
const CONFLICT_NOTICE_KEY = "mc.conflictNoticeDismissed";
const CONFLICTING_EXTENSIONS = ["ms-vscode.cpptools", "llvm-vs-code-extensions.vscode-clangd"];

let client: LanguageClient | undefined;
let output: vscode.LogOutputChannel;

export function activate(context: vscode.ExtensionContext): void {
  output = vscode.window.createOutputChannel("mc", { log: true });
  context.subscriptions.push(output);

  context.subscriptions.push(
    vscode.tasks.registerTaskProvider(MC_TASK_TYPE, new McTaskProvider()),
    vscode.commands.registerCommand("mc.restartLanguageServer", () => restartClient(true)),
    vscode.commands.registerCommand("mc.build", () => runTask("build")),
    vscode.commands.registerCommand("mc.run", () => runTask("run")),
    vscode.commands.registerCommand("mc.runFile", () => runCurrentFile()),
    vscode.commands.registerCommand("mc.test", () => runTask("test")),
    vscode.commands.registerCommand("mc.init", () => initProject()),
    vscode.workspace.onDidChangeConfiguration((e) => {
      if (e.affectsConfiguration("mc.path") || e.affectsConfiguration("mc.lsp")) void restartClient(false);
    }),
  );

  const watcher = vscode.workspace.createFileSystemWatcher("**/mc.toml");
  context.subscriptions.push(
    watcher,
    watcher.onDidCreate(() => {
      if (!client) void startClient(false);
    }),
    watcher.onDidDelete(async () => {
      if ((await findMcRoots()).length === 0) await stopClient();
    }),
  );

  // Don't block activation (and the commands/tasks above) on the server's
  // initialize handshake.
  void startClient(false).then(() => maybeShowConflictNotice(context));
}

export async function deactivate(): Promise<void> {
  await stopClient();
}

function lspEnabled(): boolean {
  return vscode.workspace.getConfiguration("mc").get<boolean>("lsp.enabled", true);
}

async function startClient(userInitiated: boolean): Promise<void> {
  if (client || !lspEnabled()) return;
  const root = await pickMcRoot();
  if (!root) {
    if (userInitiated) void vscode.window.showWarningMessage("mc: no mc.toml found in this workspace.");
    return;
  }

  const mc = resolveMc(root);
  if (!mc) {
    showNotFound();
    return;
  }

  const args = ["lsp", ...vscode.workspace.getConfiguration("mc").get<string[]>("lsp.args", [])];
  const serverOptions: ServerOptions = {
    command: mc,
    args,
    transport: TransportKind.stdio,
    options: { cwd: root },
  };
  const clientOptions: LanguageClientOptions = {
    documentSelector: [
      { scheme: "file", language: "c" },
      // VS Code maps *.h to C++ by default; headers in an mc project are C.
      { scheme: "file", language: "cpp", pattern: "**/*.h" },
    ],
    outputChannel: output,
    workspaceFolder: vscode.workspace.getWorkspaceFolder(vscode.Uri.file(root)),
  };

  output.appendLine(`Starting ${mc} ${args.join(" ")} (cwd: ${root})`);
  const next = new LanguageClient("mc", "mc", serverOptions, clientOptions);
  client = next;
  try {
    await next.start();
  } catch (err) {
    client = undefined;
    const msg = err instanceof Error ? err.message : String(err);
    output.appendLine(`mc lsp failed to start: ${msg}`);
    void vscode.window.showErrorMessage(`mc: language server failed to start: ${msg}`, "Show Output").then((pick) => {
      if (pick) output.show();
    });
  }
}

async function stopClient(): Promise<void> {
  const current = client;
  client = undefined;
  if (current) {
    try {
      await current.stop();
    } catch (err) {
      output.appendLine(`mc lsp stop failed: ${err instanceof Error ? err.message : String(err)}`);
    }
  }
}

async function restartClient(userInitiated: boolean): Promise<void> {
  await stopClient();
  await startClient(userInitiated);
}

function showNotFound(): void {
  const msg = notFoundMessage(configuredMcPath(), process.platform);
  output.appendLine(msg);
  void vscode.window.showErrorMessage(msg, "Open Settings", "Setup Docs").then((pick) => {
    if (pick === "Open Settings") void vscode.commands.executeCommand("workbench.action.openSettings", "mc.path");
    if (pick === "Setup Docs") void vscode.env.openExternal(vscode.Uri.parse(DOCS_URL));
  });
}

async function runTask(command: McTaskCommand): Promise<void> {
  const root = await pickMcRoot();
  // Without a project, "mc: Run" can still run the C file being edited.
  if (!root && command === "run") return runCurrentFile();
  if (!root) {
    void vscode.window.showErrorMessage("mc: no mc.toml found in this workspace. Run \"mc: Init Project\" first.");
    return;
  }
  if (!resolveMc(root)) {
    showNotFound();
    return;
  }

  // `mc run` with no file builds and runs the whole project (mc.toml).
  await vscode.tasks.executeTask(createMcTask({ type: MC_TASK_TYPE, command }, root));
}

/** `mc run <active file>`: one C file, without reading mc.toml. */
async function runCurrentFile(): Promise<void> {
  const active = vscode.window.activeTextEditor?.document;
  if (active?.uri.scheme !== "file" || active.languageId !== "c") {
    void vscode.window.showErrorMessage("mc: open a C file to run.");
    return;
  }
  const dir = path.dirname(active.uri.fsPath);
  const root = rootForFile(await findMcRoots(), active.uri.fsPath) ?? dir;
  if (!resolveMc(root)) {
    showNotFound();
    return;
  }
  if (active.isDirty) await active.save();
  const def = { type: MC_TASK_TYPE, command: "run" as const, file: CURRENT_FILE };
  await vscode.tasks.executeTask(createMcTask(def, root));
}

async function pickInitFolder(): Promise<string | undefined> {
  const folders = vscode.workspace.workspaceFolders ?? [];
  if (folders.length === 1 && folders[0]) return folders[0].uri.fsPath;
  if (folders.length > 1) {
    const picked = await vscode.window.showWorkspaceFolderPick({ placeHolder: "Folder to create mc.toml in" });
    return picked?.uri.fsPath;
  }
  const picked = await vscode.window.showOpenDialog({
    canSelectFolders: true,
    canSelectFiles: false,
    openLabel: "Init mc project here",
  });
  return picked?.[0]?.fsPath;
}

async function initProject(): Promise<void> {
  const dir = await pickInitFolder();
  if (!dir) return;
  if (fs.existsSync(path.join(dir, "mc.toml"))) {
    void vscode.window.showErrorMessage(`mc: ${dir} already contains mc.toml.`);
    return;
  }
  const mc = resolveMc(dir);
  if (!mc) {
    showNotFound();
    return;
  }

  const kind = await vscode.window.showQuickPick(
    [
      { label: "Application", description: "src/main.c + mc.toml", value: "application" as const },
      { label: "Package", description: "reusable library (mc init --package <git-url>)", value: "package" as const },
    ],
    { placeHolder: "Kind of mc project" },
  );
  if (!kind) return;

  const args = ["init"];
  if (kind.value === "package") {
    const url = await vscode.window.showInputBox({
      prompt: "Git URL of the package repository",
      placeHolder: "https://github.com/you/mc-pkg",
      validateInput: (v) =>
        /^(https:\/\/|ssh:\/\/|file:\/\/|git@)\S+$/.test(v.trim()) ? undefined : "Use an https://, ssh://, file:// or git@ URL",
    });
    if (!url) return;
    args.push("--package", url.trim());
  }

  const result = await new Promise<{ ok: boolean; text: string }>((resolve) => {
    execFile(mc, args, { cwd: dir }, (err, stdout, stderr) => {
      resolve({ ok: !err, text: `${stdout}${stderr}`.trim() });
    });
  });
  output.appendLine(`$ ${mc} ${args.join(" ")}  (cwd: ${dir})`);
  if (result.text) output.appendLine(result.text);
  if (!result.ok) {
    void vscode.window.showErrorMessage(`mc init failed: ${result.text || "see the mc output channel"}`);
    return;
  }

  void vscode.window.showInformationMessage(`mc: initialized ${kind.value} in ${dir}.`);
  const main = path.join(dir, "src", "main.c");
  if (fs.existsSync(main)) await vscode.window.showTextDocument(vscode.Uri.file(main));
  if (!client) await startClient(false);
}

async function maybeShowConflictNotice(context: vscode.ExtensionContext): Promise<void> {
  if (!client || context.globalState.get<boolean>(CONFLICT_NOTICE_KEY)) return;
  const present = CONFLICTING_EXTENSIONS.filter((id) => vscode.extensions.getExtension(id));
  if (present.length === 0) return;
  const pick = await vscode.window.showInformationMessage(
    `mc lsp is running alongside ${present.join(" and ")}; you may see duplicate diagnostics and completions. ` +
      `Disable one for this workspace, or set "mc.lsp.enabled" to false.`,
    "Learn More",
    "Don't Show Again",
  );
  if (pick === "Learn More") void vscode.env.openExternal(vscode.Uri.parse(DOCS_URL));
  if (pick === "Don't Show Again") await context.globalState.update(CONFLICT_NOTICE_KEY, true);
}
