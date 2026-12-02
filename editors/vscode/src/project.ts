// Workspace helpers: locate mc projects (folders with mc.toml) and the mc
// executable for them.

import * as path from "node:path";
import * as vscode from "vscode";
import { resolveMcPath } from "./mcPath.ts";

const EXCLUDE = "**/{node_modules,.git,.mccache,build,dist,bin}/**";

/** Directories containing an mc.toml, shallowest first. */
export async function findMcRoots(): Promise<string[]> {
  const files = await vscode.workspace.findFiles("**/mc.toml", EXCLUDE, 50);
  const dirs = files.filter((u) => u.scheme === "file").map((u) => path.dirname(u.fsPath));
  return [...new Set(dirs)].sort((a, b) => depth(a) - depth(b) || a.localeCompare(b));
}

function depth(p: string): number {
  return p.split(/[\\/]/).length;
}

function isInside(child: string, parent: string): boolean {
  const rel = path.relative(parent, child);
  return rel === "" || (!rel.startsWith("..") && !path.isAbsolute(rel));
}

/** The mc root that owns `file` (deepest match), if any. */
export function rootForFile(roots: readonly string[], file: string): string | undefined {
  return roots.filter((r) => isInside(file, r)).sort((a, b) => depth(b) - depth(a))[0];
}

/**
 * The mc root to act on: the one owning the active editor's file, else the
 * shallowest one in the workspace.
 */
export async function pickMcRoot(): Promise<string | undefined> {
  const roots = await findMcRoots();
  const active = vscode.window.activeTextEditor?.document.uri;
  if (active?.scheme === "file") {
    const owner = rootForFile(roots, active.fsPath);
    if (owner) return owner;
  }
  return roots[0];
}

/** The configured `mc.path` setting (raw). */
export function configuredMcPath(): string {
  return vscode.workspace.getConfiguration("mc").get<string>("path", "mc");
}

/** Resolve `mc.path` to an executable, relative paths against `baseDir`. */
export function resolveMc(baseDir?: string): string | undefined {
  const folder = vscode.workspace.workspaceFolders?.[0]?.uri.fsPath;
  return resolveMcPath(configuredMcPath(), {
    platform: process.platform,
    pathEnv: process.env["PATH"] ?? process.env["Path"],
    pathExtEnv: process.env["PATHEXT"],
    baseDir: baseDir ?? folder,
  });
}
