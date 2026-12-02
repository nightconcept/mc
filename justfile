# justfile

# Windows Python installs (mise, python.org) ship only `python`; Unix ships
# `python3` (and often no bare `python`).
python := if os_family() == "windows" { "python" } else { "python3" }

default:
    just --list

# ── build ─────────────────────────────────────────────────────────────────────
build:
    {{python}} scripts/build.py

# Portable build for published artifacts: generic CPU baseline instead of the
# build machine's native ISA, so the binary runs on any CPU of the target arch.
build-portable:
    {{python}} scripts/build.py --cpu baseline

clean:
    rm -rf build dist .mccache .zig-cache zig-out

package:
    {{python}} scripts/package.py

# ── test ──────────────────────────────────────────────────────────────────────
test-legacy:
    {{python}} tests/test_legacy.py

test-toolchain:
    {{python}} tests/test_toolchain.py

test: test-legacy test-toolchain

test-stress:
    {{python}} tests/test_stress.py

# ── quality gates ─────────────────────────────────────────────────────────────
gate:
    {{python}} scripts/gate.py

gate-fast:
    {{python}} scripts/gate.py --fast

hooks-install:
    lefthook install

# ── Zig toolchain ─────────────────────────────────────────────────────────────
fetch-tools version="22":
    {{python}} scripts/fetch_tools.py --version {{version}}

check:
    zig build check

fmt:
    zig fmt src/cli/mc.zig src/fmt/format.zig src/lint/lint.zig src/lsp src/toml/toml.zig src/packages/packages.zig build.zig

fmt-check:
    zig fmt --check src/cli/mc.zig src/fmt/format.zig src/lint/lint.zig src/lsp src/toml/toml.zig src/packages/packages.zig build.zig

lint file:
    ./build/mc lint {{file}}

# ── VS Code extension (editors/vscode; needs node + npm) ─────────────────────
# `npm --prefix` keeps the recipes shell-agnostic (works from cmd/pwsh/sh).
vscode-build:
    npm --prefix editors/vscode ci
    npm --prefix editors/vscode run build
    npm --prefix editors/vscode test

vscode-package: vscode-build
    npm --prefix editors/vscode run package

# ── meta ──────────────────────────────────────────────────────────────────────
# Update TinyCC: push changes to nightconcept/tinycc mc branch, then run:
# just update-tinycc
update-tinycc:
    mise exec -- zig fetch --save=tinycc https://github.com/nightconcept/tinycc/archive/refs/heads/mc.tar.gz

ci:
    just build-portable
    just test
    just package
