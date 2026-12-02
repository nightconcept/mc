import assert from "node:assert/strict";
import * as fs from "node:fs";
import { describe, it } from "node:test";
import * as path from "node:path";
import {
  absolutizeProblemLine,
  MC_LINT_PROBLEM_REGEXP,
  MC_PROBLEM_REGEXP,
  MC_TEST_PROBLEM_REGEXP,
  ProblemPathRewriter,
  parseDiagnostic,
  parseLintFinding,
  parseTestFailure,
} from "../src/problemMatcher.ts";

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

describe("$mc-test problem matcher", () => {
  it("package.json uses the same regexp as the source", () => {
    const matcher = manifest.contributes.problemMatchers.find((m) => m.name === "mc-test");
    assert.ok(matcher, "problem matcher `mc-test` is contributed");
    assert.equal(matcher.pattern.regexp, MC_TEST_PROBLEM_REGEXP);
  });

  it("parses an indented failed check", () => {
    assert.deepEqual(parseTestFailure("    src/calc.test.c:12: EXPECT_EQ(add(2, 2), 5)"), {
      file: "src/calc.test.c",
      line: 12,
      message: "EXPECT_EQ(add(2, 2), 5)",
    });
    assert.equal(parseTestFailure("src/a.test.c:3: ASSERT_NOT_NULL(p)\r")?.line, 3);
  });

  it("parses a crash location", () => {
    const f = parseTestFailure("    src/calc.test.c:20: at mc_test_fn_divides: RUNTIME ERROR: division by zero");
    assert.equal(f?.file, "src/calc.test.c");
    assert.equal(f?.line, 20);
  });

  it("ignores report lines", () => {
    assert.equal(parseTestFailure("  FAIL adds (0.1 ms)"), undefined);
    assert.equal(parseTestFailure("      actual:   4"), undefined);
    assert.equal(parseTestFailure("  src/calc.test.c:12: adds"), undefined);
    assert.equal(parseTestFailure("src/main.c:3: error: ';' expected"), undefined);
  });
});

describe("$mc-lint problem matcher", () => {
  it("package.json uses the same regexp as the source", () => {
    const matcher = manifest.contributes.problemMatchers.find((m) => m.name === "mc-lint");
    assert.ok(matcher, "problem matcher `mc-lint` is contributed");
    assert.equal(matcher.pattern.regexp, MC_LINT_PROBLEM_REGEXP);
  });

  it("parses a finding with its check as the code", () => {
    assert.deepEqual(
      parseLintFinding(
        "src/main.c:5:11: warning: using the result of an assignment as a condition without parentheses [clang-diagnostic-parentheses]",
      ),
      {
        file: "src/main.c",
        line: 5,
        column: 11,
        severity: "warning",
        message: "using the result of an assignment as a condition without parentheses",
        check: "clang-diagnostic-parentheses",
      },
    );
  });

  it("parses a WarningsAsErrors finding and Windows paths", () => {
    const f = parseLintFinding(
      "C:\\proj\\src\\main.c:9:5: error: function 'gets' is insecure [bugprone-unsafe-functions,-warnings-as-errors]\r",
    );
    assert.equal(f?.file, "C:\\proj\\src\\main.c");
    assert.equal(f?.severity, "error");
    assert.equal(f?.check, "bugprone-unsafe-functions");
    assert.equal(f?.message, "function 'gets' is insecure");
  });

  it("ignores snippets, summaries and tcc lines without a check", () => {
    assert.equal(parseLintFinding("    5 |     if (a = 3) a++;"), undefined);
    assert.equal(parseLintFinding("3 warnings and 1 error generated."), undefined);
    assert.equal(parseLintFinding("src/main.c:3: error: ';' expected"), undefined);
  });
});

describe("problem paths resolve against the project root", () => {
  const P = path.posix;
  const W = path.win32;

  it("makes relative diagnostic and test-failure paths absolute", () => {
    assert.equal(
      absolutizeProblemLine("src/main.c:1: error: 'x' undeclared", "/ws/examples/a", P),
      "/ws/examples/a/src/main.c:1: error: 'x' undeclared",
    );
    assert.equal(
      absolutizeProblemLine("    src/a.test.c:2: EXPECT_EQ(1, 2)", "/ws/a", P),
      "    /ws/a/src/a.test.c:2: EXPECT_EQ(1, 2)",
    );
    assert.equal(
      absolutizeProblemLine("src\\main.c:3:7: warning: unused\r", "C:\\ws\\app", W),
      "C:\\ws\\app\\src\\main.c:3:7: warning: unused\r",
    );
  });

  it("leaves absolute paths and other lines alone", () => {
    const abs = "C:/ws/app/src/main.c:1: error: 'x' undeclared";
    assert.equal(absolutizeProblemLine(abs, "D:\\other", W), abs);
    assert.equal(absolutizeProblemLine("/ws/a/src/main.c:1: error: x", "/other", P), "/ws/a/src/main.c:1: error: x");
    assert.equal(absolutizeProblemLine("  src/calc.test.c:12: adds", "/ws", P), "  src/calc.test.c:12: adds");
    assert.equal(absolutizeProblemLine("Failures:", "/ws", P), "Failures:");
  });

  it("streams chunks into CRLF lines and flushes the tail", () => {
    const r = new ProblemPathRewriter("/p", P);
    assert.equal(r.push("src/a.c:1: err"), "");
    assert.equal(r.push("or: boom\r\nok\n  src/t.test.c:4: ASSERT_TRUE(x)"), "/p/src/a.c:1: error: boom\r\nok\r\n");
    assert.equal(r.end(), "  /p/src/t.test.c:4: ASSERT_TRUE(x)\r\n");
    assert.equal(r.end(), "");
  });
});
