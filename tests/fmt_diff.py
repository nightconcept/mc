#!/usr/bin/env python3
"""Differential test: mc's native formatter against clang-format.

Copies a corpus of C files into two scratch trees per style config, formats
one with clang-format (the oracle, the version scripts/fetch_tools.py pins)
and the other with `mc fmt` (the native engine), and reports how many files
come out byte-identical, plus sample diffs.

    python tests/fmt_diff.py                    # all configs, default corpus
    python tests/fmt_diff.py --config llvm --samples 5
    python tests/fmt_diff.py --corpus path/to/c/project --show lua/lapi.c

The default corpus is mc's own C sources, the pinned TinyCC sources, and the
mc-mods projects (lua, sqlite, doomgeneric, raylib, tinycc) when
tests/.cache/mc-mods exists (`just test-stress` clones it) or MC_FMT_CORPUS
points at more directories (separated by the platform's path separator).
Needs build/mc and clang-format (PATH or .tools/).
"""
import argparse
import difflib
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))
from _env import BUILD_DIR, EXE, IS_WINDOWS, ROOT, package_dir  # noqa: E402

MC = BUILD_DIR / f"mc{EXE}"

# mc's default style, as src/fmt/config.zig spells it for clang-format.
MC_DEFAULT = (
    "{BasedOnStyle: LLVM, ColumnLimit: 120, IndentWidth: 4, UseTab: Never, "
    "PointerAlignment: Right, BreakBeforeBraces: Attach, "
    "AllowShortFunctionsOnASingleLine: Inline, AlignConsecutiveMacros: Consecutive, "
    "SortIncludes: Never, IncludeBlocks: Preserve}"
)

# name -> .clang-format text (None: no file, mc's default style)
CONFIGS = {
    "mc-default": None,
    "llvm": "BasedOnStyle: LLVM\n",
    "google": "BasedOnStyle: Google\n",
    "llvm-allman-4": "BasedOnStyle: LLVM\nIndentWidth: 4\nBreakBeforeBraces: Allman\nColumnLimit: 100\n"
                     "PointerAlignment: Left\nIndentCaseLabels: true\n",
    "microsoft": "BasedOnStyle: Microsoft\n",
}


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


def copy_tree(corpus, dest):
    out = []
    for label, root, files in corpus:
        for rel in files:
            target = dest / label / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(root / rel, target)
            out.append(target)
    return out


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


def run_engine(cmd_prefix, files, cwd, env=None):
    start = time.perf_counter()
    errors = []
    for batch in chunks(files):
        res = subprocess.run(cmd_prefix + batch, cwd=cwd, capture_output=True, env=env)
        if res.returncode != 0:
            errors.append(res.stderr.decode("utf-8", "replace"))
    return time.perf_counter() - start, errors


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", action="append", choices=sorted(CONFIGS), help="configs to run (default: all)")
    ap.add_argument("--corpus", action="append", type=Path, help="corpus directories (default: see above)")
    ap.add_argument("--samples", type=int, default=3, help="sample diffs to print per config")
    ap.add_argument("--diff-lines", type=int, default=40, help="lines per sample diff")
    ap.add_argument("--max-size", type=int, default=1 << 20, help="skip files larger than this (bytes)")
    ap.add_argument("--show", help="print the full diff for files whose path contains this")
    ap.add_argument("--keep", action="store_true", help="keep the scratch trees and print where")
    args = ap.parse_args()

    if not MC.exists():
        sys.exit(f"{MC} not found: run python scripts/build.py first")
    clang_format = find_clang_format()
    version = subprocess.run([clang_format, "--version"], capture_output=True, text=True).stdout.strip()
    corpus = collect([(p.name, p) for p in args.corpus], args.max_size) if args.corpus else default_corpus(args.max_size)
    total = sum(len(f) for _, _, f in corpus)
    print(f"oracle: {version}")
    print("corpus: " + ", ".join(f"{label} ({len(files)})" for label, _, files in corpus) + f"; {total} files")

    env = dict(os.environ)
    env.pop("MC_FMT_ENGINE", None)
    scratch = Path(tempfile.mkdtemp(prefix="mc-fmt-diff-"))
    summary = []
    try:
        for name in args.config or list(CONFIGS):
            text = CONFIGS[name]
            trees = {}
            for engine in ("clang", "native"):
                d = scratch / name / engine
                d.mkdir(parents=True)
                if text is not None:
                    (d / ".clang-format").write_text(text)
                trees[engine] = (d, copy_tree(corpus, d))
            style = "file" if text is not None else MC_DEFAULT
            t_clang, _ = run_engine([clang_format, f"--style={style}", "-i"], trees["clang"][1], trees["clang"][0])
            t_native, errs = run_engine([str(MC), "fmt"], trees["native"][1], trees["native"][0], env)
            same, diffs, unsafe = 0, [], 0
            lines_total = lines_same = 0
            for a, b in zip(trees["clang"][1], trees["native"][1]):
                want, got = a.read_bytes(), b.read_bytes()
                wl = want.splitlines()
                lines_total += len(wl)
                if want == got:
                    same += 1
                    lines_same += len(wl)
                else:
                    diffs.append((a.relative_to(trees["clang"][0]), want, got))
                    sm = difflib.SequenceMatcher(None, wl, got.splitlines(), autojunk=False)
                    lines_same += sum(m.size for m in sm.get_matching_blocks())
            for e in errs:
                unsafe += e.count("internal error")
            pct = 100.0 * same / max(1, len(trees["clang"][1]))
            lpct = 100.0 * lines_same / max(1, lines_total)
            summary.append((name, same, len(trees["clang"][1]), pct, lpct, unsafe, t_clang, t_native))
            print(f"\n== {name}: {same}/{len(trees['clang'][1])} files identical ({pct:.1f}%), "
                  f"{lpct:.1f}% of lines; {unsafe} refused by the safety check; "
                  f"clang-format {t_clang:.1f}s, native {t_native:.1f}s")
            shown = 0
            for rel, want, got in diffs:
                full = args.show and args.show.replace("\\", "/") in str(rel).replace("\\", "/")
                if not full and shown >= args.samples:
                    continue
                shown += not full
                lines = list(difflib.unified_diff(
                    want.decode("utf-8", "replace").splitlines(), got.decode("utf-8", "replace").splitlines(),
                    f"clang-format/{rel}", f"native/{rel}", lineterm="", n=1))
                limit = len(lines) if full else args.diff_lines
                print("\n".join(lines[:limit]))
                if len(lines) > limit:
                    print(f"... ({len(lines) - limit} more diff lines)")
        print("\n| config | identical files | files | % files | % lines | refused | clang-format s | native s |")
        print("|---|---|---|---|---|---|---|---|")
        for name, same, n, pct, lpct, unsafe, tc, tn in summary:
            print(f"| {name} | {same} | {n} | {pct:.1f} | {lpct:.1f} | {unsafe} | {tc:.1f} | {tn:.1f} |")
    finally:
        if args.keep:
            print(f"\nscratch trees kept in {scratch}")
        else:
            shutil.rmtree(scratch, ignore_errors=True)


if __name__ == "__main__":
    main()
