import assert from "node:assert/strict";
import * as fs from "node:fs";
import { describe, it } from "node:test";
import { MC_PROBLEM_REGEXP, parseDiagnostic } from "../src/problemMatcher.ts";

interface Manifest {
  contributes: {
    problemMatchers: { name: string; pattern: { regexp: string } }[];
  };
}

const manifest = JSON.parse(fs.readFileSync(new URL("../package.json", import.meta.url), "utf8")) as Manifest;

describe("$mc problem matcher", () => {
  it("package.json uses the same regexp as the source", () => {
    const matcher = manifest.contributes.problemMatchers.find((m) => m.name === "mc");
    assert.ok(matcher, "problem matcher `mc` is contributed");
    assert.equal(matcher.pattern.regexp, MC_PROBLEM_REGEXP);
  });

  it("parses a tcc error", () => {
    assert.deepEqual(parseDiagnostic("src/main.c:12: error: 'x' undeclared"), {
      file: "src/main.c",
      line: 12,
      column: undefined,
      severity: "error",
      message: "'x' undeclared",
    });
  });

  it("parses a tcc warning", () => {
    const d = parseDiagnostic("src/util.c:3: warning: implicit declaration of function 'foo'");
    assert.equal(d?.severity, "warning");
    assert.equal(d?.line, 3);
    assert.equal(d?.message, "implicit declaration of function 'foo'");
  });

  it("handles Windows drive letters and an optional column", () => {
    const d = parseDiagnostic("C:\\proj\\src\\main.c:7:5: error: expected ';' before '}'\r");
    assert.equal(d?.file, "C:\\proj\\src\\main.c");
    assert.equal(d?.line, 7);
    assert.equal(d?.column, 5);
    assert.equal(d?.message, "expected ';' before '}'");
  });

  it("ignores non-diagnostic lines", () => {
    assert.equal(parseDiagnostic("tcc: error: file 'x.c' not found"), undefined);
    assert.equal(parseDiagnostic("In file included from src/main.c:1:"), undefined);
    assert.equal(parseDiagnostic("Hello World"), undefined);
  });
});
