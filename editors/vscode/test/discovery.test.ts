import assert from "node:assert/strict";
import * as path from "node:path";
import { describe, it } from "node:test";
import {
  type DirEntry,
  discoverProjects,
  displayNames,
  excludedNamesFromGlobs,
  isInside,
  ownerOf,
  parseProjectName,
} from "../src/discovery.ts";

const P = path.posix;

/** A fake POSIX tree from file paths; directories are implied. */
function fakeTree(files: string[]): { readdir: (dir: string) => Promise<DirEntry[]>; reads: string[] } {
  const children = new Map<string, Map<string, boolean>>();
  for (const file of files) {
    const parts = file.split("/").filter((s) => s !== "");
    for (let i = 0; i < parts.length; i++) {
      const dir = "/" + parts.slice(0, i).join("/");
      const entries = children.get(dir) ?? new Map<string, boolean>();
      entries.set(parts[i] ?? "", i < parts.length - 1);
      children.set(dir, entries);
    }
  }
  const reads: string[] = [];
  return {
    reads,
    readdir: async (dir) => {
      reads.push(dir);
      const entries = children.get(dir);
      if (!entries) throw new Error(`ENOENT ${dir}`);
      return [...entries].map(([name, isDir]) => ({ name, isDirectory: isDir, isFile: !isDir }));
    },
  };
}

describe("discoverProjects", () => {
  it("finds nested projects, shallowest first", async () => {
    const tree = fakeTree([
      "/ws/mc.toml",
      "/ws/src/main.c",
      "/ws/examples/b/mc.toml",
      "/ws/examples/a/mc.toml",
      "/ws/examples/a/libs/inner/mc.toml",
    ]);
    const roots = await discoverProjects(["/ws"], { readdir: tree.readdir, pathApi: P });
    assert.deepEqual(roots, ["/ws", "/ws/examples/a", "/ws/examples/b", "/ws/examples/a/libs/inner"]);
  });

  it("searches every workspace folder once", async () => {
    const tree = fakeTree(["/one/mc.toml", "/two/app/mc.toml"]);
    const roots = await discoverProjects(["/one", "/two", "/one/"], { readdir: tree.readdir, pathApi: P });
    assert.deepEqual(roots, ["/one", "/two/app"]);
    assert.equal(tree.reads.filter((d) => d === "/one").length, 1);
  });

  it("skips hidden, build and dependency directories", async () => {
    const tree = fakeTree([
      "/ws/app/mc.toml",
      "/ws/node_modules/pkg/mc.toml",
      "/ws/.git/x/mc.toml",
      "/ws/.mccache/dep/mc.toml",
      "/ws/bin/mc.toml",
      "/ws/build/mc.toml",
      "/ws/zig-pkg/x/mc.toml",
    ]);
    const roots = await discoverProjects(["/ws"], { readdir: tree.readdir, pathApi: P });
    assert.deepEqual(roots, ["/ws/app"]);
    assert.ok(!tree.reads.some((d) => d.includes("node_modules") || d.includes(".git")));
  });

  it("honours extra excluded names and paths", async () => {
    const tree = fakeTree(["/ws/vendor/x/mc.toml", "/ws/cache/pkgs/y/mc.toml", "/ws/app/mc.toml"]);
    const roots = await discoverProjects(["/ws"], {
      readdir: tree.readdir,
      pathApi: P,
      excludeNames: ["vendor"],
      excludePaths: ["/ws/cache/pkgs"],
    });
    assert.deepEqual(roots, ["/ws/app"]);
  });

  it("caps depth and project count", async () => {
    const tree = fakeTree(["/ws/a/b/c/mc.toml", "/ws/x/mc.toml", "/ws/y/mc.toml", "/ws/z/mc.toml"]);
    assert.deepEqual(await discoverProjects(["/ws"], { readdir: tree.readdir, pathApi: P, maxDepth: 2 }), [
      "/ws/x",
      "/ws/y",
      "/ws/z",
    ]);
    assert.equal((await discoverProjects(["/ws"], { readdir: tree.readdir, pathApi: P, maxProjects: 2 })).length, 2);
  });

  it("ignores unreadable directories and a directory named mc.toml", async () => {
    const tree = fakeTree(["/ws/mc.toml/oops.txt", "/ws/ok/mc.toml"]);
    const roots = await discoverProjects(["/ws", "/missing"], { readdir: tree.readdir, pathApi: P });
    assert.deepEqual(roots, ["/ws/ok"]);
  });
});

describe("excludedNamesFromGlobs", () => {
  it("takes simple name globs that are switched on", () => {
    const names = excludedNamesFromGlobs(
      { "**/.git": true, "**/vendor": true, "**/third_party/**": true, "**/*.o": true, "**/off": false },
      { "deps": true, "**/{a,b}": true },
    );
    assert.deepEqual([...names].sort(), [".git", "deps", "third_party", "vendor"]);
  });
});

describe("ownerOf", () => {
  const roots = ["/ws", "/ws/examples/a", "/ws/examples/a/libs/inner", "/other"];

  it("picks the innermost project", () => {
    assert.equal(ownerOf(roots, "/ws/src/main.c", P), "/ws");
    assert.equal(ownerOf(roots, "/ws/examples/a/src/main.c", P), "/ws/examples/a");
    assert.equal(ownerOf(roots, "/ws/examples/a/libs/inner/x.h", P), "/ws/examples/a/libs/inner");
    assert.equal(ownerOf(roots, "/other/main.c", P), "/other");
  });

  it("does not match sibling prefixes or outside files", () => {
    assert.equal(ownerOf(["/ws/app"], "/ws/app2/main.c", P), undefined);
    assert.equal(ownerOf(roots, "/elsewhere/main.c", P), undefined);
  });

  it("compares Windows paths case-insensitively", () => {
    const W = path.win32;
    assert.equal(ownerOf(["C:\\Proj", "C:\\Proj\\Inner"], "c:\\proj\\inner\\src\\a.c", W), "C:\\Proj\\Inner");
    assert.ok(isInside("c:\\proj\\a.c", "C:\\Proj", W));
    assert.ok(!isInside("D:\\proj\\a.c", "C:\\Proj", W));
  });
});

describe("parseProjectName", () => {
  it("reads [project] name", () => {
    assert.equal(parseProjectName('# x\n[project]\nname    = "calc"\nversion = "0.1.0"\n'), "calc");
    assert.equal(parseProjectName("[project]\r\nname = 'lit'\r\n"), "lit");
  });

  it("ignores other sections and missing names", () => {
    assert.equal(parseProjectName('[package]\nname = "no"\n[project]\nversion = "1"\n'), undefined);
    assert.equal(parseProjectName('[project]\nname = ""\n'), undefined);
    assert.equal(parseProjectName(""), undefined);
  });
});

describe("displayNames", () => {
  it("keeps unique names and qualifies duplicates by directory", () => {
    const names = displayNames(
      [
        { root: "/ws/a", name: "myproject" },
        { root: "/ws/b", name: "myproject" },
        { root: "/ws/c", name: "calc" },
      ],
      () => "/ws",
      P,
    );
    assert.equal(names.get("/ws/c"), "calc");
    assert.equal(names.get("/ws/a"), "myproject (ws/a)");
    assert.equal(names.get("/ws/b"), "myproject (ws/b)");
  });
});
