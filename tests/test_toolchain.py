#!/usr/bin/env python3
"""Run zig unit tests and mc CLI smoke tests."""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))
from _env import BUILD_DIR, CLI_SRC, EXE, IS_WINDOWS, ROOT, ZIG, mc_version, package_dir, run


def zig_unit_tests():
    toml_pkg = package_dir("toml") / "src" / "root.zig"
    run([
        ZIG, "test",
        "--dep", "fmt", "--dep", "lint", "--dep", "lsp", "--dep", "runtime", "--dep", "toml", "--dep", "packages",
        f"-Mroot={CLI_SRC}",
        "--dep", "toml", f"-Mfmt={ROOT / 'src' / 'fmt' / 'format.zig'}",
        "--dep", "toml", "--dep", "fmt", f"-Mlint={ROOT / 'src' / 'lint' / 'lint.zig'}",
        "--dep", "toml", "--dep", "fmt", "--dep", "packages", f"-Mlsp={ROOT / 'src' / 'lsp' / 'lsp.zig'}",
        "--dep", "toml=toml_ext", f"-Mtoml={ROOT / 'src' / 'toml' / 'toml.zig'}",
        f"-Mtoml_ext={toml_pkg}",
        "--dep", "toml", f"-Mpackages={ROOT / 'src' / 'packages' / 'packages.zig'}",
        f"-Mruntime={BUILD_DIR / 'runtime_embed.zig'}",
        "-lc",
    ])
    # Tests only run for the root module, so the lsp package gets its own run.
    run([
        ZIG, "test",
        "--dep", "toml", "--dep", "fmt", "--dep", "packages", f"-Mroot={ROOT / 'src' / 'lsp' / 'lsp.zig'}",
        "--dep", "toml", f"-Mfmt={ROOT / 'src' / 'fmt' / 'format.zig'}",
        "--dep", "toml=toml_ext", f"-Mtoml={ROOT / 'src' / 'toml' / 'toml.zig'}",
        f"-Mtoml_ext={toml_pkg}",
        "--dep", "toml", f"-Mpackages={ROOT / 'src' / 'packages' / 'packages.zig'}",
        "-lc",
    ])
    run([
        ZIG, "test",
        "--dep", "toml", f"-Mroot={ROOT / 'src' / 'packages' / 'packages.zig'}",
        "--dep", "toml=toml_ext", f"-Mtoml={ROOT / 'src' / 'toml' / 'toml.zig'}",
        f"-Mtoml_ext={toml_pkg}",
    ])


def ensure_tools_available():
    if shutil.which("clang-format"):
        return
    # Check .tools/ populated by fetch_tools.py (CI cache or local fetch)
    exe_ext = ".exe" if IS_WINDOWS else ""
    local_tools = ROOT / ".tools"
    clang_format = local_tools / f"clang-format{exe_ext}"
    if clang_format.exists():
        # Prepend .tools/ to PATH so mc subprocess finds the tools
        os.environ["PATH"] = str(local_tools) + os.pathsep + os.environ.get("PATH", "")
        return
    print("clang-format not found on PATH or .tools/. Fetching LLVM tools...")
    run([sys.executable, str(ROOT / "scripts" / "fetch_tools.py")])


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

        fmt_test(tmp)
        lint_test(tmp)
        lsp_test(tmp)
        lsp_navigation_test(tmp)
        lsp_clangd_test(tmp)
        project_mode_lib_test(tmp)
        init_test(tmp)
        test_command_test(tmp)
        package_kind_test(tmp)
        package_init_test(tmp)
        package_dependency_test(tmp)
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

    assert (init_dir / "tests" / "main_test.c").exists(), "mc init did not create tests/main_test.c"
    res = subprocess.run([str(mc_bin), "test"], cwd=init_dir, capture_output=True, text=True)
    assert res.returncode == 0, f"mc test failed on initialized project: {res.stdout}{res.stderr}"
    assert "1 passed, 0 failed" in res.stdout, res.stdout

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


def package_dependency_test(tmp):
    """`mc add file://...` locks a package whose exported header is usable by name."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    remote_src = tmp / "json-src"
    remote = tmp / "json.git"
    (remote_src / "src").mkdir(parents=True)
    (remote_src / "include" / "mc-json").mkdir(parents=True)
    (remote_src / "mc.toml").write_text(
        '[project]\nname = "mc-json"\nkind = "package"\n\n[package]\nsources = ["src/**/*.c"]\ninclude_dirs = ["include"]\n'
    )
    (remote_src / "include" / "mc-json" / "json.h").write_text("int json_answer(void);\n")
    (remote_src / "src" / "json.c").write_text("int json_answer(void) { return 42; }\n")
    subprocess.run(["git", "init"], cwd=remote_src, check=True, capture_output=True)
    subprocess.run(["git", "add", "."], cwd=remote_src, check=True)
    subprocess.run(["git", "-c", "user.name=mc", "-c", "user.email=mc@example.test", "commit", "-m", "initial"], cwd=remote_src, check=True, capture_output=True)
    subprocess.run(["git", "clone", "--bare", str(remote_src), str(remote)], check=True, capture_output=True)

    app = tmp / "json-app"
    (app / "src").mkdir(parents=True)
    (app / "src" / "main.c").write_text('#include <mc-json/json.h>\nint main(void) { return json_answer() == 42 ? 0 : 1; }\n')
    (app / "mc.toml").write_text('[project]\nname = "json-app"\n')
    env = {**os.environ, "MC_PACKAGE_CACHE_DIR": str(tmp / "package-cache")}
    url = remote.as_uri()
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

    # `mc test` links dependency sources and include roots like `mc build`.
    (app / "tests").mkdir()
    (app / "tests" / "json_test.c").write_text(
        '#include <mc/test.h>\n#include <mc-json/json.h>\nTEST(answer) { EXPECT_EQ(json_answer(), 42); }\n'
    )
    res = subprocess.run([str(mc_bin), "test"], cwd=app, env=env, capture_output=True, text=True)
    assert res.returncode == 0, res.stdout + res.stderr
    assert "1 passed, 0 failed" in res.stdout, res.stdout


def test_command_test(tmp):
    """`mc test`: discovery, <mc/test.h> assertions, failures, filter, ASSERT
    abort, per-file isolation, [test] sources, and compile errors."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    proj = tmp / "test_cmd"
    (proj / "src").mkdir(parents=True)
    (proj / "tests" / "nested").mkdir(parents=True)
    (proj / "mc.toml").write_text('[project]\nname = "calc"\n')
    (proj / "src" / "calc.h").write_text("int add(int a, int b);\nconst char *greet(void);\n")
    (proj / "src" / "calc.c").write_text(
        '#include "calc.h"\nint add(int a, int b) { return a + b; }\nconst char *greet(void) { return "hi"; }\n'
    )
    (proj / "src" / "main.c").write_text('#include "calc.h"\nint main(void) { return add(0, 0); }\n')
    # Both files define the same static helper and TEST name: one runner per
    # file keeps them apart.
    (proj / "tests" / "calc_test.c").write_text(
        '#include <mc/test.h>\n#include "../src/calc.h"\n'
        'static int two(void) { return 2; }\n'
        'TEST(adds) { EXPECT_EQ(add(1, two()), 3); EXPECT_LT(add(1, 1), 3); }\n'
        'TEST(greets) { EXPECT_STREQ(greet(), "hi"); EXPECT_NEAR(0.1 + 0.2, 0.3, 1e-9); }\n'
    )
    (proj / "tests" / "nested" / "more_test.c").write_text(
        '#include <mc/test.h>\n'
        'static int two(void) { return 2; }\n'
        'TEST(adds) { EXPECT_TRUE(two() == 2); EXPECT_FALSE(two() == 3); }\n'
    )

    def mc_test(*a):
        return subprocess.run([str(mc_bin), "test", *a], cwd=proj, capture_output=True, text=True)

    res = mc_test()
    assert res.returncode == 0, f"passing suite failed: {res.stdout}{res.stderr}"
    assert "tests/calc_test.c\n  ok   adds\n  ok   greets\n" in res.stdout, res.stdout
    assert "tests/nested/more_test.c\n  ok   adds\n" in res.stdout, res.stdout
    assert res.stdout.rstrip().endswith("3 passed, 0 failed"), res.stdout

    (proj / "tests" / "fail_test.c").write_text(
        '#include <mc/test.h>\n#include "../src/calc.h"\n'
        'TEST(wrong_sum) { EXPECT_EQ(add(2, 2), 5); }\n'
        'TEST(stops) {\n'
        '    ASSERT_STREQ(greet(), "bye");\n'
        '    EXPECT_TRUE(0);\n'
        '}\n'
        'TEST(after_assert) { EXPECT_GE(add(1, 1), 2); }\n'
    )
    res = mc_test()
    assert res.returncode != 0, "failing suite exited 0"
    assert "tests/fail_test.c:3: expected add(2, 2) == 5, got 4 vs 5" in res.stdout, res.stdout
    assert 'tests/fail_test.c:5: expected greet() == "bye", got "hi" vs "bye"' in res.stdout, res.stdout
    assert "tests/fail_test.c:6:" not in res.stdout, "ASSERT did not abort the test"
    assert "  FAIL wrong_sum" in res.stdout and "  FAIL stops" in res.stdout, res.stdout
    assert "  ok   after_assert" in res.stdout, "ASSERT aborted more than its own test"
    assert res.stdout.rstrip().endswith("4 passed, 2 failed"), res.stdout

    res = mc_test("greet")
    assert res.returncode == 0, res.stdout + res.stderr
    assert "  ok   greets" in res.stdout and "adds" not in res.stdout, res.stdout
    assert res.stdout.rstrip().endswith("1 passed, 0 failed, 5 filtered out"), res.stdout

    (proj / "tests" / "fail_test.c").write_text('#include <mc/test.h>\nTEST(broken) { EXPECT_EQ(1, 1) }\n')
    res = mc_test()
    assert res.returncode != 0, "compile error exited 0"
    assert "tests/fail_test.c:2:" in res.stderr and "did not run to completion" in res.stderr, res.stderr

    (proj / "mc.toml").write_text('[project]\nname = "calc"\n\n[test]\nsources = ["tests/nested/*.c"]\n')
    res = mc_test()
    assert res.returncode == 0, res.stdout + res.stderr
    assert "calc_test" not in res.stdout and res.stdout.rstrip().endswith("1 passed, 0 failed"), res.stdout


def fmt_test(tmp):
    """Test `mc fmt` formatting and `mc.toml` [fmt] configuration."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    fmt_dir = tmp / "fmt_test"
    fmt_dir.mkdir(parents=True, exist_ok=True)

    unformatted_c = fmt_dir / "unformatted.c"
    unformatted_c.write_text("int main(void){int x=1;return x;}\n")

    # Format in-place
    subprocess.run([str(mc_bin), "fmt", str(unformatted_c)], cwd=fmt_dir, check=True)
    assert "int x = 1;" in unformatted_c.read_text(), "mc fmt failed to format file"

    # --check on formatted file should succeed
    res = subprocess.run([str(mc_bin), "fmt", "--check", str(unformatted_c)], cwd=fmt_dir, capture_output=True)
    assert res.returncode == 0, f"mc fmt --check failed on formatted file: {res.stderr.decode('utf-8', errors='replace')}"

    # Test mc.toml [fmt] section style overrides
    (fmt_dir / "mc.toml").write_text('[project]\nname = "fmt_test"\n\n[fmt]\nIndentWidth = 2\n')
    unformatted_c.write_text("int main(void) {\nint x = 1;\nreturn x;\n}\n")
    subprocess.run([str(mc_bin), "fmt", str(unformatted_c)], cwd=fmt_dir, check=True)
    assert "  int x = 1;" in unformatted_c.read_text(), "mc fmt with mc.toml [fmt] IndentWidth=2 failed"


def lint_test(tmp):
    """Test `mc lint` syntax gate, full clang-tidy pass, diagnostic formatting, and `mc.toml` [lint]."""
    mc_bin = BUILD_DIR / f"mc{EXE}"
    lint_dir = tmp / "lint_test"
    lint_dir.mkdir(parents=True, exist_ok=True)

    clean_c = lint_dir / "clean.c"
    clean_c.write_text("int main(void) { return 0; }\n")

    invalid_c = lint_dir / "invalid.c"
    invalid_c.write_text("int main(void) { return 0 }\n")

    bad_lint_c = lint_dir / "bad_lint.c"
    bad_lint_c.write_text("int main(void) { char a[5]; a[10] = 0; return 0; }\n")

    # --syntax-only checks
    subprocess.run([str(mc_bin), "lint", "--syntax-only", str(clean_c)], cwd=lint_dir, check=True)
    res = subprocess.run([str(mc_bin), "lint", "--syntax-only", str(invalid_c)], cwd=lint_dir, capture_output=True)
    assert res.returncode != 0, "mc lint --syntax-only accepted invalid C syntax"

    # Full clang-tidy pass on clean file
    subprocess.run([str(mc_bin), "lint", str(clean_c)], cwd=lint_dir, check=True)

    # Full clang-tidy pass on file with lint issues & verify diagnostic formatting
    res = subprocess.run([str(mc_bin), "lint", str(bad_lint_c)], cwd=lint_dir, capture_output=True, text=True)
    stderr = res.stderr
    assert "warning[readability-magic-numbers]" in stderr or "warning[clang-analyzer-security.ArrayBound]" in stderr, (
        f"mc lint output missing expected clang-tidy warnings: {stderr!r}"
    )
    assert "-->" in stderr, f"mc lint output missing diagnostic line pointer: {stderr!r}"
    assert "|" in stderr, f"mc lint output missing snippet line formatting: {stderr!r}"

    # Test mc.toml [lint] configuration
    (lint_dir / "mc.toml").write_text('[project]\nname = "lint_test"\n\n[lint]\nchecks = "readability-magic-numbers"\n')
    res = subprocess.run([str(mc_bin), "lint", str(bad_lint_c)], cwd=lint_dir, capture_output=True, text=True)
    assert "readability-magic-numbers" in res.stderr, f"mc lint with mc.toml [lint] checks failed: {res.stderr!r}"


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

        missing = client.request("textDocument/references", {})
        assert missing["error"]["code"] == -32601, missing

        client.notify("textDocument/didClose", {"textDocument": {"uri": uri}})
        assert client.diagnostics_for(uri)["diagnostics"] == []

        assert client.request("shutdown")["result"] is None
        client.notify("exit")
        assert client.proc.wait(timeout=10) == 0, "mc lsp did not exit 0 after shutdown+exit"
    finally:
        if client.proc.poll() is None:
            client.proc.kill()


def lsp_navigation_test(tmp):
    """Native `mc lsp` navigation: documentSymbol, definition, hover, workspace/symbol, completion."""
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
        for cap in ("documentSymbolProvider", "workspaceSymbolProvider", "definitionProvider", "hoverProvider"):
            assert caps.get(cap) is True, caps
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

        assert client.request("shutdown")["result"] is None
        client.notify("exit")
        assert client.proc.wait(timeout=10) == 0, "mc lsp did not exit 0 after shutdown+exit"
    finally:
        if client.proc.poll() is None:
            client.proc.kill()


def lsp_clangd_test(tmp):
    """Test `mc lsp --clangd` compile_commands.json generation and clangd bridge startup."""
    import json
    import time

    mc_bin = BUILD_DIR / f"mc{EXE}"
    lsp_dir = tmp / "lsp_clangd_test"
    lsp_dir.mkdir(parents=True, exist_ok=True)

    (lsp_dir / "include").mkdir()
    (lsp_dir / "include" / "hdr.h").write_text("#define VAL 42\n")
    (lsp_dir / "src").mkdir()
    (lsp_dir / "src" / "main.c").write_text('#include "hdr.h"\nint main(void) { return VAL; }\n')

    (lsp_dir / "mc.toml").write_text(
        '[project]\nname = "lsptest"\n\n[build]\ninclude_dirs = ["include"]\ndefines = ["APP_VER=1"]\n'
    )

    proc = subprocess.Popen(
        [str(mc_bin), "lsp", "--clangd"],
        cwd=lsp_dir,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    try:
        cc_json = lsp_dir / ".mccache" / "compile_commands.json"
        for _ in range(20):
            if cc_json.exists():
                break
            time.sleep(0.1)

        assert cc_json.exists(), "mc lsp failed to generate .mccache/compile_commands.json"
        data = json.loads(cc_json.read_text())
        assert len(data) > 0, "compile_commands.json is empty"
        cmd = data[0].get("command", "")
        assert "-std=c99" in cmd, f"-std=c99 missing in compile_commands.json: {cmd!r}"
        assert "-Iinclude" in cmd, f"-Iinclude missing in compile_commands.json: {cmd!r}"
        assert "-DAPP_VER=1" in cmd, f"-DAPP_VER=1 missing in compile_commands.json: {cmd!r}"
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=2)
        except subprocess.TimeoutExpired:
            proc.kill()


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
    zig_unit_tests()
    if not unit_only:
        smoke_test()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--unit-only", action="store_true", help="Run Zig unit tests only")
    args = parser.parse_args()
    test_toolchain(unit_only=args.unit_only)
