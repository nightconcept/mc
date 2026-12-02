// Entry point: runs one `mc lsp` (standard LSP over stdio) per mc project
// (folder with mc.toml) in the workspace, and registers the mc commands,
// tasks and status bar item.

import { execFile } from "node:child_process";
import * as fs from "node:fs";
import * as path from "node:path";
import * as vscode from "vscode";
import { ClientManager } from "./clients.ts";
import { notFoundMessage } from "./mcPath.ts";
import { configuredMcPath, ProjectRegistry, resolveMc } from "./project.ts";
import { McStatusBar } from "./statusBar.ts";
import { CURRENT_FILE, type McTaskCommand } from "./taskArgs.ts";
import { createMcTask, createProjectTask, MC_TASK_TYPE, McTaskProvider } from "./tasks.ts";

const DOCS_URL = "https://github.com/nightconcept/mc/blob/main/docs/editors.md";
const CONFLICT_NOTICE_KEY = "mc.conflictNoticeDismissed";
const CONFLICTING_EXTENSIONS = ["ms-vscode.cpptools", "llvm-vs-code-extensions.vscode-clangd"];

let output: vscode.LogOutputChannel;
let registry: ProjectRegistry;
let clients: ClientManager | undefined;

export function activate(context: vscode.ExtensionContext): void {
  output = vscode.window.createOutputChannel("mc", { log: true });
  registry = new ProjectRegistry();
  clients = new ClientManager(registry, {
    output,
    onNotFound: showNotFound,
    onFirstStart: () => void maybeShowConflictNotice(context),
  });

  context.subscriptions.push(
    output,
    registry,
    clients,
    new McStatusBar(registry),
    vscode.tasks.registerTaskProvider(MC_TASK_TYPE, new McTaskProvider(registry)),
    vscode.commands.registerCommand("mc.restartLanguageServer", () => restartServers()),
    vscode.commands.registerCommand("mc.build", () => runTask("build")),
    vscode.commands.registerCommand("mc.run", () => runTask("run")),
    vscode.commands.registerCommand("mc.runFile", () => runCurrentFile()),
    vscode.commands.registerCommand("mc.test", () => runTask("test")),
    vscode.commands.registerCommand("mc.init", () => initProject()),
    vscode.commands.registerCommand("mc.showOutput", () => output.show()),
    vscode.workspace.onDidChangeConfiguration((e) => {
      if (e.affectsConfiguration("mc.path") || e.affectsConfiguration("mc.lsp")) void clients?.restart();
    }),
  );

  // Servers start lazily per project as C files open; pick up the ones
  // already open. Don't block activation on discovery or the handshakes.
  void clients.ensureForOpenDocuments();
}

export async function deactivate(): Promise<void> {
  await clients?.stopAll();
}

/** Restart every server, or just the active document's when several run. */
async function restartServers(): Promise<void> {
  if (!clients) return;
  const running = clients.running();
  const active = registry.active();
  if (running.length > 1 && active && running.includes(active.root)) {
    const picked = await vscode.window.showQuickPick(
      [
        { label: `Restart all ${running.length} mc language servers`, roots: undefined },
        { label: `Restart the server for ${active.label}`, description: active.root, roots: [active.root] },
      ],
      { placeHolder: "Restart mc lsp" },
    );
    if (!picked) return;
    await clients.restart(picked.roots);
    return;
  }

  await clients.restart();
  if (clients.running().length > 0) return;
  if ((await registry.all()).length === 0) {
    void vscode.window.showWarningMessage("mc: no mc.toml found in this workspace.");
  } else if (vscode.workspace.getConfiguration("mc").get<boolean>("lsp.enabled", true)) {
    void vscode.window.showInformationMessage("mc: the language server starts when you open a C file in an mc project.");
  }
}

function showNotFound(): void {
  const msg = notFoundMessage(configuredMcPath(), process.platform);
  output.appendLine(msg);
  void vscode.window.showErrorMessage(msg, "Open Settings", "Setup Docs").then((pick) => {
    if (pick === "Open Settings") void vscode.commands.executeCommand("workbench.action.openSettings", "mc.path");
    if (pick === "Setup Docs") void vscode.env.openExternal(vscode.Uri.parse(DOCS_URL));
  });
}

/** "mc: Build/Run/Test" on the active editor's project (else the only one, else a pick). */
async function runTask(command: McTaskCommand): Promise<void> {
  const all = await registry.all();
  // Without a project, "mc: Run" can still run the C file being edited.
  if (all.length === 0 && command === "run") return runCurrentFile();
  if (all.length === 0) {
    void vscode.window.showErrorMessage("mc: no mc.toml found in this workspace. Run \"mc: Init Project\" first.");
    return;
  }
  const project = await registry.pick(`Project to ${command}`);
  if (!project) return;
  if (!resolveMc(project.root)) {
    showNotFound();
    return;
  }
  // `mc run` with no file builds and runs the whole project (mc.toml).
  await vscode.tasks.executeTask(createProjectTask({ type: MC_TASK_TYPE, command }, project, all));
}

/** `mc run <active file>`: one C file, without reading mc.toml. */
async function runCurrentFile(): Promise<void> {
  const active = vscode.window.activeTextEditor?.document;
  if (active?.uri.scheme !== "file" || active.languageId !== "c") {
    void vscode.window.showErrorMessage("mc: open a C file to run.");
    return;
  }
  const root = (await registry.ownerOfAsync(active.uri))?.root ?? path.dirname(active.uri.fsPath);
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
  // Don't wait for the file watcher: the new project should own src/main.c now.
  await registry.refresh();
  const main = path.join(dir, "src", "main.c");
  if (fs.existsSync(main)) await vscode.window.showTextDocument(vscode.Uri.file(main));
}

async function maybeShowConflictNotice(context: vscode.ExtensionContext): Promise<void> {
  if (context.globalState.get<boolean>(CONFLICT_NOTICE_KEY)) return;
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
