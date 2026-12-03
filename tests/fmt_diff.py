#!/usr/bin/env python3
"""Differential test: mc's native formatter against clang-format.

Copies a corpus of C files into a scratch tree per style config, formats it
with `mc fmt` (the native engine) and compares each file with clang-format's
output (the oracle, the version scripts/fetch_tools.py pins). Reports how
many files come out byte-identical, plus sample diffs.

    python tests/fmt_diff.py                    # all configs, default corpus
    python tests/fmt_diff.py --config llvm --samples 5
    python tests/fmt_diff.py --corpus path/to/c/project --show lua/lapi.c
    python tests/fmt_diff.py --config llvm --subset --dump out/   # one .diff per file
    python tests/fmt_diff.py --bench            # time clang-format too (no cache)

The default corpus is mc's own C sources, the pinned TinyCC sources, and the
mc-mods projects (lua, sqlite, doomgeneric, raylib, tinycc) when
tests/.cache/mc-mods exists (`just test-stress` clones it) or MC_FMT_CORPUS
points at more directories (separated by the platform's path separator).
Needs build/mc and clang-format (PATH or .tools/).

The "no-break" subset is the files that need no line breaking: clang-format
gives the same output with the config's ColumnLimit and with ColumnLimit
raised to 10000 (ignoring the padding before a macro's `\\`). It measures
the engine without its line breaker (plan 002 phase 2); the full corpus
measures the breaker too (phase 3). Every native output is also formatted a second time:
files that change again are reported as not idempotent, with in parentheses how many of
them clang-format does not keep stable either (its output changes on a second run).

clang-format's outputs are cached in tests/.cache/fmt-oracle, keyed by the
clang-format version, the style and the file's bytes.
"""
import argparse
import concurrent.futures
import difflib
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))
from _env import BUILD_DIR, EXE, ROOT, package_dir  # noqa: E402

MC = BUILD_DIR / f"mc{EXE}"
CACHE = ROOT / "tests" / ".cache" / "fmt-oracle"
WIDE = 10000

# mc's default style, as src/fmt/config.zig spells it for clang-format.
MC_DEFAULT = {
    "BasedOnStyle": "LLVM", "ColumnLimit": "120", "IndentWidth": "4", "UseTab": "Never",
    "PointerAlignment": "Right", "BreakBeforeBraces": "Attach",
    "AllowShortFunctionsOnASingleLine": "Inline", "AlignConsecutiveMacros": "Consecutive",
    "SortIncludes": "Never", "IncludeBlocks": "Preserve",
}

# name -> .clang-format keys (None: no file, mc's default style)
CONFIGS = {
    "mc-default": None,
    "llvm": {"BasedOnStyle": "LLVM"},
    "google": {"BasedOnStyle": "Google"},
    "llvm-allman-4": {"BasedOnStyle": "LLVM", "IndentWidth": "4", "BreakBeforeBraces": "Allman",
                      "ColumnLimit": "100", "PointerAlignment": "Left", "IndentCaseLabels": "true"},
    "microsoft": {"BasedOnStyle": "Microsoft"},
    "llvm-align": {"BasedOnStyle": "LLVM", "AlignConsecutiveAssignments": "Consecutive",
                   "AlignConsecutiveDeclarations": "Consecutive"},
}


def flow(keys):
    return "{" + ", ".join(f"{k}: {v}" for k, v in keys.items()) + "}"


def find_clang_format():
    exe = shutil.which("clang-format")
    if exe:
        return exe
    local = ROOT / ".tools" / f"clang-format{EXE}"
    if local.exists():
        return str(local)
    sys.exit("clang-format not found on PATH or in .tools/ (run: just fetch-tools)")


def default_corpus(max_size):
    """(label, root, [relative paths]) for each corpus directory found."""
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
    corpus = []
    for label, root in roots:
        files = []
        for p in sorted(root.rglob("*")):
            if p.suffix not in (".c", ".h") or not p.is_file():
                continue
            if any(part.startswith(".") for part in p.relative_to(root).parts):
                continue
            if p.stat().st_size > max_size:
                continue
            files.append(p.relative_to(root))
        if files:
            corpus.append((label, root, files))
    return corpus


def chunks(items, limit=24000):
    batch, size = [], 0
    for item in items:
        s = str(item)
        if batch and size + len(s) + 3 > limit:
            yield batch
            batch, size = [], 0
        batch.append(s)
        size += len(s) + 3
    if batch:
        yield batch


def run_batched(cmd_prefix, files, cwd, env=None):
    """Run `cmd_prefix + files` in batches; (seconds, [stdout+stderr of failures])."""
    start = time.perf_counter()
    out = []
    for batch in chunks(files):
        res = subprocess.run(cmd_prefix + batch, cwd=cwd, capture_output=True, env=env)
        out.append((res.returncode, res.stdout.decode("utf-8", "replace") + res.stderr.decode("utf-8", "replace")))
    return time.perf_counter() - start, out


class Oracle:
    """clang-format outputs, cached on disk."""

    def __init__(self, exe, version):
        self.exe = exe
        self.version = version

    def outputs(self, style, sources):
        """{index: bytes} of clang-format's output for each source (bytes, name)."""
        tag = hashlib.sha1(f"{self.version}\n{style}".encode()).hexdigest()[:16]
        cache = CACHE / tag
        cache.mkdir(parents=True, exist_ok=True)
        result, todo = {}, []
        for i, (data, name) in enumerate(sources):
            key = cache / hashlib.sha1(name.encode() + b"\0" + data).hexdigest()
            if key.exists():
                result[i] = key.read_bytes()
            else:
                todo.append((i, data, name, key))

        def one(item):
            i, data, name, key = item
            res = subprocess.run([self.exe, f"--style={style}", f"--assume-filename={name}"],
                                 input=data, capture_output=True)
            out = res.stdout if res.returncode == 0 else data
            key.write_bytes(out)
            return i, out

        with concurrent.futures.ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
            for i, out in pool.map(one, todo):
                result[i] = out
        return result


def strip_escape_padding(text):
    """Collapse the blanks before a line-ending backslash to one space."""
    out = []
    for line in text.split(b"\n"):
        if line.endswith(b"\\"):
            line = line[:-1].rstrip(b" \t") + b" \\"
        out.append(line)
    return b"\n".join(out)


def deleted_lines(pairs, scratch):
    """{rel: oracle lines missing from the native output} for (rel, want, got)
    pairs, from one `git diff --no-index --numstat` run (difflib is too slow)."""
    if not pairs:
        return {}
    root = Path(tempfile.mkdtemp(prefix="numstat-", dir=scratch))
    for rel, want, got in pairs:
        for side, data in (("w", want), ("g", got)):
            p = root / side / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_bytes(data)
    res = subprocess.run(["git", "-c", "core.autocrlf=false", "-c", "core.safecrlf=false", "diff", "--no-index",
                          "--no-renames", "--numstat", "-z", "w", "g"], cwd=root, capture_output=True)
    out = {}
    fields = res.stdout.split(bytes(1))
    i = 0
    while i + 2 < len(fields):
        stat = fields[i].split(bytes([9]))
        if len(stat) == 3 and stat[2] == b"":
            # Two-path form: "added TAB deleted TAB", old, new.
            old = fields[i + 1].decode("utf-8", "replace")
            i += 3
        else:
            old = stat[2].decode("utf-8", "replace") if len(stat) == 3 else ""
            i += 1
        if old.startswith("w/") and stat[1] != b"-":
            out[old[2:]] = int(stat[1])
    shutil.rmtree(root, ignore_errors=True)
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", action="append", choices=sorted(CONFIGS), help="configs to run (default: all)")
    ap.add_argument("--corpus", action="append", type=Path, help="corpus directories (default: see above)")
    ap.add_argument("--samples", type=int, default=3, help="sample diffs to print per config")
    ap.add_argument("--diff-lines", type=int, default=40, help="lines per sample diff")
    ap.add_argument("--max-size", type=int, default=1 << 20, help="skip files larger than this (bytes)")
    ap.add_argument("--show", help="print the full diff for files whose path contains this")
    ap.add_argument("--subset", action="store_true", help="samples and --dump only from the no-break subset")
    ap.add_argument("--dump", type=Path, help="write one <config>/<file>.diff per differing file here")
    ap.add_argument("--bench", action="store_true", help="also time clang-format on the tree (uncached, sequential batches)")
    ap.add_argument("--keep", action="store_true", help="keep the scratch trees and print where")
    args = ap.parse_args()

    if not MC.exists():
        sys.exit(f"{MC} not found: run python scripts/build.py first")
    clang_format = find_clang_format()
    version = subprocess.run([clang_format, "--version"], capture_output=True, text=True).stdout.strip()
    oracle = Oracle(clang_format, version)
    corpus = collect([(p.name, p) for p in args.corpus], args.max_size) if args.corpus else default_corpus(args.max_size)
    total = sum(len(f) for _, _, f in corpus)
    print(f"oracle: {version}")
    print("corpus: " + ", ".join(f"{label} ({len(files)})" for label, _, files in corpus) + f"; {total} files")
    sources = []  # (bytes, label/rel)
    for label, root, files in corpus:
        for rel in files:
            sources.append(((root / rel).read_bytes(), f"{label}/{rel.as_posix()}"))

    env = dict(os.environ)
    env.pop("MC_FMT_ENGINE", None)
    scratch = Path(tempfile.mkdtemp(prefix="mc-fmt-diff-"))
    summary = []
    crashes = 0
    try:
        for name in args.config or list(CONFIGS):
            keys = CONFIGS[name]
            style = dict(keys if keys is not None else MC_DEFAULT)
            limit = int(style.get("ColumnLimit", {"Google": 80, "Microsoft": 120}.get(style["BasedOnStyle"], 80)))
            t0 = time.perf_counter()
            want = oracle.outputs(flow(style), sources)
            wide = oracle.outputs(flow({**style, "ColumnLimit": str(WIDE)}), sources)
            t_oracle = time.perf_counter() - t0
            no_break = {i for i in want if strip_escape_padding(want[i]) == strip_escape_padding(wide[i])}

            tree = scratch / name
            tree.mkdir(parents=True)
            if keys is not None:
                (tree / ".clang-format").write_text("".join(f"{k}: {v}\n" for k, v in keys.items()))
            paths = []
            for data, rel in sources:
                p = tree / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_bytes(data)
                paths.append(p)
            t_native, runs = run_batched([str(MC), "fmt"], paths, tree, env)
            unsafe = sum(text.count("internal error") for _, text in runs)
            # A crash leaves a whole batch unformatted: say so loudly.
            crashed = [text for _, text in runs if "panic" in text]
            if crashed:
                print(f"error: mc fmt crashed on {len(crashed)} batch(es) ({name}): {crashed[0][:2000]}", file=sys.stderr)
                crashes += 1
            got = [p.read_bytes() for p in paths]
            # Idempotency: a second run must change nothing.
            _, checks = run_batched([str(MC), "fmt", "--check"], paths, tree, env)
            unstable = sorted({line.split(": would be reformatted")[0] for _, text in checks
                               for line in text.splitlines() if "would be reformatted" in line})
            # Files clang-format itself changes on a second run (its output is
            # not stable either) are counted apart.
            by_path = {str(p): i for i, p in enumerate(paths)}
            idx = [by_path[u] for u in unstable if u in by_path]
            again = oracle.outputs(flow(style), [(want[i], sources[i][1]) for i in idx])
            oracle_unstable = {unstable[j] for j, i in enumerate(idx) if again[j] != want[i]}
            t_bench = None
            if args.bench:
                btree = scratch / (name + "-bench")
                for data, rel in sources:
                    p = btree / rel
                    p.parent.mkdir(parents=True, exist_ok=True)
                    p.write_bytes(data)
                t_bench, _ = run_batched([clang_format, f"--style={flow(style)}", "-i"],
                                         [btree / rel for _, rel in sources], btree)

            stats = {"all": [0, 0, 0, 0], "nb": [0, 0, 0, 0]}  # same, files, lines_same, lines_total
            diffs = []
            differing = [(rel, want[i], got[i]) for i, (_, rel) in enumerate(sources) if want[i] != got[i]]
            deleted = deleted_lines(differing, scratch)
            for i, (data, rel) in enumerate(sources):
                w, g = want[i], got[i]
                subsets = ("all", "nb") if i in no_break else ("all",)
                lt = len(w.splitlines())
                if w == g:
                    ls, same = lt, 1
                else:
                    ls = max(0, lt - deleted.get(rel, lt))
                    same = 0
                    if not args.subset or i in no_break:
                        diffs.append((rel, w, g))
                for s in subsets:
                    st = stats[s]
                    st[0] += same
                    st[1] += 1
                    st[2] += ls
                    st[3] += lt

            def pct(a, b):
                return 100.0 * a / max(1, b)

            a, nb = stats["all"], stats["nb"]
            summary.append((name, a, nb, unsafe, f"{len(unstable)} ({len(oracle_unstable)})", t_oracle, t_native, t_bench))
            print(f"\n== {name} (ColumnLimit {limit}): {a[0]}/{a[1]} files identical ({pct(a[0], a[1]):.1f}%), "
                  f"{pct(a[2], a[3]):.1f}% of lines; no-break subset {nb[0]}/{nb[1]} ({pct(nb[0], nb[1]):.1f}%), "
                  f"{pct(nb[2], nb[3]):.1f}% of lines; {unsafe} refused by the safety check; "
                  f"{len(unstable)} not idempotent ({len(oracle_unstable)} where clang-format is not either); "
                  f"native {t_native:.1f}s")
            for u in unstable[:10]:
                print(f"  not idempotent: {u}" + (" (clang-format: not either)" if u in oracle_unstable else ""))
            refused = [line for _, text in runs for line in text.splitlines() if "internal error" in line]
            for r in refused[:10]:
                print(f"  refused: {r}")
            if args.dump:
                d = args.dump / name
                d.mkdir(parents=True, exist_ok=True)
                for rel, w, g in diffs:
                    lines = difflib.unified_diff(
                        w.decode("utf-8", "replace").splitlines(), g.decode("utf-8", "replace").splitlines(),
                        f"clang-format/{rel}", f"native/{rel}", lineterm="", n=2)
                    (d / (rel.replace("/", "__") + ".diff")).write_text("\n".join(lines) + "\n", encoding="utf-8")
            shown = 0
            for rel, w, g in diffs:
                full = args.show and args.show.replace("\\", "/") in rel
                if not full and shown >= args.samples:
                    continue
                shown += not full
                lines = list(difflib.unified_diff(
                    w.decode("utf-8", "replace").splitlines(), g.decode("utf-8", "replace").splitlines(),
                    f"clang-format/{rel}", f"native/{rel}", lineterm="", n=1))
                limit_l = len(lines) if full else args.diff_lines
                print("\n".join(lines[:limit_l]))
                if len(lines) > limit_l:
                    print(f"... ({len(lines) - limit_l} more diff lines)")
        print("\n| config | identical files | % files | % lines | no-break identical | % no-break | "
              "% no-break lines | refused | not idempotent (clang-format too) | native s" + (" | clang-format s |" if args.bench else " |"))
        print("|---|---|---|---|---|---|---|---|---|---|" + ("---|" if args.bench else ""))
        for name, a, nb, unsafe, unstable, _, tn, tb in summary:
            row = (f"| {name} | {a[0]} / {a[1]} | {100.0 * a[0] / max(1, a[1]):.1f} | {100.0 * a[2] / max(1, a[3]):.1f} | "
                   f"{nb[0]} / {nb[1]} | {100.0 * nb[0] / max(1, nb[1]):.1f} | {100.0 * nb[2] / max(1, nb[3]):.1f} | "
                   f"{unsafe} | {unstable} | {tn:.1f} |")
            if args.bench:
                row += f" {tb:.1f} |"
            print(row)
        if crashes:
            sys.exit(f"mc fmt crashed in {crashes} config(s)")
    finally:
        if args.keep:
            print(f"\nscratch trees kept in {scratch}")
        else:
            shutil.rmtree(scratch, ignore_errors=True)


if __name__ == "__main__":
    main()
