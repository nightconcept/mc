#!/usr/bin/env python3
"""Clean-room similarity checker, round 2 part A (bt-exe.o). Stdlib only.

Run:  python -I similarity.py > similarity-report.txt

Adapted from docs/cleanroom/runtime/similarity.py (round 1). Changes:
  * originals are read and sliced IN MEMORY (whole files and per-function line
    ranges of tccrun.c / tcc.h); calibration copies (renamed originals) are
    also built in memory, so no TinyCC-derived text is ever written to disk;
  * per-function comparisons (new decoder vs original decoder, etc.);
  * calibration against two independent, permissively licensed DWARF line
    program decoders (Zig std, MIT; Go debug/dwarf, BSD-3) and a noise floor
    from unrelated first-party C;
  * a "transplant" calibration: a renamed copy of the original opcode loop
    spliced into the new dwarf.c, to show what partial copying would score.

Metrics (as in round 1): token k-gram Jaccard/containment (k = 8, 12) on the
raw and on the normalized stream (identifiers -> ID, literals -> LIT, C
keywords and directive names kept), MOSS-style winnowing (k = 8, w = 4),
maximal common normalized token runs (LCR) with line ranges and raw-identical
counts, shared comment phrases (>= 5 words), spec-vs-original runs and prose
phrases (>= 6 words), and identifiers shared with the originals that the spec
never mentions.
"""
import hashlib
import os
import re

NEW = "D:/git/mc-wt/btexe/src/runtime/lib"
ORIG = "D:/git/mc/zig-pkg/N-V-__8AANAIRwCJgwor8QOPYpQqHecFUMqRlyqE1-E7_Eqp/src"
SPEC = "D:/git/mc-wt/cleanroom2/spec"
SPEC_FILES = ["00-overview.md", "40-bt-exe.md", "41-line-info.md", "60-testing.md"]
ZIGLIB = "C:/Users/Danny/AppData/Local/mise/installs/zig/0.16.0/lib"
GOSRC = "C:/Users/Danny/go/pkg/mod/golang.org/toolchain@v0.0.1-go1.27.0.windows-amd64/src"
R1 = "D:/git/mc/src/runtime/lib"  # round-1 first-party runtime (unrelated code, noise floor)
NEW_TESTS = "D:/git/mc-wt/btexe/tests/test_runtime.py"

NEW_FILES = ["bt-exe.c", "bt/engine.h", "bt/stabs.c", "bt/dwarf.c", "bt/posix.c", "bt/windows.c"]

# Original units: (label, file, first line, last line) -- inclusive, 1-based; None = whole file.
ORIG_UNITS = [
    ("bt-exe.c (whole)", "lib/bt-exe.c", None, None),
    ("bt-log.c (whole)", "lib/bt-log.c", None, None),
    ("tccrun.c (whole)", "tccrun.c", None, None),
    ("tccrun.c backtrace part L26-73,600-1536", "tccrun.c", [(26, 73), (600, 1536)], None),
    ("tcc.h dwarf readers L1865-1911", "tcc.h", 1865, 1911),
]
FUNCS = {
    "rt_context L26-73": ("tccrun.c", 26, 73),
    "rt_printf/rt_elfsym L659-699": ("tccrun.c", 659, 699),
    "rt_printline (stabs) L701-804": ("tccrun.c", 701, 804),
    "rt_printline_dwarf L806-1105": ("tccrun.c", 806, 1105),
    "_tcc_backtrace+rt_error L1106-1212": ("tccrun.c", 1106, 1212),
    "rt_getcontext L1214-1316": ("tccrun.c", 1214, 1316),
    "sig_error+set_exception_handler(posix) L1318-1394": ("tccrun.c", 1318, 1394),
    "cpu_exception_handler+set_exc(win) L1396-1438": ("tccrun.c", 1396, 1438),
    "rt_get_caller_pc L1440-1527": ("tccrun.c", 1440, 1527),
    "bt-exe.c __bt_init/__bt_exit/pe_base L10-87": ("lib/bt-exe.c", 10, 87),
    "tcc.h dwarf_read_* L1865-1911": ("tcc.h", 1865, 1911),
}
# intended pairs: new file -> original function units it replaces
PAIRS = {
    "bt-exe.c": ["_tcc_backtrace+rt_error L1106-1212", "bt-exe.c __bt_init/__bt_exit/pe_base L10-87",
                 "rt_get_caller_pc L1440-1527", "rt_printf/rt_elfsym L659-699"],
    "bt/engine.h": ["rt_context L26-73", "tcc.h dwarf_read_* L1865-1911"],
    "bt/stabs.c": ["rt_printline (stabs) L701-804"],
    "bt/dwarf.c": ["rt_printline_dwarf L806-1105", "tcc.h dwarf_read_* L1865-1911"],
    "bt/posix.c": ["sig_error+set_exception_handler(posix) L1318-1394", "rt_getcontext L1214-1316"],
    "bt/windows.c": ["cpu_exception_handler+set_exc(win) L1396-1438", "bt-exe.c __bt_init/__bt_exit/pe_base L10-87",
                     "rt_getcontext L1214-1316"],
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
 |(?P<num>(?:0[xX][0-9A-Fa-f]+|\d+\.?\d*(?:[eE][+-]?\d+)?|\.\d+(?:[eE][+-]?\d+)?)[uUlLfF]*)
 |(?P<id>[A-Za-z_$][A-Za-z0-9_$]*)
 |(?P<op><<=|>>=|\.\.\.|->|\+\+|--|<<|>>|<=|>=|==|!=|&&|\|\||[-+*/%=&|^~!<>?:;,.(){}\[\]#\\@])
""", re.X)


def read(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


def slice_lines(text, ranges):
    """Keep only the given 1-based inclusive line ranges; blank the rest so line
    numbers stay those of the original file."""
    lines = text.split("\n")
    keep = set()
    for a, b in ranges:
        keep.update(range(a, b + 1))
    return "\n".join(ln if i in keep else "" for i, ln in enumerate(lines, 1))


def orig_text(fname, a=None, b=None):
    t = read(f"{ORIG}/{fname}")
    if isinstance(a, list):
        return slice_lines(t, a)
    if a is not None:
        return slice_lines(t, [(a, b)])
    return t


def strip_comments(text):
    out, comments = [], []
    i, n, line = 0, len(text), 1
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
        if text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            comments.append((line, text[i + 2:j]))
            i = j
            continue
        if c in "\"'":
            m = re.match(r'"(?:\\.|[^"\\\n])*"' if c == '"' else r"'(?:\\.|[^'\\\n])*'", text[i:])
            if m:
                out.append(m.group(0))
                i += len(m.group(0))
                continue
        if c == "\n":
            line += 1
        out.append(c)
        i += 1
    return "".join(out), comments


def tokenize_text(text):
    code, comments = strip_comments(text)
    toks = []
    for lineno, ln in enumerate(code.split("\n"), 1):
        for m in TOKEN_RE.finditer(ln):
            kind, raw = m.lastgroup, m.group(0)
            if kind in ("str", "chr", "num"):
                norm = "LIT"
            elif kind == "id":
                norm = raw if raw in C_KEYWORDS else "ID"
            else:
                norm = raw
            toks.append((raw, norm, lineno))
    return toks, comments


def kgrams(seq, k):
    return [tuple(seq[i:i + k]) for i in range(len(seq) - k + 1)]


def h(t):
    return int.from_bytes(hashlib.md5("\x1f".join(t).encode()).digest()[:8], "big")


def winnow(seq, k=8, w=4):
    hs = [h(g) for g in kgrams(seq, k)]
    if not hs:
        return set()
    if len(hs) < w:
        return {min(hs)}
    return {min(hs[i:i + w]) for i in range(len(hs) - w + 1)}


def sim(a, b, k):
    A, B = set(kgrams(a, k)), set(kgrams(b, k))
    if not A or not B:
        return 0.0, 0.0
    inter = len(A & B)
    return inter / len(A | B), inter / len(A)


def common_runs(ta, tb, minrun):
    a = [t[1] for t in ta]
    b = [t[1] for t in tb]
    if len(a) < minrun or len(b) < minrun:
        return []
    idx = {}
    for j in range(len(b) - minrun + 1):
        idx.setdefault(tuple(b[j:j + minrun]), []).append(j)
    runs, covered = [], set()
    for i in range(len(a) - minrun + 1):
        for j in idx.get(tuple(a[i:i + minrun]), ()):
            if (i, j) in covered or (i > 0 and j > 0 and a[i - 1] == b[j - 1]):
                continue
            L = minrun
            while i + L < len(a) and j + L < len(b) and a[i + L] == b[j + L]:
                L += 1
            for d in range(L):
                covered.add((i + d, j + d))
            raw_same = sum(1 for d in range(L) if ta[i + d][0] == tb[j + d][0])
            runs.append((L, raw_same, i, j))
    runs.sort(reverse=True)
    return [{"len": L, "raw_identical": rs,
             "a_lines": (ta[i][2], ta[i + L - 1][2]), "b_lines": (tb[j][2], tb[j + L - 1][2]),
             "text": " ".join(t[0] for t in ta[i:i + L])[:220]} for L, rs, i, j in runs]


WORD_RE = re.compile(r"[A-Za-z0-9_]+")


def comment_phrases(ca, cb, n=5):
    def words(comments):
        return [(w.lower(), line) for line, body in comments for w in WORD_RE.findall(body)]
    wa, wb = words(ca), words(cb)
    B = {}
    for j in range(len(wb) - n + 1):
        B.setdefault(tuple(w for w, _ in wb[j:j + n]), []).append(wb[j][1])
    hits, i = [], 0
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


def compare(ta_text, tb_text, la, lb, minrun=12, maxruns=6, show_runs=True):
    ta, ca = tokenize_text(ta_text)
    tb, cb = tokenize_text(tb_text)
    ra, rb = [t[0] for t in ta], [t[0] for t in tb]
    na, nb = [t[1] for t in ta], [t[1] for t in tb]
    res = {"a": la, "b": lb, "ntok_a": len(ta), "ntok_b": len(tb)}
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
    s = (f"{res['a'][:40]:<40} vs {res['b'][:46]:<46} tok {res['ntok_a']:>5}/{res['ntok_b']:<5} "
         f"raw J8 {res['raw_j8']:.3f} C8 {res['raw_c8']:.3f} C12 {res['raw_c12']:.3f} | "
         f"norm J8 {res['norm_j8']:.3f} C8 {res['norm_c8']:.3f} C12 {res['norm_c12']:.3f} | "
         f"winnow {res['winnow']:.3f} | LCR {res['lcr']}")
    out = [s]
    for r in res["runs"]:
        out.append(f"    run len {r['len']} (raw-identical {r['raw_identical']}) "
                   f"A L{r['a_lines'][0]}-{r['a_lines'][1]} B L{r['b_lines'][0]}-{r['b_lines'][1]}: {r['text']}")
    for line, phrase, bline in res["comments"]:
        out.append(f"    shared comment phrase (A L{line}, B L{bline}): \"{phrase}\"")
    return "\n".join(out)


def renamed(text):
    """Known-copy calibration (in memory): strip comments, rename every
    non-keyword identifier to v0, v1, ..."""
    code, _ = strip_comments(text)
    names = {}

    def sub(m):
        w = m.group(0)
        if w in C_KEYWORDS:
            return w
        names.setdefault(w, f"v{len(names)}")
        return names[w]
    return re.sub(r"(?<![\w.])[A-Za-z_][A-Za-z0-9_]*\b", sub, code)


def new_text(nf):
    return read(f"{NEW}/{nf}")


def section(title):
    print()
    print("=" * 110)
    print(title)
    print("=" * 110)


def main():
    func_text = {k: orig_text(f, a, b) for k, (f, a, b) in FUNCS.items()}
    unit_text = {lab: orig_text(f, a, b) for lab, f, a, b in ORIG_UNITS}
    new_all = "\n".join(new_text(nf) for nf in NEW_FILES)

    section("SECTION 1: intended pairs (new file vs the original function range(s) it replaces)")
    for nf, funcs in PAIRS.items():
        for fn in funcs:
            print(fmt(compare(new_text(nf), func_text[fn], nf, fn)))

    section("SECTION 2a: every new file vs every original unit (whole files and the backtrace range)")
    for nf in NEW_FILES:
        for lab, _, _, _ in ORIG_UNITS:
            print(fmt(compare(new_text(nf), unit_text[lab], nf, lab, minrun=10, maxruns=3)))
    print()
    print(fmt(compare(new_all, unit_text["tccrun.c backtrace part L26-73,600-1536"],
                      "ALL NEW (concatenated)", "tccrun.c backtrace part", minrun=10, maxruns=8)))
    print(fmt(compare(new_all, unit_text["bt-exe.c (whole)"], "ALL NEW (concatenated)", "bt-exe.c", minrun=10)))

    section("SECTION 2b: every new file vs every original function range (norm C8 / raw C8 / LCR); flagged if normC8>=0.10 or LCR>=16")
    for nf in NEW_FILES:
        row = []
        for fn, t in func_text.items():
            r = compare(new_text(nf), t, nf, fn, minrun=10, show_runs=False)
            row.append(r)
        best = max(row, key=lambda r: r["norm_c8"])
        lmax = max(row, key=lambda r: r["lcr"])
        print(f"{nf:<14} best normC8 {best['norm_c8']:.3f} (rawC8 {best['raw_c8']:.3f}) vs {best['b']:<50} | max LCR {lmax['lcr']} vs {lmax['b']}")
        for r in row:
            if (r["norm_c8"] >= 0.10 or r["lcr"] >= 16) and r["b"] not in PAIRS[nf]:
                print("   cross: " + fmt(r).split("\n")[0])

    section("SECTION 2c: new vs new (internal duplication, context)")
    for i, a in enumerate(NEW_FILES):
        for b in NEW_FILES[i + 1:]:
            r = compare(new_text(a), new_text(b), a, b, show_runs=False)
            print("  " + fmt(r).split("\n")[0])

    section("SECTION 2d: shared comment phrases (>=5 words), each new file vs whole bt-exe.c, tccrun.c, tcc.h, bt-log.c")
    any_c = False
    tcch = read(f"{ORIG}/tcc.h")
    for nf in NEW_FILES:
        _, cn = tokenize_text(new_text(nf))
        for lab, t in [("lib/bt-exe.c", unit_text["bt-exe.c (whole)"]), ("tccrun.c", unit_text["tccrun.c (whole)"]),
                       ("tcc.h", tcch), ("lib/bt-log.c", unit_text["bt-log.c (whole)"])]:
            _, co = tokenize_text(t)
            for line, phrase, bline in comment_phrases(cn, co):
                any_c = True
                print(f"  {nf} L{line} ~ {lab} L{bline}: \"{phrase}\"")
    if not any_c:
        print("  (none)")

    section("SECTION 2e: string literals shared by new code and the originals (messages/format pieces)")
    def strings(t):
        return {raw for raw, norm, _ in tokenize_text(t)[0] if raw.startswith('"')}
    so = strings(unit_text["tccrun.c (whole)"]) | strings(unit_text["bt-exe.c (whole)"])
    for nf in NEW_FILES:
        sh = sorted(strings(new_text(nf)) & so)
        if sh:
            print(f"  {nf:<14} {' '.join(sh)}")

    section("SECTION 2f: identifiers shared by new code and any original (bt-exe.c, tccrun.c, tcc.h, bt-log.c)\n"
            "that the spec (00, 40, 41, 60) never mentions -- candidates for leaked internal names")
    spec_text = "".join(read(f"{SPEC}/{s}") for s in SPEC_FILES)
    spec_words = set(re.findall(r"[A-Za-z_][A-Za-z0-9_]*", spec_text))
    orig_ids = set()
    for t in [unit_text["tccrun.c (whole)"], unit_text["bt-exe.c (whole)"], tcch, unit_text["bt-log.c (whole)"]]:
        orig_ids |= {r for r, n, _ in tokenize_text(t)[0] if re.match(r"[A-Za-z_]", r)}
    for nf in NEW_FILES:
        ids = {r for r, n, _ in tokenize_text(new_text(nf))[0] if re.match(r"[A-Za-z_]", r)}
        shared = sorted(i for i in ids & orig_ids if i not in C_KEYWORDS and i not in spec_words)
        print(f"  {nf:<14} {' '.join(shared) if shared else '(none)'}")

    section("SECTION 2g: new tests (tests/test_runtime.py, whole file) vs TinyCC backtrace tests")
    for tf in ["tests/tests2/112_backtrace.c", "tests/tests2/113_btdll.c", "tests/tests2/126_bound_global.c"]:
        print(fmt(compare(read(NEW_TESTS), read(f"{ORIG}/{tf}"), "tests/test_runtime.py", tf, minrun=12, maxruns=3)))

    section("SECTION 3: spec (markdown, tokenized as code) vs originals -- LCR>=10 normalized tokens, raw 8-grams, comment phrases")
    spec_targets = [("lib/bt-exe.c", unit_text["bt-exe.c (whole)"]),
                    ("tccrun.c backtrace part", unit_text["tccrun.c backtrace part L26-73,600-1536"]),
                    ("tcc.h dwarf readers", unit_text["tcc.h dwarf readers L1865-1911"]),
                    ("lib/bt-log.c", unit_text["bt-log.c (whole)"])]
    for s in SPEC_FILES:
        for lab, t in spec_targets:
            r = compare(read(f"{SPEC}/{s}"), t, s, lab, minrun=10, maxruns=8)
            print(fmt(r))
    print()
    print("Spec prose (all text) vs original comments: shared phrases of >= 6 words")
    any_p = False
    for s in SPEC_FILES:
        prose = list(enumerate(read(f"{SPEC}/{s}").split("\n"), 1))
        for lab, t in [("lib/bt-exe.c", unit_text["bt-exe.c (whole)"]), ("tccrun.c", unit_text["tccrun.c (whole)"]),
                       ("tcc.h", tcch)]:
            _, oc = tokenize_text(t)
            for line, phrase, bline in comment_phrases(prose, oc, n=6):
                any_p = True
                print(f"  {s} L{line} ~ {lab} L{bline}: \"{phrase}\"")
    if not any_p:
        print("  (none)")

    section("SECTION 4: calibration")
    print("4a. KNOWN COPY: original range vs itself with comments stripped and every identifier renamed (in memory)")
    for fn in ["rt_printline (stabs) L701-804", "rt_printline_dwarf L806-1105", "_tcc_backtrace+rt_error L1106-1212",
               "sig_error+set_exception_handler(posix) L1318-1394", "bt-exe.c __bt_init/__bt_exit/pe_base L10-87"]:
        print(fmt(compare(renamed(func_text[fn]), func_text[fn], "RENAMED " + fn, fn, maxruns=0)))
    print()
    print("4b. TRANSPLANT: new dwarf.c with a renamed copy of the original opcode loop (tccrun.c L986-1093) appended")
    loop = renamed(orig_text("tccrun.c", 986, 1093))
    print(fmt(compare(new_text("bt/dwarf.c") + "\n" + loop, func_text["rt_printline_dwarf L806-1105"],
                      "dwarf.c + renamed orig loop", "rt_printline_dwarf", maxruns=1)))
    loop2 = renamed(orig_text("tccrun.c", 719, 793))
    print(fmt(compare(new_text("bt/stabs.c") + "\n" + loop2, func_text["rt_printline (stabs) L701-804"],
                      "stabs.c + renamed orig scan loop", "rt_printline", maxruns=1)))
    print()
    print("4c. INDEPENDENT DWARF line-program decoders (Zig std MIT, Go debug/dwarf BSD-3) vs the original and each other")
    zig = slice_lines(read(f"{ZIGLIB}/std/debug/Dwarf.zig"), [(952, 1214)])
    go = slice_lines(read(f"{GOSRC}/debug/dwarf/line.go"), [(186, 660)])
    print(fmt(compare(zig, func_text["rt_printline_dwarf L806-1105"], "INDEP zig runLineNumberProgram", "rt_printline_dwarf", maxruns=2)))
    print(fmt(compare(go, func_text["rt_printline_dwarf L806-1105"], "INDEP go LineReader L186-660", "rt_printline_dwarf", maxruns=2)))
    print(fmt(compare(zig, go, "INDEP zig", "INDEP go", maxruns=2)))
    print()
    print("4d. NEW dwarf.c vs the independent decoders (how close a fresh decoder of the same spec lands)")
    print(fmt(compare(new_text("bt/dwarf.c"), zig, "bt/dwarf.c", "INDEP zig runLineNumberProgram", maxruns=2)))
    print(fmt(compare(new_text("bt/dwarf.c"), go, "bt/dwarf.c", "INDEP go LineReader", maxruns=2)))
    print()
    print("4e. NOISE FLOOR: unrelated first-party C (round 1) vs the tccrun.c backtrace part")
    for f in ["coverage.c", "win32/bt-dll.c", "atomic-rmw.c", "bt-log.c"]:
        print(fmt(compare(read(f"{R1}/{f}"), unit_text["tccrun.c backtrace part L26-73,600-1536"],
                          "R1 " + f, "tccrun.c backtrace part", maxruns=1)))
    print()
    print("4f. NOISE FLOOR: new files vs the NON-backtrace part of tccrun.c (L76-599: relocation / memory code)")
    nonbt = orig_text("tccrun.c", 76, 599)
    for nf in NEW_FILES:
        print(fmt(compare(new_text(nf), nonbt, nf, "tccrun.c L76-599 (unrelated)", show_runs=False)))


if __name__ == "__main__":
    main()
