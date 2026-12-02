// Status bar item: the active mc project and the mc version. Clicking it
// opens a quick pick of mc commands.

import { execFile } from "node:child_process";
import * as vscode from "vscode";
import { type McVersion, parseMcVersion } from "./mcPath.ts";
import { type ProjectRegistry, resolveMc } from "./project.ts";

export const SHOW_COMMANDS = "mc.showCommands";

interface CommandItem extends vscode.QuickPickItem {
  command: string;
}

const COMMANDS: readonly CommandItem[] = [
  { label: "$(tools) Build", description: "mc build", command: "mc.build" },
  { label: "$(play) Run", description: "mc run (project)", command: "mc.run" },
  { label: "$(file-code) Run Current File", description: "mc run <file>", command: "mc.runFile" },
  { label: "$(beaker) Test", description: "mc test", command: "mc.test" },
  { label: "$(refresh) Restart Language Server", description: "mc lsp", command: "mc.restartLanguageServer" },
  { label: "$(new-folder) Init Project", description: "mc init", command: "mc.init" },
  { label: "$(output) Show Output", description: "mc output channel", command: "mc.showOutput" },
];

/** Run `mc --version`; undefined if it fails or prints something else. */
function queryVersion(mc: string): Promise<McVersion | undefined> {
  return new Promise((resolve) => {
    execFile(mc, ["--version"], { timeout: 10000, windowsHide: true }, (err, stdout) => {
      resolve(err ? undefined : parseMcVersion(stdout));
    });
  });
}

export class McStatusBar implements vscode.Disposable {
  private readonly item = vscode.window.createStatusBarItem("mc.status", vscode.StatusBarAlignment.Left, 0);
  private readonly disposables: vscode.Disposable[] = [this.item];
  private readonly registry: ProjectRegistry;
  /** mc executable → its version (undefined: not mc / failed). */
  private readonly versions = new Map<string, Promise<McVersion | undefined>>();

  constructor(registry: ProjectRegistry) {
    this.registry = registry;
    this.item.name = "mc";
    this.item.command = SHOW_COMMANDS;
    const update = (): void => void this.update();
    this.disposables.push(
      vscode.commands.registerCommand(SHOW_COMMANDS, () => showCommands()),
      vscode.window.onDidChangeActiveTextEditor(update),
      registry.onDidChange(update),
      vscode.workspace.onDidChangeConfiguration((e) => {
        if (e.affectsConfiguration("mc.path")) {
          this.versions.clear();
          update();
        }
      }),
    );
    update();
  }

  dispose(): void {
    for (const d of this.disposables) d.dispose();
  }

  private version(mc: string): Promise<McVersion | undefined> {
    let v = this.versions.get(mc);
    if (!v) {
      v = queryVersion(mc);
      this.versions.set(mc, v);
    }
    return v;
  }

  private seq = 0;

  async update(): Promise<void> {
    const seq = ++this.seq;
    const projects = await this.registry.all();
    if (seq !== this.seq) return;
    const editor = vscode.window.activeTextEditor?.document;
    const project = this.registry.active() ?? (projects.length === 1 ? projects[0] : undefined);
    const cEditor = editor?.languageId === "c";
    if (projects.length === 0 && !cEditor) {
      this.item.hide();
      return;
    }

    const mc = resolveMc(project?.root);
    const version = mc ? await this.version(mc) : undefined;
    if (seq !== this.seq) return; // a newer update is in charge
    const where = project ? `${project.label} · ` : "";
    if (!mc) {
      this.item.text = `$(warning) ${where}mc not found`;
      this.item.tooltip = 'mc: could not find the mc executable; set "mc.path". Click for mc commands.';
    } else {
      this.item.text = `$(tools) ${where}mc ${version?.version ?? "?"}`;
      const lines = [
        version ? `mc ${version.version}${version.tcc ? ` (tcc ${version.tcc})` : ""}` : `${mc} --version failed`,
        `Executable: ${mc}`,
        project ? `Project: ${project.label} (${project.root})` : "No mc project for this file",
        "Click for mc commands",
      ];
      this.item.tooltip = lines.join("\n");
    }
    this.item.show();
  }
}

async function showCommands(): Promise<void> {
  const picked = await vscode.window.showQuickPick(COMMANDS, { placeHolder: "mc command" });
  if (picked) await vscode.commands.executeCommand(picked.command);
}
