# Test command

`mc test` runs a project's C tests, written against `<mc/test.h>`, which
ships inside mc's embedded runtime: nothing to install or vendor. (For the
tests of the mc tool itself, see [Testing](testing.md).)

## Example

Tests go in `*.test.c` files anywhere in the project, usually next to the
code they test, or inline in an ordinary source file:

```c
// src/calc.c: inline tests can reach static functions
#include <mc/test.h>
#include "calc.h"

static int clamp(int x) { return x < 0 ? 0 : x; }

int add(int a, int b) { return clamp(a + b); }
const char *name(void) { return "calc"; }

TEST(clamp_negative) {
    EXPECT_EQ(clamp(-5), 0);
}
```

```c
// src/calc.test.c
#include <mc/test.h>
#include "calc.h"

TEST(adds) {
    EXPECT_EQ(add(2, 2), 4);
    EXPECT_EQ(add(2, 2), 5);
}

TEST(names) {
    EXPECT_EQ(name(), "calc");
}

TEST(crashes) {
    int *p = 0;
    *p = 1;
}
```

```text
$ mc test
src/calc.c
  ok   clamp_negative (0.0 ms)
src/calc.test.c
  FAIL adds (0.1 ms)
    src/calc.test.c:6: EXPECT_EQ(add(2, 2), 5)
      actual:   4
      expected: 5
  ok   names (0.0 ms)
  CRASH crashes (exit code 255)
    src/calc.test.c:15: at mc_test_fn_crashes: RUNTIME ERROR: invalid memory access

Failures:
  src/calc.test.c:6: adds
  src/calc.test.c:13: crashes (crashed: exit code 255)

2 passed, 1 failed, 1 crashed (2 files, 62 ms)
```

A crash (segfault, `abort()`, `exit()`) only costs the test that caused it:
the remaining tests in that file still run. So does a hang: a test that runs
longer than the timeout (10 s by default, see below) is killed and reported
as `TIMEOUT`. `mc test` exits non-zero if any test fails, crashes, or times
out, or a test file does not compile. Colour is used only
when stdout is a terminal and `NO_COLOR` is unset.

## Usage

```text
$ mc test --help
Usage:
  mc test [options] [filter...]

Run the project's *.test.c files and inline TEST() blocks. A filter is a
test-name substring, or a path if it has a / or ends in .c/.h.

Options:
  -w, --watch         Rerun when sources, headers, or tests change
  -j, --jobs N        Runners to run at once (default: CPU count)
  --timeout SECONDS   Per-test time limit (default: 10; 0: none)
  --reporter junit    Also write a JUnit XML report (needs --output)
  -o, --output FILE   Where --reporter junit writes its report
  -h, --help          Show this help

Examples:
  mc test
  mc test parse
  mc test src/calc.test.c -j 4
  mc test --reporter junit --output out/junit.xml
```

More examples:

```sh
mc test                  # every *.test.c file and inline TEST
mc test parse            # tests whose name contains "parse"
mc test src/calc.test.c  # one file (a path has a / or ends in .c/.h)
mc test calc.test.c      # ... matched by trailing path components
mc test src/parser/      # every test under a directory
mc test src/calc.c       # the inline tests of one source file
mc test -j 4             # at most 4 runners at once (default: CPU count)
mc test --watch          # rerun on every change; Ctrl+C to stop (also -w)
mc test --timeout 30     # per-test time limit in seconds (default 10; 0: none)
mc test --reporter junit --output out/junit.xml   # also write JUnit XML
```

Several filters may be given; a test runs if it matches any name filter and
any path filter. An unknown flag or a bad value (`-j 0`, `--timeout 1.5`) is a usage
error: exit 2, with the problem on stderr.

## `<mc/test.h>`

Every macro evaluates its operands once. `EXPECT_*` records a failure and
continues; each has an `ASSERT_*` twin that records it and ends the current
test, even when called from a helper function.

| Macro | Checks |
| --- | --- |
| `EXPECT_EQ/NE/LT/LE/GT/GE(a, b)` | generic comparison, see below |
| `EXPECT_TRUE(c)` / `EXPECT_FALSE(c)` | truthiness |
| `EXPECT_NULL(p)` / `EXPECT_NOT_NULL(p)` | null pointers |
| `EXPECT_NEAR(a, b, tol)` | `\|a - b\| <= tol`, as doubles |
| `EXPECT_MEMEQ(a, b, n)` | `n` bytes equal; prints a hex dump at the first difference |
| `EXPECT_STREQ(a, b)` | strings equal (kept for compatibility; `EXPECT_EQ` does this) |

The comparison family picks behaviour from the operand types (`_Generic`):

- **integers**, signed and unsigned, compare by value with no sign-mixing
  surprises (`-1 < 0u` holds) and print exactly (`18446744073709551615`);
- **floating point** compares exactly (use `EXPECT_NEAR` for tolerance);
- **`char *` / `const char *`** (and `char` arrays) compare as strings,
  `NULL`-safe, and print quoted with escapes, truncated around the first
  difference when long;
- **`bool`** prints `true`/`false`, **`char`** prints `'a' (97)`;
- **other pointers** compare and print by address.

Failure output is the expression as written plus labelled values
(`actual`/`expected` for `EQ`, `left`/`right` for the others). Lines start
with `file:line:`, so terminals link them and the VS Code `$mc-test`
problem matcher picks them up.

## Inline tests and `mc build`

`mc test` compiles everything with `MC_TEST` defined; `TEST(name)` then
registers a test (via a constructor, spelled `__attribute((constructor))` so
a `#define __attribute__(x)` in earlier code can't drop it). Everywhere else
(`mc build`, `mc run`, `mc build -c`) `TEST(name)` expands to an unused
`static inline` function, which tcc never compiles or emits: no test code,
strings, or references to the runner reach the binary, with no `#ifdef`
needed. A helper used only by tests should be `static inline` for the same
reason. `mc lsp` also defines `MC_TEST`, so test code gets diagnostics.

`*.test.c` files are never part of `mc build`, whatever `build.sources`
says (see [Build command](build.md)). Other `.c` files next to tests are
ordinary sources.

## What gets compiled

Each runner is JIT-run via tcc's `-run` with `-bt` (a crash prints a
`file:line` backtrace), working directory the project root, project paths
relative to it. So a runner whose sources define a thread-local variable
can't run (see [Run](run.md#thread-local-variables)); `mc test` notes that
under tcc's error.

- **runner 0**: the project's sources, running the inline tests of each
  source that mentions `TEST(`;
- **one runner per `*.test.c` file**: that file plus the project's sources,
  running only that file's tests.

The project's sources are what `mc build` compiles: `[build] sources`
(default `src/**/*.c`), or `[package] sources` for a package. The file that
defines `main()` is included with `main` renamed (`-Dmain=mc__app_main`),
so its inline tests run too. Dependency sources and include roots come from
`mc.lock`; their inline tests compile but never run. `include_dirs`,
`defines`, `lib_dirs`, and `libs` come from `[test]`, falling back to
`[build]` per key. As with `mc run`, a runner finds vendored shared
libraries in `lib_dirs` (on Windows they go in front of its `PATH`).
`<mc/test_main.c>` from the runtime provides `main()`.

One runner per file keeps `static` helpers and `TEST` names file-local and
lets runners run in parallel. A runner that dies inside a test, or is
killed for running past the timeout, is relaunched after that test. Discovery skips hidden directories (`.git`, `.mccache`,
`tests/.cache`), `node_modules`, and the root `bin/`.

`--watch` polls the modification times of the project's `.c`/`.h` files and
`mc.toml`/`mc.lock`, waits for writes to settle, clears the screen (on a
terminal), and reruns. The watcher (`src/cli/watch.zig`) is shared with
`mc run --watch` (see [Run command](run.md#watch-mode)); an edit made while
the tests are running also triggers the next run.

## Timeouts

Each test gets 10 seconds by default. The clock starts when the test does,
so compiling the runner never counts against it. When a test runs past the
limit, `mc test` kills its runner, reports the test as `TIMEOUT` (with
whatever it printed), lists it under Failures, and relaunches the runner
after it, the same way a crash is handled:

```text
tests/net.test.c
  ok   connects (0.2 ms)
  TIMEOUT waits_forever (timed out after 10 s)
  ok   closes (0.1 ms)

Failures:
  tests/net.test.c:12: waits_forever (timed out after 10 s)

2 passed, 0 failed, 1 timed out (1 file, 10.04 s)
```

The JUnit report marks a timed-out test as an `<error type="timeout">`.
Set the limit with `--timeout <seconds>` or `[test] timeout` (whole
seconds; `0` turns it off). The command-line flag wins. A limit applies to
each test, also with `-j` and `--watch`.

## Configuration

None is needed. To use another set of test files instead of `*.test.c`:

```toml
[test]
sources = ["tests/unit/*.c"]   # every matched .c is a test file
defines = ["TESTING=1"]         # optional; replaces [build] defines
timeout = 30                    # optional; seconds per test (default 10, 0: none)
```

## Limitations

- The timeout clock only runs while a test does: a runner that hangs in a
  constructor, before its first test starts, is not timed out.
- Inline tests are found by the text `TEST(`; a false positive only costs
  runner 0 a compile.
- Each runner recompiles the project's sources, which tcc makes cheap.
