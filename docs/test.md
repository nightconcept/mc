# Test command

`mc test` runs a project's C unit tests, written against the `<mc/test.h>`
header that ships inside mc's embedded runtime — no install, no framework
to vendor. (For the tests of the mc tool itself, see [Testing](testing.md).)

## Usage

```sh
mc test            # run every test in tests/**/*.c
mc test parse      # run only tests whose name contains "parse"
```

```c
// tests/calc_test.c
#include <mc/test.h>
#include "../src/calc.h"

TEST(adds) {
    EXPECT_EQ(add(1, 2), 3);
}

TEST(parses) {
    const char *s = parse("x");
    ASSERT_TRUE(s != NULL);      // stops this test on failure
    EXPECT_STREQ(s, "x");
}
```

Output, with a failure:

```text
tests/calc_test.c
  ok   adds
tests/calc_test.c:12: expected s != NULL to be true, got false
  FAIL parses

1 passed, 1 failed
```

`mc test` exits non-zero if any test fails or any test file fails to
compile, crashes, or calls `exit()` before finishing. `mc init` scaffolds
`tests/main_test.c` so a fresh project has a passing suite.

## `<mc/test.h>`

- `TEST(name) { ... }` — registers a test automatically
  (`__attribute__((constructor))`; works on ELF, Mach-O, and PE). Tests run
  in source order.
- `EXPECT_TRUE(c)` / `EXPECT_FALSE(c)`
- `EXPECT_EQ/NE/LT/LE/GT/GE(a, b)` — integers (compared as `long long`,
  each operand evaluated once)
- `EXPECT_STREQ(a, b)` — C strings (`NULL`-safe)
- `EXPECT_NEAR(a, b, tol)` — doubles, `|a - b| <= tol`
- `ASSERT_*` — same set; on failure, records it and `return`s from the test
  function, so use them directly in a `TEST` body (not in helpers).

Failures print `file:line: expected <expr>, got <values>`. The header is
plain C99 plus the constructor attribute and is readable in one sitting:
`src/runtime/include/mc/test.h`.

## What gets compiled

Each test file is built into its own runner and JIT-run via tcc's `-run`
(like `mc run`) with `-bt`, so a crash prints a `file:line` backtrace:

- the test file;
- the project's sources — `[build] sources` (default `src/**/*.c`), or
  `[package] sources` for a `kind = "package"` project — **minus** the file
  that defines `main()` (`build.main` if set, else the same `int main(`
  detection `mc build` uses), and minus any test file;
- dependency sources and exported include roots from `mc.lock`, as in
  `mc build`;
- `include_dirs`/`defines`/`lib_dirs`/`libs` from `[test]`, falling back to
  `[build]` per key;
- `<mc/test_main.c>` from the runtime, which provides `main()`.

The runner's working directory is the project root, and project paths are
passed relative to it, so messages read `tests/x.c:12:` and test fixtures
can be opened by project-relative path.

**One runner per test file** (not one for the whole suite): `static`
helpers and `TEST` names only need to be unique within a file, and a crash
or `exit()` in one file can't hide the results of another. The cost is
recompiling the project's sources once per test file, which tcc makes cheap.
A consequence: every `.c` matched by the test pattern is a test file —
shared helpers belong in a header or under `src/`.

## Configuration

Convention over configuration: none is needed. To change which files are
test files:

```toml
[test]
sources = ["tests/unit/*.c"]   # same pattern rules as build.sources
defines = ["TESTING=1"]         # optional; replaces [build] defines
```
