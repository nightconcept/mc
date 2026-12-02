// The tcc diagnostic format mc prints, shared by the `$mc` problem matcher
// in package.json (kept in sync by test/problemMatcher.test.ts).
//
//   src/main.c:12: error: 'x' undeclared
//   src/main.c:3: warning: implicit declaration of function 'foo'
//   C:\proj\src\main.c:7:5: error: ...      (column is optional)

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
