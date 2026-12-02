import assert from "node:assert/strict";
import * as path from "node:path";
import { describe, it } from "node:test";
import { candidateNames, isPathLike, notFoundMessage, parseMcVersion, resolveMcPath } from "../src/mcPath.ts";

function fakeFs(files: string[]): (p: string) => boolean {
  const set = new Set(files.map((f) => f.toLowerCase()));
  return (p) => set.has(p.toLowerCase());
}

describe("candidateNames", () => {
  it("returns the bare name on POSIX", () => {
    assert.deepEqual(candidateNames("mc", "linux"), ["mc"]);
  });
  it("tries .exe first, then PATHEXT, on Windows", () => {
    assert.deepEqual(candidateNames("mc", "win32", ".COM;.EXE;.BAT"), ["mc.exe", "mc.com", "mc.bat"]);
  });
  it("keeps an explicit extension on Windows", () => {
    assert.deepEqual(candidateNames("mc.exe", "win32"), ["mc.exe"]);
  });
});

describe("isPathLike", () => {
  it("treats separators as paths", () => {
    assert.equal(isPathLike("mc", "linux"), false);
    assert.equal(isPathLike("./build/mc", "linux"), true);
    assert.equal(isPathLike("build\\mc", "win32"), true);
    assert.equal(isPathLike("build\\mc", "linux"), false);
  });
});

describe("resolveMcPath", () => {
  it("finds mc on PATH (POSIX)", () => {
    const got = resolveMcPath("mc", {
      platform: "linux",
      pathEnv: "/usr/bin:/opt/mc/bin",
      isFile: fakeFs(["/opt/mc/bin/mc"]),
    });
    assert.equal(got, "/opt/mc/bin/mc");
  });

  it("treats an empty setting as mc", () => {
    const got = resolveMcPath("  ", { platform: "linux", pathEnv: "/bin", isFile: fakeFs(["/bin/mc"]) });
    assert.equal(got, "/bin/mc");
  });

  it("resolves mc.exe on the Windows PATH, including quoted entries", () => {
    const got = resolveMcPath("mc", {
      platform: "win32",
      pathEnv: 'C:\\Windows;"C:\\Tools\\mc"',
      pathExtEnv: ".COM;.EXE",
      isFile: fakeFs(["C:\\Tools\\mc\\mc.exe"]),
    });
    assert.equal(got, "C:\\Tools\\mc\\mc.exe");
  });

  it("returns undefined when mc is missing", () => {
    assert.equal(resolveMcPath("mc", { platform: "linux", pathEnv: "/bin", isFile: () => false }), undefined);
    assert.equal(resolveMcPath("mc", { platform: "linux", pathEnv: undefined, isFile: () => true }), undefined);
  });

  it("resolves relative paths against baseDir", () => {
    const got = resolveMcPath("./build/mc", {
      platform: "linux",
      pathEnv: "",
      baseDir: "/work/proj",
      isFile: fakeFs(["/work/proj/build/mc"]),
    });
    assert.equal(got, "/work/proj/build/mc");
  });

  it("appends .exe to an extensionless absolute path on Windows", () => {
    const got = resolveMcPath("D:\\git\\mc\\build\\mc", {
      platform: "win32",
      pathEnv: "",
      isFile: fakeFs(["D:\\git\\mc\\build\\mc.exe"]),
    });
    assert.equal(got, "D:\\git\\mc\\build\\mc.exe");
  });

  it("does not search PATH for an explicit path", () => {
    const got = resolveMcPath("/nope/mc", { platform: "linux", pathEnv: "/bin", isFile: fakeFs(["/bin/mc"]) });
    assert.equal(got, undefined);
  });

  it("expands ~", () => {
    const got = resolveMcPath("~/bin/mc", {
      platform: "linux",
      pathEnv: "",
      homeDir: "/home/me",
      isFile: fakeFs([path.posix.join("/home/me", "bin/mc")]),
    });
    assert.equal(got, "/home/me/bin/mc");
  });
});

describe("notFoundMessage", () => {
  it("names the setting and the platform executable", () => {
    const msg = notFoundMessage(undefined, "win32");
    assert.match(msg, /"mc\.path" is "mc"/);
    assert.match(msg, /mc\.exe on your PATH/);
    assert.match(notFoundMessage("/x/mc", "linux"), /"\/x\/mc"/);
  });
});

describe("parseMcVersion", () => {
  it("reads `mc X.Y.Z (tcc ...)`", () => {
    assert.deepEqual(parseMcVersion("mc 0.1.0 (tcc 0.9.28rc)\n"), { version: "0.1.0", tcc: "0.9.28rc" });
    assert.deepEqual(parseMcVersion("mc 1.2.3-dev\r\n"), { version: "1.2.3-dev", tcc: undefined });
  });

  it("rejects other output", () => {
    assert.equal(parseMcVersion(""), undefined);
    assert.equal(parseMcVersion("tcc version 0.9.28"), undefined);
  });
});
