// Pure helpers for locating the `mc` executable. No `vscode` import here so
// the logic is unit-testable with node:test.

import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

export interface ResolveOptions {
  /** `process.platform`-style platform id. */
  platform: NodeJS.Platform;
  /** The `PATH` environment variable. */
  pathEnv: string | undefined;
  /** The `PATHEXT` environment variable (Windows only). */
  pathExtEnv?: string | undefined;
  /** Directory relative `mc.path` values are resolved against. */
  baseDir?: string | undefined;
  /** Home directory used to expand a leading `~`. */
  homeDir?: string;
  /** Returns true when `p` is an existing regular file. */
  isFile?: (p: string) => boolean;
}

const DEFAULT_PATHEXT = ".COM;.EXE;.BAT;.CMD";

export function defaultIsFile(p: string): boolean {
  try {
    return fs.statSync(p).isFile();
  } catch {
    return false;
  }
}

function pathApi(platform: NodeJS.Platform): path.PlatformPath {
  return platform === "win32" ? path.win32 : path.posix;
}

/** True if `value` names a path (has a separator) rather than a bare command. */
export function isPathLike(value: string, platform: NodeJS.Platform): boolean {
  return value.includes("/") || (platform === "win32" && value.includes("\\"));
}

/**
 * Candidate file names for `name` on `platform`: on Windows a name without
 * an extension is tried with `.exe` first, then each `PATHEXT` entry.
 */
export function candidateNames(name: string, platform: NodeJS.Platform, pathExtEnv?: string): string[] {
  if (platform !== "win32") return [name];
  if (pathApi(platform).extname(name) !== "") return [name];
  const exts = (pathExtEnv ?? DEFAULT_PATHEXT)
    .split(";")
    .map((e) => e.trim().toLowerCase())
    .filter((e) => e !== "");
  const ordered = [".exe", ...exts.filter((e) => e !== ".exe")];
  return ordered.map((ext) => name + ext);
}

/**
 * Resolve the configured `mc.path` to an absolute executable path, or
 * `undefined` if nothing usable exists. An empty setting means `mc`.
 */
export function resolveMcPath(configured: string | undefined, opts: ResolveOptions): string | undefined {
  const p = pathApi(opts.platform);
  const isFile = opts.isFile ?? defaultIsFile;
  let value = (configured ?? "").trim();
  if (value === "") value = "mc";

  if (value === "~" || value.startsWith("~/") || value.startsWith("~\\")) {
    value = p.join(opts.homeDir ?? os.homedir(), value.slice(1));
  }

  if (p.isAbsolute(value) || isPathLike(value, opts.platform)) {
    const full = p.isAbsolute(value) ? value : p.resolve(opts.baseDir ?? process.cwd(), value);
    return candidateNames(full, opts.platform, opts.pathExtEnv).find(isFile);
  }

  const sep = opts.platform === "win32" ? ";" : ":";
  const dirs = (opts.pathEnv ?? "").split(sep).filter((d) => d !== "");
  for (const dir of dirs) {
    const clean = opts.platform === "win32" ? dir.replace(/^"(.*)"$/, "$1") : dir;
    for (const name of candidateNames(value, opts.platform, opts.pathExtEnv)) {
      const full = p.join(clean, name);
      if (isFile(full)) return full;
    }
  }
  return undefined;
}

/** Human-readable fix hint for the "mc not found" notification. */
export function notFoundMessage(configured: string | undefined, platform: NodeJS.Platform): string {
  const exe = platform === "win32" ? "mc.exe" : "mc";
  const shown = configured && configured.trim() !== "" ? configured : "mc";
  return (
    `mc: could not find the mc executable ("mc.path" is "${shown}"). ` +
    `Put ${exe} on your PATH, or set "mc.path" to its full path, then run "mc: Restart Language Server".`
  );
}

export interface McVersion {
  /** mc's own version, e.g. `0.1.0`. */
  version: string;
  /** The bundled TinyCC version, e.g. `0.9.28rc`, when printed. */
  tcc: string | undefined;
}

/** Parse `mc --version` output: `mc X.Y.Z (tcc ...)`. */
export function parseMcVersion(text: string): McVersion | undefined {
  const m = /^\s*mc\s+(\S+)(?:\s+\(tcc\s+([^)]+)\))?/m.exec(text);
  if (!m?.[1]) return undefined;
  return { version: m[1], tcc: m[2]?.trim() };
}
