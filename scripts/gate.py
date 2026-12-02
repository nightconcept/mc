#!/usr/bin/env python3
"""Quality gate: fmt-check -> zig unit tests -> [build -> legacy -> toolchain]."""
import argparse
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = Path(__file__).parent
TESTS = REPO_ROOT / "tests"

ZIG_SOURCES = [
    "src/cli/mc.zig",
    "src/fmt/format.zig",
    "src/lint",
    "src/cparse",
    "src/lsp",
    "src/stdio",
    "build.zig",
]


def _run(cmd):
    result = subprocess.run(cmd, cwd=REPO_ROOT)
    if result.returncode != 0:
        sys.exit(result.returncode)


def _py(script, *args):
    _run([sys.executable, str(SCRIPTS / script), *args])


def _test(script, *args):
    _run([sys.executable, str(TESTS / script), *args])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--fast", action="store_true",
        help="Skip build and test suites (fmt check + zig unit tests only)",
    )
    args = parser.parse_args()

    # Filter to existing Zig sources
    existing = [s for s in ZIG_SOURCES if (REPO_ROOT / s).exists()]
    _run(["zig", "fmt", "--check", *existing])
    _run(["zig", "build", "check"])

    # mc.zig embeds the compiled tcc runtime archive (build/mc-runtime.tar),
    # so even the fast unit-test path needs one prior build to exist.
    if not (REPO_ROOT / "build" / "mc-runtime.tar").exists():
        _py("build.py")
    _test("test_toolchain.py", "--unit-only")

    if args.fast:
        return

    _py("build.py")
    _test("test_legacy.py")
    _test("test_toolchain.py")


if __name__ == "__main__":
    main()
