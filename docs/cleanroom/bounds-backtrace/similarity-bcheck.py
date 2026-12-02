#!/usr/bin/env python3
"""Clean-room similarity checker, round 3 (bcheck.o). Stdlib only.

Run:  python -I similarity.py > similarity-report.txt

Adapted from docs/cleanroom/bounds-backtrace/similarity.py (round 2). Changes:
  * the original is TinyCC lib/bcheck.c, read and sliced IN MEMORY (whole and
    per function range); calibration copies (renamed originals, transplants)
    are built in memory only, so no TinyCC-derived text is written to disk;
  * calibration against independent, permissively licensed code doing the
    same jobs: musl's AVL tsearch/tdelete (MIT), mingw's tsearch (public
    domain, plain BST), and ThreadSanitizer's POSIX interceptors (Apache-2.0
    WITH LLVM-exception: malloc/free/signal/sigaction/fork/pthread_create
    hooks); noise floor from unrelated mc first-party C;
  * leaked-identifier check against bcheck.c's internal names (statics,
    macros, struct fields), not only "not in spec";
  * new tests (BCX_C etc. in tests/test_runtime.py) vs TinyCC's bound tests.

Metrics: token k-gram Jaccard/containment (k = 8, 12) on the raw and on the
normalized stream (identifiers -> ID, literals -> LIT, C keywords and
directive names kept), MOSS-style winnowing (k = 8, w = 4), maximal common
normalized token runs (LCR) with line ranges and raw-identical counts, shared
comment phrases (>= 5 words), spec-vs-original runs and prose phrases
(>= 6 words).
"""
import hashlib
import re

NEW = "D:/git/mc-wt/bcheck/src/runtime/lib"
NEW_TESTS = "D:/git/mc-wt/bcheck/tests/test_runtime.py"
ORIG = "D:/git/mc/zig-pkg/N-V-__8AANAIRwCJgwor8QOPYpQqHecFUMqRlyqE1-E7_Eqp/src"
SPEC = "D:/git/mc-wt/cleanroom3/spec"
SPEC_FILES = ["00-overview.md", "50-bcheck-interface.md", "51-bcheck-semantics.md", "52-bcheck-reporting.md",
              "60-testing.md"]
ZIGLIB = "C:/Users/Danny/AppData/Local/mise/installs/zig/0.16.0/lib"
MUSL_AVL = [f"{ZIGLIB}/libc/musl/src/search/tsearch.c", f"{ZIGLIB}/libc/musl/src/search/tdelete.c"]
MINGW_BST = f"{ZIGLIB}/libc/mingw/misc/tsearch.c"
TSAN = f"{ZIGLIB}/libtsan/tsan_interceptors_posix.cpp"
R1 = "D:/git/mc/src/runtime/lib"  # earlier first-party runtime (unrelated code, noise floor)

NEW_FILES = ["bcheck.c", "bcheck/map.c", "bcheck/heap.c", "bcheck/strings.c", "bcheck/posix.c",
             "bcheck/windows.c", "win32/bt-dll.c"]

BC = "lib/bcheck.c"
FUNCS = {
    "config/platform macros L20-214": (20, 214),
    "types/decls/counters L215-456": (215, 456),
    "report macros+helpers+user API L458-516": (458, 516),
    "ptr_add + PTR_INDIR L518-621": (518, 621),
    "local_new/local_delete L633-743": (633, 743),
    "new_region L745-800": (745, 800),
    "setjmp/long_jump L802-927": (802, 927),
    "bound_init L933-1110": (933, 1110),
    "main_arg L1112-1165": (1112, 1165),
    "bound_exit/exit_dll L1167-1298": (1167, 1298),
    "pthread_create L1300-1349": (1300, 1349),
    "signal/sigaction L1351-1449": (1351, 1449),
    "fork L1451-1464": (1451, 1464),
    "malloc..calloc L1466-1670": (1466, 1670),
    "mmap/munmap L1672-1705": (1672, 1705),
    "check/overlap/mem* L1707-1788": (1707, 1788),
    "aeabi L1790-1841": (1790, 1841),
    "str* L1843-1997": (1843, 1997),
    "strdup L1999-2021": (1999, 2021),
    "splay tree L2023-2266": (2023, 2266),
}
PAIRS = {
    "bcheck.c": ["ptr_add + PTR_INDIR L518-621", "local_new/local_delete L633-743", "setjmp/long_jump L802-927",
                 "bound_init L933-1110", "main_arg L1112-1165", "bound_exit/exit_dll L1167-1298",
                 "report macros+helpers+user API L458-516", "types/decls/counters L215-456"],
    "bcheck/map.c": ["splay tree L2023-2266", "new_region L745-800", "local_new/local_delete L633-743"],
    "bcheck/heap.c": ["malloc..calloc L1466-1670", "mmap/munmap L1672-1705", "strdup L1999-2021"],
    "bcheck/strings.c": ["check/overlap/mem* L1707-1788", "str* L1843-1997"],
    "bcheck/posix.c": ["config/platform macros L20-214", "pthread_create L1300-1349", "signal/sigaction L1351-1449",
                       "fork L1451-1464", "bound_init L933-1110", "malloc..calloc L1466-1670"],
    "bcheck/windows.c": ["config/platform macros L20-214", "types/decls/counters L215-456", "bound_init L933-1110"],
    "win32/bt-dll.c": [],
}

# bcheck.c's internal (non-interface) names: statics, macros, typedefs, struct
# fields and locals with a distinctive spelling. Public/ABI names and libc
# names are excluded on purpose.
ORIG_INTERNAL = """dprintf bounds_loc FASTCALL DLL_EXPORT INIT_SEM EXIT_SEM WAIT_SEM POST_SEM TRY_SEM
HAVE_MEMALIGN MALLOC_REDIR HAVE_PTHREAD_CREATE HAVE_CTYPE HAVE_ERRNO HAVE_SIGNAL HAVE_SIGACTION HAVE_FORK
HAVE_TLS_FUNC HAVE_TLS_VAR bounds_sem bounds_spin bounds_mtx use_sem malloc_redir calloc_redir free_redir
realloc_redir memalign_redir pthread_create_redir signal_redir sigaction_redir fork_redir pool_index initial_pool
TCC_TYPE_NONE TCC_TYPE_MALLOC TCC_TYPE_CALLOC TCC_TYPE_REALLOC TCC_TYPE_MEMALIGN TCC_TYPE_STRDUP INVALID_POINTER
tree_node Tree is_invalid alloca_list_struct alloca_list_type alloca_list jmp_list_struct jmp_list_type jmp_list
penv end_fp BOUND_TID_TYPE BOUND_GET_TID BOUND_STATISTIC_SPLAY splay splay_end splay_insert splay_delete
splay_printtree BOUND_MALLOC BOUND_MEMALIGN BOUND_FREE BOUND_REALLOC BOUND_CALLOC FREE_REUSE_SIZE free_reuse_index
free_reuse_list TREE_REUSE tree_free_list inited print_warn_ptr_add print_calls print_heap print_statistic no_strdup
never_fatal no_checking no_checking_key NO_CHECKING_CHECK NO_CHECKING_GET NO_CHECKING_SET exec BOUND_DEBUG
BOUND_STATISTIC INCR_COUNT INCR_COUNT_SPLAY bound_warning bound_error bound_alloc_error bound_not_found_warning
bound_not_found GET_CALLER_FP BOUND_PTR_INDIR dsize __bound_long_jump bound_thread_create bound_thread_create_type
old_mask start_routine bound_sig bound_sig_type bound_sig_used bound_sig_data signal_handler sig_handler
sig_sigaction __bound_check check_overlap compare compare_end compare_destroy alloc_type cure pe add_bounds
no_bounds bound_mempcy_count bound_ptr_add_count""".split()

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
    lines = text.split("\n")
    keep = set()
    for a, b in ranges:
        keep.update(range(a, b + 1))
    return "\n".join(ln if i in keep else "" for i, ln in enumerate(lines, 1))


def orig_text(fname=BC, a=None, b=None):
    t = read(f"{ORIG}/{fname}")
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
    s = (f"{res['a'][:40]:<40} vs {res['b'][:42]:<42} tok {res['ntok_a']:>5}/{res['ntok_b']:<5} "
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


def py_block(text, start_marker):
    """A C program embedded in a Python raw string: from `NAME = r'''` to `'''`."""
    i = text.find(start_marker)
    if i < 0:
        return ""
    i = text.find("\n", i) + 1
    return text[i:text.find("'''", i)]


def main():
    bc = orig_text()
    func_text = {k: orig_text(BC, a, b) for k, (a, b) in FUNCS.items()}
    new_all = "\n".join(new_text(nf) for nf in NEW_FILES[:-1])

    section("SECTION 1: intended pairs (new file vs the original function range(s) it replaces)")
    for nf, funcs in PAIRS.items():
        for fn in funcs:
            print(fmt(compare(new_text(nf), func_text[fn], nf, fn)))

    section("SECTION 2a: every new file, and all of them concatenated, vs whole bcheck.c")
    for nf in NEW_FILES:
        print(fmt(compare(new_text(nf), bc, nf, "bcheck.c (whole)", minrun=10, maxruns=4)))
    print()
    print(fmt(compare(new_all, bc, "ALL NEW bcheck sources (concatenated)", "bcheck.c (whole)", minrun=10, maxruns=10)))
    print()
    print("new win32/bt-dll.c vs TinyCC lib/bt-dll.c (the round-1 first-party file; only 2 names added this round)")
    print(fmt(compare(new_text("win32/bt-dll.c"), orig_text("lib/bt-dll.c"), "win32/bt-dll.c", "lib/bt-dll.c",
                      minrun=10, maxruns=4)))

    section("SECTION 2b: every new file vs every original function range; flagged if normC8>=0.10 or LCR>=16")
    for nf in NEW_FILES:
        row = [compare(new_text(nf), t, nf, fn, minrun=10, show_runs=False) for fn, t in func_text.items()]
        best = max(row, key=lambda r: r["norm_c8"])
        lmax = max(row, key=lambda r: r["lcr"])
        print(f"{nf:<17} best normC8 {best['norm_c8']:.3f} (rawC8 {best['raw_c8']:.3f}) vs {best['b']:<42} "
              f"| max LCR {lmax['lcr']} vs {lmax['b']}")
        for r in row:
            if (r["norm_c8"] >= 0.10 or r["lcr"] >= 16):
                print("   flag: " + fmt(r).split("\n")[0])

    section("SECTION 2c: new vs new (internal duplication, context)")
    for i, a in enumerate(NEW_FILES[:-1]):
        for b in NEW_FILES[i + 1:-1]:
            r = compare(new_text(a), new_text(b), a, b, show_runs=False)
            print("  " + fmt(r).split("\n")[0])

    section("SECTION 2d: shared comment phrases (>=5 words), each new file vs bcheck.c and bt-dll.c")
    any_c = False
    for nf in NEW_FILES:
        _, cn = tokenize_text(new_text(nf))
        for lab, t in [("lib/bcheck.c", bc), ("lib/bt-dll.c", orig_text("lib/bt-dll.c"))]:
            _, co = tokenize_text(t)
            for line, phrase, bline in comment_phrases(cn, co):
                any_c = True
                print(f"  {nf} L{line} ~ {lab} L{bline}: \"{phrase}\"")
    if not any_c:
        print("  (none)")

    section("SECTION 2e: string literals shared by new code and bcheck.c (messages/format pieces)")
    def strings(t):
        return {raw for raw, norm, _ in tokenize_text(t)[0] if raw.startswith('"')}
    so = strings(bc)
    for nf in NEW_FILES[:-1]:
        sh = sorted(strings(new_text(nf)) & so)
        print(f"  {nf:<17} {' | '.join(sh) if sh else '(none)'}")
    print("  substrings: original format strings whose fixed text (split at %-conversions) appears inside a new literal")
    newlits = " ".join(strings(new_all))
    for s in sorted(so):
        parts = [p for p in re.split(r"%[-0-9.]*l*[a-zA-Z]", s.strip('"')) if len(p.strip()) >= 8]
        for p in parts:
            if p in newlits:
                print(f"    {p!r}  (from {s[:70]})")

    section("SECTION 2f: identifiers -- (i) bcheck.c INTERNAL names found in new code; (ii) all identifiers shared\n"
            "with bcheck.c that the spec (00, 50, 51, 52, 60) never mentions")
    spec_text = "".join(read(f"{SPEC}/{s}") for s in SPEC_FILES)
    spec_words = set(re.findall(r"[A-Za-z_][A-Za-z0-9_]*", spec_text))
    orig_ids = {r for r, n, _ in tokenize_text(bc)[0] if re.match(r"[A-Za-z_]", r)}
    missing = [x for x in ORIG_INTERNAL if x not in orig_ids]
    print(f"  (internal-name list sanity: {len(ORIG_INTERNAL)} names, not found in bcheck.c: {missing or 'none'})")
    for nf in NEW_FILES:
        ids = {r for r, n, _ in tokenize_text(new_text(nf))[0] if re.match(r"[A-Za-z_]", r)}
        internal = sorted(i for i in ids if i in ORIG_INTERNAL)
        shared = sorted(i for i in ids & orig_ids if i not in C_KEYWORDS and i not in spec_words)
        print(f"  {nf:<17} (i) {' '.join(internal) if internal else '(none)'}")
        print(f"  {'':<17} (ii) {' '.join(shared) if shared else '(none)'}")
    print("  case-insensitive substring hits of distinctive internal names (splay, alloca_list, jmp_list, free_reuse,")
    print("  no_checking, is_invalid, initial_pool, _redir, use_sem, tree_free) in new code incl. comments:")
    pat = re.compile(r"splay|alloca_list|jmp_list|free_reuse|no_checking|is_invalid|initial_pool|_redir|use_sem|tree_free",
                     re.I)
    hits = 0
    for nf in NEW_FILES:
        for ln, line in enumerate(new_text(nf).split("\n"), 1):
            if pat.search(line):
                hits += 1
                print(f"    {nf} L{ln}: {line.strip()[:120]}")
    if not hits:
        print("    (none)")

    section("SECTION 2g: new tests vs TinyCC's bound/bcheck tests")
    tr = read(NEW_TESTS)
    blocks = {"BCX_C": py_block(tr, "BCX_C = r'''"), "BC_LIB_C": py_block(tr, "BC_LIB_C = r'''"),
              "BC_HOST_C": py_block(tr, "BC_HOST_C = r'''"), "BC_WMAIN_C": py_block(tr, "BC_WMAIN_C = r'''")}
    tests = ["tests/boundtest.c", "tests/tests2/112_backtrace.c", "tests/tests2/113_btdll.c",
             "tests/tests2/114_bound_signal.c", "tests/tests2/115_bound_setjmp.c", "tests/tests2/116_bound_setjmp2.c",
             "tests/tests2/117_builtins.c", "tests/tests2/122_vla_reuse.c", "tests/tests2/126_bound_global.c",
             "tests/tests2/132_bound_test.c"]
    for name, t in blocks.items():
        for tf in tests:
            r = compare(t, read(f"{ORIG}/{tf}"), name, tf, minrun=12, maxruns=2)
            if r["norm_c8"] >= 0.05 or r["lcr"] >= 12:
                print(fmt(r))
            else:
                print(fmt(r).split("\n")[0])
    expects = ["112_backtrace.expect", "114_bound_signal.expect", "115_bound_setjmp.expect", "116_bound_setjmp2.expect",
               "117_builtins.expect", "126_bound_global.expect", "132_bound_test.expect"]
    print("  expected-output lines (>= 20 chars) of TinyCC .expect files that appear verbatim in test_runtime.py:")
    anyx = False
    for e in expects:
        for line in read(f"{ORIG}/tests/tests2/{e}").split("\n"):
            if len(line.strip()) >= 20 and line.strip() in tr:
                anyx = True
                print(f"    {e}: {line.strip()[:110]}")
    if not anyx:
        print("    (none)")

    section("SECTION 3: spec (markdown, tokenized as code) vs bcheck.c -- LCR>=10 normalized tokens, comment phrases")
    for s in SPEC_FILES:
        r = compare(read(f"{SPEC}/{s}"), bc, s, "bcheck.c (whole)", minrun=10, maxruns=8)
        print(fmt(r))
    print()
    print("Spec prose (all text) vs bcheck.c comments: shared phrases of >= 6 words")
    any_p = False
    _, oc = tokenize_text(bc)
    for s in SPEC_FILES:
        prose = list(enumerate(read(f"{SPEC}/{s}").split("\n"), 1))
        for line, phrase, bline in comment_phrases(prose, oc, n=6):
            any_p = True
            print(f"  {s} L{line} ~ bcheck.c L{bline}: \"{phrase}\"")
    if not any_p:
        print("  (none)")
    print()
    print("bcheck.c internal names mentioned in the spec (file: names)")
    for s in SPEC_FILES:
        w = set(re.findall(r"[A-Za-z_][A-Za-z0-9_]*", read(f"{SPEC}/{s}")))
        print(f"  {s:<26} {' '.join(sorted(x for x in ORIG_INTERNAL if x in w)) or '(none)'}")

    section("SECTION 4: calibration")
    print("4a. KNOWN COPY: original range vs itself with comments stripped and every identifier renamed (in memory)")
    for fn in ["splay tree L2023-2266", "malloc..calloc L1466-1670", "str* L1843-1997", "signal/sigaction L1351-1449",
               "setjmp/long_jump L802-927", "bound_init L933-1110"]:
        print(fmt(compare(renamed(func_text[fn]), func_text[fn], "RENAMED " + fn, fn, maxruns=0)))
    print(fmt(compare(renamed(bc), bc, "RENAMED bcheck.c (whole)", "bcheck.c (whole)", maxruns=0)))
    print()
    print("4b. TRANSPLANT: a new file with ONE renamed original function appended (partial-paste control)")
    for nf, (a, b), fn, lab in [
            ("bcheck/map.c", (2076, 2124), "splay tree L2023-2266", "splay()"),
            ("bcheck/map.c", (2179, 2223), "splay tree L2023-2266", "splay_insert()"),
            ("bcheck/strings.c", (1946, 1962), "str* L1843-1997", "__bound_strncat"),
            ("bcheck/heap.c", (1549, 1590), "malloc..calloc L1466-1670", "free()"),
            ("bcheck/posix.c", (1408, 1448), "signal/sigaction L1351-1449", "sigaction()")]:
        pasted = new_text(nf) + "\n" + renamed(orig_text(BC, a, b))
        print(fmt(compare(pasted, func_text[fn], f"{nf} + renamed {lab}", fn, maxruns=1)))
        print(fmt(compare(pasted, bc, f"{nf} + renamed {lab}", "bcheck.c (whole)", maxruns=0)))
    print()
    print("4c. INDEPENDENT code doing the same jobs, vs bcheck.c ranges and vs the new files")
    musl = "\n".join(read(p) for p in MUSL_AVL)
    mingw = read(MINGW_BST)
    tsan = read(TSAN)
    print(fmt(compare(musl, func_text["splay tree L2023-2266"], "INDEP musl AVL tsearch+tdelete", "bcheck splay tree", maxruns=1)))
    print(fmt(compare(mingw, func_text["splay tree L2023-2266"], "INDEP mingw tsearch (BST)", "bcheck splay tree", maxruns=1)))
    print(fmt(compare(new_text("bcheck/map.c"), musl, "bcheck/map.c", "INDEP musl AVL tsearch+tdelete", maxruns=2)))
    print(fmt(compare(new_text("bcheck/map.c"), mingw, "bcheck/map.c", "INDEP mingw tsearch (BST)", maxruns=1)))
    for fn in ["malloc..calloc L1466-1670", "signal/sigaction L1351-1449", "pthread_create L1300-1349", "fork L1451-1464"]:
        print(fmt(compare(func_text[fn], tsan, "bcheck " + fn, "INDEP tsan interceptors", maxruns=1)))
    for nf in ["bcheck/heap.c", "bcheck/posix.c"]:
        print(fmt(compare(new_text(nf), tsan, nf, "INDEP tsan interceptors", maxruns=1)))
    print()
    print("4d. NOISE FLOOR: unrelated mc first-party C vs whole bcheck.c")
    for f in ["coverage.c", "bt-log.c", "atomic-rmw.c", "runmain.c", "bt-exe.c", "bt/posix.c", "bt/windows.c"]:
        print(fmt(compare(read(f"{R1}/{f}"), bc, "mc " + f, "bcheck.c (whole)", maxruns=1)))


if __name__ == "__main__":
    main()
