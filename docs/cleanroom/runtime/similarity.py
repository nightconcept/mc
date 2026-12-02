#!/usr/bin/env python3
"""Clean-room similarity checker (stdlib only; run with `python -I`).

Compares the first-party runtime (new) against the TinyCC originals:
  * token k-gram Jaccard / containment (k = 8 and 12), raw and normalized
    (identifiers -> ID, literals -> LIT; C keywords, preprocessor directives
    and asm registers kept),
  * MOSS-style winnowing fingerprints (k = 8, window 4) over normalized tokens,
  * maximal common token runs (>= MINRUN normalized tokens) with line ranges,
  * shared comment phrases (>= 5 consecutive words),
  * the same tools applied to the spec (markdown) vs the originals,
  * calibration: original vs renamed copy of itself (known copy) and
    independent implementations (clang headers, mingw-w64 crt, musl).

Usage: python -I similarity.py > similarity-report.txt
"""
import hashlib
import os
import re
import sys

NEW = "D:/git/mc-wt/rtmit/src/runtime"
ORIG = "D:/git/mc/zig-pkg/N-V-__8AAC1GRgB9G2l-44WGy2StmLVyzhcitF0plwENpVm4/src"
SPEC = "D:/git/mc-wt/cleanroom/spec"
ZIG = "C:/Users/Danny/AppData/Local/mise/installs/zig/0.16.0/lib"

NEW_FILES = [
    "include/stdarg.h", "include/stddef.h", "include/float.h", "include/stdbool.h",
    "include/stdalign.h", "include/stdnoreturn.h", "include/tgmath.h",
    "lib/atomic-rmw.c", "lib/bitops.c", "lib/bt-log.c", "lib/clear-cache.c",
    "lib/coverage.c", "lib/dso-handle.c", "lib/runmain.c", "lib/stackalloc-bound.S",
    "lib/stackalloc.S", "lib/sysv-va-arg.c", "lib/win32/bt-dll.c",
    "lib/win32/console-run.c", "lib/win32/console-start.c", "lib/win32/console-wrun.c",
    "lib/win32/console-wstart.c", "lib/win32/crt.h", "lib/win32/ctors.h",
    "lib/win32/dll-main.c", "lib/win32/dll-start.c", "lib/win32/fence.c",
    "lib/win32/gui-run.c", "lib/win32/gui-start.c", "lib/win32/gui-wrun.c",
    "lib/win32/gui-wstart.c", "lib/win32/gui.h", "lib/win32/stack-probe.S",
]
ORIG_FILES = [
    "include/stdarg.h", "include/stddef.h", "include/float.h", "include/stdbool.h",
    "include/stdalign.h", "include/stdnoreturn.h", "include/tgmath.h",
    "lib/builtin.c", "lib/stdatomic.c", "lib/alloca.S", "lib/alloca-bt.S",
    "lib/va_list.c", "lib/dsohandle.c", "lib/armflush.c", "lib/runmain.c",
    "lib/tcov.c", "lib/bt-log.c", "lib/bt-dll.c",
    "win32/lib/crt1.c", "win32/lib/crt1w.c", "win32/lib/wincrt1.c",
    "win32/lib/wincrt1w.c", "win32/lib/dllcrt1.c", "win32/lib/dllmain.c",
    "win32/lib/crtinit.c", "win32/lib/chkstk.S", "win32/lib/winex.c",
]
# intended replacement pairs (new -> list of originals)
PAIRS = {
    "include/stdarg.h": ["include/stdarg.h"],
    "include/stddef.h": ["include/stddef.h"],
    "include/float.h": ["include/float.h"],
    "include/stdbool.h": ["include/stdbool.h"],
    "include/stdalign.h": ["include/stdalign.h"],
    "include/stdnoreturn.h": ["include/stdnoreturn.h"],
    "include/tgmath.h": ["include/tgmath.h"],
    "lib/atomic-rmw.c": ["lib/stdatomic.c"],
    "lib/bitops.c": ["lib/builtin.c"],
    "lib/bt-log.c": ["lib/bt-log.c"],
    "lib/clear-cache.c": ["lib/armflush.c"],
    "lib/coverage.c": ["lib/tcov.c"],
    "lib/dso-handle.c": ["lib/dsohandle.c"],
    "lib/runmain.c": ["lib/runmain.c"],
    "lib/stackalloc-bound.S": ["lib/alloca-bt.S"],
    "lib/stackalloc.S": ["lib/alloca.S"],
    "lib/sysv-va-arg.c": ["lib/va_list.c"],
    "lib/win32/bt-dll.c": ["lib/bt-dll.c"],
    "lib/win32/console-run.c": ["win32/lib/crt1.c"],
    "lib/win32/console-start.c": ["win32/lib/crt1.c", "win32/lib/crtinit.c"],
    "lib/win32/console-wrun.c": ["win32/lib/crt1.c", "win32/lib/crt1w.c"],
    "lib/win32/console-wstart.c": ["win32/lib/crt1.c", "win32/lib/crt1w.c"],
    "lib/win32/crt.h": ["win32/lib/crt1.c"],
    "lib/win32/ctors.h": ["win32/lib/crtinit.c"],
    "lib/win32/dll-main.c": ["win32/lib/dllmain.c"],
    "lib/win32/dll-start.c": ["win32/lib/dllcrt1.c"],
    "lib/win32/fence.c": ["win32/lib/winex.c"],
    "lib/win32/gui-run.c": ["win32/lib/wincrt1.c"],
    "lib/win32/gui-start.c": ["win32/lib/wincrt1.c"],
    "lib/win32/gui-wrun.c": ["win32/lib/wincrt1.c"],
    "lib/win32/gui-wstart.c": ["win32/lib/wincrt1.c"],
    "lib/win32/gui.h": ["win32/lib/wincrt1.c"],
    "lib/win32/stack-probe.S": ["win32/lib/chkstk.S"],
}

C_KEYWORDS = set("""auto break case char const continue default do double else enum
extern float for goto if inline int long register restrict return short signed
sizeof static struct switch typedef union unsigned void volatile while _Bool
_Generic _Alignas _Alignof _Noreturn _Static_assert _Thread_local __attribute__
__asm__ asm __typeof__ typeof define undef ifdef ifndef if elif else endif
include error pragma defined""".split())

TOKEN_RE = re.compile(r"""
  (?P<str>"(?:\\.|[^"\\\n])*")
 |(?P<chr>'(?:\\.|[^'\\\n])+')
 |(?P<reg>%[A-Za-z][A-Za-z0-9]*)
 |(?P<num>\$?(?:0[xX][0-9A-Fa-f]+|\d+\.?\d*(?:[eE][+-]?\d+)?|\.\d+(?:[eE][+-]?\d+)?|0[xX][0-9A-Fa-f.]+[pP][+-]?\d+)[uUlLfF]*)
 |(?P<id>[A-Za-z_.$][A-Za-z0-9_.$]*)
 |(?P<op><<=|>>=|\.\.\.|->|\+\+|--|<<|>>|<=|>=|==|!=|&&|\|\||[-+*/%=&|^~!<>?:;,.(){}\[\]#\\@])
""", re.X)


def strip_comments(text, asm):
    """Return (code_text_with_same_newlines, list of (line, comment))."""
    out, comments = [], []
    i, n, line = 0, len(text), 1
    at_line_start = True
    while i < n:
        c = text[i]
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            body = text[i + 2:j - 2]
            comments.append((line, body))
            nl = body.count("\n")
            out.append("\n" * nl + " ")
            line += nl
            i = j
            continue
        if text.startswith("//", i) or (asm and c == "#" and not at_line_start) or (
                asm and c == ";" and False):
            j = text.find("\n", i)
            j = n if j < 0 else j
            comments.append((line, text[i + 2 if c == "/" else i + 1:j]))
            i = j
            continue
        if asm and c == "#" and at_line_start:
            m = re.match(r"#\s*(define|undef|ifdef|ifndef|if|elif|else|endif|include|error)\b", text[i:])
            if not m:
                j = text.find("\n", i)
                j = n if j < 0 else j
                comments.append((line, text[i + 1:j]))
                i = j
                continue
        if c in "\"'":
            m = re.match(r'"(?:\\.|[^"\\\n])*"' if c == '"' else r"'(?:\\.|[^'\\\n])*'", text[i:])
            if m:
                out.append(m.group(0))
                i += len(m.group(0))
                at_line_start = False
                continue
        if c == "\n":
            line += 1
            at_line_start = True
        elif not c.isspace():
            at_line_start = False
        out.append(c)
        i += 1
    return "".join(out), comments


def tokenize(path):
    text = open(path, encoding="utf-8", errors="replace").read()
    asm = path.endswith(".S") or path.endswith(".s")
    code, comments = strip_comments(text, asm)
    toks = []  # (raw, norm, line)
    for lineno, ln in enumerate(code.split("\n"), 1):
        for m in TOKEN_RE.finditer(ln):
            kind = m.lastgroup
            raw = m.group(0)
            if kind in ("str", "chr", "num"):
                norm = "LIT"
            elif kind == "id":
                norm = raw if raw in C_KEYWORDS else "ID"
            else:
                norm = raw.lower() if kind == "reg" else raw
            toks.append((raw, norm, lineno))
    return toks, comments


def kgrams(seq, k):
    return [tuple(seq[i:i + k]) for i in range(len(seq) - k + 1)]


def h(t):
    return int.from_bytes(hashlib.md5("\x1f".join(t).encode()).digest()[:8], "big")


def winnow(seq, k=8, w=4):
    hs = [h(g) for g in kgrams(seq, k)]
    fp = set()
    if not hs:
        return fp
    if len(hs) < w:
        fp.add(min(hs))
        return fp
    for i in range(len(hs) - w + 1):
        win = hs[i:i + w]
        fp.add(min(win))
    return fp


def sim(a, b, k):
    A, B = set(kgrams(a, k)), set(kgrams(b, k))
    if not A or not B:
        return 0.0, 0.0
    inter = len(A & B)
    return inter / len(A | B), inter / len(A)


def common_runs(ta, tb, minrun):
    """Maximal common runs of normalized tokens, length >= minrun."""
    a = [t[1] for t in ta]
    b = [t[1] for t in tb]
    if len(a) < minrun or len(b) < minrun:
        return []
    idx = {}
    for j in range(len(b) - minrun + 1):
        idx.setdefault(tuple(b[j:j + minrun]), []).append(j)
    runs = []
    covered = set()
    for i in range(len(a) - minrun + 1):
        for j in idx.get(tuple(a[i:i + minrun]), ()):
            if (i, j) in covered:
                continue
            # skip non-maximal on the left
            if i > 0 and j > 0 and a[i - 1] == b[j - 1]:
                continue
            L = minrun
            while i + L < len(a) and j + L < len(b) and a[i + L] == b[j + L]:
                L += 1
            for d in range(L):
                covered.add((i + d, j + d))
            raw_same = sum(1 for d in range(L) if ta[i + d][0] == tb[j + d][0])
            runs.append((L, raw_same, i, j))
    runs.sort(reverse=True)
    out = []
    for L, raw_same, i, j in runs:
        out.append({
            "len": L, "raw_identical": raw_same,
            "a_lines": (ta[i][2], ta[i + L - 1][2]),
            "b_lines": (tb[j][2], tb[j + L - 1][2]),
            "text": " ".join(t[0] for t in ta[i:i + L])[:200],
        })
    return out


WORD_RE = re.compile(r"[A-Za-z0-9_]+")


def comment_phrases(ca, cb, n=5):
    def shingles(comments):
        words = []
        for line, body in comments:
            for w in WORD_RE.findall(body):
                words.append((w.lower(), line))
        return words
    wa, wb = shingles(ca), shingles(cb)
    B = {}
    for j in range(len(wb) - n + 1):
        B.setdefault(tuple(w for w, _ in wb[j:j + n]), []).append(wb[j][1])
    hits = []
    i = 0
    while i <= len(wa) - n:
        g = tuple(w for w, _ in wa[i:i + n])
        if g in B:
            j = i + n
            while j < len(wa) and tuple(w for w, _ in wa[j - n + 1:j + 1]) in B:
                j += 1
            hits.append((wa[i][1], " ".join(w for w, _ in wa[i:j]), B[g][0]))
            i = j
        else:
            i += 1
    return hits


def compare(pa, pb, label_a, label_b, show_runs=True, minrun=12, maxruns=6):
    ta, ca = tokenize(pa)
    tb, cb = tokenize(pb)
    ra, rb = [t[0] for t in ta], [t[0] for t in tb]
    na, nb = [t[1] for t in ta], [t[1] for t in tb]
    res = {"a": label_a, "b": label_b, "ntok_a": len(ta), "ntok_b": len(tb)}
    for k in (8, 12):
        res[f"raw_j{k}"], res[f"raw_c{k}"] = sim(ra, rb, k)
        res[f"norm_j{k}"], res[f"norm_c{k}"] = sim(na, nb, k)
    fa, fb = winnow(na), winnow(nb)
    res["winnow"] = len(fa & fb) / len(fa) if fa else 0.0
    runs = common_runs(ta, tb, minrun)
    res["lcr"] = runs[0]["len"] if runs else 0
    res["runs"] = runs[:maxruns] if show_runs else []
    res["comments"] = comment_phrases(ca, cb)
    return res


def fmt(res):
    s = (f"{res['a']:<34} vs {res['b']:<34} tok {res['ntok_a']:>5}/{res['ntok_b']:<5} "
         f"raw J8 {res['raw_j8']:.3f} C8 {res['raw_c8']:.3f} C12 {res['raw_c12']:.3f} | "
         f"norm J8 {res['norm_j8']:.3f} C8 {res['norm_c8']:.3f} C12 {res['norm_c12']:.3f} | "
         f"winnow {res['winnow']:.3f} | LCR {res['lcr']}")
    lines = [s]
    for r in res["runs"]:
        lines.append(f"    run len {r['len']} (raw-identical {r['raw_identical']}) "
                     f"new L{r['a_lines'][0]}-{r['a_lines'][1]} orig L{r['b_lines'][0]}-{r['b_lines'][1]}: {r['text']}")
    for line, phrase, bline in res["comments"]:
        lines.append(f"    shared comment phrase (new L{line}, orig L{bline}): \"{phrase}\"")
    return "\n".join(lines)


def renamed_copy(path, dest):
    """Known-copy calibration: strip comments, rename every non-keyword identifier."""
    text = open(path, encoding="utf-8", errors="replace").read()
    code, _ = strip_comments(text, path.endswith(".S"))
    names = {}

    def sub(m):
        w = m.group(0)
        if w in C_KEYWORDS or w.startswith("__") or w.startswith("."):
            return w
        if w not in names:
            names[w] = f"v{len(names)}"
        return names[w]
    out = re.sub(r"(?<![%$\w.])[A-Za-z_][A-Za-z0-9_]*\b", sub, code)
    with open(dest, "w", encoding="utf-8") as f:
        f.write(out)


def spec_vs_orig(spec_path, orig_paths):
    """Tokenize markdown (prose and code) and look for code-like token runs
    shared with the originals; also scan inline/fenced code for identifiers
    that appear in the originals but not in the allowed-name list."""
    out = []
    for op in orig_paths:
        res = compare(spec_path, op, os.path.basename(spec_path), os.path.relpath(op, ORIG),
                      minrun=10, maxruns=8)
        if res["lcr"] >= 10 or res["raw_c8"] > 0 or res["comments"]:
            out.append(res)
    return out


def main():
    print("=" * 100)
    print("SECTION 1: intended pairs (new vs original it replaces)")
    print("=" * 100)
    for nf, origs in PAIRS.items():
        for of in origs:
            print(fmt(compare(f"{NEW}/{nf}", f"{ORIG}/{of}", nf, of)))
    print()
    print("=" * 100)
    print("SECTION 2: all new x all original -- max per new file (norm C8, raw C8, LCR)")
    print("=" * 100)
    matrix = {}
    for nf in NEW_FILES:
        best = []
        for of in ORIG_FILES:
            r = compare(f"{NEW}/{nf}", f"{ORIG}/{of}", nf, of, show_runs=False, minrun=10)
            matrix[(nf, of)] = r
            best.append((r["norm_c8"], r["raw_c8"], r["lcr"], of))
        best.sort(reverse=True)
        top = best[0]
        lcrmax = max(best, key=lambda x: x[2])
        print(f"{nf:<34} best normC8 {top[0]:.3f} rawC8 {top[1]:.3f} vs {top[3]:<22} | "
              f"max LCR {lcrmax[2]} vs {lcrmax[3]}")
    print()
    print("Cross-pairs (non-intended) with normC8 >= 0.10 or LCR >= 16:")
    for (nf, of), r in matrix.items():
        if of in PAIRS.get(nf, []):
            continue
        if r["norm_c8"] >= 0.10 or r["lcr"] >= 16:
            print("  " + fmt(r).split("\n")[0])
    print()
    print("New vs new (internal duplication, for context) with normC8 >= 0.30:")
    for i, a in enumerate(NEW_FILES):
        for b in NEW_FILES[i + 1:]:
            r = compare(f"{NEW}/{a}", f"{NEW}/{b}", a, b, show_runs=False)
            if r["norm_c8"] >= 0.30:
                print("  " + fmt(r).split("\n")[0])
    print()
    print("Shared comment phrases (>=5 words) over ALL new x original pairs:")
    any_c = False
    for (nf, of), r in matrix.items():
        for line, phrase, bline in r["comments"]:
            any_c = True
            print(f"  {nf} L{line} ~ {of} L{bline}: \"{phrase}\"")
    if not any_c:
        print("  (none)")

    print()
    print("=" * 100)
    print("SECTION 3: spec (markdown) vs originals (LCR >= 10 normalized tokens, or raw 8-grams, or comment phrases)")
    print("=" * 100)
    specs = sorted(os.listdir(SPEC))
    for s in specs:
        hits = spec_vs_orig(f"{SPEC}/{s}", [f"{ORIG}/{o}" for o in ORIG_FILES]
                            + [f"{ORIG}/include/tccdefs.h", f"{ORIG}/tcclib.h"])
        for res in hits:
            print(fmt(res))

    print()
    print("Spec prose (all text) vs original comments: shared phrases of >= 6 words")
    any_p = False
    for s in specs:
        prose = [(i, ln) for i, ln in enumerate(open(f"{SPEC}/{s}", encoding="utf-8").read().split("\n"), 1)]
        for of in ORIG_FILES + ["include/tccdefs.h", "tcclib.h"]:
            _, oc = tokenize(f"{ORIG}/{of}")
            for line, phrase, bline in comment_phrases(prose, oc, n=6):
                any_p = True
                print(f"  {s} L{line} ~ {of} L{bline}: \"{phrase}\"")
    if not any_p:
        print("  (none)")

    print()
    print("=" * 100)
    print("SECTION 3b: identifiers shared by a new file and ANY original that the spec never mentions")
    print("(candidates for leaked non-ABI names; names in the spec are treated as dictated/allowed)")
    print("=" * 100)
    spec_text = "".join(open(f"{SPEC}/{s}", encoding="utf-8").read() for s in specs)
    spec_words = set(re.findall(r"[A-Za-z_][A-Za-z0-9_]*", spec_text))
    orig_ids = set()
    for of in ORIG_FILES:
        orig_ids |= {t[0] for t in tokenize(f"{ORIG}/{of}")[0] if re.match(r"[A-Za-z_]", t[0])}
    for nf in NEW_FILES:
        ids = {t[0] for t in tokenize(f"{NEW}/{nf}")[0] if re.match(r"[A-Za-z_]", t[0])}
        shared = sorted(i for i in ids & orig_ids if i not in C_KEYWORDS and i not in spec_words)
        if shared:
            print(f"{nf:<34} {' '.join(shared)}")

    print()
    print("=" * 100)
    print("SECTION 4: calibration")
    print("=" * 100)
    tmp = os.path.join(os.path.dirname(os.path.abspath(__file__)), "calib")
    os.makedirs(tmp, exist_ok=True)
    print("4a. Known copy: original vs itself with comments stripped and all non-reserved identifiers renamed")
    for of in ["lib/tcov.c", "lib/runmain.c", "win32/lib/crt1.c", "lib/va_list.c", "win32/lib/chkstk.S"]:
        dest = os.path.join(tmp, of.replace("/", "_") + ".renamed" + os.path.splitext(of)[1])
        renamed_copy(f"{ORIG}/{of}", dest)
        print(fmt(compare(dest, f"{ORIG}/{of}", "RENAMED " + of, of, maxruns=1)))
    print()
    print("4b. Independent implementations of the same thing (clang/zig headers, mingw-w64 crt, musl)")
    calib = [
        (f"{ZIG}/include/stddef.h", "include/stddef.h"),
        (f"{ZIG}/include/stdarg.h", "include/stdarg.h"),
        (f"{ZIG}/include/stdbool.h", "include/stdbool.h"),
        (f"{ZIG}/include/stdalign.h", "include/stdalign.h"),
        (f"{ZIG}/include/stdnoreturn.h", "include/stdnoreturn.h"),
        (f"{ZIG}/include/float.h", "include/float.h"),
        (f"{ZIG}/include/tgmath.h", "include/tgmath.h"),
        (f"{ZIG}/libc/mingw/misc/dllmain.c", "win32/lib/dllmain.c"),
        (f"{ZIG}/libc/mingw/crt/crtexe.c", "win32/lib/crt1.c"),
        (f"{ZIG}/libc/mingw/crt/crtexewin.c", "win32/lib/wincrt1.c"),
        (f"{ZIG}/libc/mingw/crt/crtdll.c", "win32/lib/dllcrt1.c"),
        (f"{ZIG}/libc/musl/src/exit/atexit.c", "lib/runmain.c"),
    ]
    for p, of in calib:
        if os.path.exists(p):
            print(fmt(compare(p, f"{ORIG}/{of}", "INDEP " + os.path.relpath(p, ZIG), of, maxruns=2)))
    print()
    print("4c. New code vs the independent implementations (how close is 'dictated')")
    calib2 = [
        ("include/stddef.h", f"{ZIG}/include/stddef.h"),
        ("include/stdarg.h", f"{ZIG}/include/stdarg.h"),
        ("include/stdbool.h", f"{ZIG}/include/stdbool.h"),
        ("include/float.h", f"{ZIG}/include/float.h"),
        ("include/tgmath.h", f"{ZIG}/include/tgmath.h"),
        ("lib/win32/dll-main.c", f"{ZIG}/libc/mingw/misc/dllmain.c"),
        ("lib/win32/console-start.c", f"{ZIG}/libc/mingw/crt/crtexe.c"),
        ("lib/runmain.c", f"{ZIG}/libc/musl/src/exit/atexit.c"),
        ("lib/win32/gui-start.c", f"{ZIG}/libc/mingw/crt/crtexewin.c"),
        ("lib/win32/gui.h", f"{ZIG}/libc/mingw/crt/crtexewin.c"),
        ("lib/win32/dll-start.c", f"{ZIG}/libc/mingw/crt/crtdll.c"),
        ("lib/win32/console-wrun.c", f"{ZIG}/libc/mingw/crt/crtexe.c"),
    ]
    for nf, p in calib2:
        if os.path.exists(p):
            print(fmt(compare(f"{NEW}/{nf}", p, nf, "INDEP " + os.path.relpath(p, ZIG), maxruns=2)))


if __name__ == "__main__":
    main()
