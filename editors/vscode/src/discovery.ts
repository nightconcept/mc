// Pure helpers for finding mc projects (directories containing mc.toml) in
// the workspace and deciding which project owns a file. No `vscode` import
// so the logic is unit-testable with node:test.

import * as fs from "node:fs";
import * as path from "node:path";

/** Directory names never searched for mc.toml (besides hidden `.*` ones). */
export const DEFAULT_EXCLUDED_DIRS: readonly string[] = [
  "node_modules",
  "bin",
  "build",
  "dist",
  "out",
  "zig-out",
  "zig-pkg",
  "target",
];

export const DEFAULT_MAX_DEPTH = 8;
export const DEFAULT_MAX_PROJECTS = 50;
/** Upper bound on directories read per discovery, so huge trees stay cheap. */
export const DEFAULT_MAX_DIRS = 20000;

export interface DirEntry {
  name: string;
  isDirectory: boolean;
  isFile: boolean;
}

export interface DiscoverOptions {
  /** Directory levels below each folder to search (the folder itself is 0). */
  maxDepth?: number;
  /** Stop after this many projects. */
  maxProjects?: number;
  /** Stop after reading this many directories. */
  maxDirs?: number;
  /** Extra directory names to skip (e.g. from `files.exclude`). */
  excludeNames?: Iterable<string>;
  /** Absolute directories to skip with everything below them (e.g. the package cache). */
  excludePaths?: Iterable<string>;
  /** Lists a directory; defaults to `fs.promises.readdir`. Errors skip the directory. */
  readdir?: (dir: string) => Promise<DirEntry[]>;
  /** Path flavour; defaults to the host's. */
  pathApi?: path.PlatformPath;
}

async function nodeReaddir(dir: string): Promise<DirEntry[]> {
  const entries = await fs.promises.readdir(dir, { withFileTypes: true });
  return entries.map((e) => ({ name: e.name, isDirectory: e.isDirectory(), isFile: e.isFile() }));
}

/** True for directory names discovery never descends into. */
export function isExcludedDirName(name: string, extra?: ReadonlySet<string>): boolean {
  return name.startsWith(".") || DEFAULT_EXCLUDED_DIRS.includes(name) || (extra?.has(name) ?? false);
}

/**
 * Directory names excluded by `files.exclude` / `search.exclude`-style glob
 * maps. Only simple name globs (`name`, `**​/name`, `**​/name/**`) are
 * understood; anything with other wildcards is ignored.
 */
export function excludedNamesFromGlobs(...maps: (Record<string, unknown> | undefined)[]): Set<string> {
  const names = new Set<string>();
  for (const map of maps) {
    for (const [glob, on] of Object.entries(map ?? {})) {
      if (on !== true) continue;
      const m = /^(?:\*\*\/)?([^*?{}[\]/\\]+)(?:\/\*\*)?\/?$/.exec(glob.trim());
      if (m?.[1]) names.add(m[1]);
    }
  }
  return names;
}

function samePath(a: string, b: string, p: path.PlatformPath): boolean {
  const ra = p.resolve(a);
  const rb = p.resolve(b);
  return p === path.win32 ? ra.toLowerCase() === rb.toLowerCase() : ra === rb;
}

/**
 * Directories under `folders` that contain an `mc.toml`, breadth-first,
 * skipping hidden and build/dependency directories. Sorted shallowest first.
 */
export async function discoverProjects(folders: readonly string[], opts: DiscoverOptions = {}): Promise<string[]> {
  const p = opts.pathApi ?? path;
  const readdir = opts.readdir ?? nodeReaddir;
  const maxDepth = opts.maxDepth ?? DEFAULT_MAX_DEPTH;
  const maxProjects = opts.maxProjects ?? DEFAULT_MAX_PROJECTS;
  let budget = opts.maxDirs ?? DEFAULT_MAX_DIRS;
  const extra = new Set(opts.excludeNames ?? []);
  const skipPaths = [...(opts.excludePaths ?? [])].filter((s) => s.trim() !== "");

  const found: string[] = [];
  const seen = new Set<string>();
  let queue: string[] = [];
  for (const folder of folders) {
    const key = p === path.win32 ? p.resolve(folder).toLowerCase() : p.resolve(folder);
    if (!seen.has(key)) {
      seen.add(key);
      queue.push(p.resolve(folder));
    }
  }

  for (let depth = 0; depth <= maxDepth && queue.length > 0; depth++) {
    const next: string[] = [];
    for (const dir of queue) {
      if (found.length >= maxProjects || budget <= 0) break;
      budget--;
      let entries: DirEntry[];
      try {
        entries = await readdir(dir);
      } catch {
        continue;
      }
      if (entries.some((e) => e.isFile && e.name === "mc.toml")) found.push(dir);
      for (const e of entries) {
        if (!e.isDirectory || isExcludedDirName(e.name, extra)) continue;
        const child = p.join(dir, e.name);
        if (skipPaths.some((s) => samePath(child, s, p))) continue;
        next.push(child);
      }
    }
    queue = next;
  }
  return sortRoots(found, p);
}

function depthOf(p: string): number {
  return p.split(/[\\/]+/).filter((s) => s !== "").length;
}

/** Shallowest first, then alphabetical. */
export function sortRoots(roots: readonly string[], p: path.PlatformPath = path): string[] {
  return [...new Set(roots.map((r) => p.resolve(r)))].sort((a, b) => depthOf(a) - depthOf(b) || a.localeCompare(b));
}

/** True if `child` is `parent` or below it. */
export function isInside(child: string, parent: string, p: path.PlatformPath = path): boolean {
  // path.win32.relative compares case-insensitively, like the file system.
  const rel = p.relative(parent, child);
  return rel === "" || (!rel.startsWith("..") && !p.isAbsolute(rel));
}

/** The project owning `file`: the innermost root that contains it. */
export function ownerOf(roots: readonly string[], file: string, p: path.PlatformPath = path): string | undefined {
  let best: string | undefined;
  for (const root of roots) {
    if (isInside(file, root, p) && (best === undefined || depthOf(root) > depthOf(best))) best = root;
  }
  return best;
}

/** `[project] name = "..."` from mc.toml text, if present. */
export function parseProjectName(toml: string): string | undefined {
  let section = "";
  for (const raw of toml.split(/\r?\n/)) {
    const line = raw.trim();
    const header = /^\[\s*([^\]]+?)\s*\]/.exec(line);
    if (header) {
      section = header[1] ?? "";
      continue;
    }
    if (section !== "project") continue;
    const m = /^name\s*=\s*(?:"((?:[^"\\]|\\.)*)"|'([^']*)')/.exec(line);
    if (m) {
      const name = (m[1] ?? m[2] ?? "").trim();
      return name === "" ? undefined : name;
    }
  }
  return undefined;
}

export interface ProjectInfo {
  root: string;
  /** `[project] name`, or the directory name. */
  name: string;
}

/**
 * Names to show for each project, unique across the list: the project name,
 * plus its directory (relative to the workspace folder when known) for
 * duplicates.
 */
export function displayNames(
  projects: readonly ProjectInfo[],
  folderOf: (root: string) => string | undefined = () => undefined,
  p: path.PlatformPath = path,
): Map<string, string> {
  const counts = new Map<string, number>();
  for (const proj of projects) counts.set(proj.name, (counts.get(proj.name) ?? 0) + 1);
  const out = new Map<string, string>();
  for (const proj of projects) {
    if ((counts.get(proj.name) ?? 0) <= 1) {
      out.set(proj.root, proj.name);
      continue;
    }
    const folder = folderOf(proj.root);
    const base = folder ? p.dirname(folder) : p.dirname(proj.root);
    const rel = p.relative(base, proj.root).split(p.sep).join("/") || p.basename(proj.root);
    out.set(proj.root, `${proj.name} (${rel})`);
  }
  return out;
}
