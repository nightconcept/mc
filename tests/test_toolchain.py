#!/usr/bin/env python3
"""Run zig unit tests and mc CLI smoke tests."""
import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))
from _env import BUILD_DIR, CLI_SRC, EXE, IS_WINDOWS, ROOT, ZIG, mc_version, package_dir, run
from test_runtime import runtime_tests


def zig_unit_tests():
    toml_pkg = package_dir("toml") / "src" / "root.zig"
    run([
        ZIG, "test",
        "--dep", "fmt", "--dep", "lint", "--dep", "lsp", "--dep", "runtime", "--dep", "toml", "--dep", "packages",
        "--dep", "stdio", f"-Mroot={CLI_SRC}",
        "--dep", "toml", "--dep", "stdio", f"-Mfmt={ROOT / 'src' / 'fmt' / 'format.zig'}",
        "--dep", "toml", "--dep", "fmt", "--dep", "stdio", "--dep", "cparse", f"-Mlint={ROOT / 'src' / 'lint' / 'lint.zig'}",
        "--dep", "toml", "--dep", "fmt", "--dep", "packages", "--dep", "stdio", "--dep", "cparse", "--dep", "lint",
        f"-Mlsp={ROOT / 'src' / 'lsp' / 'lsp.zig'}",
        f"-Mcparse={ROOT / 'src' / 'cparse' / 'cparse.zig'}",
        "--dep", "toml=toml_ext", f"-Mtoml={ROOT / 'src' / 'toml' / 'toml.zig'}",
        f"-Mtoml_ext={toml_pkg}",
        f"-Mstdio={ROOT / 'src' / 'stdio' / 'stdio.zig'}",
        "--dep", "toml", f"-Mpackages={ROOT / 'src' / 'packages' / 'packages.zig'}",
        f"-Mruntime={BUILD_DIR / 'runtime_embed.zig'}",
        "-lc",
    ])
    # Tests only run for the root module, so the fmt, lint, lsp, packages and
    # stdio modules get their own runs.
    run([
        ZIG, "test",
        "--dep", "toml", "--dep", "stdio", f"-Mroot={ROOT / 'src' / 'fmt' / 'format.zig'}",
        "--dep", "toml=toml_ext", f"-Mtoml={ROOT / 'src' / 'toml' / 'toml.zig'}",
        f"-Mtoml_ext={toml_pkg}",
        f"-Mstdio={ROOT / 'src' / 'stdio' / 'stdio.zig'}",
    ])
    run([
        ZIG, "test",
        "--dep", "toml", "--dep", "fmt", "--dep", "stdio", "--dep", "cparse", f"-Mroot={ROOT / 'src' / 'lint' / 'lint.zig'}",
        "--dep", "toml", "--dep", "stdio", f"-Mfmt={ROOT / 'src' / 'fmt' / 'format.zig'}",
        f"-Mcparse={ROOT / 'src' / 'cparse' / 'cparse.zig'}",
        "--dep", "toml=toml_ext", f"-Mtoml={ROOT / 'src' / 'toml' / 'toml.zig'}",
        f"-Mtoml_ext={toml_pkg}",
        f"-Mstdio={ROOT / 'src' / 'stdio' / 'stdio.zig'}",
    ])
    run([
        ZIG, "test",
        "--dep", "toml", "--dep", "fmt", "--dep", "packages", "--dep", "stdio", "--dep", "cparse", "--dep", "lint",
        f"-Mroot={ROOT / 'src' / 'lsp' / 'lsp.zig'}",
        "--dep", "toml", "--dep", "stdio", f"-Mfmt={ROOT / 'src' / 'fmt' / 'format.zig'}",
        f"-Mcparse={ROOT / 'src' / 'cparse' / 'cparse.zig'}",
        "--dep", "toml", "--dep", "fmt", "--dep", "stdio", "--dep", "cparse", f"-Mlint={ROOT / 'src' / 'lint' / 'lint.zig'}",
        "--dep", "toml=toml_ext", f"-Mtoml={ROOT / 'src' / 'toml' / 'toml.zig'}",
        f"-Mtoml_ext={toml_pkg}",
        f"-Mstdio={ROOT / 'src' / 'stdio' / 'stdio.zig'}",
        "--dep", "toml", f"-Mpackages={ROOT / 'src' / 'packages' / 'packages.zig'}",
        "-lc",
    ])
    run([
        ZIG, "test",
        "--dep", "toml", f"-Mroot={ROOT / 'src' / 'packages' / 'packages.zig'}",
        "--dep", "toml=toml_ext", f"-Mtoml={ROOT / 'src' / 'toml' / 'toml.zig'}",
        f"-Mtoml_ext={toml_pkg}",
    ])
    run([ZIG, "test", f"-Mroot={ROOT / 'src' / 'stdio' / 'stdio.zig'}"])
    run([ZIG, "test", f"-Mroot={ROOT / 'src' / 'cparse' / 'cparse.zig'}"])


def ensure_tools_available():
    # Prefer the pinned tools in .tools/ (fetch_tools.py, cached in CI) over
    # whatever clang-format the machine has: CI runner images ship older
    # versions that reject newer style keys.
    exe_ext = ".exe" if IS_WINDOWS else ""
    local_tools = ROOT / ".tools"
    clang_format = local_tools / f"clang-format{exe_ext}"
    if not clang_format.exists():
        if shutil.which("clang-format"):
            return
        print("clang-format not found on PATH or .tools/. Fetching LLVM tools...")
        run([sys.executable, str(ROOT / "scripts" / "fetch_tools.py")])
    if clang_format.exists():
        # Prepend .tools/ to PATH so mc subprocess finds the tools
        os.environ["PATH"] = str(local_tools) + os.pathsep + os.environ.get("PATH", "")


def smoke_test():
    ensure_tools_available()
    mc_bin = BUILD_DIR / f"mc{EXE}"
    tmp = Path(tempfile.mkdtemp(prefix="mc-smoke-"))
    try:
        preamble = "void printf (const char *, ...);\n" if IS_WINDOWS else "#include <stdio.h>\n"

        hello_c = tmp / "hello.c"
        hello_c.write_text(f'{preamble}int main(void){{printf("Hello World\\n");return 0;}}\n')

        args_c = tmp / "args.c"
        args_c.write_text(
            f'{preamble}'
            'int main(int argc,char**argv){\n'
            '  for(int i=0;i<argc;i++) printf("arg %d: %s\\n", i, argv[i]);\n'
            '  return 0;\n'
            '}\n'
        )

        invalid_c = tmp / "invalid.c"
        invalid_c.write_text("int main(void) { return 0 }\n")

        def mc(*a, **kw):
            kw.setdefault("cwd", tmp)
            return subprocess.run([str(mc_bin), *a], **kw)

        out = mc(str(hello_c), capture_output=True, text=True, check=True).stdout.strip()
        assert out == "Hello World", f"run failed: {out!r}"

        out = mc("run", str(args_c), "--", "one", "two", capture_output=True, text=True, check=True).stdout
        assert out.strip().splitlines()[-1] == "arg 2: two", "args test failed"

        real_header_c = tmp / "real_header.c"
        real_header_c.write_text('#include <string.h>\nint main(void){ return (int) strlen("abcd"); }\n')
        rc = mc(str(real_header_c), capture_output=True, text=True).returncode
        assert rc == 4, f"real system-header compile/run failed: rc={rc}"

        hello_obj = tmp / ("hello.obj" if IS_WINDOWS else "hello.o")
        mc("build", str(hello_c), "-c", "-o", str(hello_obj), check=True)

        # Test mc fmt and mc fmt --check
        mc("fmt", str(hello_c), check=True)
        result = mc("fmt", "--check", str(hello_c), capture_output=True)
        assert result.returncode == 0, f"mc fmt --check failed: {result.stderr.decode('utf-8') if isinstance(result.stderr, bytes) else result.stderr}"

        # Test mc lint --syntax-only
        mc("lint", "--syntax-only", str(hello_c), check=True)

        result = mc("lint", "--syntax-only", str(invalid_c), capture_output=True)
        if result.returncode == 0:
            sys.exit("mc lint accepted invalid C")

        mc("tcc", "-h", capture_output=True, check=True)

        version_test(mc)
        help_test(tmp)
        redirect_test(tmp)

        fmt_test(tmp)
        lint_test(tmp)
        lint_compile_db_test(tmp)
        lsp_test(tmp)
        tcc_keywords_test()
        lsp_tcc_upstream_test(tmp)
        lsp_navigation_test(tmp)
        lsp_format_test(tmp)
        lsp_args_test(tmp)
        project_mode_lib_test(tmp)
        project_run_test(tmp)
        init_test(tmp)
        test_command_test(tmp)
        attribute_test(tmp)
        package_kind_test(tmp)
        package_init_test(tmp)
        package_dependency_test(tmp)
        long_path_test(tmp)
        unicode_path_test(tmp)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def version_test(mc):
    """`mc --version`/`-V` report mc's own version; `mc tcc -v` stays raw tcc."""
    tcc_version = (BUILD_DIR / "tcc-version.txt").read_text().strip()
    expected = f"mc {mc_version()} (tcc {tcc_version})"
    for flag in ("--version", "-V"):
        out = mc(flag, capture_output=True, text=True, check=True).stdout.strip()
        assert out == expected, f"mc {flag}: expected {expected!r}, got {out!r}"

    result = mc("tcc", "-v", capture_output=True, text=True, check=True)
    out = result.stdout + result.stderr
    assert f"tcc version {tcc_version}" in out, f"mc tcc -v: unexpected output {out!r}"


# Every mc command with its own help, and arguments it rejects as a usage error.
HELP_COMMANDS = {
    "run": ["--bogus"],
    "build": ["--locked", "extra.c"],
    "test": ["--bogus"],
    "init": ["--bogus"],
    "add": ["--bogus"],
    "update": ["--bogus"],
    "fmt": ["--bogus"],
    "lint": ["--bogus"],
    "lsp": ["--bogus"],
}


def help_test(tmp):
    """`mc --help` and `mc <command> --help` print one shared format to
    stdout and exit 0; usage errors are two lines on stderr and exit 2;
    flags after `mc run file.c` (or `mc file.c`) belong to the program."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    cwd = tmp / "help"
    cwd.mkdir()

    def mc(*a):
        return subprocess.run(
            [str(mc_bin), *a], cwd=cwd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60
        )

    header = f"mc {mc_version()} - the all-in-one C toolchain\n"
    top = mc("--help").stdout
    for args in ([], ["help"], ["--help"], ["-h"]):
        res = mc(*args)
        assert res.returncode == 0 and res.stderr == "", f"mc {args}: rc={res.returncode} {res.stderr!r}"
        assert res.stdout.startswith(header) and res.stdout == top, f"mc {args}: {res.stdout!r}"
    for name in [*HELP_COMMANDS, "tcc"]:
        assert f"\n  {name}  " in top, f"mc --help does not list {name}: {top!r}"
    assert "Run 'mc <command> --help' for details." in top, top

    for name, bad in HELP_COMMANDS.items():
        for args in ([name, "--help"], [name, "-h"], ["help", name], ["--help", name]):
            res = mc(*args)
            assert res.returncode == 0 and res.stderr == "", f"mc {args}: rc={res.returncode} {res.stderr!r}"
            assert res.stdout.startswith(f"Usage:\n  mc {name}"), f"mc {args}: {res.stdout!r}"
            assert "\nOptions:\n" in res.stdout and "\nExamples:\n" in res.stdout, res.stdout
        assert mc("help", name).stdout == mc(name, "--help").stdout

        res = mc(name, *bad)
        lines = res.stderr.splitlines()
        assert res.returncode == 2 and res.stdout == "", f"mc {name} {bad}: rc={res.returncode} {res.stdout!r}"
        assert len(lines) == 2 and lines[0].startswith(f"mc {name}: "), f"mc {name} {bad}: {res.stderr!r}"
        assert lines[1] == f"Run 'mc {name} --help' for usage.", res.stderr

    # --help anywhere before `--` is mc's.
    assert mc("test", "parse", "--help").stdout.startswith("Usage:\n  mc test")
    assert mc("build", "hello.c", "-h").stdout.startswith("Usage:\n  mc build")
    assert "mc tcc --help" in mc("build", "--help").stdout
    # `mc tcc --help` (and `mc help tcc`) is tcc's own help.
    res = mc("tcc", "--help")
    assert res.returncode == 0 and "Usage: tcc" in res.stdout, res.stdout + res.stderr
    assert mc("help", "tcc").stdout == res.stdout

    # After the source file, flags are the program's.
    (cwd / "args.c").write_text(
        '#include <stdio.h>\n'
        'int main(int c, char **v) { for (int i = 1; i < c; i++) printf("[%s]\\n", v[i]); return 0; }\n'
    )
    res = mc("run", "args.c", "--help")
    assert res.returncode == 0 and res.stdout == "[--help]\n", res.stdout + res.stderr
    res = mc("args.c", "-h", "x")
    assert res.returncode == 0 and res.stdout == "[-h]\n[x]\n", res.stdout + res.stderr
    assert mc("run", "--help", "args.c").stdout.startswith("Usage:\n  mc run")

    # Unknown commands, with a suggestion only for a near miss.
    res = mc("biuld")
    assert res.returncode == 2 and res.stderr == (
        "mc: unknown command 'biuld'\nDid you mean 'mc build'?\nRun 'mc --help' for usage.\n"
    ), res.stderr
    res = mc("frobnicate")
    assert res.returncode == 2 and res.stderr == "mc: unknown command 'frobnicate'\nRun 'mc --help' for usage.\n", res.stderr
    res = mc("help", "tset")
    assert res.returncode == 2 and "mc help: unknown command 'tset'\nDid you mean 'mc test'?" in res.stderr, res.stderr

    # Package commands say what they need.
    res = mc("add")
    assert res.returncode == 2 and res.stderr.startswith("mc add: missing the Git URL"), res.stderr
    res = mc("add", "acme/json")
    assert res.returncode == 2 and "'acme/json' is not a Git URL" in res.stderr, res.stderr
    res = mc("update")
    assert res.returncode == 1 and res.stderr.startswith("mc update: no mc.toml found"), res.stderr


def stdio_source_test():
    """mc's Zig code writes to stdout/stderr only through src/stdio/stdio.zig,
    whose writers stream: a positional `File.writer` starts at offset 0 and
    overwrites earlier output when the stream is redirected to a file."""
    direct = re.compile(r"\b(?:File\.(?:stdout|stderr|stdin)\(\)|stdout_file|stderr_file)\s*\.\s*(?:writer|writerStreaming|reader|readerStreaming)\(")
    offenders = []
    for path in sorted((ROOT / "src").rglob("*.zig")):
        rel = path.relative_to(ROOT).as_posix()
        if rel.startswith(("src/runtime/", "src/stdio/")):
            continue
        for n, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            if direct.search(line):
                offenders.append(f"{rel}:{n}: {line.strip()}")
    assert not offenders, "use stdio.stdout/stderr/stdin (src/stdio/stdio.zig) instead of:\n" + "\n".join(offenders)


def redirect_test(tmp):
    """With stdout/stderr redirected to a file that already holds output (the
    caller's, tcc's, a child's), mc's own messages follow it instead of
    overwriting it from offset 0."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    cwd = tmp / "redirect"
    (cwd / "proj" / "src").mkdir(parents=True)
    out = cwd / "out.txt"
    earlier = "earlier output\n"
    env = {**os.environ, "NO_COLOR": "1"}
    env.pop("MC_FMT_ENGINE", None)

    def read():
        return out.read_bytes().decode("utf-8", errors="replace").replace("\r\n", "\n")

    def mc_to_file(*args, where=cwd, both=False):
        """Run mc with stderr (and stdout if `both`) on a file the test has
        already written a line to; return (exit code, file text)."""
        with open(out, "wb") as f:
            f.write(earlier.encode())
            f.flush()
            res = subprocess.run(
                [str(mc_bin), *args], cwd=where, env=env, stdin=subprocess.DEVNULL,
                stdout=f if both else subprocess.DEVNULL, stderr=f, timeout=120,
            )
        return res.returncode, read()

    def in_order(text, parts, what):
        pos = 0
        for part in parts:
            found = text.find(part, pos)
            assert found >= 0, f"{what}: missing (or out of order) {part!r} in:\n{text}"
            pos = found + len(part)

    # mc run: tcc's error, then mc's note.
    (cwd / "tls.c").write_text(
        "static _Thread_local int calls;\nint main(void) { return ++calls - 1; }\n"
    )
    rc, text = mc_to_file("run", "tls.c")
    assert rc == 1, text
    if sys.platform == "darwin":  # tcc refuses thread-locals on macOS at compile time
        in_order(text, [earlier, "thread-local variables are not supported on macOS yet"], "mc run tls.c 2> file")
    else:
        in_order(text, [earlier, "thread-local storage not supported with -run",
                        "mc run: note: thread-local variables can't run in memory"], "mc run tls.c 2> file")

    # mc run: a compile error with a warning before it.
    (cwd / "bad.c").write_text("int main(void) { return helper() }\n")
    rc, text = mc_to_file("run", "bad.c")
    assert rc == 1, text
    in_order(text, [earlier, "warning: implicit declaration of function 'helper'", "error:"], "mc run bad.c 2> file")

    # mc build (project): warnings and errors from several sources.
    proj = cwd / "proj"
    (proj / "mc.toml").write_text('[project]\nname = "redir"\n')
    (proj / "src" / "main.c").write_text(
        "#include <mc/test.h>\nint main(void) { return helper(); }\nint broken(void) { return 1 }\n"
    )
    rc, text = mc_to_file("build", where=proj)
    assert rc == 1, text
    in_order(text, [earlier, "warning: implicit declaration of function 'helper'", "error: ';' expected"], "mc build 2> file")
    rc, text = mc_to_file("run", where=proj)
    assert rc == 1, text
    in_order(text, [earlier, "warning: implicit declaration", "error: ';' expected"], "mc run (project) 2> file")

    # mc test: failures on stdout and stderr, both on one file.
    (proj / "src" / "main.c").write_text(
        "#include <mc/test.h>\nint main(void) { return 0; }\nTEST(fails) { EXPECT_EQ(1, 2); }\n"
    )
    (proj / "src" / "more.test.c").write_text(
        "#include <mc/test.h>\nTEST(passes) { EXPECT_EQ(1, 1); }\nTEST(fails_too) { EXPECT_EQ(3, 4); }\n"
    )
    rc, text = mc_to_file("test", where=proj, both=True)
    assert rc == 1, text
    in_order(text, [earlier, "FAIL fails", "expected: 2", "FAIL fails_too", "expected: 4",
                    "Failures:", "1 passed, 2 failed"], "mc test > file 2>&1")
    # A test file that does not compile: tcc's error inside mc's report.
    (proj / "src" / "broken.test.c").write_text("#include <mc/test.h>\nTEST(nope) { int x = 1 }\n")
    rc, text = mc_to_file("test", where=proj, both=True)
    assert rc == 1, text
    in_order(text, [earlier, "src/broken.test.c", "did not compile", "error:", "Failures:"], "mc test (compile error) > file 2>&1")
    (proj / "src" / "broken.test.c").unlink()

    # mc fmt --check: one line per file.
    (cwd / "a.c").write_text("int  a ;\n")
    (cwd / "b.c").write_text("int  b ;\n")
    rc, text = mc_to_file("fmt", "--check", "a.c", "b.c")
    assert rc == 1, text
    in_order(text, [earlier, "a.c: would be reformatted", "b.c: would be reformatted"], "mc fmt --check 2> file")

    # Help and usage errors.
    rc, text = mc_to_file("--help", both=True)
    assert rc == 0, text
    in_order(text, [earlier, f"mc {mc_version()} - the all-in-one C toolchain", "Run 'mc <command> --help'"], "mc --help > file")
    rc, text = mc_to_file("run", "--help", both=True)
    assert rc == 0 and text.startswith(earlier + "Usage:"), text
    rc, text = mc_to_file("--version", both=True)
    assert rc == 0 and text.startswith(earlier + f"mc {mc_version()} (tcc "), text
    rc, text = mc_to_file("run", "--bogus")
    assert rc == 2, text
    in_order(text, [earlier, "mc run: unknown flag '--bogus'", "Run 'mc run --help' for usage."], "usage error 2> file")

    # The shell's `2>>`: each command appends after what is already there.
    out.write_bytes(b"pre-filled line\n")
    for cmd in ("run tls.c", "fmt --check a.c", "run --bogus"):
        res = subprocess.run(f'"{mc_bin}" {cmd} 2>> out.txt', shell=True, cwd=cwd, env=env,
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, timeout=120)
        assert res.returncode != 0, cmd
    tls_lines = (["thread-local variables are not supported on macOS yet"] if sys.platform == "darwin"
                 else ["thread-local storage not supported with -run", "mc run: note: thread-local variables"])
    in_order(read(), ["pre-filled line\n", *tls_lines, "a.c: would be reformatted",
                      "mc run: unknown flag '--bogus'"], "mc ... 2>> file")


def init_test(tmp):
    """Test `mc init` scaffolding and project mode build execution."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    init_dir = tmp / "init_test"
    init_dir.mkdir(parents=True, exist_ok=True)

    res = subprocess.run([str(mc_bin), "init"], cwd=init_dir, capture_output=True, text=True)
    assert res.returncode == 0, f"mc init failed: {res.stderr}"
    assert (init_dir / "mc.toml").exists(), "mc init did not create mc.toml"
    assert (init_dir / "src" / "main.c").exists(), "mc init did not create src/main.c"
    assert "name    = \"myproject\"" in (init_dir / "mc.toml").read_text()
    assert "Hello World" in (init_dir / "src" / "main.c").read_text()

    res = subprocess.run([str(mc_bin), "build"], cwd=init_dir, capture_output=True, text=True)
    assert res.returncode == 0, f"mc build failed on initialized project: {res.stderr}"

    bin_path = init_dir / "bin" / f"myproject{EXE}"
    assert bin_path.exists(), f"mc build did not create expected binary at {bin_path}"

    res = subprocess.run([str(bin_path)], capture_output=True, text=True)
    assert res.returncode == 0
    assert "Hello World" in res.stdout, f"built binary output unexpected: {res.stdout}"

    # The scaffold's inline TEST runs under `mc test` and is compiled away by
    # `mc build`.
    assert "TEST(greeting)" in (init_dir / "src" / "main.c").read_text()
    assert b"mc_test" not in bin_path.read_bytes(), "mc build linked the scaffold's inline test"
    res = subprocess.run([str(mc_bin), "test"], cwd=init_dir, capture_output=True, text=True)
    assert res.returncode == 0, f"mc test failed on initialized project: {res.stdout}{res.stderr}"
    assert "src/main.c\n  ok   greeting (" in res.stdout, res.stdout
    assert "1 passed, 0 failed (1 file, " in res.stdout, res.stdout

    res = subprocess.run([str(mc_bin), "init"], cwd=init_dir, capture_output=True, text=True)
    assert res.returncode == 1, "mc init succeeded when mc.toml already exists"
    assert "already exists" in res.stderr


def package_kind_test(tmp):
    """A package is not an executable project and cannot be built directly."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    package_dir = tmp / "package_kind"
    (package_dir / "src").mkdir(parents=True)
    (package_dir / "src" / "library.c").write_text("int answer(void) { return 42; }\n")
    (package_dir / "mc.toml").write_text(
        '[project]\nname = "answer"\nkind = "package"\n\n[package]\nsources = ["src/**/*.c"]\n'
    )
    res = subprocess.run([str(mc_bin), "build"], cwd=package_dir, capture_output=True, text=True)
    assert res.returncode == 1
    assert "packages are built by a consuming application" in res.stderr


def package_init_test(tmp):
    """Package initialization creates headers and no application entry point."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    package_dir = tmp / "package_init"
    package_dir.mkdir()
    res = subprocess.run([str(mc_bin), "init", "--package", "https://github.com/acme/mc-json.git"], cwd=package_dir, capture_output=True, text=True)
    assert res.returncode == 0, res.stderr
    assert (package_dir / "include" / "mc-json").is_dir()
    assert not (package_dir / "src" / "main.c").exists()
    assert 'kind = "package"' in (package_dir / "mc.toml").read_text()


def make_git_package(tmp, name, files):
    """A local bare Git repository holding one `kind = "package"` project
    (`files` maps relative paths to contents); returns its file:// URL."""
    remote_src = tmp / f"{name}-src"
    remote = tmp / f"{name}.git"
    remote_src.mkdir(parents=True)
    (remote_src / "mc.toml").write_text(
        f'[project]\nname = "{name}"\nkind = "package"\n\n[package]\nsources = ["src/**/*.c"]\ninclude_dirs = ["include"]\n'
    )
    for rel, text in files.items():
        (remote_src / rel).parent.mkdir(parents=True, exist_ok=True)
        (remote_src / rel).write_text(text)
    subprocess.run(["git", "init"], cwd=remote_src, check=True, capture_output=True)
    subprocess.run(["git", "add", "."], cwd=remote_src, check=True, capture_output=True)
    subprocess.run(["git", "-c", "user.name=mc", "-c", "user.email=mc@example.test", "commit", "-m", "initial"], cwd=remote_src, check=True, capture_output=True)
    subprocess.run(["git", "clone", "--bare", str(remote_src), str(remote)], check=True, capture_output=True)
    return remote.as_uri()


def package_dependency_test(tmp):
    """`mc add file://...` locks a package whose exported header is usable by name."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    url = make_git_package(tmp, "mc-json", {
        "include/mc-json/json.h": "int json_answer(void);\n",
        "src/json.c": "int json_answer(void) { return 42; }\n",
    })

    app = tmp / "json-app"
    (app / "src").mkdir(parents=True)
    (app / "src" / "main.c").write_text('#include <mc-json/json.h>\nint main(void) { return json_answer() == 42 ? 0 : 1; }\n')
    (app / "mc.toml").write_text('[project]\nname = "json-app"\n')
    cache = tmp / "package-cache"
    env = {**os.environ, "MC_PACKAGE_CACHE_DIR": str(cache)}
    res = subprocess.run([str(mc_bin), "add", url], cwd=app, env=env, capture_output=True, text=True)
    assert res.returncode == 0, res.stderr
    assert "tree_hash = \"sha256:" in (app / "mc.lock").read_text()
    lock_path = app / "mc.lock"
    lock = lock_path.read_text()
    lock_path.write_text(lock.replace("sha256:", "sha256:broken", 1))
    res = subprocess.run([str(mc_bin), "build", "--locked"], cwd=app, env=env, capture_output=True, text=True)
    assert res.returncode == 1 and "content hash" in res.stderr, res.stderr
    lock_path.write_text(lock)
    res = subprocess.run([str(mc_bin), "build", "--locked"], cwd=app, env=env, capture_output=True, text=True)
    assert res.returncode == 0, res.stderr
    assert (app / "bin" / f"json-app{EXE}").exists()
    # `mc run` links the locked dependency exactly like `mc build`.
    (app / "src" / "main.c").write_text('#include <mc-json/json.h>\nint main(void) { return json_answer(); }\n')
    res = subprocess.run([str(mc_bin), "run", "--locked"], cwd=app, env=env, capture_output=True, text=True)
    assert res.returncode == 42, res.stdout + res.stderr
    (app / "src" / "main.c").write_text('#include <mc-json/json.h>\nint main(void) { return json_answer() == 42 ? 0 : 1; }\n')

    # `mc test` links dependency sources and include roots like `mc build`.
    (app / "tests").mkdir()
    (app / "tests" / "json.test.c").write_text(
        '#include <mc/test.h>\n#include <mc-json/json.h>\nTEST(answer) { EXPECT_EQ(json_answer(), 42); }\n'
    )
    res = subprocess.run([str(mc_bin), "test"], cwd=app, env=env, capture_output=True, text=True)
    assert res.returncode == 0, res.stdout + res.stderr
    assert "1 passed, 0 failed (1 file, " in res.stdout, res.stdout

    # Checkouts are named by 16 hex digits of sha256(url\nrevision); one made
    # by an older mc under the full 64-digit name is still used, not refetched.
    (checkout,) = [p for p in cache.iterdir() if p.is_dir()]
    assert len(checkout.name) == 16, checkout.name
    revision = re.search(r'revision = "([0-9a-f]+)"', lock).group(1)
    legacy = cache / hashlib.sha256(f"{url}\n{revision}".encode()).hexdigest()
    assert legacy.name.startswith(checkout.name)
    checkout.rename(legacy)
    res = subprocess.run([str(mc_bin), "build", "--locked"], cwd=app, env=env, capture_output=True, text=True)
    assert res.returncode == 0, res.stderr
    assert [p.name for p in cache.iterdir()] == [legacy.name], list(cache.iterdir())

    # A Git failure shows the command and Git's own error output.
    res = subprocess.run([str(mc_bin), "add", (tmp / "missing.git").as_uri()], cwd=app, env=env, capture_output=True, text=True)
    assert res.returncode == 1, res.stderr
    assert "Git could not resolve or fetch the dependency\n  $ git " in res.stderr and "ls-remote" in res.stderr, res.stderr
    assert "fatal:" in res.stderr or "does not appear to be a git repository" in res.stderr, res.stderr

    package_long_path_test(tmp, url, lock)


def package_long_path_test(tmp, url, short_lock):
    """Windows: `mc add` into a package cache whose path is ~200 characters
    (MAX_PATH is 260) works, and writes the same mc.lock as a short cache."""
    if not IS_WINDOWS:
        return
    mc_bin = BUILD_DIR / f"mc{EXE}"
    base = tmp / "deep-cache"
    cache = base / ("d" * (200 - len(str(base)) - 1))
    assert len(str(cache)) == 200, len(str(cache))
    app = tmp / "deep-app"
    (app / "src").mkdir(parents=True)
    (app / "src" / "main.c").write_text('#include <mc-json/json.h>\nint main(void) { return json_answer(); }\n')
    (app / "mc.toml").write_text('[project]\nname = "json-app"\n')
    env = {**os.environ, "MC_PACKAGE_CACHE_DIR": str(cache)}
    res = subprocess.run([str(mc_bin), "add", url], cwd=app, env=env, capture_output=True, text=True)
    assert res.returncode == 0, res.stderr
    assert (app / "mc.lock").read_text() == short_lock
    res = subprocess.run([str(mc_bin), "run", "--locked"], cwd=app, env=env, capture_output=True, text=True)
    assert res.returncode == 42, res.stdout + res.stderr
    # Python's rmtree may trip over the deep checkout; clean it up with the
    # extended-length prefix so the temp directory removal does not.
    shutil.rmtree("\\\\?\\" + str(base), ignore_errors=True)


def long_paths_enabled():
    """Windows' system-wide LongPathsEnabled switch (registry/group policy)."""
    import winreg
    try:
        with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, r"SYSTEM\CurrentControlSet\Control\FileSystem") as key:
            return winreg.QueryValueEx(key, "LongPathsEnabled")[0] == 1
    except OSError:
        return False


def long_path_test(tmp):
    """Windows: mc.exe carries a longPathAware manifest, so `mc build`/`mc run`
    compile sources and headers whose full path is over MAX_PATH (260). The
    compile itself needs LongPathsEnabled=1, so it is skipped without it."""
    if not IS_WINDOWS:
        return
    mc_bin = BUILD_DIR / f"mc{EXE}"
    assert b"<longPathAware" in mc_bin.read_bytes(), "mc.exe has no longPathAware manifest"
    if not long_paths_enabled():
        print("skip: long-path compile test (LongPathsEnabled is not 1)")
        return
    # The project root stays short (a process cwd cannot pass MAX_PATH);
    # only the files inside it are deep.
    proj = tmp / "long-path"
    deep = Path("d" * 100) / ("e" * 100)
    src, inc = proj / "src" / deep, proj / "include" / deep
    src.mkdir(parents=True)
    inc.mkdir(parents=True)
    (proj / "mc.toml").write_text(f'[project]\nname = "deep"\n\n[build]\ninclude_dirs = ["include/{deep.as_posix()}"]\n')
    (inc / "answer.h").write_text("#define ANSWER 40\n")
    (src / "local.h").write_text("#define EXTRA 2\n")
    main_c = src / "main.c"
    main_c.write_text('#include "answer.h"\n#include "local.h"\nint main(void) { return ANSWER + EXTRA; }\n')
    assert len(str(main_c)) > 260 and len(str(inc / "answer.h")) > 260, len(str(main_c))

    def mc(*a):
        return subprocess.run([str(mc_bin), *a], cwd=proj, capture_output=True, text=True)

    res = mc("build")
    assert res.returncode == 0, res.stdout + res.stderr
    assert subprocess.run([str(proj / "bin" / "deep.exe")]).returncode == 42
    res = mc("run")
    assert res.returncode == 42, res.stdout + res.stderr
    # Passthrough mode hands the deep paths straight to tcc.
    res = mc("build", "-I", str(inc), str(main_c), "-o", str(proj / "direct.exe"))
    assert res.returncode == 0, res.stdout + res.stderr
    assert subprocess.run([str(proj / "direct.exe")]).returncode == 42


def unicode_path_test(tmp):
    """Non-ASCII source, header and argument paths compile and open (on
    Windows this relies on mc.exe's UTF-8 active code page)."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    d = tmp / "naïve-日本"
    d.mkdir()
    (d / "hé.h").write_text("#define V 7\n", encoding="utf-8")
    (d / "dätä.txt").write_text("x", encoding="utf-8")
    main_c = d / "mäin.c"
    main_c.write_text(
        '#include <stdio.h>\n#include "hé.h"\n'
        'int main(int argc, char **argv) {\n'
        '    FILE *f = argc > 1 ? fopen(argv[1], "r") : NULL;\n'
        '    if (f) fclose(f);\n'
        '    return argc > 1 ? (f ? V : 1) : V;\n'
        '}\n',
        encoding="utf-8",
    )
    res = subprocess.run([str(mc_bin), "run", str(main_c), "--", str(d / "dätä.txt")], capture_output=True)
    assert res.returncode == 7, res.stdout + res.stderr
    out = d / f"öut{EXE}"
    res = subprocess.run([str(mc_bin), "build", str(main_c), "-o", str(out)], capture_output=True)
    assert res.returncode == 0, res.stdout + res.stderr
    assert subprocess.run([str(out)]).returncode == 7


def test_command_test(tmp):
    """`mc test`: *.test.c discovery anywhere (and exclusion from `mc build`),
    inline TESTs (compiled away by `mc build`), generic comparisons, ASSERT
    from a helper, crash isolation, the failures section, filters, -j,
    JUnit, compile errors, [test] sources, and --watch."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    proj = tmp / "test_cmd"
    (proj / "src").mkdir(parents=True)
    (proj / "tests").mkdir()
    (proj / "mc.toml").write_text('[project]\nname = "calc"\n')
    (proj / "src" / "calc.h").write_text(
        "int add(int a, int b);\nunsigned long long big(void);\nconst char *greet(void);\n"
    )
    # Inline tests: one exercises a static function, one lives next to main().
    (proj / "src" / "calc.c").write_text(
        '#include <mc/test.h>\n#include "calc.h"\n'
        'static int twice(int x) { return x * 2; }\n'
        'int add(int a, int b) { return a + b; }\n'
        'unsigned long long big(void) { return 18446744073709551615ull; }\n'
        'const char *greet(void) { return "hi"; }\n'
        'TEST(twice_is_static) { EXPECT_EQ(twice(21), 42); }\n'
    )
    (proj / "src" / "main.c").write_text(
        '#include <mc/test.h>\n#include <stdio.h>\n#include "calc.h"\n'
        'int main(void) { printf("%d\\n", add(1, 2)); return 0; }\n'
        'TEST(next_to_main) { EXPECT_EQ(add(2, 2), 4); }\n'
    )
    # A colocated test file, and one under tests/ with the same static helper
    # and TEST name: one runner per file keeps them apart.
    (proj / "src" / "calc.test.c").write_text(
        '#include <mc/test.h>\n#include "calc.h"\n'
        'static int two(void) { return 2; }\n'
        'TEST(adds) { EXPECT_EQ(add(1, two()), 3); EXPECT_LT(add(1, 1), 3); }\n'
        'TEST(generic) {\n'
        '    int x = 0; int *p = &x; double d = 0.1 + 0.2; char buf[4] = "hi";\n'
        '    EXPECT_EQ(big(), 18446744073709551615ull); EXPECT_GT(big(), -1); EXPECT_LT(-1, 0u);\n'
        '    EXPECT_EQ(greet(), "hi"); EXPECT_EQ(buf, greet()); EXPECT_STREQ(greet(), "hi");\n'
        '    EXPECT_NE(greet(), "bye"); EXPECT_EQ((const char *)0, (const char *)0);\n'
        '    EXPECT_EQ(p, &x); EXPECT_NOT_NULL(p); EXPECT_NULL((void *)0);\n'
        '    EXPECT_NEAR(d, 0.3, 1e-9); EXPECT_EQ(1.5, 1.5f); EXPECT_EQ(buf[0], \'h\');\n'
        '    EXPECT_MEMEQ("abc", "abc", 3); EXPECT_TRUE(two() == 2); EXPECT_FALSE(two() == 3);\n'
        '}\n'
    )
    (proj / "tests" / "more.test.c").write_text(
        '#include <mc/test.h>\n'
        'static int two(void) { return 2; }\n'
        'TEST(adds) { ASSERT_EQ(two(), 2); }\n'
    )
    # Build outputs and caches are never searched for tests.
    for skipped in ("bin", ".mccache", "tests/.cache"):
        (proj / skipped).mkdir(parents=True, exist_ok=True)
        (proj / skipped / "stale.test.c").write_text('#include <mc/test.h>\nTEST(stale) { EXPECT_TRUE(0); }\n')

    def mc_test(*a):
        return subprocess.run([str(mc_bin), "test", *a], cwd=proj, capture_output=True, text=True)

    res = mc_test()
    assert res.returncode == 0, f"passing suite failed: {res.stdout}{res.stderr}"
    out = res.stdout
    assert "src/calc.c\n  ok   twice_is_static (" in out, out
    assert "src/main.c\n  ok   next_to_main (" in out, out
    assert "src/calc.test.c\n  ok   adds (" in out and "\n  ok   generic (" in out, out
    assert "tests/more.test.c\n  ok   adds (" in out, out
    assert "stale" not in out and "Failures:" not in out, out
    assert "5 passed, 0 failed (4 files, " in out, out

    # `mc build` (default and explicit sources) never compiles *.test.c, and
    # inline tests vanish: no test code, names, or runner references.
    for toml in ('[project]\nname = "calc"\n', '[project]\nname = "calc"\n\n[build]\nsources = ["src/*.c"]\n'):
        (proj / "mc.toml").write_text(toml)
        res = subprocess.run([str(mc_bin), "build"], cwd=proj, capture_output=True, text=True)
        assert res.returncode == 0, res.stdout + res.stderr
        binary = (proj / "bin" / f"calc{EXE}").read_bytes()
        for needle in (b"mc_test", b"twice_is_static", b"next_to_main", b"EXPECT_EQ", b"calc.test.c"):
            assert needle not in binary, f"mc build output contains {needle!r}"
        res = subprocess.run([str(proj / "bin" / f"calc{EXE}")], capture_output=True, text=True)
        assert res.stdout.strip() == "3", res.stdout
        res = subprocess.run([str(mc_bin), "run"], cwd=proj, capture_output=True, text=True)
        assert res.returncode == 0 and res.stdout.strip() == "3", res.stdout + res.stderr
    obj = proj / ("calc.obj" if IS_WINDOWS else "calc.o")
    subprocess.run([str(mc_bin), "build", "-c", "src/calc.c", "-o", str(obj)], cwd=proj, check=True)
    assert b"mc_test" not in obj.read_bytes() and b"twice_is_static" not in obj.read_bytes()
    obj.unlink()
    (proj / "mc.toml").write_text('[project]\nname = "calc"\n')

    # Failures: labelled values, ASSERT from a helper, a crash that does not
    # stop later tests in the same file, and the failures section.
    (proj / "tests" / "fail.test.c").write_text(
        '#include <mc/test.h>\n#include <stdlib.h>\n#include "../src/calc.h"\n'
        'static void positive(int x) { ASSERT_GT(x, 0); }\n'
        'TEST(wrong_sum) { EXPECT_EQ(add(2, 2), 5); }\n'
        'TEST(wrong_big) { EXPECT_EQ(big(), 1u); }\n'
        'TEST(wrong_str) { EXPECT_EQ(greet(), "h\\"o\\n"); }\n'
        'TEST(wrong_ptr) { int x; EXPECT_NULL(&x); }\n'
        'TEST(wrong_double) { EXPECT_EQ(0.1 + 0.2, 0.3); }\n'
        'TEST(wrong_mem) { EXPECT_MEMEQ("abcd", "abXd", 4); }\n'
        'TEST(helper_assert) {\n'
        '    positive(-3);\n'
        '    EXPECT_TRUE(0);\n'
        '}\n'
        'TEST(crashes) { volatile int *p = 0; *p = 1; }\n'
        'TEST(exits) { exit(7); }\n'
        'TEST(after_crash) { EXPECT_GE(add(1, 1), 2); }\n'
    )
    res = mc_test("tests/fail.test.c")
    assert res.returncode == 1, "failing suite exited 0"
    out = res.stdout
    assert "    tests/fail.test.c:5: EXPECT_EQ(add(2, 2), 5)\n      actual:   4\n      expected: 5\n" in out, out
    assert "      actual:   18446744073709551615\n      expected: 1\n" in out, out
    assert '      actual:   "hi"\n      expected: "h\\"o\\n"\n' in out, out
    assert "    tests/fail.test.c:8: EXPECT_NULL(&x)\n      actual:   0x" in out, out
    assert "      actual:   0.30000000000000004\n      expected: 0.3\n" in out, out
    assert "      first difference at byte 2 of 4\n      actual:   61 62 63 64\n      expected: 61 62 58 64\n" in out, out
    assert "    tests/fail.test.c:4: ASSERT_GT(x, 0)\n      left:     -3\n      right:    0\n" in out, out
    assert "tests/fail.test.c:13:" not in out, "ASSERT in a helper did not stop the test"
    assert "  CRASH crashes (" in out and "  CRASH exits (exit code 7)" in out, out
    assert "  ok   after_crash (" in out, "a crash stopped the remaining tests in its file"
    failures = out[out.index("\nFailures:\n"):]
    assert "  tests/fail.test.c:5: wrong_sum\n" in failures, failures
    assert "  tests/fail.test.c:4: helper_assert\n" in failures, failures
    assert "  tests/fail.test.c:15: crashes (crashed: " in failures, failures
    assert "1 passed, 7 failed, 2 crashed (1 file, " in out, out

    # Filters: name substrings, file paths, and directories.
    res = mc_test("adds")
    assert res.returncode == 0, res.stdout + res.stderr
    assert "generic" not in res.stdout and "twice" not in res.stdout, res.stdout
    assert "2 passed, 0 failed, 13 filtered out (2 files, " in res.stdout, res.stdout
    res = mc_test("src/calc.test.c")
    assert res.returncode == 0 and "2 passed, 0 failed (1 file, " in res.stdout, res.stdout
    res = mc_test("src/calc.c")
    assert res.returncode == 0 and "src/calc.c\n  ok   twice_is_static" in res.stdout, res.stdout
    assert "1 passed, 0 failed (1 file, " in res.stdout, res.stdout
    res = mc_test("src/")
    assert res.returncode == 0 and "4 passed, 0 failed (3 files, " in res.stdout, res.stdout
    res = mc_test("no_such_test")
    assert res.returncode == 1 and "no tests match" in res.stderr, res.stdout + res.stderr

    # -j only changes scheduling, never the report.
    def stable(text):
        text = re.sub(r"0x[0-9a-f]+", "0x?", text)  # addresses vary per run
        return re.sub(r"\d+(\.\d+)? m?s\)", "T)", text)
    serial, parallel = mc_test("-j", "1"), mc_test("-j8")
    assert serial.returncode == parallel.returncode == 1
    assert stable(serial.stdout) == stable(parallel.stdout), serial.stdout + parallel.stdout

    # JUnit report.
    res = mc_test("--reporter", "junit", "--output", "out/junit.xml", "tests/fail.test.c")
    xml = (proj / "out" / "junit.xml").read_text()
    assert '<testsuite name="tests/fail.test.c" tests="10" failures="7" errors="2"' in xml, xml
    assert '<testcase name="after_crash" classname="tests/fail.test.c"' in xml, xml
    (proj / "tests" / "fail.test.c").unlink()

    # A test that hangs is killed after the timeout and reported as TIMEOUT;
    # the runner is relaunched, so later tests in the same file still run.
    (proj / "tests" / "hang.test.c").write_text(
        '#include <mc/test.h>\n#include <stdio.h>\n'
        'TEST(before_hang) { EXPECT_TRUE(1); }\n'
        'TEST(hangs) {\n    printf("spinning\\n");\n    for (volatile int i = 0;; i++) {\n    }\n}\n'
        'TEST(after_hang) { EXPECT_TRUE(1); }\n'
    )
    started = time.monotonic()
    res = mc_test("--timeout", "1", "-j", "4", "--reporter", "junit", "--output", "out/hang.xml")
    elapsed = time.monotonic() - started
    assert res.returncode == 1, res.stdout + res.stderr
    out = res.stdout
    assert "tests/hang.test.c\n  ok   before_hang (" in out, out
    assert "  TIMEOUT hangs (timed out after 1 s)\n    spinning\n  ok   after_hang (" in out, out
    assert "  tests/hang.test.c:4: hangs (timed out after 1 s)\n" in out[out.index("\nFailures:\n"):], out
    assert "7 passed, 0 failed, 1 timed out (5 files, " in out, out
    assert elapsed < 9, f"--timeout 1 took {elapsed:.1f} s"
    xml = (proj / "out" / "hang.xml").read_text()
    assert '<testsuite name="tests/hang.test.c" tests="3" failures="0" errors="1"' in xml, xml
    assert '<error type="timeout" message="timed out after 1 s">' in xml, xml
    # [test] timeout, overridden by --timeout (0: none).
    (proj / "mc.toml").write_text('[project]\nname = "calc"\n\n[test]\ntimeout = 1\n')
    res = mc_test("hang.test.c")
    assert "TIMEOUT hangs (timed out after 1 s)" in res.stdout and "ok   after_hang" in res.stdout, res.stdout
    (proj / "mc.toml").write_text('[project]\nname = "calc"\n\n[test]\ntimeout = "soon"\n')
    res = mc_test("hang.test.c")
    assert res.returncode == 1 and "[test] timeout must be a whole number" in res.stderr, res.stderr
    res = mc_test("--timeout", "2", "hang.test.c")
    assert "TIMEOUT hangs (timed out after 2 s)" in res.stdout, res.stdout
    (proj / "mc.toml").write_text('[project]\nname = "calc"\n')
    (proj / "tests" / "hang.test.c").unlink()

    # A test file that does not compile is reported, and the others still run.
    (proj / "tests" / "broken.test.c").write_text('#include <mc/test.h>\nTEST(broken) { EXPECT_EQ(1, 1) }\n')
    res = mc_test()
    assert res.returncode == 1, "compile error exited 0"
    assert "tests/broken.test.c\n  ERROR did not compile" in res.stdout, res.stdout
    assert "\ntests/broken.test.c:2: error:" in res.stdout, res.stdout
    assert "5 passed, 0 failed, 1 file did not run (5 files, " in res.stdout, res.stdout
    (proj / "tests" / "broken.test.c").unlink()

    # [test] sources overrides discovery (every matched .c is a test file).
    (proj / "tests" / "legacy").mkdir()
    (proj / "tests" / "legacy" / "old_test.c").write_text('#include <mc/test.h>\nTEST(legacy) { EXPECT_TRUE(1); }\n')
    (proj / "mc.toml").write_text('[project]\nname = "calc"\n\n[test]\nsources = ["tests/legacy/*.c"]\n')
    res = mc_test()
    assert res.returncode == 0, res.stdout + res.stderr
    assert "tests/legacy/old_test.c\n  ok   legacy (" in res.stdout and "more.test.c" not in res.stdout, res.stdout
    (proj / "mc.toml").write_text('[project]\nname = "calc"\n')

    watch_smoke_test(mc_bin, proj)


def watch_smoke_test(mc_bin, proj):
    """`mc test --watch` reruns after a file changes."""
    proc = subprocess.Popen(
        [str(mc_bin), "test", "--watch", "tests/more.test.c"],
        cwd=proj, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
    )
    lines = []
    reader = threading.Thread(target=lambda: lines.extend(proc.stdout), daemon=True)
    reader.start()

    def wait_for(predicate, timeout=30):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if predicate("".join(lines)):
                return True
            time.sleep(0.1)
        return False

    try:
        assert wait_for(lambda s: "Watching for changes" in s), "".join(lines)
        assert "1 passed, 0 failed" in "".join(lines), "".join(lines)
        (proj / "tests" / "more.test.c").write_text('#include <mc/test.h>\nTEST(changed) { EXPECT_EQ(1, 2); }\n')
        assert wait_for(lambda s: s.count("Watching for changes") >= 2), "".join(lines)
        assert "0 passed, 1 failed" in "".join(lines), "".join(lines)
    finally:
        proc.kill()
        proc.wait(10)


def attribute_test(tmp):
    """`__attribute__` keeps working after system headers. glibc before 2.43
    defines it to nothing for compilers other than GCC/clang (tcc included),
    which silently dropped packed/aligned/constructor in programs and left
    `mc test` finding no tests; mc's <sys/cdefs.h> shim undoes that."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    proj = tmp / "attributes"
    (proj / "src").mkdir(parents=True)
    (proj / "mc.toml").write_text('[project]\nname = "attrs"\n')
    cdefs = "" if IS_WINDOWS else "#include <sys/cdefs.h>\n"
    (proj / "src" / "main.c").write_text(
        "#include <stdio.h>\n#include <stdlib.h>\n#include <string.h>\n" + cdefs +
        "#include <mc/test.h>\n"
        "struct __attribute__((packed)) packed { char c; int i; };\n"
        "struct over { char c __attribute__((aligned(16))); };\n"
        "static int ran;\n"
        "static void init(void) __attribute__((constructor));\n"
        "static void init(void) { ran = 1; }\n"
        "int main(void) {\n"
        '    printf("packed=%d over=%d ctor=%d\\n", (int)sizeof(struct packed), (int)sizeof(struct over), ran);\n'
        "    return 0;\n"
        "}\n"
        "TEST(after_system_headers) { EXPECT_EQ(sizeof(struct packed), 5); EXPECT_EQ(ran, 1); }\n"
    )
    # Code that defines __attribute__ away itself (a common portability
    # fallback) still gets its TESTs registered.
    (proj / "src" / "own.test.c").write_text(
        "#include <stdio.h>\n#define __attribute__(x)\n#include <mc/test.h>\n"
        "TEST(attribute_defined_away) { EXPECT_TRUE(1); }\n"
    )

    def mc(*a):
        return subprocess.run([str(mc_bin), *a], cwd=proj, capture_output=True, text=True)

    want = "packed=5 over=16 ctor=1"
    res = mc("run")
    assert res.returncode == 0 and res.stdout.strip() == want, f"mc run: {res.stdout}{res.stderr}"
    res = mc("build")
    assert res.returncode == 0, f"mc build: {res.stderr}"
    out = subprocess.run([str(proj / "bin" / f"attrs{EXE}")], capture_output=True, text=True).stdout
    assert out.strip() == want, f"built binary: {out!r}"

    res = mc("test")
    assert res.returncode == 0, res.stdout + res.stderr
    assert "ok   after_system_headers (" in res.stdout, res.stdout
    assert "ok   attribute_defined_away (" in res.stdout, res.stdout
    assert "2 passed, 0 failed (2 files, " in res.stdout, res.stdout

    if not IS_WINDOWS:
        # The shim only undoes the C library's definition, not the program's.
        own = proj / "own_define.c"
        own.write_text(
            "#define __attribute__(x)\n#include <stdio.h>\n"
            "#ifndef __attribute__\n#error the program's __attribute__ macro was dropped\n#endif\n"
            "struct __attribute__((packed)) p { char c; int i; };\n"
            'int main(void) { printf("%d\\n", (int)sizeof(struct p)); return 0; }\n'
        )
        res = mc("run", str(own))
        assert res.returncode == 0 and res.stdout.strip() == "8", f"own __attribute__: {res.stdout}{res.stderr}"


def fmt_test(tmp):
    """`mc fmt` with the native formatter: formatting, --check, --stdout, and the
    style precedence ([fmt] in mc.toml laid over the nearest .clang-format)."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    fmt_dir = tmp / "fmt_test"
    fmt_dir.mkdir(parents=True, exist_ok=True)
    env = {k: v for k, v in os.environ.items() if k != "MC_FMT_ENGINE"}

    def mc_fmt(*args, extra_env=None):
        return subprocess.run([str(mc_bin), "fmt", *args], cwd=fmt_dir, capture_output=True,
                              env={**env, **(extra_env or {})})

    def write(path, text):
        path.write_bytes(text.encode())

    def read(path):
        return path.read_bytes().decode()

    src = fmt_dir / "unformatted.c"
    write(src, "int main(void){int x=1;return x;}\n")

    # --check reports the file and changes nothing.
    res = mc_fmt("--check", str(src))
    assert res.returncode == 1 and b"would be reformatted" in res.stderr, res
    assert read(src) == "int main(void){int x=1;return x;}\n"

    # --stdout prints and writes nothing; no flag writes. mc's default style.
    want = "int main(void) {\n    int x = 1;\n    return x;\n}\n"
    res = mc_fmt("--stdout", str(src))
    assert res.returncode == 0 and res.stdout.replace(b"\r\n", b"\n").decode() == want, res
    assert mc_fmt(str(src)).returncode == 0
    assert read(src) == want, read(src)
    res = mc_fmt("--check", str(src))
    assert res.returncode == 0, f"mc fmt --check failed on formatted file: {res.stderr.decode('utf-8', errors='replace')}"

    # A .clang-format is read like clang-format reads it; an unsupported
    # option gets a note, not an error.
    write(fmt_dir / ".clang-format", "---\nBasedOnStyle: Google\nInsertBraces: true\n...\n")
    write(src, "int main(void) {\nint *p = 0; return *p; // done\n}\n")
    res = mc_fmt(str(src))
    assert res.returncode == 0, res
    assert read(src) == "int main(void) {\n  int* p = 0;\n  return *p;  // done\n}\n", read(src)
    assert b"InsertBraces" in res.stderr, res.stderr

    # [fmt] in mc.toml wins, key by key, over the .clang-format. The
    # clang-format spelling of a key works as well as mc's snake_case.
    write(fmt_dir / "mc.toml", '[project]\nname = "fmt_test"\n\n[fmt]\nIndentWidth = 3\n')
    assert mc_fmt(str(src)).returncode == 0
    assert read(src) == "int main(void) {\n   int* p = 0;\n   return *p;  // done\n}\n", read(src)
    write(fmt_dir / "mc.toml", '[project]\nname = "fmt_test"\n\n[fmt]\nindent_width = 2\n'
                              'pointer_alignment = "right"\nspaces_before_trailing_comments = 1\n')
    assert mc_fmt(str(src)).returncode == 0
    assert read(src) == "int main(void) {\n  int *p = 0;\n  return *p; // done\n}\n", read(src)

    # Without a .clang-format, [fmt] is laid over mc's default; nested
    # options are sub-tables.
    (fmt_dir / ".clang-format").unlink()
    write(fmt_dir / "mc.toml", '[project]\nname = "fmt_test"\n\n[fmt]\nbreak_before_braces = "custom"\n\n'
                              '[fmt.brace_wrapping]\nafter_function = true\n')
    assert mc_fmt(str(src)).returncode == 0
    assert read(src) == "int main(void)\n{\n    int *p = 0;\n    return *p; // done\n}\n", read(src)

    # The escape hatch runs clang-format with the same resolved style.
    if shutil.which("clang-format"):
        write(src, "int main(void){int *p=0;return *p;}\n")
        res = mc_fmt("--stdout", str(src), extra_env={"MC_FMT_ENGINE": "clang-format"})
        out = res.stdout.replace(b"\r\n", b"\n").decode()
        assert res.returncode == 0 and out == "int main(void)\n{\n    int *p = 0;\n    return *p;\n}\n", res


def lint_test(tmp):
    """`mc lint`: native checks, clang-tidy's output format, exit codes,
    `.clang-tidy` and `[lint]` precedence, NOLINT, whole-project runs and
    the MC_LINT_ENGINE=clang-tidy escape hatch."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    lint_dir = tmp / "lint_test"
    (lint_dir / "src").mkdir(parents=True, exist_ok=True)

    def lint(*args, cwd=lint_dir, env=None):
        full_env = None
        if env:
            full_env = os.environ.copy()
            full_env.update(env)
        return subprocess.run([str(mc_bin), "lint", *args], cwd=cwd, capture_output=True, text=True, env=full_env)

    clean_c = lint_dir / "clean.c"
    clean_c.write_text("int main(void) { return 0; }\n")
    invalid_c = lint_dir / "invalid.c"
    invalid_c.write_text("int main(void) { return 0 }\n")
    bad_c = lint_dir / "bad.c"
    bad_c.write_text(
        "#define SQ(x) (x * x)\n"
        "static int unused_fn(void) { return 1; }\n"
        "int main(void) {\n"
        "    int a = 2;\n"
        "    if (a = 3) a++;\n"
        "    if (a = 4) return SQ(a); // NOLINT(clang-diagnostic-parentheses)\n"
        "    return 0;\n"
        "}\n"
    )

    res = lint(str(clean_c))
    assert res.returncode == 0 and res.stdout == "" and res.stderr == "", res

    # A compile error is a clang-diagnostic-error finding, and fails.
    res = lint("--syntax-only", str(invalid_c))
    assert res.returncode == 1, res
    assert "invalid.c:1:" in res.stdout and "error:" in res.stdout and "[clang-diagnostic-error]" in res.stdout, res

    # Default checks: clang-tidy's format on stdout, the summary on stderr,
    # warnings exit 0.
    res = lint(str(bad_c))
    assert res.returncode == 0, res
    out = res.stdout.replace("\r\n", "\n")
    assert f"{bad_c.name}:1:16: warning: macro argument should be enclosed in parentheses [bugprone-macro-parentheses]" in out, out
    assert ":2:12: warning: unused function 'unused_fn' [clang-diagnostic-unused-function]" in out, out
    assert ":5:11: warning: using the result of an assignment as a condition without parentheses [clang-diagnostic-parentheses]" in out, out
    assert "    5 |     if (a = 3) a++;\n      |           ^\n" in out, out
    assert ":6:" not in out, f"NOLINT(check) did not suppress: {out}"
    assert "warnings generated." in res.stderr and "Suppressed 1 warnings (1 NOLINT)." in res.stderr, res.stderr

    # .clang-tidy: Checks append to mc's defaults; WarningsAsErrors fails
    # the run and marks the finding.
    (lint_dir / "mc.toml").write_text('[project]\nname = "lint_test"\n')
    (lint_dir / ".clang-tidy").write_text(
        "Checks: '-clang-diagnostic-unused-function,readability-braces-around-statements'\n"
        "WarningsAsErrors: 'clang-diagnostic-parentheses'\n"
    )
    res = lint(str(bad_c))
    assert res.returncode == 1, res
    assert "unused_fn" not in res.stdout, res.stdout
    assert ":5:15: warning: statement should be inside braces [readability-braces-around-statements]" in res.stdout, res.stdout
    assert ("error: using the result of an assignment as a condition without parentheses "
            "[clang-diagnostic-parentheses,-warnings-as-errors]") in res.stdout, res.stdout
    assert "and 1 error generated." in res.stderr, res.stderr

    # [lint] in mc.toml overrides .clang-tidy key by key: its checks replace
    # the file's Checks, its WarningsAsErrors is kept from .clang-tidy.
    (lint_dir / "mc.toml").write_text('[project]\nname = "lint_test"\n\n[lint]\nchecks = ["-*", "clang-diagnostic-parentheses"]\n')
    res = lint(str(bad_c))
    assert res.returncode == 1, res
    lines = [ln for ln in res.stdout.splitlines() if ": warning: " in ln or ": error: " in ln]
    assert len(lines) == 1 and "[clang-diagnostic-parentheses,-warnings-as-errors]" in lines[0], res.stdout
    (lint_dir / "mc.toml").write_text(
        '[project]\nname = "lint_test"\n\n[lint]\nchecks = "-*,clang-diagnostic-parentheses,cert-err33-c,no-such-check"\n'
        "warnings_as_errors = false\n"
    )
    res = lint(str(bad_c))
    assert res.returncode == 0, res
    assert "check 'no-such-check' is not implemented natively" in res.stderr, res.stderr
    res = lint("--list-checks")
    assert res.returncode == 0, res
    assert "    cert-err33-c\n" in res.stdout.replace("\r\n", "\n") and "unused-function" not in res.stdout, res.stdout

    # An unmatched NOLINTBEGIN is an error, as in clang-tidy.
    nolint_c = lint_dir / "nolint.c"
    nolint_c.write_text("// NOLINTBEGIN(clang-diagnostic-parentheses)\nint main(void) { return 0; }\n")
    res = lint(str(nolint_c))
    assert res.returncode == 1 and "[clang-tidy-nolint]" in res.stdout, res

    # --fix applies the reported findings' fixes in place (NOLINT'd ones
    # stay) and notes each one; a fix that overlaps an earlier one waits for
    # the next run; a file with compile errors is left alone.
    (lint_dir / "mc.toml").write_text(
        '[project]\nname = "lint_test"\n\n[lint]\n'
        'checks = "-*,bugprone-macro-parentheses,readability-braces-around-statements,readability-else-after-return,'
        'readability-duplicate-include,clang-diagnostic-parentheses"\nwarnings_as_errors = false\n'
    )
    fix_c = lint_dir / "fix.c"
    fix_c.write_text(
        "#include <stdio.h>\n#include <stdio.h>\n#define ADD(a, b) a + b\n"
        "int f(int a) {\n"
        "    if (a = 2) return 1;\n"
        "    if (a)\n        return ADD(a, 1);\n    else\n        a++;\n"
        "    while (a) a--; // NOLINT\n"
        "    return a;\n}\n"
    )
    res = lint("--fix", str(fix_c))
    assert res.returncode == 0, res
    out = res.stdout.replace("\r\n", "\n")
    assert f"{fix_c.name}:2:1: warning: duplicate include [readability-duplicate-include]\n" in out, out
    assert f"{fix_c.name}:2:1: note: FIX-IT applied suggested code changes\n" in out, out
    assert f"{fix_c.name}:8:5: note: this fix will not be applied because it overlaps with another fix\n" in out, out
    assert "mc lint: applied 5 of 6 suggested fixes." in res.stderr, res.stderr
    head = "#include <stdio.h>\n#define ADD(a, b) (a + b)\nint f(int a) {\n    if (a = 2) { return 1; }\n"
    tail = "    while (a) a--; // NOLINT\n    return a;\n}\n"
    assert fix_c.read_text() == head + "    if (a) {\n        return ADD(a, 1);\n    } else {\n        a++;\n    }\n" + tail, fix_c.read_text()
    # The next run: the else after the braced branch, and the arguments of
    # the now parenthesized macro.
    res = lint("--fix", str(fix_c))
    assert res.returncode == 0 and "mc lint: applied 3 of 3 suggested fixes." in res.stderr, res
    head = head.replace("(a + b)", "((a) + (b))")
    fixed = head + "    if (a) {\n        return ADD(a, 1);\n    }\n    a++;\n" + tail
    assert fix_c.read_text() == fixed, fix_c.read_text()
    # Nothing left but the assignment, whose two fixes are alternatives for
    # the editor that --fix doesn't apply (as clang-tidy's notes).
    res = lint("--fix", str(fix_c))
    assert res.returncode == 0 and fix_c.read_text() == fixed, res
    assert "FIX-IT" not in res.stdout and "[clang-diagnostic-parentheses]" in res.stdout, res
    broken = "#define ADD(a, b) a + b\nint f(void) { return ADD(1, 2) }\n"
    fix_c.write_text(broken)
    res = lint("--fix", str(fix_c))
    assert res.returncode == 1 and fix_c.read_text() == broken, res
    assert "found compile errors; fixes were not applied" in res.stderr, res.stderr
    res = lint("--fix", "--list-checks")
    assert res.returncode == 2, res
    fix_c.unlink()

    # No files: the project's own sources (build sources, tests, headers).
    (lint_dir / ".clang-tidy").unlink()
    for f in (clean_c, invalid_c, bad_c, nolint_c):
        f.unlink()
    (lint_dir / "src" / "main.c").write_text("int main(void) { int x; if (x = 1) return 1; return 0; }\n")
    (lint_dir / "src" / "util.h").write_text("#define TWICE(v) v + v\n")
    (lint_dir / "mc.toml").write_text('[project]\nname = "lint_test"\n\n[build]\nsources = ["src/main.c"]\n')
    res = lint()
    assert res.returncode == 0, res
    assert "main.c:1:" in res.stdout and "util.h:1:" in res.stdout, res.stdout
    sub = lint(cwd=lint_dir / "src")
    assert sub.returncode == 0 and "main.c:1:" in sub.stdout, sub

    outside = tmp / "lint_no_project"
    outside.mkdir(exist_ok=True)
    res = lint(cwd=outside)
    assert res.returncode == 1 and "no mc.toml found" in res.stderr, res
    res = lint("--no-such-flag", cwd=outside)
    assert res.returncode == 2, res

    # The escape hatch runs clang-tidy with the same configuration.
    if shutil.which("clang-tidy"):
        (lint_dir / "mc.toml").write_text(
            '[project]\nname = "lint_test"\n\n[build]\nsources = ["src/main.c"]\n\n'
            '[lint]\nchecks = "-*,bugprone-assignment-in-if-condition"\nwarnings_as_errors = true\n'
        )
        res = lint(str(Path("src") / "main.c"), env={"MC_LINT_ENGINE": "clang-tidy"})
        assert res.returncode == 1, res
        assert "[bugprone-assignment-in-if-condition" in res.stdout + res.stderr, res


def lint_compile_db_test(tmp):
    """With MC_LINT_ENGINE=clang-tidy in a project, `mc lint` writes
    .mccache/compile_commands.json with the mc.toml include dirs and
    defines, and points clang-tidy at it. The native engine compiles with
    the same flags."""
    import json

    mc_bin = BUILD_DIR / f"mc{EXE}"
    proj = tmp / "lint_compile_db_test"
    (proj / "include").mkdir(parents=True)
    (proj / "include" / "hdr.h").write_text("#define VAL 42\n")
    (proj / "src").mkdir()
    (proj / "src" / "util.c").write_text('#include "hdr.h"\nint util(void) { return VAL + APP_VER; }\n')
    (proj / "tools").mkdir()
    (proj / "tools" / "gen.c").write_text("int main(void) { return 0; }\n")
    (proj / "mc.toml").write_text(
        '[project]\nname = "lintdb"\n\n[build]\ninclude_dirs = ["include"]\ndefines = ["APP_VER=1"]\n'
        '\n[lint]\nchecks = "-*,bugprone-*"\n'
    )

    # Native: the include dir and define resolve (no clang-diagnostic-error).
    res = subprocess.run([str(mc_bin), "lint", str(Path("src") / "util.c")], cwd=proj, capture_output=True, text=True)
    assert res.returncode == 0 and "error" not in res.stdout, res
    assert not (proj / ".mccache" / "compile_commands.json").exists(), "the native engine wrote a compile database"

    if not shutil.which("clang-tidy"):
        return
    env = os.environ.copy()
    env["MC_LINT_ENGINE"] = "clang-tidy"
    subprocess.run([str(mc_bin), "lint", str(Path("tools") / "gen.c")], cwd=proj, check=True, env=env)

    cc_json = proj / ".mccache" / "compile_commands.json"
    assert cc_json.exists(), "mc lint did not write .mccache/compile_commands.json"
    data = json.loads(cc_json.read_text())
    files = sorted(Path(entry["file"]).name for entry in data)
    assert files == ["gen.c", "util.c"], f"compile_commands.json files: {files!r}"
    cmd = data[0]["command"]
    for flag in ("-std=c99", "-Iinclude", "-DAPP_VER=1"):
        assert flag in cmd, f"{flag} missing in compile_commands.json: {cmd!r}"


class LspClient:
    """Minimal LSP client over a subprocess's stdio (Content-Length framing)."""

    def __init__(self, argv, cwd, env=None):
        import queue
        import threading

        self.proc = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.messages = queue.Queue()
        self.next_id = 0
        threading.Thread(target=self._read_loop, daemon=True).start()

    def _read_loop(self):
        import json

        out = self.proc.stdout
        while True:
            length = None
            while True:
                line = out.readline()
                if not line:
                    self.messages.put(None)
                    return
                line = line.strip()
                if not line:
                    break
                name, _, value = line.decode("ascii").partition(":")
                if name.strip().lower() == "content-length":
                    length = int(value.strip())
            self.messages.put(json.loads(out.read(length)))

    def send(self, payload):
        import json

        body = json.dumps(payload).encode("utf-8")
        self.proc.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
        self.proc.stdin.flush()

    def request(self, method, params=None):
        self.next_id += 1
        self.send({"jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params})
        return self.wait(lambda m: m.get("id") == self.next_id and "method" not in m)

    def notify(self, method, params=None):
        self.send({"jsonrpc": "2.0", "method": method, "params": params})

    def wait(self, predicate, timeout=30):
        import queue

        while True:
            try:
                msg = self.messages.get(timeout=timeout)
            except queue.Empty:
                raise AssertionError("timed out waiting for an LSP message")
            assert msg is not None, f"mc lsp closed its output early: {self.proc.stderr.read().decode(errors='replace')}"
            if predicate(msg):
                return msg

    def diagnostics_for(self, uri):
        return self.wait(lambda m: m.get("method") == "textDocument/publishDiagnostics" and m["params"]["uri"] == uri)["params"]


def lsp_test(tmp):
    """Native `mc lsp`: lifecycle, document sync and libtcc diagnostics."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    lsp_dir = tmp / "lsp_native_test"
    (lsp_dir / "include").mkdir(parents=True)
    (lsp_dir / "include" / "hdr.h").write_text("#define VAL 42\n")
    (lsp_dir / "src").mkdir()
    main_c = lsp_dir / "src" / "main.c"
    good = '#include "hdr.h"\nint main(void) {\n    return VAL + APP_VER;\n}\n'
    main_c.write_text(good)
    (lsp_dir / "mc.toml").write_text(
        '[project]\nname = "lsptest"\n\n[build]\ninclude_dirs = ["include"]\ndefines = ["APP_VER=1"]\n'
    )
    # VS Code spells drive letters lower-case with an encoded colon.
    uri = main_c.resolve().as_uri()
    if IS_WINDOWS:
        uri = "file:///" + uri[len("file:///"):][0].lower() + "%3A" + uri[len("file:///") + 2:]

    client = LspClient([str(mc_bin), "lsp"], cwd=lsp_dir)
    try:
        early = client.request("textDocument/hover", {})
        assert early["error"]["code"] == -32002, early

        init = client.request("initialize", {"processId": None, "rootUri": lsp_dir.resolve().as_uri(), "capabilities": {}})
        caps = init["result"]["capabilities"]
        assert caps["textDocumentSync"] == {"openClose": True, "change": 1}, caps
        client.notify("initialized", {})

        # Missing ';' after line 3; tcc reports it at the next token, the '}' on
        # line 4 (0-based 3).
        broken = '#include "hdr.h"\nint main(void) {\n    return VAL + APP_VER\n}\n'
        client.notify("textDocument/didOpen", {"textDocument": {"uri": uri, "languageId": "c", "version": 1, "text": broken}})
        params = client.diagnostics_for(uri)
        diags = params["diagnostics"]
        assert len(diags) == 1, diags
        assert diags[0]["severity"] == 1, diags
        assert diags[0]["range"]["start"]["line"] == 3, diags
        assert "';' expected" in diags[0]["message"], diags
        assert params["version"] == 1, params

        # Fixed buffer (include dir, define and quoted include all resolve) -> empty diagnostics.
        client.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 2}, "contentChanges": [{"text": good}]})
        params = client.diagnostics_for(uri)
        assert params["diagnostics"] == [], params
        assert params["version"] == 2, params

        # Error in an included header is attributed to the #include line.
        (lsp_dir / "include" / "bad.h").write_text("static int broken(void) {\n    return 0\n}\n")
        with_bad = 'int x;\n#include "bad.h"\nint main(void) { return 0; }\n'
        client.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 3}, "contentChanges": [{"text": with_bad}]})
        diags = client.diagnostics_for(uri)["diagnostics"]
        assert len(diags) == 1 and diags[0]["range"]["start"]["line"] == 1, diags
        assert "bad.h" in diags[0]["message"], diags

        # mc lint's native checks publish alongside, as source "mc lint" with
        # the check name as code; NOLINT and `[lint]` apply as in `mc lint`.
        linted = ("#define MUL(a, b) ((a) * b)\nint main(void) {\n    int a = 1;\n    if (a = 2) return MUL(a, a);\n"
                  "    if (a = 3) return 1; // NOLINT\n    return 0;\n}\n")
        client.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 5}, "contentChanges": [{"text": linted}]})
        diags = client.diagnostics_for(uri)["diagnostics"]
        lint_diags = sorted((d["code"], d["range"]["start"]["line"], d["range"]["start"]["character"], d["severity"])
                            for d in diags if d["source"] == "mc lint")
        assert lint_diags == [
            ("bugprone-macro-parentheses", 0, 25, 2),
            ("clang-diagnostic-parentheses", 3, 10, 2),
        ], diags
        assert all(d["source"] in ("mc", "mc lint") for d in diags), diags

        # TEST() bodies compile with MC_TEST, as under `mc test`, so their errors show.
        in_test = '#include <mc/test.h>\nTEST(t) {\n    EXPECT_EQ(1, 1)\n}\n'
        client.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 4}, "contentChanges": [{"text": in_test}]})
        diags = client.diagnostics_for(uri)["diagnostics"]
        assert len(diags) == 1 and diags[0]["range"]["start"]["line"] == 3, diags

        # Two independent errors in two functions: the second compile blanks
        # the first body and finds the other one. The undeclared identifier
        # is underlined by itself, not the whole line.
        two = (
            "int f(void) {\n"
            "    return missing_a + 1;\n"
            "}\n"
            "int g(void) {\n"
            "    int x = 1;\n"
            "    return x + missing_b;\n"
            "}\n"
        )
        client.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 5}, "contentChanges": [{"text": two}]})
        diags = client.diagnostics_for(uri)["diagnostics"]
        errors = [d for d in diags if d["severity"] == 1]
        assert [d["range"]["start"]["line"] for d in errors] == [1, 5], diags
        assert "'missing_a' undeclared" in errors[0]["message"], diags
        assert errors[0]["range"] == {"start": {"line": 1, "character": 11}, "end": {"line": 1, "character": 20}}, errors[0]
        assert errors[1]["range"] == {"start": {"line": 5, "character": 15}, "end": {"line": 5, "character": 24}}, errors[1]

        # Inactive preprocessor regions: faded (Unnecessary) hints over the
        # skipped lines, and no semantic tokens there. APP_VER comes from
        # mc.toml and _WIN32/__linux__ from tcc's predefined macros.
        cond = (
            "int live(int v);\n"  # 0
            "#ifdef NOT_DEFINED\n"  # 1
            "int dead(int v) { return live(v); }\n"  # 2
            "#define DEAD 1\n"  # 3
            "#else\n"  # 4
            "int alive(int v) { return live(v); }\n"  # 5
            "#endif\n"  # 6
            "#if APP_VER > 1\n"  # 7
            "int too_new;\n"  # 8
            "#endif\n"  # 9
            "#if defined(_WIN32) || defined(__linux__) || defined(__APPLE__)\n"  # 10
            "int on_host;\n"  # 11
            "#endif\n"  # 12
        )
        client.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 6}, "contentChanges": [{"text": cond}]})
        params = client.diagnostics_for(uri)
        hints = params["diagnostics"]
        assert all(d["severity"] == 4 and d["tags"] == [1] and d["message"] == "inactive preprocessor region" for d in hints), hints
        assert [(d["range"]["start"]["line"], d["range"]["end"]["line"]) for d in hints] == [(2, 3), (8, 8)], hints
        assert hints[0]["range"]["start"]["character"] == 0 and hints[0]["range"]["end"]["character"] == 14, hints
        tokens = client.request("textDocument/semanticTokens/full", {"textDocument": {"uri": uri}})["result"]["data"]
        token_lines, line = [], 0
        for i in range(0, len(tokens), 5):
            line += tokens[i]
            token_lines.append(line)
        assert 0 in token_lines and 5 in token_lines and 11 in token_lines, token_lines
        assert not {2, 3, 8} & set(token_lines), token_lines

        missing = client.request("textDocument/codeLens", {})
        assert missing["error"]["code"] == -32601, missing

        client.notify("textDocument/didClose", {"textDocument": {"uri": uri}})
        assert client.diagnostics_for(uri)["diagnostics"] == []

        assert client.request("shutdown")["result"] is None
        client.notify("exit")
        assert client.proc.wait(timeout=10) == 0, "mc lsp did not exit 0 after shutdown+exit"
    finally:
        if client.proc.poll() is None:
            client.proc.kill()


def tcc_keywords_test():
    """The LSP's keyword list (csyntax.tcc_keywords) is exactly the keyword
    section of the pinned tcc's tcctok.h, plus `_Noreturn`."""
    tcctok = (package_dir("tinycc") / "src" / "tcctok.h").read_text()
    section = tcctok.split("/* keywords */", 1)[1].split("/* the following are not keywords", 1)[0]
    tcc = set(re.findall(r'DEF\(\w+, "(\w+)"\)', section)) | {"_Noreturn"}
    csyntax = (ROOT / "src" / "cparse" / "csyntax.zig").read_text()
    block = csyntax.split("pub const tcc_keywords = [_][]const u8{", 1)[1].split("};", 1)[0]
    lsp = set(re.findall(r'"(\w+)"', block))
    assert lsp == tcc, f"keywords only in tcc: {sorted(tcc - lsp)}; only in the LSP: {sorted(lsp - tcc)}"
    assert "typeof_unqual" in lsp and "__typeof_unqual__" in lsp and "_Optional" not in lsp


def lsp_tcc_upstream_test(tmp):
    """`mc lsp` and `mc run`/`mc test` on what the upstream tcc merge changed: typeof_unqual,
    the new assignment/conversion diagnostics, and thread-local storage under -run."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    proj = tmp / "lsp_tcc_upstream"
    (proj / "src").mkdir(parents=True)
    (proj / "mc.toml").write_text('[project]\nname = "upstream"\n')
    main_c = proj / "src" / "main.c"
    text = (
        "const int limit = 10;\n"  # 0
        "typeof_unqual(limit) counter;\n"  # 1
        "_Thread_local int tls_counter = 5;\n"  # 2
        "__thread int tls_zero;\n"  # 3
        "struct P { const int x; int y; };\n"  # 4
        "int pick(typeof_unqual(limit) a, __typeof_unqual__(limit) b) { return a + b; }\n"  # 5
        "int main(void) {\n"  # 6
        "    __typeof_unqual__(limit) local = 1;\n"  # 7
        "    struct P p = {1, 2}, q = {3, 4};\n"  # 8
        "    p = q;\n"  # 9
        "    counter = local + pick(1, 2) + tls_counter + tls_zero + p.y;\n"  # 10
        "    return counter;\n"  # 11
        "}\n"  # 12
        "double scale(void) {\n"  # 13
        "    char buf[4];\n"  # 14
        "    double d = buf;\n"  # 15
        "    return d;\n"  # 16
        "}\n"  # 17
    )
    if sys.platform == "darwin":
        # tcc refuses thread-local variables on macOS (no Mach-O TLV support
        # yet); keep the line numbers, drop the storage class.
        text = text.replace("_Thread_local int tls_counter", "int tls_counter").replace("__thread int tls_zero", "int tls_zero")
    main_c.write_text(text)
    lines = text.split("\n")
    uri = main_c.resolve().as_uri()

    def span(r):
        assert r["start"]["line"] == r["end"]["line"], r
        return r["start"]["line"], lines[r["start"]["line"]][r["start"]["character"]:r["end"]["character"]]

    client = LspClient([str(mc_bin), "lsp"], cwd=proj)
    try:
        init = client.request("initialize", {"processId": None, "rootUri": proj.resolve().as_uri(), "capabilities": {}})
        legend = init["result"]["capabilities"]["semanticTokensProvider"]["legend"]
        client.notify("initialized", {})
        client.notify("textDocument/didOpen", {"textDocument": {"uri": uri, "languageId": "c", "version": 1, "text": text}})

        # The read-only warning underlines the struct written; the
        # pointer->double error (in another function: the second pass finds
        # it) the value, not the quoted 'char [4]'; thread-local variables
        # compile as an object file without complaint.
        diags = client.diagnostics_for(uri)["diagnostics"]
        got = sorted((d["severity"], *span(d["range"]), d["message"]) for d in diags)
        assert got == [
            (1, 15, "buf", "cannot convert 'char [4]' to 'double'"),
            (2, 9, "p", "assignment of read-only location"),
        ], diags

        # typeof_unqual is a keyword (both spellings); the names it declares are indexed.
        data = client.request("textDocument/semanticTokens/full", {"textDocument": {"uri": uri}})["result"]["data"]
        tokens, line, col = {}, 0, 0
        for i in range(0, len(data), 5):
            line += data[i]
            col = col + data[i + 1] if data[i] == 0 else data[i + 1]
            tokens[(line, col)] = (lines[line][col:col + data[i + 2]], legend["tokenTypes"][data[i + 3]])
        assert tokens[(1, 0)] == ("typeof_unqual", "keyword"), tokens
        assert tokens[(1, 21)] == ("counter", "variable"), tokens
        assert tokens[(7, 4)] == ("__typeof_unqual__", "keyword"), tokens
        assert tokens[(7, 29)] == ("local", "variable"), tokens
        assert tokens[(10, 14)] == ("local", "variable"), tokens
        assert tokens[(5, 30)] == ("a", "parameter"), tokens

        symbols = client.request("textDocument/documentSymbol", {"textDocument": {"uri": uri}})["result"]
        counter = next(s for s in symbols if s["name"] == "counter")
        assert counter["detail"] == "typeof_unqual(limit) counter", counter
        at = lambda line, ch: {"textDocument": {"uri": uri}, "position": {"line": line, "character": ch}}
        definition = client.request("textDocument/definition", at(10, 6))["result"]
        assert [(d["range"]["start"]["line"], d["range"]["start"]["character"]) for d in definition] == [(1, 21)], definition
        local = client.request("textDocument/definition", at(10, 16))["result"]
        assert [(d["range"]["start"]["line"], d["range"]["start"]["character"]) for d in local] == [(7, 29)], local
        hover = client.request("textDocument/hover", at(10, 16))["result"]
        assert "__typeof_unqual__(limit) local" in hover["contents"]["value"], hover

        # Completion offers both spellings; inlay hints name typeof_unqual parameters.
        items = client.request("textDocument/completion", at(11, 4))["result"]["items"]
        assert {"typeof_unqual", "__typeof_unqual__"} <= {i["label"] for i in items if i["kind"] == 14}, items
        hints = client.request("textDocument/inlayHint", {
            "textDocument": {"uri": uri}, "range": {"start": {"line": 10, "character": 0}, "end": {"line": 11, "character": 0}},
        })["result"]
        assert [(h["position"]["character"], h["label"]) for h in hints] == [(27, "a:"), (30, "b:")], hints

        assert client.request("shutdown")["result"] is None
        client.notify("exit")
        assert client.proc.wait(timeout=10) == 0
    finally:
        if client.proc.poll() is None:
            client.proc.kill()

    # The thread-local variables are fine for `mc build`, but tcc's -run
    # can't load them: `mc run` and `mc test` add a note to tcc's error.
    main_c.write_text(
        "#include <stdio.h>\n#include <mc/test.h>\n"
        "static _Thread_local int calls;\n"
        "int bump(void) { return ++calls; }\n"
        "int main(void) { printf(\"%d\\n\", bump()); return 0; }\n"
        "TEST(bumps) { EXPECT_EQ(bump(), 1); }\n"
    )
    if sys.platform == "darwin":
        res = subprocess.run([str(mc_bin), "build"], cwd=proj, capture_output=True, text=True)
        assert res.returncode != 0 and "thread-local variables are not supported on macOS yet" in res.stdout + res.stderr, res
        res = subprocess.run([str(mc_bin), "run"], cwd=proj, capture_output=True, text=True)
        assert res.returncode != 0 and "not supported on macOS yet" in res.stdout + res.stderr and "note" not in res.stderr, res
        return
    subprocess.run([str(mc_bin), "build"], cwd=proj, check=True, capture_output=True)
    res = subprocess.run([str(proj / "bin" / f"upstream{EXE}")], capture_output=True, text=True)
    assert res.returncode == 0 and res.stdout.strip() == "1", res
    res = subprocess.run([str(mc_bin), "run"], cwd=proj, capture_output=True, text=True)
    assert res.returncode == 1, res
    assert "thread-local storage not supported with -run" in res.stderr, res.stderr
    assert "mc run: note: thread-local variables can't run in memory (tcc -run); build with `mc build` and run the binary" in res.stderr, res.stderr
    single = subprocess.run([str(mc_bin), "run", str(main_c)], cwd=proj, capture_output=True, text=True)
    assert single.returncode == 1 and f"build with `mc build {main_c}`" in single.stderr, single.stderr
    res = subprocess.run([str(mc_bin), "test"], cwd=proj, capture_output=True, text=True)
    assert res.returncode == 1, res
    assert "note: mc test runs tests in memory (tcc -run), which can't load thread-local variables" in res.stdout, res.stdout
    # No note when the program merely exits 1 (no thread-local variables).
    main_c.write_text("int main(void) { return 1; }\n")
    res = subprocess.run([str(mc_bin), "run"], cwd=proj, capture_output=True, text=True)
    assert res.returncode == 1 and "note" not in res.stderr, res


def lsp_navigation_test(tmp):
    """Native `mc lsp` navigation: documentSymbol, definition, hover, workspace/symbol, completion,
    references, documentHighlight, rename, signatureHelp, semantic tokens, inlay hints and folding."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    proj = tmp / "lsp_nav_test"
    (proj / "include").mkdir(parents=True)
    (proj / "src").mkdir()
    (proj / "mc.toml").write_text('[project]\nname = "navtest"\n\n[build]\ninclude_dirs = ["include"]\n')
    (proj / "include" / "lib.h").write_text(
        "#ifndef LIB_H\n"
        "#define LIB_H\n"
        "\n"
        "/* A point on the grid. */\n"
        "struct Point {\n"
        "    int x;\n"
        "    int y;\n"
        "};\n"
        "\n"
        "/** Add two integers and return the sum. */\n"
        "int add(int a, int b);\n"
        "\n"
        "#endif\n"
    )
    (proj / "src" / "lib.c").write_text('#include "lib.h"\n\nint add(int a, int b) {\n    return a + b;\n}\n')
    main_c = proj / "src" / "main.c"
    main_text = (
        '#include "lib.h"\n'
        "\n"
        "static int counter;\n"
        "\n"
        "int main(void) {\n"
        "    struct Point p = {1, 2};\n"
        "    return add(p.x, p.y) + counter;\n"
        "}\n"
    )
    main_c.write_text(main_text)

    def same_file(uri, path):
        from urllib.parse import unquote, urlparse

        raw = unquote(urlparse(uri).path)
        if IS_WINDOWS and raw.startswith("/"):
            raw = raw[1:]
        return Path(raw).resolve() == path.resolve()

    uri = main_c.resolve().as_uri()
    client = LspClient([str(mc_bin), "lsp"], cwd=proj)
    try:
        init = client.request("initialize", {"processId": None, "rootUri": proj.resolve().as_uri(), "capabilities": {}})
        caps = init["result"]["capabilities"]
        for cap in ("documentSymbolProvider", "workspaceSymbolProvider", "definitionProvider", "hoverProvider",
                    "referencesProvider", "documentHighlightProvider"):
            assert caps.get(cap) is True, caps
        assert caps["renameProvider"] == {"prepareProvider": True}, caps
        assert caps["signatureHelpProvider"]["triggerCharacters"] == ["(", ","], caps
        assert set(caps["completionProvider"]["triggerCharacters"]) == {".", ">", '"', "<", "/"}, caps
        client.notify("initialized", {})
        client.notify("textDocument/didOpen", {"textDocument": {"uri": uri, "languageId": "c", "version": 1, "text": main_text}})
        assert client.diagnostics_for(uri)["diagnostics"] == []

        syms = client.request("textDocument/documentSymbol", {"textDocument": {"uri": uri}})["result"]
        by_name = {s["name"]: s for s in syms}
        assert set(by_name) == {"counter", "main"}, syms
        assert by_name["main"]["kind"] == 12 and by_name["main"]["detail"] == "int main(void)", syms
        assert by_name["main"]["selectionRange"]["start"] == {"line": 4, "character": 4}, syms
        assert by_name["counter"]["kind"] == 13, syms

        # Struct members from the header are children of the struct.
        header_uri = (proj / "include" / "lib.h").resolve().as_uri()
        hsyms = client.request("textDocument/documentSymbol", {"textDocument": {"uri": header_uri}})["result"]
        point = next(s for s in hsyms if s["name"] == "Point")
        assert point["kind"] == 23, point
        assert [c["name"] for c in point["children"]] == ["x", "y"], point
        assert point["children"][0]["kind"] == 8, point

        # The call to add() goes to the definition in lib.c, not the prototype in lib.h.
        call = {"line": 6, "character": 12}
        locs = client.request("textDocument/definition", {"textDocument": {"uri": uri}, "position": call})["result"]
        assert len(locs) == 1, locs
        assert same_file(locs[0]["uri"], proj / "src" / "lib.c"), locs
        assert locs[0]["range"]["start"] == {"line": 2, "character": 4}, locs

        # The field in `p.x` goes to the member in the header.
        locs = client.request("textDocument/definition", {"textDocument": {"uri": uri}, "position": {"line": 6, "character": 17}})["result"]
        assert len(locs) == 1 and same_file(locs[0]["uri"], proj / "include" / "lib.h"), locs
        assert locs[0]["range"]["start"] == {"line": 5, "character": 8}, locs

        # The local `p` goes to its declaration in main().
        locs = client.request("textDocument/definition", {"textDocument": {"uri": uri}, "position": {"line": 6, "character": 15}})["result"]
        assert locs[0]["range"]["start"] == {"line": 5, "character": 17}, locs

        # Hover shows the signature and the doc comment from the header prototype.
        hov = client.request("textDocument/hover", {"textDocument": {"uri": uri}, "position": call})["result"]
        value = hov["contents"]["value"]
        assert hov["contents"]["kind"] == "markdown", hov
        assert "```c\nint add(int a, int b)\n```" in value, value
        assert "Add two integers and return the sum." in value, value
        assert hov["range"]["start"] == {"line": 6, "character": 11}, hov

        # workspace/symbol finds the struct in the header (never opened).
        found = client.request("workspace/symbol", {"query": "Poi"})["result"]
        point = [s for s in found if s["name"] == "Point"]
        assert len(point) == 1 and point[0]["kind"] == 23, found
        assert same_file(point[0]["location"]["uri"], proj / "include" / "lib.h"), found
        # A function with a definition is listed once, at the definition.
        adds = [s for s in client.request("workspace/symbol", {"query": "add"})["result"] if s["name"] == "add"]
        assert len(adds) == 1 and same_file(adds[0]["location"]["uri"], proj / "src" / "lib.c"), adds

        # Unsaved edits win over the disk copy.
        edited = main_text.replace("static int counter;", "static int total;").replace("+ counter", "+ total")
        client.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 2}, "contentChanges": [{"text": edited}]})
        syms = client.request("textDocument/documentSymbol", {"textDocument": {"uri": uri}})["result"]
        assert {s["name"] for s in syms} == {"total", "main"}, syms

        # Completion on a half-typed buffer.
        typing = (
            '#include "lib.h"\n'
            '#include "\n'
            "\n"
            "int main(void) {\n"
            "    struct Point p = {1, 2};\n"
            "    struct Point *ptr = &p;\n"
            "    int local_total = 0;\n"
            "    p.\n"
            "    ;\n"
            "    ptr->\n"
            "    ;\n"
            "    local_\n"
            "    ;\n"
            "    return ad\n"
            "}\n"
        )
        client.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 3}, "contentChanges": [{"text": typing}]})

        def complete(line, character, trigger=None):
            ctx = {"triggerKind": 2, "triggerCharacter": trigger} if trigger else {"triggerKind": 1}
            params = {"textDocument": {"uri": uri}, "position": {"line": line, "character": character}, "context": ctx}
            result = client.request("textDocument/completion", params)["result"]
            return result, {item["label"]: item for item in result["items"]}

        # A function declared in the included header, with its doc comment.
        result, items = complete(13, 13)
        assert result["isIncomplete"] is False, result
        add = items.get("add")
        assert add and add["kind"] == 3 and add["detail"] == "int add(int a, int b)", result
        assert "Add two integers" in add["documentation"]["value"], add
        assert add["textEdit"] == {
            "range": {"start": {"line": 13, "character": 11}, "end": {"line": 13, "character": 13}},
            "newText": "add",
        }, add

        # Members after `p.` and `ptr->` come from struct Point only.
        for line, character, trigger in ((7, 6, "."), (9, 9, ">")):
            result, items = complete(line, character, trigger)
            assert sorted(items) == ["x", "y"], result
            assert items["x"]["kind"] == 5 and items["x"]["detail"] == "int x", result

        # A local variable, ranked first.
        result, items = complete(11, 10)
        assert result["items"][0]["label"] == "local_total", result
        assert items["local_total"]["kind"] == 6 and items["local_total"]["detail"] == "int local_total", result

        # Header names after `#include "`, with the closing quote added.
        result, items = complete(1, 10, '"')
        lib = items.get("lib.h")
        assert lib and lib["kind"] == 17 and lib["textEdit"]["newText"] == 'lib.h"', result

        # References, highlights, rename and signature help on a new buffer.
        calls = (
            "#include <stdio.h>\n"
            '#include "lib.h"\n'
            "\n"
            "int main(void) {\n"
            "    int sum = add(1, 2);\n"
            '    printf("%d\\n", add(sum, 3));\n'
            "    return 0;\n"
            "}\n"
        )
        client.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 4}, "contentChanges": [{"text": calls}]})
        at_add = {"textDocument": {"uri": uri}, "position": {"line": 4, "character": 15}}

        def where(locs):
            out = set()
            for loc in locs:
                name = "main.c" if loc["uri"] == uri else next(
                    n for n, f in (("lib.h", proj / "include" / "lib.h"), ("lib.c", proj / "src" / "lib.c")) if same_file(loc["uri"], f)
                )
                out.add((name, loc["range"]["start"]["line"], loc["range"]["start"]["character"]))
            return out

        # The header prototype and the definition in lib.c count as declarations.
        locs = client.request("textDocument/references", {**at_add, "context": {"includeDeclaration": True}})["result"]
        assert where(locs) == {("lib.h", 10, 4), ("lib.c", 2, 4), ("main.c", 4, 14), ("main.c", 5, 19)}, locs
        locs = client.request("textDocument/references", {**at_add, "context": {"includeDeclaration": False}})["result"]
        assert where(locs) == {("main.c", 4, 14), ("main.c", 5, 19)}, locs

        # The local `sum`, highlighted in the current document.
        hl = client.request("textDocument/documentHighlight", {"textDocument": {"uri": uri}, "position": {"line": 5, "character": 24}})["result"]
        assert sorted((h["range"]["start"]["line"], h["range"]["start"]["character"]) for h in hl) == [(4, 8), (5, 23)], hl

        # Rename edits the open buffer, the header and lib.c (`changes` form:
        # this client didn't advertise documentChanges).
        prep = client.request("textDocument/prepareRename", at_add)["result"]
        assert prep["placeholder"] == "add" and prep["range"]["start"] == {"line": 4, "character": 14}, prep
        edit = client.request("textDocument/rename", {**at_add, "newName": "plus"})["result"]
        edits = [(u, e) for u, es in edit["changes"].items() for e in es]
        assert all(e["newText"] == "plus" for _, e in edits), edit
        assert where([{"uri": u, "range": e["range"]} for u, e in edits]) == {
            ("lib.h", 10, 4), ("lib.c", 2, 4), ("main.c", 4, 14), ("main.c", 5, 19)
        }, edit
        bad = client.request("textDocument/rename", {**at_add, "newName": "3d"})
        assert bad["error"]["code"] == -32803 and "not a valid C identifier" in bad["error"]["message"], bad

        # printf comes from a system header: refused.
        refused = client.request("textDocument/prepareRename", {"textDocument": {"uri": uri}, "position": {"line": 5, "character": 6}})
        assert refused["error"]["code"] == -32803, refused
        message = refused["error"]["message"]
        if "outside the project" not in message:
            # No stdio.h to resolve (the system headers aren't installed).
            assert not IS_WINDOWS and "no declaration found" in message, message

        # Signature help on the second argument of add(1, 2).
        help_ = client.request("textDocument/signatureHelp", {"textDocument": {"uri": uri}, "position": {"line": 4, "character": 21}})["result"]
        sig = help_["signatures"][0]
        assert sig["label"] == "int add(int a, int b)", help_
        assert help_["activeParameter"] == 1 and [p["label"] for p in sig["parameters"]] == [[8, 13], [15, 20]], help_
        assert "Add two integers" in sig["documentation"]["value"], help_
        # Outside any call: nothing.
        none = client.request("textDocument/signatureHelp", {"textDocument": {"uri": uri}, "position": {"line": 6, "character": 12}})
        assert none["result"] is None, none

        # Semantic tokens: decode the relative encoding with the advertised legend.
        legend = caps["semanticTokensProvider"]["legend"]
        assert caps["semanticTokensProvider"]["full"] == {"delta": True} and caps["semanticTokensProvider"]["range"], caps
        full = client.request("textDocument/semanticTokens/full", {"textDocument": {"uri": uri}})["result"]
        data, line, col, tokens = full["data"], 0, 0, {}
        for i in range(0, len(data), 5):
            d_line, d_start, length, kind, mods = data[i:i + 5]
            line += d_line
            col = col + d_start if d_line == 0 else d_start
            names = {legend["tokenModifiers"][b] for b in range(len(legend["tokenModifiers"])) if mods >> b & 1}
            tokens[(line, col)] = (calls.split("\n")[line][col:col + length], legend["tokenTypes"][kind], names)
        assert tokens[(3, 4)] == ("main", "function", {"declaration", "definition"}), tokens
        assert tokens[(4, 8)] == ("sum", "variable", {"declaration", "definition"}), tokens
        assert tokens[(4, 14)] == ("add", "function", set()), tokens
        assert tokens[(5, 23)] == ("sum", "variable", set()), tokens
        printf = tokens.get((5, 4))
        if printf is not None or IS_WINDOWS:
            # From the runtime's <stdio.h>: a library function.
            assert printf == ("printf", "function", {"defaultLibrary"}), tokens
        assert all(t[1] != "keyword" for t in tokens.values()), tokens
        delta = client.request(
            "textDocument/semanticTokens/full/delta", {"textDocument": {"uri": uri}, "previousResultId": full["resultId"]}
        )["result"]
        assert delta["edits"] == [] and delta["resultId"] != full["resultId"], delta

        # Parameter-name inlay hints (printf's variadic call gets none).
        hints = client.request("textDocument/inlayHint", {
            "textDocument": {"uri": uri}, "range": {"start": {"line": 0, "character": 0}, "end": {"line": 8, "character": 0}},
        })["result"]
        assert sorted((h["position"]["line"], h["position"]["character"], h["label"], h["kind"]) for h in hints) == [
            (4, 18, "a:", 2), (4, 21, "b:", 2), (5, 23, "a:", 2), (5, 28, "b:", 2)
        ], hints

        # Folding: the include run and main's body (this client folds within lines).
        folds = client.request("textDocument/foldingRange", {"textDocument": {"uri": uri}})["result"]
        assert {"startLine": 0, "endLine": 1, "kind": "imports"} in folds, folds
        assert {"startLine": 3, "startCharacter": 16, "endLine": 7, "endCharacter": 0} in folds, folds

        assert client.request("shutdown")["result"] is None
        client.notify("exit")
        assert client.proc.wait(timeout=10) == 0, "mc lsp did not exit 0 after shutdown+exit"
    finally:
        if client.proc.poll() is None:
            client.proc.kill()


def apply_lsp_edits(text, edits):
    """Apply LSP TextEdits (positions in UTF-16 units) to `text`."""

    def offset(pos):
        lines = text.splitlines(keepends=True)
        start = sum(len(l) for l in lines[: pos["line"]])
        line = lines[pos["line"]] if pos["line"] < len(lines) else ""
        units = 0
        for i, ch in enumerate(line):
            if units >= pos["character"] or ch in "\r\n":
                return start + i
            units += 2 if ord(ch) > 0xFFFF else 1
        return start + len(line)

    spans = sorted(((offset(e["range"]["start"]), offset(e["range"]["end"]), e["newText"]) for e in edits), reverse=True)
    for start, end, new in spans:
        text = text[:start] + new + text[end:]
    return text


def lsp_format_test(tmp):
    """Native `mc lsp` formatting (mc's formatter on the open buffer) and quick-fix code actions."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    proj = tmp / "lsp_fmt_test"
    (proj / "include").mkdir(parents=True)
    (proj / "src").mkdir()
    (proj / "mc.toml").write_text('[project]\nname = "lspfmt"\n\n[build]\ninclude_dirs = ["include"]\n')
    (proj / "include" / "util.h").write_text(
        "#ifndef UTIL_H\n#define UTIL_H\n/* Doubles x. */\nint helper(int x);\n#define LIMIT 10\n#endif\n"
    )
    (proj / "src" / "util.c").write_text('#include "util.h"\nint helper(int x) { return x * 2; }\n')
    main_c = proj / "src" / "main.c"
    on_disk = "int main(void) { return 0; }\n"
    main_c.write_text(on_disk)
    uri = main_c.resolve().as_uri()

    client = LspClient([str(mc_bin), "lsp"], cwd=proj)
    try:
        caps = client.request("initialize", {"processId": None, "rootUri": proj.resolve().as_uri(), "capabilities": {}})["result"]["capabilities"]
        assert caps["codeActionProvider"] == {"codeActionKinds": ["quickfix", "source.fixAll.mc-lint"]}, caps
        client.notify("initialized", {})

        messy = "#include <stdio.h>\nint main(void){\nint x=1;\n      if(x){\nreturn x;}\n  return 0;\n}\n"
        client.notify("textDocument/didOpen", {"textDocument": {"uri": uri, "languageId": "c", "version": 1, "text": messy}})
        client.diagnostics_for(uri)
        assert caps.get("documentFormattingProvider") is True and caps.get("documentRangeFormattingProvider") is True, caps
        # The buffer is formatted, not the file on disk, with mc fmt's
        # default style (4 spaces, attached braces).
        edits = client.request("textDocument/formatting", {
            "textDocument": {"uri": uri}, "options": {"tabSize": 2, "insertSpaces": True},
        })["result"]
        assert edits and all(e["range"]["start"]["character"] == 0 for e in edits), edits
        assert edits[0]["range"]["start"]["line"] == 1, edits  # the #include line is untouched
        formatted = apply_lsp_edits(messy, edits)
        assert formatted == (
            "#include <stdio.h>\nint main(void) {\n    int x = 1;\n    if (x) {\n        return x;\n    }\n    return 0;\n}\n"
        ), formatted
        assert main_c.read_text() == on_disk

        # Formatted text needs no more edits.
        client.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 2}, "contentChanges": [{"text": formatted}]})
        again = client.request("textDocument/formatting", {"textDocument": {"uri": uri}, "options": {"tabSize": 4, "insertSpaces": True}})
        assert again["result"] == [], again

        # Range formatting: only the `if` statement (lines 3-4) changes.
        client.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 3}, "contentChanges": [{"text": messy}]})
        ranged = client.request("textDocument/rangeFormatting", {
            "textDocument": {"uri": uri},
            "range": {"start": {"line": 3, "character": 0}, "end": {"line": 4, "character": 10}},
            "options": {"tabSize": 4, "insertSpaces": True},
        })["result"]
        lines = apply_lsp_edits(messy, ranged).splitlines()
        assert lines[1:3] == ["int main(void){", "int x=1;"] and "if (x) {" in lines[3] and lines[-2] == "  return 0;", lines

        # [fmt] in mc.toml applies, read per request.
        (proj / "mc.toml").write_text(
            '[project]\nname = "lspfmt"\n\n[build]\ninclude_dirs = ["include"]\n\n[fmt]\nIndentWidth = 2\n'
        )
        two = apply_lsp_edits(messy, client.request("textDocument/formatting", {"textDocument": {"uri": uri}, "options": {}})["result"])
        assert "\n  int x = 1;\n" in two, two

        # Quick fix: helper() and LIMIT are declared in include/util.h, which
        # main.c doesn't include yet.
        text = '#include <stdio.h>\n\nint main(void) {\n    int r = helper(2);\n    return r + LIMIT;\n}\n'
        client.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 4}, "contentChanges": [{"text": text}]})
        diags = client.diagnostics_for(uri)["diagnostics"]
        assert any("implicit declaration of function 'helper'" in d["message"] for d in diags), diags
        assert any("'LIMIT' undeclared" in d["message"] for d in diags), diags
        actions = client.request("textDocument/codeAction", {
            "textDocument": {"uri": uri},
            "range": {"start": {"line": 3, "character": 0}, "end": {"line": 4, "character": 0}},
            "context": {"diagnostics": diags},
        })["result"]
        assert [a["title"] for a in actions] == ['Add #include "util.h"'], actions
        fix = actions[0]
        assert fix["kind"] == "quickfix" and fix["isPreferred"] is True and len(fix["diagnostics"]) == 2, fix
        fixed = apply_lsp_edits(text, fix["edit"]["changes"][uri])
        assert fixed.startswith('#include <stdio.h>\n#include "util.h"\n\nint main'), fixed
        client.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 5}, "contentChanges": [{"text": fixed}]})
        assert client.diagnostics_for(uri)["diagnostics"] == []

        # Quick fix: a missing ';', reported by tcc at the next token.
        broken = "int main(void) {\n    return 1 + 2\n}\n"
        client.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 6}, "contentChanges": [{"text": broken}]})
        diags = client.diagnostics_for(uri)["diagnostics"]
        actions = client.request("textDocument/codeAction", {
            "textDocument": {"uri": uri},
            "range": diags[0]["range"],
            "context": {"diagnostics": diags, "only": ["quickfix"]},
        })["result"]
        assert [a["title"] for a in actions] == ["Insert missing ';'"], actions
        assert apply_lsp_edits(broken, actions[0]["edit"]["changes"][uri]) == "int main(void) {\n    return 1 + 2;\n}\n", actions

        # mc lint fix-its: a quick fix on each "mc lint" diagnostic, and "fix
        # all" (source.fixAll.mc-lint) for the whole buffer.
        (proj / "mc.toml").write_text(
            '[project]\nname = "lspfmt"\n\n[build]\ninclude_dirs = ["include"]\n\n'
            '[lint]\nchecks = "readability-braces-around-statements"\n'
        )
        linty = "#define ADD(a, b) a + b\nint main(void) {\n    int x = 1;\n    if (x)\n        return ADD(x, 1);\n    return 0;\n}\n"
        client.notify("textDocument/didChange", {"textDocument": {"uri": uri, "version": 7}, "contentChanges": [{"text": linty}]})
        diags = [d for d in client.diagnostics_for(uri)["diagnostics"] if d.get("source") == "mc lint"]
        assert sorted(d["code"] for d in diags) == ["bugprone-macro-parentheses", "readability-braces-around-statements"], diags
        braces = next(d for d in diags if d["code"] == "readability-braces-around-statements")
        actions = client.request("textDocument/codeAction", {
            "textDocument": {"uri": uri}, "range": braces["range"], "context": {"diagnostics": [braces]},
        })["result"]
        quick = [a for a in actions if a["kind"] == "quickfix"]
        assert [a["title"] for a in quick] == ["Add braces"] and quick[0]["isPreferred"] is True, actions
        assert quick[0]["diagnostics"] == [braces], quick
        assert apply_lsp_edits(linty, quick[0]["edit"]["changes"][uri]) == (
            "#define ADD(a, b) a + b\nint main(void) {\n    int x = 1;\n    if (x) {\n        return ADD(x, 1);\n    }\n    return 0;\n}\n"
        ), quick
        all_fixed = "#define ADD(a, b) (a + b)\nint main(void) {\n    int x = 1;\n    if (x) {\n        return ADD(x, 1);\n    }\n    return 0;\n}\n"
        fix_all = [a for a in actions if a["kind"] == "source.fixAll.mc-lint"]
        assert len(fix_all) == 1 and apply_lsp_edits(linty, fix_all[0]["edit"]["changes"][uri]) == all_fixed, actions
        # Asked for by kind, as editor.codeActionsOnSave does.
        actions = client.request("textDocument/codeAction", {
            "textDocument": {"uri": uri}, "range": {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 0}},
            "context": {"diagnostics": [], "only": ["source.fixAll"]},
        })["result"]
        assert [a["kind"] for a in actions] == ["source.fixAll.mc-lint"], actions
        assert apply_lsp_edits(linty, actions[0]["edit"]["changes"][uri]) == all_fixed, actions

        assert client.request("shutdown")["result"] is None
        client.notify("exit")
        assert client.proc.wait(timeout=10) == 0
    finally:
        if client.proc.poll() is None:
            client.proc.kill()


def lsp_args_test(tmp):
    """`mc lsp --help` prints usage; unknown flags (the removed `--clangd`
    bridge included) are rejected before the server starts."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    res = subprocess.run([str(mc_bin), "lsp", "--help"], cwd=tmp, capture_output=True, text=True, timeout=30)
    assert res.returncode == 0, f"mc lsp --help failed: rc={res.returncode} {res.stderr!r}"
    assert res.stdout.startswith("Usage:\n  mc lsp"), f"mc lsp --help printed no usage: {res.stdout!r}"

    res = subprocess.run(
        [str(mc_bin), "lsp", "--clangd"], cwd=tmp, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30
    )
    assert res.returncode == 2, f"mc lsp --clangd: expected rc=2, got {res.returncode}"
    assert "mc lsp: unknown flag '--clangd'" in res.stderr, f"mc lsp --clangd error: {res.stderr!r}"


def project_run_test(tmp):
    """Project-mode `mc run`: builds like `mc build` but JIT-runs in memory,
    forwards `-- args`, inherits stdin, propagates the exit code, picks one
    of build.outputs, and leaves `mc run file.c` as it was."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    proj = tmp / "run_proj"
    (proj / "src" / "util").mkdir(parents=True)
    (proj / "include").mkdir()
    build = '[build]\ninclude_dirs = ["include"]\ndefines = ["GREETING=\\"hi\\""]\n'
    (proj / "mc.toml").write_text('[project]\nname = "runner"\n\n' + build)
    (proj / "include" / "util.h").write_text("int twice(int x);\n")
    (proj / "src" / "util" / "util.c").write_text('#include "util.h"\nint twice(int x) { return 2 * x; }\n')
    (proj / "src" / "main.c").write_text(
        '#include <stdio.h>\n#include <string.h>\n#include "util.h"\n'
        'int main(int argc, char **argv) {\n'
        '    char line[64] = "";\n'
        '    printf("%s argc=%d\\n", GREETING, argc);\n'
        '    for (int i = 1; i < argc; i++) printf("arg %d: %s\\n", i, argv[i]);\n'
        '    if (fgets(line, sizeof line, stdin)) printf("stdin: %s", line);\n'
        '    return argc > 1 ? twice((int)strlen(argv[1])) : 0;\n'
        '}\n'
    )
    (proj / "src" / "main.test.c").write_text('#include <mc/test.h>\nTEST(ignored) { EXPECT_TRUE(1); }\n')

    def mc(*a, cwd=proj, stdin=""):
        return subprocess.run([str(mc_bin), *a], cwd=cwd, input=stdin, capture_output=True, text=True)

    res = mc("run", "--", "abc", "two words", "--flag", stdin="typed\n")
    assert res.returncode == 6, f"exit code not propagated: {res.returncode}\n{res.stdout}{res.stderr}"
    assert res.stdout.splitlines() == ["hi argc=4", "arg 1: abc", "arg 2: two words", "arg 3: --flag", "stdin: typed"], res.stdout
    assert not (proj / "bin").exists(), "mc run wrote a binary"

    # From a subdirectory, like `mc build`; --locked with no dependencies.
    res = mc("run", "--locked", cwd=proj / "src" / "util")
    assert res.returncode == 0 and res.stdout.strip() == "hi argc=1", res.stdout + res.stderr

    # Single-file mode is unchanged inside a project.
    (proj / "hello.c").write_text('#include <stdio.h>\nint main(int c, char **v) { printf("%s\\n", v[c - 1]); return 3; }\n')
    res = mc("run", "hello.c", "--", "x")
    assert res.returncode == 3 and res.stdout.strip() == "x", res.stdout + res.stderr
    res = mc("hello.c", "y")
    assert res.returncode == 3 and res.stdout.strip() == "y", res.stdout + res.stderr
    (proj / "hello.c").unlink()

    # Bad arguments.
    res = mc("run", "nope")
    assert res.returncode == 1 and "unknown output 'nope'" in res.stderr, res.stderr
    res = mc("run", "a", "b")
    assert res.returncode == 2 and "mc run: unexpected argument 'b'" in res.stderr, res.stderr

    # A compile error fails the run without running anything.
    (proj / "src" / "util" / "util.c").write_text('int twice(int x) { return 2 * x }\n')
    res = mc("run")
    assert res.returncode == 1 and "util.c:1:" in res.stderr and "argc" not in res.stdout, res.stdout + res.stderr
    (proj / "src" / "util" / "util.c").write_text('#include "util.h"\nint twice(int x) { return 2 * x; }\n')

    # Several outputs: name one; without a name the error lists them.
    (proj / "src" / "tool.c").write_text('#include <stdio.h>\nint main(void) { puts("tool"); return 0; }\n')
    (proj / "mc.toml").write_text(
        '[project]\nname = "runner"\n\n' + build + 'outputs = ["app", "tool"]\n\n'
        '[build.app]\nsources = ["src/main.c", "src/util/util.c"]\n\n'
        '[build.tool]\nsources = ["src/tool.c"]\n'
    )
    res = mc("run")
    assert res.returncode == 1 and "several outputs" in res.stderr, res.stderr
    assert "  app\n" in res.stderr and "  tool\n" in res.stderr, res.stderr
    res = mc("run", "tool")
    assert res.returncode == 0 and res.stdout.strip() == "tool", res.stdout + res.stderr
    res = mc("run", "app", "--", "abcd")
    assert res.returncode == 8 and "arg 1: abcd" in res.stdout, res.stdout + res.stderr
    res = mc("run", "other")
    assert res.returncode == 1 and "unknown output 'other'" in res.stderr and "  tool\n" in res.stderr, res.stderr

    # Outside any project there is nothing to run.
    outside = tmp / "run_outside"
    outside.mkdir()
    res = mc("run", cwd=outside)
    assert res.returncode == 1 and "no mc.toml found" in res.stderr, res.stderr

    run_watch_test(tmp)
    run_watch_file_test(tmp)


# A program that never exits on its own (like a server): prints a line
# every 100 ms. LABEL comes from a header so a header edit can change it.
LOOP_C = (
    '#include <stdio.h>\n#include "label.h"\n'
    '#ifdef _WIN32\n#include <windows.h>\n#define nap() Sleep(100)\n'
    '#else\n#include <unistd.h>\n#define nap() usleep(100000)\n#endif\n'
    'int main(int argc, char **argv) {\n'
    '    for (int i = 0;; i++) {\n'
    '        printf("%s %s %d\\n", LABEL, argc > 1 ? argv[1] : "-", i);\n'
    '        fflush(stdout);\n'
    '        nap();\n'
    '    }\n'
    '}\n'
)


class WatchedRun:
    """`mc run --watch ...` in the background, its stdout+stderr collected.
    Polls instead of sleeping fixed amounts, with generous timeouts for CI."""

    def __init__(self, args, cwd):
        mc_bin = BUILD_DIR / f"mc{EXE}"
        # Windows: own process group, so CTRL_BREAK reaches only this tree.
        flags = subprocess.CREATE_NEW_PROCESS_GROUP if IS_WINDOWS else 0
        self.proc = subprocess.Popen(
            [str(mc_bin), "run", "--watch", *args], cwd=cwd, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, creationflags=flags,
        )
        self.lines = []
        self.reader = threading.Thread(target=lambda: self.lines.extend(self.proc.stdout), daemon=True)
        self.reader.start()

    def text(self):
        return "".join(self.lines)

    def wait_for(self, needle, since=0, timeout=60):
        """Wait until `needle` appears at or after offset `since`."""
        deadline = time.time() + timeout
        while time.time() < deadline:
            if needle in self.text()[since:]:
                return
            time.sleep(0.05)
        raise AssertionError(f"timed out waiting for {needle!r}; output:\n{self.text()}")

    def interrupt(self):
        """Ctrl+C (CTRL_BREAK on Windows): the watch kills the program and
        exits 130; once the program is gone too, stdout reaches EOF."""
        import signal
        self.proc.send_signal(signal.CTRL_BREAK_EVENT if IS_WINDOWS else signal.SIGINT)
        rc = self.proc.wait(30)
        self.reader.join(30)
        assert not self.reader.is_alive(), "the watched program outlived mc run --watch"
        assert rc == 130, f"exit code {rc}\n{self.text()}"

    def close(self):
        if self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait(30)


def run_watch_test(tmp):
    """`mc run --watch` restarts a still-running program when a source or
    header changes, reports a program that exits or fails to compile, and
    keeps watching."""
    proj = tmp / "watch_proj"
    (proj / "src").mkdir(parents=True)
    (proj / "mc.toml").write_text('[project]\nname = "server"\n')
    (proj / "src" / "label.h").write_text('#define LABEL "v1"\n')
    (proj / "src" / "main.c").write_text(LOOP_C)
    run = WatchedRun(["--", "arg"], proj)
    try:
        run.wait_for("v1 arg 2")
        (proj / "src" / "label.h").write_text('#define LABEL "v2"\n')
        run.wait_for("v2 arg 1")
        assert "[mc] restarting (src/label.h changed)\n" in run.text(), run.text()
        # Not a terminal: no clear-screen escape.
        assert "\x1b[" not in run.text(), run.text()

        (proj / "src" / "main.c").write_text("int main(void) { return 3; }\n")
        run.wait_for("[mc] exited with code 3; waiting for changes")
        assert "[mc] restarting (src/main.c changed)\n" in run.text(), run.text()
        (proj / "src" / "main.c").write_text("int main(void) { return 3 }\n")
        run.wait_for("[mc] exited with code 1; waiting for changes")
        assert "main.c:1:" in run.text(), run.text()

        # A new source file and the manifest are watched too.
        mark = len(run.text())
        (proj / "src" / "main.c").write_text(LOOP_C)
        run.wait_for("v2 arg 0", since=mark)
        (proj / "mc.toml").write_text('[project]\nname = "server"\n\n[build]\ndefines = ["EXTRA=1"]\n')
        mark = len(run.text())
        run.wait_for("[mc] restarting (mc.toml changed)", since=mark)
        run.wait_for("v2 arg 0", since=mark)
        run.interrupt()
    finally:
        run.close()


def run_watch_file_test(tmp):
    """Single-file `mc run --watch file.c -- args` restarts when the file or a
    header it includes changes."""
    work = tmp / "watch_file"
    (work / "inc").mkdir(parents=True)
    (work / "inc" / "label.h").write_text('#define LABEL "one"\n')
    (work / "loop.c").write_text(LOOP_C.replace('"label.h"', '"inc/label.h"'))
    run = WatchedRun(["loop.c", "--", "x"], work)
    try:
        run.wait_for("one x 1")
        (work / "inc" / "label.h").write_text('#define LABEL "two"\n')
        run.wait_for("two x 1")
        assert "label.h changed)\n" in run.text(), run.text()
        (work / "loop.c").write_text(LOOP_C.replace('"label.h"', '"inc/label.h"').replace("argv[1]", '"y"'))
        run.wait_for("two y 1")
        assert "[mc] restarting (loop.c changed)\n" in run.text(), run.text()
        run.interrupt()
    finally:
        run.close()


def project_mode_lib_test(tmp):
    """`mc build` (project mode) linking a vendored shared library via
    build.lib_dirs/build.libs: build a tiny DLL/.so with passthrough mode
    (-shared -rdynamic), then a project-mode consumer that links it two
    ways - explicit lib_dirs, and the implicit default `lib/` directory."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    if IS_WINDOWS:
        dll_suffix = ".dll"
    elif sys.platform == "darwin":
        dll_suffix = ".dylib"
    else:
        dll_suffix = ".so"
    dll_name = f"{'' if IS_WINDOWS else 'lib'}addlib{dll_suffix}"

    libproj = tmp / "libproj"
    (libproj / "lib").mkdir(parents=True)
    addlib_c = libproj / "addlib.c"
    addlib_c.write_text("int add(int a, int b) { return a + b; }\n")
    dll_path = libproj / "lib" / dll_name
    subprocess.run(
        [str(mc_bin), "build", "-shared", "-rdynamic", str(addlib_c), "-o", str(dll_path)],
        check=True,
    )

    preamble = "void printf (const char *, ...);\n" if IS_WINDOWS else "#include <stdio.h>\n"
    main_c_src = f'{preamble}int add(int a, int b);\nint main(void){{printf("result: %d\\n", add(2, 3));return 0;}}\n'

    def build_and_run(project_dir, mc_toml_build_section):
        project_dir.mkdir(parents=True, exist_ok=True)
        (project_dir / "src").mkdir()
        (project_dir / "src" / "main.c").write_text(main_c_src)
        (project_dir / "mc.toml").write_text(
            f'[project]\nname = "{project_dir.name}"\n\n[build]\n{mc_toml_build_section}\n'
        )
        # `mc run` JIT-runs the same build; the shared library is found
        # through lib_dirs alone (nothing has been copied next to a binary).
        res = subprocess.run([str(mc_bin), "run"], cwd=project_dir, capture_output=True, text=True)
        assert res.returncode == 0 and res.stdout.strip() == "result: 5", (
            f"mc run with a vendored shared lib: rc={res.returncode}\nstdout: {res.stdout!r}\nstderr: {res.stderr!r}"
        )
        # So does a `mc test` runner.
        (project_dir / "src" / "add.test.c").write_text(
            '#include <mc/test.h>\nint add(int a, int b);\nTEST(adds) { EXPECT_EQ(add(2, 3), 5); }\n'
        )
        res = subprocess.run([str(mc_bin), "test"], cwd=project_dir, capture_output=True, text=True)
        assert res.returncode == 0 and "1 passed, 0 failed" in res.stdout, (
            f"mc test with a vendored shared lib: rc={res.returncode}\nstdout: {res.stdout}\nstderr: {res.stderr}"
        )
        subprocess.run([str(mc_bin), "build"], cwd=project_dir, check=True)
        bin_dir = project_dir / "bin"
        shutil.copy(dll_path, bin_dir / dll_name)
        exe = bin_dir / f"{project_dir.name}{EXE}"
        res = subprocess.run([str(exe)], cwd=bin_dir, capture_output=True, text=True)
        if res.returncode != 0 and sys.platform == "darwin":
            # Show how dyld sees the binaries: load commands name the dylib
            # the loader looks for, and its own install name/rpaths.
            for args in (["otool", "-L", str(exe)], ["otool", "-l", str(exe)], ["otool", "-D", str(dll_path)]):
                diag = subprocess.run(args, capture_output=True, text=True)
                print(f"$ {' '.join(args)}\n{diag.stdout}{diag.stderr}")
        assert res.returncode == 0, (
            f"lib link test: {exe.name} exited {res.returncode}\nstdout: {res.stdout!r}\nstderr: {res.stderr!r}"
        )
        assert res.stdout.strip() == "result: 5", f"lib link test failed: {res.stdout!r}"

    build_and_run(tmp / "consumer_explicit", 'lib_dirs = ["../libproj/lib"]\nlibs = ["addlib"]')

    # implicit default: no lib_dirs set, but ./lib exists under the project.
    consumer_default = tmp / "consumer_default"
    (consumer_default / "lib").mkdir(parents=True)
    shutil.copy(dll_path, consumer_default / "lib" / dll_name)
    build_and_run(consumer_default, 'libs = ["addlib"]')


def test_toolchain(unit_only=False):
    stdio_source_test()
    zig_unit_tests()
    if not unit_only:
        smoke_test()
        runtime_tests()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--unit-only", action="store_true", help="Run Zig unit tests only")
    args = parser.parse_args()
    test_toolchain(unit_only=args.unit_only)
