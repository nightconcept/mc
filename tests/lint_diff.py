#!/usr/bin/env python3
"""Differential test: mc's native lint checks against clang-tidy.

Runs `mc lint` and clang-tidy (the oracle, the version scripts/fetch_tools.py
pins) with the same checks over a corpus of C files and reports, per check,
how many findings each produced and how many agree on file, line and column:
precision is the share of mc's findings clang-tidy also reports, recall the
share of clang-tidy's that mc reports.

    python tests/lint_diff.py                       # every native check, default corpus
    python tests/lint_diff.py --check bugprone-macro-parentheses --samples 10
    python tests/lint_diff.py --corpus path/to/c/project
    python tests/lint_diff.py --unit                # the unit tests' snippets
    python tests/lint_diff.py --fixes               # `mc lint --fix` vs `clang-tidy --fix`
    python tests/lint_diff.py --unit --fixes        # the fix tests' snippets vs `clang-tidy --fix`

The default corpus is the one tests/fmt_diff.py uses: mc's own C sources,
the pinned TinyCC sources, and the mc-mods projects (lua, sqlite,
doomgeneric, raylib, tinycc) when tests/.cache/mc-mods exists (`just
test-stress` clones it) or MC_FMT_CORPUS points at more directories. Only
`.c` files are linted (headers are reached through them by clang-tidy, and
only findings in the linted file itself are compared). Files clang cannot
compile are left out of the comparison: clang-tidy skips several checks
after a compile error. Needs build/mc and clang-tidy (PATH or .tools/).

`--unit` extracts the `expect(...)` snippets of src/lint/*.zig unit tests,
runs clang-tidy on each with the snippet's checks, and compares with the
findings the test expects, so the tests keep matching the oracle where the
semantics are meant to match.

`--fixes` compares fix-its instead: each check that has them runs alone with
`mc lint --fix` and `clang-tidy --fix` on copies of every file, and the
fixed files are compared byte for byte and token for token (mc places
braces and indentation by the file's layout, clang-tidy leaves that to a
formatter, so "same tokens" is the agreement that matters). With `--unit`,
the `expectFixed` snippets' expected text is compared with clang-tidy's.
"""
import argparse
import concurrent.futures
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from collections import defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))
from _env import BUILD_DIR, EXE, ROOT, package_dir  # noqa: E402

MC = BUILD_DIR / f"mc{EXE}"

# Native checks compared with clang-tidy (the tcc-backed clang-diagnostic-*
# names are tcc's warnings, not reimplementations, and are not compared).
CHECKS = [
    "bugprone-assignment-in-if-condition",
    "bugprone-macro-parentheses",
    "bugprone-sizeof-expression",
    "bugprone-suspicious-semicolon",
    "bugprone-suspicious-string-compare",
    "bugprone-switch-missing-default-case",
    "bugprone-unsafe-functions",
    "cert-err33-c",
    "clang-diagnostic-empty-body",
    "clang-diagnostic-parentheses",
    "clang-diagnostic-unused-function",
    "clang-diagnostic-unused-variable",
    "clang-diagnostic-unused-const-variable",
    "misc-unused-parameters",
    "readability-braces-around-statements",
    "readability-duplicate-include",
    "readability-else-after-return",
]

# Checks with fix-its (`mc lint --fix` applies them). The others have none,
# as in clang-tidy (or only note alternatives: clang-diagnostic-parentheses).
FIX_CHECKS = [
    "bugprone-macro-parentheses",
    "bugprone-suspicious-semicolon",
    "bugprone-suspicious-string-compare",
    "readability-braces-around-statements",
    "readability-duplicate-include",
    "readability-else-after-return",
]

# Checks whose clang-tidy counterpart reports a subset of a larger rule:
# only the messages mc implements are compared.
MESSAGE_FILTER = {
    "bugprone-sizeof-expression": re.compile(r"sizeof\(sizeof\(\.\.\.\)\)|sizeof\(K\)"),
}

DIAG = re.compile(r"^(.*?):(\d+):(\d+): (warning|error): (.*) \[([^\]]+)\]\s*$")

# clang-tidy refuses to run with only clang-diagnostic-* checks enabled; this
# one never fires in a .c file and is filtered out anyway.
PLACEHOLDER = "misc-definitions-in-headers"

CLANG_FLAGS = ["-std=c99", "-Wall", "-Wno-error=implicit-function-declaration", "-Wno-error=int-conversion",
               "-Wno-error=incompatible-pointer-types"]


def find_clang_tidy():
    exe = shutil.which("clang-tidy")
    if exe:
        return exe
    local = ROOT / ".tools" / f"clang-tidy{EXE}"
    if local.exists():
        return str(local)
    sys.exit("clang-tidy not found on PATH or in .tools/ (run: just fetch-tools)")


def norm(path):
    p = os.path.normcase(os.path.abspath(path)).replace("\\", "/")
    return p


def default_corpus(max_size):
    roots = [("mc", ROOT / "src")]
    try:
        roots.append(("tinycc", package_dir("tinycc")))
    except SystemExit:
        pass
    mods = ROOT / "tests" / ".cache" / "mc-mods"
    if mods.is_dir():
        for d in sorted(mods.iterdir()):
            if d.is_dir():
                roots.append((d.name, d))
    for extra in filter(None, os.environ.get("MC_FMT_CORPUS", "").split(os.pathsep)):
        roots.append((Path(extra).name, Path(extra)))
    return collect(roots, max_size)


def collect(roots, max_size):
    files = []
    for label, root in roots:
        for p in sorted(root.rglob("*.c")):
            if not p.is_file() or p.stat().st_size > max_size:
                continue
            if any(part.startswith(".") for part in p.relative_to(root).parts):
                continue
            files.append((label, p))
    return files


def parse(output, files_wanted, checks):
    """{check: set((file, line, col))} for findings in the linted files."""
    out = defaultdict(set)
    for line in output.splitlines():
        m = DIAG.match(line)
        if not m:
            continue
        path, ln, col, _sev, msg, check = m.groups()
        check = check.split(",")[0]
        if check not in checks:
            continue
        f = norm(path)
        if f not in files_wanted:
            continue
        flt = MESSAGE_FILTER.get(check)
        if flt and not flt.search(msg):
            continue
        out[check].add((f, int(ln), int(col)))
    return out


def run_clang_tidy(tidy, path, checks):
    d = str(Path(path).parent)
    cmd = [tidy, str(path), f"--checks=-*,{PLACEHOLDER},{','.join(checks)}", "--header-filter=^$", "--", *CLANG_FLAGS, f"-I{d}"]
    res = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
    errors = any(": error: " in ln for ln in res.stdout.splitlines())
    return res.stdout, errors


def run_mc(files, checks, workdir):
    """Lint `files` in batches from `workdir` (an mc project whose [lint]
    selects exactly `checks`)."""
    out = []
    batch, size = [], 0
    for f in files + [None]:
        if f is not None and (not batch or size + len(str(f)) < 24000):
            batch.append(str(f))
            size += len(str(f)) + 3
            continue
        if batch:
            res = subprocess.run([str(MC), "lint", *batch], cwd=workdir, capture_output=True, text=True,
                                 encoding="utf-8", errors="replace")
            out.append(res.stdout)
        batch, size = ([str(f)], len(str(f))) if f is not None else ([], 0)
    return "\n".join(out)


def make_project(workdir, checks):
    (workdir / "mc.toml").write_text(
        '[project]\nname = "lintdiff"\n\n[lint]\nchecks = "-*,' + ",".join(checks) + '"\n', encoding="utf-8")


def report(native, oracle, checks, samples, label_of):
    rows = []
    for c in checks:
        n, o = native.get(c, set()), oracle.get(c, set())
        both = n & o
        p = 100.0 * len(both) / len(n) if n else None
        r = 100.0 * len(both) / len(o) if o else None
        rows.append((c, len(n), len(o), len(both), p, r))
    w = max(len(c) for c in checks)
    print(f"{'check':<{w}}  {'mc':>6} {'tidy':>6} {'both':>6} {'precision':>9} {'recall':>7}")
    for c, nn, no, nb, p, r in rows:
        ps = f"{p:8.1f}%" if p is not None else "        -"
        rs = f"{r:6.1f}%" if r is not None else "      -"
        print(f"{c:<{w}}  {nn:>6} {no:>6} {nb:>6} {ps} {rs}")
    if samples:
        for c in checks:
            n, o = native.get(c, set()), oracle.get(c, set())
            fp = sorted(n - o)[:samples]
            fn = sorted(o - n)[:samples]
            if not fp and not fn:
                continue
            print(f"\n{c}:")
            for f, ln, col in fp:
                print(f"  only mc:    {label_of(f)}:{ln}:{col}: {source_line(f, ln)}")
            for f, ln, col in fn:
                print(f"  only tidy:  {label_of(f)}:{ln}:{col}: {source_line(f, ln)}")


def source_line(f, ln):
    try:
        with open(f, encoding="utf-8", errors="replace") as fh:
            for i, line in enumerate(fh, 1):
                if i == ln:
                    return line.strip()[:100]
    except OSError:
        pass
    return ""


def corpus_mode(args):
    tidy = find_clang_tidy()
    checks = args.check or CHECKS
    corpus = collect([(Path(c).name, Path(c)) for c in args.corpus], args.max_size) if args.corpus else default_corpus(args.max_size)
    if args.limit:
        corpus = corpus[: args.limit]
    labels = {norm(p): f"{label}/{p.name}" for label, p in corpus}
    print(f"corpus: {len(corpus)} files; oracle: {subprocess.run([tidy, '--version'], capture_output=True, text=True).stdout.split('version')[1].split()[0]}")

    start = time.perf_counter()
    oracle_out = {}
    uncompilable = set()
    with concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
        futures = {pool.submit(run_clang_tidy, tidy, p, checks): norm(p) for _, p in corpus}
        for fut in concurrent.futures.as_completed(futures):
            f = futures[fut]
            out, errors = fut.result()
            oracle_out[f] = out
            if errors:
                uncompilable.add(f)
    t_tidy = time.perf_counter() - start

    compiled = {norm(p) for _, p in corpus} - uncompilable
    oracle = parse("\n".join(oracle_out.values()), compiled, checks)

    with tempfile.TemporaryDirectory(prefix="mc-lint-diff-") as tmp:
        work = Path(tmp)
        make_project(work, checks)
        start = time.perf_counter()
        native_out = run_mc([p for _, p in corpus], checks, work)
        t_mc = time.perf_counter() - start
    native = parse(native_out, compiled, checks)

    print(f"compared: {len(compiled)} files ({len(uncompilable)} left out: clang reports errors)")
    print(f"time: clang-tidy {t_tidy:.1f} s ({os.cpu_count()} threads), mc lint {t_mc:.1f} s (one thread)\n")
    report(native, oracle, checks, args.samples, lambda f: labels.get(f, f))


# ── --unit ──────────────────────────────────────────────────────────────────

HEAD = re.compile(r'try expect\("([^"]+)", "([^"]+)",\s*$')
WANT = re.compile(r'\.line = (\d+), \.col = (\d+), \.check = "([^"]+)"')


def unit_cases(text):
    """(path, checks, source, expected) of each multi-line `expect` call."""
    lines = text.split("\n")
    i = 0
    while i < len(lines):
        m = HEAD.search(lines[i])
        i += 1
        # A case the comment above marks as differing from clang-tidy on
        # purpose (clang sees one preprocessor branch, or has types).
        if not m or "Not oracle-comparable" in "".join(lines[max(0, i - 4):i - 1]):
            continue
        body = []
        while i < len(lines) and lines[i].lstrip().startswith("\\\\"):
            body.append(lines[i].lstrip()[2:])
            i += 1
        if i >= len(lines) or not lines[i].lstrip().startswith(", &.{"):
            continue
        want = []
        while i < len(lines):
            want.append(lines[i])
            if lines[i].rstrip().endswith("});"):
                break
            i += 1
        expected = {(int(a), int(b), c) for a, b, c in WANT.findall("\n".join(want))}
        yield m.group(1), m.group(2), "\n".join(body) + "\n", expected


def unit_mode(args):
    tidy = find_clang_tidy()
    cases = []
    for zig in sorted((ROOT / "src" / "lint").glob("*.zig")):
        for name, checks, src, expected in unit_cases(zig.read_text(encoding="utf-8")):
            cases.append((zig.name, name, checks, src, expected))
    bad = 0
    with tempfile.TemporaryDirectory(prefix="mc-lint-unit-") as tmp:
        for i, (zig, name, checks, src, expected) in enumerate(cases):
            path = Path(tmp) / f"case{i}{Path(name).suffix}"
            path.write_text(src, encoding="utf-8")
            res = subprocess.run([tidy, str(path), f"--checks=-*,{PLACEHOLDER},{checks}", "--", *CLANG_FLAGS],
                                 capture_output=True, text=True, encoding="utf-8", errors="replace")
            got = set()
            errors = []
            for ln in res.stdout.splitlines():
                m = DIAG.match(ln)
                if not m:
                    continue
                f, line, col, sev, msg, check = m.groups()
                if norm(f) != norm(path):
                    continue
                check = check.split(",")[0]
                if sev == "error" and check.startswith("clang-diagnostic-"):
                    errors.append(f"{line}:{col} {msg}")
                    continue
                flt = MESSAGE_FILTER.get(check)
                if flt and not flt.search(msg):
                    continue
                got.add((int(line), int(col), check))
            label = f"{zig}: {checks}"
            if errors:
                print(f"SKIP {label}: clang errors: {'; '.join(errors[:3])}")
                continue
            if got == expected:
                print(f"ok   {label}")
                continue
            bad += 1
            print(f"DIFF {label}")
            for x in sorted(expected - got):
                print(f"  test only:  {x[0]}:{x[1]} [{x[2]}]")
            for x in sorted(got - expected):
                print(f"  tidy only:  {x[0]}:{x[1]} [{x[2]}]")
    return 1 if bad else 0


# ── --fixes ─────────────────────────────────────────────────────────────────

C_TOKEN = re.compile(r'"(?:\\.|[^"\\\n])*"|\'(?:\\.|[^\'\\\n])*\'|//[^\n]*|/\*.*?\*/|\w+|\S', re.S)


def tokens(text):
    """The text's C tokens, without whitespace and comments (where a comment
    lands next to an inserted brace is layout, not code)."""
    text = text.replace("\r", "").replace("\\\n", "")
    return [t for t in C_TOKEN.findall(text) if not t.startswith(("//", "/*"))]


def fix_with_clang_tidy(tidy, path, check, include_dir):
    subprocess.run([tidy, str(path), f"--checks=-*,{PLACEHOLDER},{check}", "--fix", "--header-filter=^$", "--",
                    *CLANG_FLAGS, f"-I{include_dir}"], capture_output=True, text=True, encoding="utf-8", errors="replace")
    return path.read_bytes()


def fix_with_mc(path, check, include_dir):
    (path.parent / "mc.toml").write_text(
        '[project]\nname = "lintfix"\n\n[build]\ninclude_dirs = [' + toml_str(str(include_dir)) + ']\n\n'
        '[lint]\nchecks = "-*,' + check + '"\n', encoding="utf-8")
    subprocess.run([str(MC), "lint", "--fix", path.name], cwd=path.parent, capture_output=True, text=True,
                   encoding="utf-8", errors="replace")
    return path.read_bytes()


def toml_str(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


class FixTally:
    def __init__(self):
        self.rows = defaultdict(lambda: {"changed": 0, "bytes": 0, "tokens": 0, "only_mc": 0, "only_tidy": 0, "differ": 0})
        self.samples = defaultdict(list)

    def add(self, check, label, original, mine, theirs):
        if mine == original and theirs == original:
            return
        r = self.rows[check]
        r["changed"] += 1
        if mine == theirs:
            r["bytes"] += 1
            r["tokens"] += 1
            return
        dm, dt = mine.decode("utf-8", "replace"), theirs.decode("utf-8", "replace")
        if tokens(dm) == tokens(dt):
            r["tokens"] += 1
            return
        kind = "only_tidy" if mine == original else "only_mc" if theirs == original else "differ"
        r[kind] += 1
        self.samples[check].append((kind, label, first_diff(tokens(dm), tokens(dt))))

    def report(self, samples):
        print(f"{'check':<38} {'changed':>7} {'bytes':>6} {'tokens':>6} {'only mc':>7} {'only tidy':>9} {'differ':>6}")
        for check in FIX_CHECKS:
            r = self.rows[check]
            print(f"{check:<38} {r['changed']:>7} {r['bytes']:>6} {r['tokens']:>6} {r['only_mc']:>7} {r['only_tidy']:>9} {r['differ']:>6}")
        for check in FIX_CHECKS:
            if not self.samples[check] or not samples:
                continue
            print(f"\n{check}:")
            for kind, label, diff in self.samples[check][:samples]:
                print(f"  {kind:<9} {label}: {diff}")


def first_diff(a, b):
    """Where two token lists part, as `mc: ... | tidy: ...`."""
    i = 0
    while i < len(a) and i < len(b) and a[i] == b[i]:
        i += 1
    lo = max(0, i - 4)
    return f"mc: {' '.join(a[lo:i + 6])[:70]!r} | tidy: {' '.join(b[lo:i + 6])[:70]!r}"


def fixes_corpus_mode(args):
    tidy = find_clang_tidy()
    checks = [c for c in (args.check or FIX_CHECKS) if c in FIX_CHECKS]
    corpus = collect([(Path(c).name, Path(c)) for c in args.corpus], args.max_size) if args.corpus else default_corpus(args.max_size)
    if args.limit:
        corpus = corpus[: args.limit]
    print(f"corpus: {len(corpus)} files; checks: {len(checks)}")
    tally = FixTally()
    with tempfile.TemporaryDirectory(prefix="mc-lint-fixes-") as tmp:
        # Files clang can't compile are left out, as in the findings mode.
        def compiles(p):
            return not run_clang_tidy(tidy, p, [PLACEHOLDER])[1]
        with concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
            ok = list(pool.map(compiles, [p for _, p in corpus]))
        files = [(label, p) for (label, p), good in zip(corpus, ok) if good]
        print(f"compared: {len(files)} files ({len(corpus) - len(files)} left out: clang reports errors)\n")

        def one(job):
            k, check, label, p = job
            base = Path(tmp) / f"{k}"
            (base / "tidy").mkdir(parents=True)
            (base / "mc").mkdir()
            original = p.read_bytes()
            (base / "tidy" / p.name).write_bytes(original)
            (base / "mc" / p.name).write_bytes(original)
            theirs = fix_with_clang_tidy(tidy, base / "tidy" / p.name, check, p.parent)
            mine = fix_with_mc(base / "mc" / p.name, check, p.parent)
            shutil.rmtree(base, ignore_errors=True)
            return check, f"{label}/{p.name}", original, mine, theirs

        jobs = [(k, check, label, p) for k, (check, (label, p)) in enumerate((c, f) for c in checks for f in files)]
        with concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
            for result in pool.map(one, jobs):
                tally.add(*result)
    tally.report(args.samples)


FIX_HEAD = re.compile(r'expectFixed\("([^"]+)", "([^"]+)",\s*$')


def fixed_cases(text):
    """(path, checks, source, expected) of each multi-line `expectFixed` call."""
    lines = text.split("\n")
    i = 0
    while i < len(lines):
        m = FIX_HEAD.search(lines[i])
        i += 1
        if not m:
            continue
        parts = [[], []]
        for part in parts:
            while i < len(lines) and lines[i].lstrip().startswith("\\\\"):
                part.append(lines[i].lstrip()[2:])
                i += 1
            if i < len(lines) and lines[i].strip() in (",", ");"):
                i += 1
        if parts[0] and parts[1]:
            yield m.group(1), m.group(2), "\n".join(parts[0]), "\n".join(parts[1])


def fixes_unit_mode(args):
    tidy = find_clang_tidy()
    tally = FixTally()
    with tempfile.TemporaryDirectory(prefix="mc-lint-unit-fixes-") as tmp:
        k = 0
        for zig in sorted((ROOT / "src" / "lint").glob("*.zig")):
            for name, check, src, expected in fixed_cases(zig.read_text(encoding="utf-8")):
                if check not in FIX_CHECKS:
                    continue
                k += 1
                path = Path(tmp) / f"case{k}{Path(name).suffix}"
                path.write_text(src, encoding="utf-8", newline="\n")
                theirs = fix_with_clang_tidy(tidy, path, check, tmp)
                tally.add(check, f"{zig.name} case {k}", src.encode(), expected.encode(), theirs)
    tally.report(args.samples)
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--check", action="append", choices=CHECKS, help="checks to compare (default: all)")
    ap.add_argument("--corpus", action="append", help="corpus directories (default: see above)")
    ap.add_argument("--samples", type=int, default=3, help="disagreements to print per check")
    ap.add_argument("--max-size", type=int, default=1 << 20, help="skip files larger than this (bytes)")
    ap.add_argument("--limit", type=int, help="only the first N files (quick runs)")
    ap.add_argument("--unit", action="store_true", help="compare the unit tests' snippets instead")
    ap.add_argument("--fixes", action="store_true", help="compare `--fix` results instead of findings")
    args = ap.parse_args()
    if not MC.exists():
        sys.exit(f"{MC} not found (run: python scripts/build.py)")
    if args.fixes:
        sys.exit(fixes_unit_mode(args) if args.unit else fixes_corpus_mode(args))
    if args.unit:
        sys.exit(unit_mode(args))
    corpus_mode(args)


if __name__ == "__main__":
    main()
