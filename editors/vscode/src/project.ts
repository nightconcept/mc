// Workspace view of mc projects (folders with mc.toml): discovery across all
// workspace folders, the innermost project owning a file, and locating the
// mc executable.

import * as fs from "node:fs";
import * as path from "node:path";
import * as vscode from "vscode";
import { discoverProjects, displayNames, excludedNamesFromGlobs, ownerOf, parseProjectName } from "./discovery.ts";
import { resolveMcPath } from "./mcPath.ts";

export interface McProject {
  /** Directory containing mc.toml. */
  root: string;
  /** `[project] name` from mc.toml, else the directory name. */
  name: string;
  /** Unique label for UI (name, qualified when several projects share it). */
  label: string;
  /** Workspace folder containing the project. */
  folder: vscode.WorkspaceFolder | undefined;
}

function readName(root: string): string {
  try {
    return parseProjectName(fs.readFileSync(path.join(root, "mc.toml"), "utf8")) ?? path.basename(root);
  } catch {
    return path.basename(root);
  }
}

function folderOf(root: string): vscode.WorkspaceFolder | undefined {
  return vscode.workspace.getWorkspaceFolder(vscode.Uri.file(root));
}

/** Directory names excluded by the user's `files.exclude` and `search.exclude`. */
function userExcludedNames(): Set<string> {
  const files = vscode.workspace.getConfiguration("files").get<Record<string, unknown>>("exclude");
  const search = vscode.workspace.getConfiguration("search").get<Record<string, unknown>>("exclude");
  return excludedNamesFromGlobs(files, search);
}

/** Tracks the mc projects in the workspace; refreshed when mc.toml files or folders change. */
export class ProjectRegistry implements vscode.Disposable {
  private projects: McProject[] = [];
  private pending: Promise<void> | undefined;
  private generation = 0;
  private dirty = true;
  private readonly changed = new vscode.EventEmitter<void>();
  private readonly disposables: vscode.Disposable[] = [this.changed];

  /** Fires after the project list (or a project name) changed. */
  readonly onDidChange = this.changed.event;

  constructor() {
    const watcher = vscode.workspace.createFileSystemWatcher("**/mc.toml");
    const refresh = (): void => void this.refresh();
    this.disposables.push(
      watcher,
      watcher.onDidCreate(refresh),
      watcher.onDidDelete(refresh),
      watcher.onDidChange(refresh),
      vscode.workspace.onDidChangeWorkspaceFolders(refresh),
      vscode.workspace.onDidChangeConfiguration((e) => {
        if (e.affectsConfiguration("files.exclude") || e.affectsConfiguration("search.exclude")) refresh();
      }),
    );
  }

  dispose(): void {
    for (const d of this.disposables) d.dispose();
  }

  /** All projects, shallowest first. Discovers on first use. */
  async all(): Promise<readonly McProject[]> {
    if (this.dirty) await this.refresh();
    else if (this.pending) await this.pending;
    return this.projects;
  }

  /** Re-scan the workspace; fires onDidChange when the result differs. */
  refresh(): Promise<void> {
    this.dirty = false;
    const generation = ++this.generation;
    const run = this.scan().then((next) => {
      if (generation !== this.generation) return; // a newer scan owns the result
      const key = (list: McProject[]): string => list.map((p) => `${p.root}\0${p.label}`).join("\n");
      const changed = key(next) !== key(this.projects);
      this.projects = next;
      if (changed) this.changed.fire();
    });
    this.pending = run;
    return run;
  }

  private async scan(): Promise<McProject[]> {
    const folders = (vscode.workspace.workspaceFolders ?? [])
      .filter((f) => f.uri.scheme === "file")
      .map((f) => f.uri.fsPath);
    const cache = process.env["MC_PACKAGE_CACHE_DIR"];
    const roots = await discoverProjects(folders, {
      excludeNames: userExcludedNames(),
      excludePaths: cache ? [cache] : [],
    });
    const infos = roots.map((root) => ({ root, name: readName(root) }));
    const labels = displayNames(infos, (root) => folderOf(root)?.uri.fsPath);
    return infos.map((info) => ({
      ...info,
      label: labels.get(info.root) ?? info.name,
      folder: folderOf(info.root),
    }));
  }

  /** The project owning `uri` (innermost mc.toml), from the last scan. */
  ownerOf(uri: vscode.Uri | undefined): McProject | undefined {
    if (uri?.scheme !== "file") return undefined;
    const root = ownerOf(
      this.projects.map((p) => p.root),
      uri.fsPath,
    );
    return this.projects.find((p) => p.root === root);
  }

  /** The project for `uri` after making sure discovery has run. */
  async ownerOfAsync(uri: vscode.Uri | undefined): Promise<McProject | undefined> {
    await this.all();
    return this.ownerOf(uri);
  }

  /** The project of the active editor, if any. */
  active(): McProject | undefined {
    return this.ownerOf(vscode.window.activeTextEditor?.document.uri);
  }

  /**
   * The project to act on: the active editor's, else the only one, else the
   * user's pick. Undefined when there is none or the pick was cancelled.
   */
  async pick(placeHolder: string): Promise<McProject | undefined> {
    const all = await this.all();
    const active = this.active();
    if (active) return active;
    if (all.length <= 1) return all[0];
    const picked = await vscode.window.showQuickPick(
      all.map((p) => ({ label: p.label, description: vscode.workspace.asRelativePath(p.root, true), project: p })),
      { placeHolder },
    );
    return picked?.project;
  }
}

/** The configured `mc.path` setting (raw). */
export function configuredMcPath(): string {
  return vscode.workspace.getConfiguration("mc").get<string>("path", "mc");
}

/**
 * Resolve `mc.path` to an executable. Relative paths resolve against the
 * workspace folder containing `dir` (else the first folder, else `dir`).
 */
export function resolveMc(dir?: string): string | undefined {
  const folder = (dir ? folderOf(dir) : undefined) ?? vscode.workspace.workspaceFolders?.[0];
  return resolveMcPath(configuredMcPath(), {
    platform: process.platform,
    pathEnv: process.env["PATH"] ?? process.env["Path"],
    pathExtEnv: process.env["PATHEXT"],
    baseDir: folder?.uri.fsPath ?? dir,
  });
}
