# Lint

`mc lint` (`src/lint/lint.zig`) runs a syntax gate followed by clang-tidy,
and reformats its diagnostics.

## Default checks

```
-*, bugprone-*, clang-analyzer-*, readability-*,
-bugprone-easily-swappable-parameters, -readability-identifier-length
```

Overridable via the `[lint]` section in `mc.toml`; falls back to the
defaults above when unset.

## Usage

```text
$ mc lint --help
Usage:
  mc lint [--syntax-only] <file...>

Check C files: a tcc syntax gate, then clang-tidy with the project's flags.

Options:
  --syntax-only   Run only the tcc syntax gate
  -h, --help      Show this help

Examples:
  mc lint src/main.c
  mc lint --syntax-only src/main.c src/util.c
```

- Exit code `0` on clean, `1` on issues found or if `clang-tidy` is
  missing, `2` on a usage error (an unknown flag, or no files).
- `--syntax-only` skips the clang-tidy pass and only runs the syntax gate.
- Via `just`: `just lint <file>` (requires `just build` first).

## Compile database

Inside a project (an `mc.toml` above the current directory), `mc lint`
writes `.mccache/compile_commands.json` (`src/lint/compdb.zig`) before the
clang-tidy pass and runs clang-tidy with `-p .mccache`, so it parses each
file with the project's flags: `-std=c99`, `[build]` `include_dirs` and
`defines`, and the include roots of locked packages. The database lists the
linted files plus the `[build]` sources and locked package sources. Outside
a project clang-tidy runs with no flags (`--`).

## Notes

- Diagnostic formatting is adapted from DonIsaac/zlint's `src/Error.zig`
  (MIT), reworked for C/clang-tidy output.
- `lint.zig` depends on `fmt.zig`'s `findTool` to locate `clang-tidy`
  (`.exe` appended on Windows).
