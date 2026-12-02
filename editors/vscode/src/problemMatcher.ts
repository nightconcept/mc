// The tcc diagnostic format mc prints, shared by the `$mc` problem matcher
// in package.json (kept in sync by test/problemMatcher.test.ts).
//
//   src/main.c:12: error: 'x' undeclared
//   src/main.c:3: warning: implicit declaration of function 'foo'
//   C:\proj\src\main.c:7:5: error: ...      (column is optional)

import * as path from "node:path";

export const MC_PROBLEM_REGEXP = "^(.+?):(\\d+):(?:(\\d+):)? (error|warning): (.*)$";

export interface McDiagnostic {
  file: string;
  line: number;
  column: number | undefined;
  severity: "error" | "warning";
  message: string;
}

const re = new RegExp(MC_PROBLEM_REGEXP);

/** Parse one line of mc/tcc output, or return undefined if it isn't a diagnostic. */
export function parseDiagnostic(line: string): McDiagnostic | undefined {
  const m = re.exec(line.replace(/\r$/, ""));
  if (!m) return undefined;
  const [, file, lineNo, col, severity, message] = m;
  if (file === undefined || lineNo === undefined || message === undefined) return undefined;
  return {
    file,
    line: Number(lineNo),
    column: col === undefined ? undefined : Number(col),
    severity: severity === "warning" ? "warning" : "error",
    message,
  };
}

// `mc test` failure lines, shared by the `$mc-test` problem matcher. mc
// indents them under the failing test; the file:line is the failed check (or
// where a crashing test died):
//
//       src/calc.test.c:12: EXPECT_EQ(add(2, 2), 5)
//       src/calc.test.c:20: at mc_test_fn_divides: RUNTIME ERROR: division by zero

export const MC_TEST_PROBLEM_REGEXP =
  "^\\s*(.+?):(\\d+): ((?:EXPECT|ASSERT)_[A-Z_]+\\(.*\\)|at .*RUNTIME ERROR: .*)$";

export interface McTestFailure {
  file: string;
  line: number;
  message: string;
}

const testRe = new RegExp(MC_TEST_PROBLEM_REGEXP);

/** Parse one line of `mc test` output, or return undefined if it isn't a failed check or crash. */
export function parseTestFailure(line: string): McTestFailure | undefined {
  const m = testRe.exec(line.replace(/\r$/, ""));
  if (!m) return undefined;
  const [, file, lineNo, message] = m;
  if (file === undefined || lineNo === undefined || message === undefined) return undefined;
  return { file, line: Number(lineNo), message };
}

// `mc lint` findings, in clang-tidy's format, shared by the `$mc-lint`
// problem matcher. The check name becomes the problem's code; a finding
// promoted by WarningsAsErrors carries `,-warnings-as-errors`:
//
//   src/main.c:5:11: warning: using the result of an assignment as a condition without parentheses [clang-diagnostic-parentheses]
//   src/main.c:9:5: error: function 'gets' is insecure, ... [bugprone-unsafe-functions,-warnings-as-errors]

export const MC_LINT_PROBLEM_REGEXP =
  "^(.+?):(\\d+):(\\d+): (error|warning): (.*) \\[([^,\\]]+)(?:,-warnings-as-errors)?\\]$";

export interface McLintFinding {
  file: string;
  line: number;
  column: number;
  severity: "error" | "warning";
  message: string;
  check: string;
}

const lintRe = new RegExp(MC_LINT_PROBLEM_REGEXP);

/** Parse one line of `mc lint` output, or return undefined if it isn't a finding. */
export function parseLintFinding(line: string): McLintFinding | undefined {
  const m = lintRe.exec(line.replace(/\r$/, ""));
  if (!m) return undefined;
  const [, file, lineNo, col, severity, message, check] = m;
  if (file === undefined || lineNo === undefined || col === undefined || message === undefined || check === undefined) {
    return undefined;
  }
  return {
    file,
    line: Number(lineNo),
    column: Number(col),
    severity: severity === "warning" ? "warning" : "error",
    message,
    check,
  };
}


// mc prints some paths relative to the directory it ran in (`mc test` always
// does). VS Code's problem matchers can only resolve relative paths against
// the workspace folder, which is wrong for a project in a subfolder, so the
// build and test tasks rewrite those paths to absolute ones before the
// matcher sees them.

/**
 * Make the file of a `$mc` / `$mc-test` line absolute against `cwd`. Lines
 * that are not diagnostics, or already absolute, come back unchanged.
 */
export function absolutizeProblemLine(line: string, cwd: string, p: path.PlatformPath = path): string {
  const eol = line.endsWith("\r") ? "\r" : "";
  const text = eol ? line.slice(0, -1) : line;
  const file = parseDiagnostic(text)?.file ?? parseTestFailure(text)?.file;
  if (file === undefined || p.isAbsolute(file)) return line;
  const start = text.indexOf(file);
  return text.slice(0, start) + p.resolve(cwd, file) + text.slice(start + file.length) + eol;
}

/**
 * Splits streamed output into lines, rewrites each with
 * absolutizeProblemLine, and returns terminal-ready text (CRLF line ends).
 */
export class ProblemPathRewriter {
  private partial = "";
  private readonly cwd: string;
  private readonly p: path.PlatformPath;

  constructor(cwd: string, p: path.PlatformPath = path) {
    this.cwd = cwd;
    this.p = p;
  }

  /** Feed a chunk; returns the complete lines it finished. */
  push(chunk: string): string {
    const lines = (this.partial + chunk).split("\n");
    this.partial = lines.pop() ?? "";
    return lines.map((l) => this.rewrite(l) + "\r\n").join("");
  }

  /** Flush a trailing line without a newline. */
  end(): string {
    const rest = this.partial;
    this.partial = "";
    return rest === "" ? "" : this.rewrite(rest) + "\r\n";
  }

  private rewrite(line: string): string {
    return absolutizeProblemLine(line.replace(/\r$/, ""), this.cwd, this.p);
  }
}
