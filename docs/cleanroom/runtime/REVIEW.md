# Clean-room review: first-party MIT runtime (`wip/rtmit`) vs TinyCC originals

Reviewer: independent agent, read-only on all repos. Date: 2026-12-02.
Branch reviewed: `D:/git/mc-wt/rtmit` `wip/rtmit` (diff vs `dev/0.1.0`), files under
`src/runtime/lib/**` and `src/runtime/include/*.h` (not `mc/`).
Originals: TinyCC at `zig-pkg/N-V-__8AAC1GRgB9G2l-.../src/{lib,win32/lib,include}`.
Artifacts: `similarity.py` (stdlib, run with `python -I similarity.py > similarity-report.txt`),
`similarity-report.txt` (raw numbers), this file.

## Verdict

**Approve to merge. No MUST-FIX. One optional MINOR, in the Windows GUI startup group.**
No file is a copy, translation or close paraphrase of its TinyCC original beyond
what the ABI, the C standard, the Microsoft CRT/Win32 API contracts and the
compiler's hard-coded calling contracts require. Where structure lines up, the
cause is the spec's functional step lists (each step is an observable external
call). It is not expressive carry-over by the implementer. The provenance
breach (one `readelf` line) is immaterial.

## 1. Method

### 1.1 Automated (`similarity.py`)

- Tokenizer for C and GAS/AT&T asm. It strips `/* */`, `//` and asm `#`
  comments, keeps preprocessor directives as code, and treats `%reg` as one
  token. There are two streams:
  - **raw**: the tokens exactly as written;
  - **norm**: identifiers become `ID` and literals become `LIT`. C keywords,
    directive names and asm registers are kept. This catches copies whose
    names were changed.
- k-gram (k = 8, 12) Jaccard and containment. Containment is the share of the
  new file's k-grams found in the original.
- MOSS-style winnowing: k = 8, window 4, over the norm stream. The score is the
  share of the new file's fingerprints found in the original.
- Maximal common token runs on the norm stream, at least 12 tokens long (10 in
  the all-vs-all and spec passes). Each run is reported with line ranges on
  both sides and with how many of its tokens are also raw-identical.
- Comment phrases: comments are extracted separately and any shared run of 5
  or more words is reported.
- Passes:
  - S1: intended pairs.
  - S2: every new file against every original (the full cross matrix), plus
    new-vs-new duplication.
  - S3: every spec `.md` against every original, plus `tccdefs.h` and
    `tcclib.h`. Prose is tokenized as code, which catches transcribed code.
    The spec prose is also checked against original comments for shared runs
    of 6 or more words.
  - S3b: identifiers that a new file shares with any original and that the
    spec never mentions. This catches leaked internal names.
  - S4: calibration.

### 1.2 Calibration (what the numbers mean)

| Comparison | norm C8 | raw C8 | LCR (tokens) | Meaning |
| --- | --- | --- | --- | --- |
| **Known copy**: original vs itself with comments stripped and every identifier renamed (tcov.c, runmain.c, crt1.c, va_list.c, chkstk.S) | **1.000** | 0.006-0.087 | whole file (272-2481) | A renamed copy scores 1.0 normalized and leaves raw near zero. Raw scores alone are useless against renaming. |
| **Independent**: clang `stddef/stdarg/float/stdnoreturn` vs TinyCC | 0.000-0.013 | ~0 | 0 | Independent headers that use different internal macros barely overlap. |
| **Independent**: clang `stdbool.h` vs TinyCC | 0.085 | 0.061 | 13 | The standard's dictated lines (`bool`/`true`/`false`) form a 13-token run whoever writes them. |
| **Independent**: mingw-w64 `crtexewin.c` vs TinyCC `wincrt1.c` | 0.114 | 0.008 | 23 | The `GetStartupInfo` / `STARTF_USESHOWWINDOW` / `SW_SHOWDEFAULT` idiom recurs independently. |
| **Independent**: new `stdbool.h` vs clang | 0.533 | 0.353 | 13 | Tiny dictated files score high against any implementation. |
| **Independent**: new `console-start.c` vs mingw `crtexe.c` | 0.262 | 0 | 17 | About a quarter of the new console entry's 8-grams also occur in mingw's unrelated CRT. This is the dictated `__getmainargs(&__argc, &__argv, &_environ, _dowildcard, &si)` call shape. |

How to read the numbers:

- A file of 150 tokens or more with norm C8 of 0.5 or more, or with a non-API
  LCR of about 60 tokens or more, would need explanation.
- Files under about 100 tokens can't be told apart by these numbers. Every
  correct implementation converges. They were judged by hand only.
- A normalized LCR made of repeated one-line macro definitions (tgmath) is
  inflated: every `#define f(x) M(f, x)` normalizes to the same token string.

### 1.3 Manual

Every new file was read side by side with its original (and with the spec it
was written from). For each overlap the question was whether it is dictated
or expressive:

- **Dictated:** ABI symbol names, register contracts, ISO C and psABI macros
  and values, Microsoft CRT/Win32 call sequences, and the data formats defined
  by the compiler.
- **Expressive:** decomposition, ordering, local names, idioms, comments and
  messages that could have been written differently.

## 2. Per-file results

Scores are for the intended pair (S1). In the S2 cross matrix, three files
match a different original more closely than their intended one. None of
these matches is meaningful:

- `stdarg.h` vs `tgmath.h`, norm C8 0.413: short `#define ID(ID) ID(ID)`
  shapes.
- `console-run.c` vs `runmain.c`, 0.411: the dictated
  `ctors; main; dtors; __run_on_exit; return` sequence and the
  `(int argc, char **argv, char **envp)` signature.
- `stackalloc.S` vs `alloca-bt.S`, 0.180: the `__leading_underscore` macro
  and `add/and` rounding.

The raw scores for all three are 0.000-0.125.

| New file | Original | tokens | raw C8 | norm C8 | norm C12 | winnow | LCR | Verdict |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| include/stdarg.h | include/stdarg.h | 74 | 0.030 | 0.174 | 0.040 | 0.188 | 13 | CLEAN |
| include/stddef.h | include/stddef.h | 129 | 0.254 | 0.490 | 0.376 | 0.447 | 32 | CLEAN |
| include/float.h | include/float.h | 384 | 0.134 | 0.254 | 0.197 | 0.208 | 36 | CLEAN |
| include/stdbool.h | include/stdbool.h | 24 | 0.647 | 1.000 | 1.000 | 1.000 | 24 | CLEAN (fully dictated) |
| include/stdalign.h | include/stdalign.h | 24 | 0.647 | 0.647 | 0.538 | 0.833 | 18 | CLEAN (fully dictated) |
| include/stdnoreturn.h | include/stdnoreturn.h | 12 | 0.000 | 1.000 | 1.000 | 1.000 | 12 | CLEAN (fully dictated) |
| include/tgmath.h | include/tgmath.h | 1150 | 0.023 | 0.228 | 0.182 | 0.159 | 193* | CLEAN |
| lib/atomic-rmw.c | lib/stdatomic.c | 671 | 0.008 | 0.153 | 0.035 | 0.126 | 17 | CLEAN |
| lib/bitops.c | lib/builtin.c | 691 | 0.006 | 0.062 | 0.026 | 0.066 | 18 | CLEAN |
| lib/bt-log.c | lib/bt-log.c | 247 | 0.118 | 0.249 | 0.093 | 0.212 | 18 | CLEAN |
| lib/clear-cache.c | lib/armflush.c | 34 | 0.000 | 0.222 | 0.043 | 0.182 | 12 | CLEAN |
| lib/coverage.c | lib/tcov.c | 4254 | 0.005 | 0.091 | 0.027 | 0.081 | 23 | CLEAN |
| lib/dso-handle.c | lib/dsohandle.c | 65 | 0.000 | 0.000 | 0.000 | 0.000 | 0 | CLEAN |
| lib/runmain.c | lib/runmain.c | 560 | 0.035 | 0.111 | 0.061 | 0.129 | 26 (40 vs crt1.c) | CLEAN |
| lib/stackalloc.S | lib/alloca.S | 188 | 0.017 | 0.168 | 0.080 | 0.132 | 21 | CLEAN |
| lib/stackalloc-bound.S | lib/alloca-bt.S | 238 | 0.074 | 0.339 | 0.200 | 0.322 | 32 | CLEAN |
| lib/sysv-va-arg.c | lib/va_list.c | 317 | 0.014 | 0.098 | 0.032 | 0.097 | 19 | CLEAN |
| lib/win32/bt-dll.c | lib/bt-dll.c | 674 | 0.000 | 0.026 | 0.000 | 0.033 | 0 | CLEAN |
| lib/win32/crt.h | win32/lib/crt1.c | 295 | 0.000 | 0.091 | 0.042 | 0.082 | 18 | CLEAN |
| lib/win32/ctors.h | win32/lib/crtinit.c | 155 | 0.000 | 0.143 | 0.075 | 0.146 | 19 | CLEAN |
| lib/win32/console-start.c | win32/lib/crt1.c | 121 | 0.009 | 0.411 | 0.336 | 0.383 | 47 | CLEAN |
| lib/win32/console-wstart.c | win32/lib/crt1.c | 124 | 0.000 | 0.373 | 0.327 | 0.383 | 47 | CLEAN |
| lib/win32/console-run.c | win32/lib/crt1.c | 127 | 0.036 | 0.374 | 0.198 | 0.419 | 29 | CLEAN |
| lib/win32/console-wrun.c | win32/lib/crt1.c | 159 | 0.066 | 0.434 | 0.345 | 0.459 | 43 | CLEAN |
| lib/win32/gui.h | win32/lib/wincrt1.c | 482 | 0.000 | 0.124 | 0.066 | 0.108 | 33 | MINOR (optional) |
| lib/win32/gui-start.c | win32/lib/wincrt1.c | 71 | 0.000 | 0.562 | 0.500 | 0.560 | 41 | MINOR (optional) |
| lib/win32/gui-wstart.c | win32/lib/wincrt1.c | 71 | 0.000 | 0.562 | 0.500 | 0.560 | 41 | MINOR (optional) |
| lib/win32/gui-run.c | win32/lib/wincrt1.c | 53 | 0.022 | 0.283 | 0.119 | 0.222 | 16 | CLEAN |
| lib/win32/gui-wrun.c | win32/lib/wincrt1.c | 94 | 0.023 | 0.345 | 0.217 | 0.314 | 24 | CLEAN |
| lib/win32/dll-start.c | win32/lib/dllcrt1.c | 93 | 0.000 | 0.303 | 0.218 | 0.250 | 27 | CLEAN |
| lib/win32/dll-main.c | win32/lib/dllmain.c | 35 | 0.000 | 0.000 | 0.000 | 0.000 | 0 | CLEAN |
| lib/win32/fence.c | win32/lib/winex.c | 17 | 0.000 | 0.100 | 0.000 | 0.333 | 0 | CLEAN |
| lib/win32/stack-probe.S | win32/lib/chkstk.S | 99 | 0.000 | 0.000 | 0.000 | 0.000 | 0 | CLEAN |

\* The tgmath LCR is the normalization artifact described in 1.2. Only 112 of
its 193 tokens are raw-identical, and those are the ISO C function names in
the order the standard lists them.

Comment phrases of 5 or more words shared with any original, across all
new x original pairs: **none**. The S3b scan of identifiers shared with any
original but not named in the spec found only standard or library names
(`O_RDWR`, `flock`, `HANDLE`, header names, asm mnemonics, registers) and
generic locals (`fd`, `len`, `j`, `k`). A targeted grep for TinyCC-internal
names found **no hits** in the new code. The names searched were `run_ctors`,
`run_dtors`, `catch_sig`, `go_winmain`, `rt_exitfunc`, `__rt_nr_exit`,
`tcov_*`, `all_ptrs`, `REDIR`, `start_info`, `szCmd`, `get_value`,
`sort_func`, `table_1_32`, `ATOMIC_GEN`, `use_overflow_area`, `arg_type`,
the `rt_frame` typedef, the `_(s)` macro and asm labels `P0`/`p3`.

### 2.1 Evidence and reasoning per file

**Headers**

- **stdarg.h** (new 9-27 / orig 1-14):
  - The shared content is `typedef __builtin_va_list va_list` and the four
    `va_*` mappings. ISO C requires them, and the spec (30 §1 items 1-4)
    requires both compat items.
  - The new file differs in form: function-like macros instead of
    object-like, a different guard name, and the `__need___va_list` handling.
    Its comments are its own.
- **stddef.h** (new 13-53 / orig 4-39):
  - The runs are the typedef lines (dictated by ISO C and spec 30 §2 items
    1-3 and 7), `NULL`/`offsetof` (dictated), and the `__need_wint_t`/`_WINT_T`
    block. That block is the glibc protocol, mandated by spec 30 §2 item 8,
    and the same idiom appears in GCC's stddef.h.
  - Expressive residue differs:
    - typedef order: new `size_t, ptrdiff_t, wchar_t | ssize_t, intptr_t,
      uintptr_t`, original `size_t, ssize_t, wchar_t, ptrdiff_t, ...`;
    - `max_align_t` members: new has 4 members with `__mc_` names, original
      has 2;
    - the new file omits the `alloca` declaration and adds `__need_*`
      `#undef`s;
    - comments are its own.
- **float.h**:
  - Every value is dictated by IEEE and C11 5.2.4.2.2.
  - The new file uses hex-float limits where the original uses decimal. It
    puts the target selection on `_WIN32` / Apple arm64 (a correction of the
    original), adds `FLT_EVAL_METHOD` and the C11 macros, and uses a
    different block order (EVAL/ROUNDS first; MAX/EPSILON/MIN after the
    exponent limits).
  - The 36-token run is the guard plus `FLT_RADIX..FLT_MIN_EXP`, which is the
    standard's own order.
- **stdbool.h / stdalign.h / stdnoreturn.h**: their entire content is
  mandated by C11 7.18, 7.15 and 7.23. Guard names and comments differ. The
  new stdalign drops the original's pre-C11 fallback.
- **tgmath.h**:
  - The mechanism is different. The new file uses nested per-argument
    `_Generic` on `+(x)` that selects whole calls. The original uses one
    `_Generic` on the sum `(x)+(y)` that selects a function designator.
  - The new file groups by arity and fixes `nexttoward` (non-generic second
    argument).
  - Shared tokens are the ISO C 7.22p4/p5 function names in the standard's
    order. The new file follows the standard (`scalbn, scalbln`); the
    original does not (`scalbln, scalbn`). That is positive evidence that the
    order came from the standard.

**Portable runtime**

- **atomic-rmw.c**:
  - Both files use "CAS loop over `__atomic_load` + `__atomic_compare_exchange`,
    generated by macros". Spec 22 §2/§3.5 suggests exactly this technique (an
    idea, not expression), and it is the standard libatomic fallback.
  - The expression differs:
    - an op table plus a body macro plus a per-size list (the original
      instead has 13 per-op wrapper macros);
    - function order: new `exchange, fetch_*, *_fetch`, original
      `exchange, *_fetch, fetch_*`;
    - weak flag 0 vs 1 and seq_cst vs relaxed initial load;
    - widened return type for 1- and 2-byte forms;
    - a one-expression `is_lock_free` (the original uses a switch).
  - The 17-token runs are the ABI function signatures.
- **bitops.c** (new 15-17 / orig 71-73):
  - Three lines of SWAR popcount are near-identical. This is the textbook
    public-domain popcount (Hacker's Delight; Wikipedia "Hamming weight").
    It is scènes à faire.
  - Everything else is a different algorithm: binary-search clz and
    ctz-via-popcount, where the original uses de Bruijn tables. The new file
    also uses a different decomposition (64-bit core plus width adjustment)
    and no alias macros.
- **bt-log.c** (new 34-51 / orig 28-42):
  - The behavior is set by spec 28 §2.2:
    - the `^...^` skip;
    - the `\001` no-newline;
    - ip from `__builtin_return_address(0)` and fp from
      `__builtin_frame_address(1)`;
    - the `rt_frame` field order `ip, fp, sp`, a layout shared with the host.
  - The new file is written differently:
    - the weak declaration comes before the headers, with a reason;
    - a single `va_start` covers both branches;
    - an `int newline` flag replaces the `nl` string;
    - `fputc` replaces `fprintf("%s")`.
- **clear-cache.c**: one call to tcc's builtin, as option 1 of spec 25
  describes. The only overlap is the ABI signature.
- **coverage.c** (670 lines vs 428):
  - The architecture is entirely different:
    - growable arrays, not a linked list;
    - the whole previous report is loaded and parsed by File: ordinal, where
      the original scans it with fgets;
    - a per-line view array drives output, where the original interleaves
      fgets and printf;
    - it has its own decimal formatter and truncation.
  - The shared items are:
    - the error string `Cannot create coverage file: %s`, which spec 27 §3
      step 1 mandates;
    - the report format tokens (`Runs:`, `All:`, `File:`, `Function:`,
      `#####`, `*`, column widths), mandated by spec 27 §3.1;
    - the POSIX locking idiom (`F_WRLCK`/`SEEK_SET`/`F_SETLKW`/`EINTR`), which
      is the documented API usage;
    - the sort criterion "first line, then descending count", from spec 27
      §3 step 3.
  - The 23-token run is a `qsort(f->funcs, f->nfuncs, sizeof ...)` call.
- **dso-handle.c**: a different construction: static storage plus a hidden
  alias, and a `__cxa_finalize` destructor. There is zero overlap.
- **runmain.c**:
  - The registry design differs: tagged entries of two kinds, entries
    removed before they run, and different limits/return codes.
  - The overlaps are the ABI signatures (`_runmain`, `main`) and the
    spec 26 §3.3 sequence `ctors; main; dtors; __run_on_exit; return`.
  - `frame.ip = exit; frame.fp = 0` is required by spec 26 §3.2 item 4.
- **stackalloc.S**:
  - The contract dictates "pop the return address, round to 16, sub, return
    the new SP". The new file is written in different registers and forms:
    `r10`/`r11` with `lea` and `jmp *reg`, where the original uses `rdx` with
    `push`/`ret`.
  - The Windows probe loop (cmp 4096 / touch / sub / loop) is the canonical
    loop that spec 23 §3.2 requires, and it is written with different
    registers.
  - `0xcb2063ff` is the only A64 encoding of `sub sp, sp, x0`. The
    implementer derived it from the Arm ARM and documented the bitfields in
    a comment (new 60-63).
  - The `MC_SYM` underscore macro is required by spec 00 §1.2.
- **stackalloc-bound.S** (new 23-39, 68-78 / orig 56-70, 170-176):
  - The Windows `inc rcx; jmp alloca` and the `__bound_alloca_nr` body follow
    the register contract that spec 23 §3.4 spells out: RCX = size+1, RAX
    preserved, 32-byte home area, `__bound_new_region(RAX, RCX-1)`. About 8
    instructions have essentially one form.
  - The arm64 `stp x29,x30 / bl / ldp / mov x0,sp / ret` is the standard
    AAPCS64 call-save idiom.
  - The SysV path is written differently: an early test, `lea 16(%rdi)`, and
    `r11` with `jmp *reg`.
- **sysv-va-arg.c**:
  - The algorithm is the psABI 3.5.7 one. The in-place gathering of
    two-eightbyte SSE args is recommended by spec 20 §3 step 2 (an idea).
  - The expression differs:
    - its own struct with commented field ranges;
    - `switch` on numeric classes with `break` to a common tail, where the
      original uses an enum, `goto` and a label;
    - align-then-advance, where the original does
      advance-align-step back;
    - the straddle correction;
    - a direct 8-byte store instead of `memcpy`.
  - The only run is the ABI prototype.
- **win32/bt-dll.c**:
  - Both use X-macros over the 29 forwarded names. Their order is the
    grouping that spec 28 §3.2 lists.
  - Everything else differs:
    - two-list X-macro (A/B), not a single list with a pointer-range test;
    - separate name/slot arrays;
    - asm stubs written as `jmp *slot(%rip)`, where the original uses a
      computed-goto or `.int` trampolines;
    - its own message text and a hand-built message buffer.
  - S1 score is 0.

**Windows startup**

- **crt.h / ctors.h**:
  - These are hand-written declarations from Microsoft documentation
    (reduced structs and dllimport data). The only runs are the
    `_XcptFilter(info->record->code, info)` body (the documented API use,
    spec 11 §3.1 step 1) and macro values `0x00010000u`/`0x00030000u`
    (Microsoft's documented `_PC_53`/`_MCW_PC`).
  - The ctor/dtor walkers use a pointer `for`/`while` with null checks,
    where the original uses an indexed `while` (`[i++]`, `[--i]`).
- **console-start.c, console-wstart.c, console-run.c, console-wrun.c** (runs of 29-47
  tokens):
  - Each run is the spec 11 §3.1-3.4 numbered step list, one external call
    per step. Examples are console-start 20-29 vs crt1.c 53-67, and
    console-wrun 23-27 vs crt1.c 80-87.
  - Calibration shows about 26% of console-start's 8-grams also occur in
    mingw's independent `crtexe.c`.
  - Expressive choices differ:
    - narrow/wide written as separate members, where the original uses a
      `_UNICODE` re-include with `_t*` macros;
    - helper names and the flush helper;
    - no `#if` on CPU;
    - `(void)` casts;
    - comments are its own.
  - The 3-statement argv-trim block
    (`if (argc < __argc) { __wargv += __argc - argc; __argc = argc; }`) is
    raw-identical. It is a word-for-word rendering of spec 11 §3.4 step 2,
    and there is no shorter natural way to write it. Merger.
- **dll-start.c / dll-main.c**:
  - `attach -> ctors; r = DllMain(...); detach -> dtors; return r` is spec 13
    §3 steps 1-5. mingw's `crtdll.c` uses the same shape (calibration LCR
    16).
  - The default DllMain is a one-liner with no overlap.
- **fence.c**: `lock; orq $0,(%rsp)` (the original uses `orl`), which spec 15
  §3 lists as an acceptable form. No overlap.
- **stack-probe.S**: a completely different algorithm and register plan.
  It uses scratch slots below E and walks with RBP, where the original uses
  xchg/push/RCX. Score 0.
- **gui.h + gui-start.c + gui-wstart.c (MINOR, optional)**:
  - These are the highest normalized similarities in the set. gui-start and
    gui-wstart score norm C8 0.56 on 71 tokens, with a 41-token run (new
    12-15 vs wincrt1.c 68-71). `mc_gui_call` (gui.h 71-99) follows the
    original helper (wincrt1.c 31-58) step for step:
    1. GetStartupInfo and show;
    2. GetCommandLine;
    3. strstr for the first argument, back up over a quote, or strdup "";
    4. `_controlfp`;
    5. ctors;
    6. `WinMain(GetModuleHandle(NULL), NULL, cmd, show)`;
    7. dtors;
    8. return.
  - Nearly all of this is specified by spec 12 §3.1 steps 1-7 and §3.2. The
    helper-with-`first_arg` decomposition, `_controlfp` inside the helper and
    "freshly allocated empty string" are all written into the spec. So the
    parallel was transmitted by the spec, not by the implementer, and each
    step is an observable API effect.
  - The new code's local expression differs:
    - its own STARTUPINFO struct and macro-switched A/W names;
    - a ternary for `show`;
    - a null check on `full`;
    - a static empty buffer;
    - separate members instead of a `_UNICODE` re-include.
  - The residual coincidences are expression choices: the one-statement
    `exit(helper(__argc > 1 ? argv[1] : NULL))` composition, and the
    decomposition itself. They are too thin to be protectable on their own,
    so this is not a blocker. Because this group is the closest structural
    match in the set, an optional cosmetic change is listed in section 3.

## 3. Remediation list (new-code terms only)

**MUST-FIX:** none.

**MINOR (optional, cosmetic; does not block merge):**

1. `src/runtime/lib/win32/gui-start.c` line 15 and `gui-wstart.c` line 15:
   split the single statement that calls `exit` on the helper's result with
   an inline conditional argument into separate steps. First compute the
   first-argument pointer into a named local with an `if`, then store the
   helper's result in a local `status`, then call `exit(status)`. Optionally
   drop the unreachable `return 0;` after `exit` by declaring the entry's
   behavior with a comment instead.
2. `src/runtime/lib/win32/gui.h` `mc_gui_call` (lines 71-99): optionally
   restructure into two smaller static helpers, so the file's decomposition
   is no longer "one helper doing everything":
   - one returns the `nCmdShow` value;
   - one returns the `lpCmdLine` pointer, given the full command line and
     the first argument.
   Then call them from `mc_gui_call`. Keep the observable order (show value,
   command line, `_controlfp`, constructors, user entry, destructors), since
   spec 12 §3.1 fixes it. Do not change the "freshly allocated empty string"
   behavior, because the spec requires it.

Nothing else is recommended. The other overlaps are dictated, and changing
them would mean breaking the ABI or the spec. That covers the console
argv-trim block, the console step order, the DLL entry shape, the
`MC_SYM` macro, the popcount lines, the tgmath name order, the
coverage format strings and the error string.

## 4. Spec audit

- **Transcribed code:**
  - None of the code in the spec comes from TinyCC runtime bodies. All code
    blocks are interface prototypes (`__va_arg`, the `__atomic_*_N`
    signatures, `__store_test_coverage`, `__bt_init_dll`, `_tcc_backtrace`
    and the `rt_frame` layout).
  - The rest is the byte layouts defined by the compiler (27 §2.1) and the
    dictated typedef/macro lines of the standard headers (30 §1-2).
  - S3 found no spec-to-original run longer than 23 normalized tokens. Every
    run of 13 or more is a prototype or a documented call, for example
    `__getmainargs(&__argc, &__argv, &_environ, _dowildcard, &si)`,
    `BOOL WINAPI DllMain(HINSTANCE, DWORD, LPVOID)` and the `__va_arg`
    prototype that also appears in the kept `tccdefs.h`.
- **Prose vs original comments:** one shared phrase of 6 or more words.
  21-builtin.md line 54 shares with builtin.c line 106 "number of bits
  following the most significant bit that are (identical to it)". Both quote
  the GCC manual's `__builtin_clrsb` description, which the spec cites as its
  source. Not TinyCC expression.
- **Line-by-line paraphrase:** the step lists in
  - 11 §3.1/3.3/3.4,
  - 12 §3.1-3.4,
  - 13 §3,
  - 26 §3.2/3.3,
  - 28 §2.2
  are close functional paraphrases of the originals' control flow, at the
  granularity of one external call per step. For startup glue of 10-30
  lines, where each step is an observable API effect, this is the normal
  content of a functional spec, and it is acceptable. It is also the
  channel through which the GUI helper's decomposition reached the new code
  (section 2.1).
  - Process recommendation for future specs: phrase such steps as required
    observable effects and ordering constraints ("before WinMain is called,
    constructors have run and x87 precision is 53-bit"), rather than as a
    numbered procedure that also prescribes the helper boundary.
- **Non-required original identifiers in the spec:**
  - `rt_frame` and `arg_type` appear. Both also occur in shipped or kept
    TinyCC headers (`tcclib.h`, `tccdefs.h`), and the new code uses neither
    (`mc_rt_frame`, `arg_class`).
  - TinyCC compiler-internal function names (`pe_add_runtime`,
    `gfunc_prolog`, `tcc_add_support`, ...) appear only as provenance
    references for why a contract exists, and none appears in the new code.
  - The spec also notes a few original implementation facts, for example
    "the original declares the first parameter as `void *`", "the original
    consumed one XMM slot ...", "the original returned 0". These are
    behavioral notes motivating corrections, not code.
- **Result:** PASS with the process note above.

## 5. Provenance breach assessment (`readelf -s` on the baseline `dsohandle.o`)

**Immaterial.**

- What the implementer saw was one symbol-table line: `__dso_handle` is
  GLOBAL with HIDDEN visibility.
- That fact was already in the spec. Spec 24 §2 says "Binding global,
  Visibility hidden (`STV_HIDDEN`)", and spec 00 §8 lists `__dso_handle` as
  "hidden data".
- It is also ABI-mandated (Itanium C++ ABI, ELF gABI). Symbol metadata of a
  binary is not copyrightable expression.
- According to the log, the new object was already hidden before the look.
  The look only confirmed a linker behavior that the implementer then worked
  around.
- The new `dso-handle.c` shares zero tokens with the original's single line.
  It is built differently: a static object with a hidden alias plus a
  `__cxa_finalize` destructor.
- Black-box execution of the baseline `mc` to compare behavior is ordinary
  clean-room practice.
- No remediation. Keep the disclosure in the provenance record.

## 6. Limitations

- **Training-data exposure.** The implementer is a language model that may
  have seen TinyCC during training. Clean-room isolation of the session
  cannot exclude memorized structure.
  - What the numbers show: there is no literal, renamed or reordered copying
    at the token level. Every file of 150 tokens or more is far below the
    known-copy calibration (norm C8 of 0.49 or less vs 1.0).
  - There are no shared comments, no shared internal identifiers and no
    shared non-mandated strings.
  - Several algorithms are demonstrably different: clz/ctz, the chkstk
    register plan, tgmath selection, the coverage architecture and the
    bt-dll stubs. Several of the new files also diverge from the original
    where the standard or the spec says to, for example tgmath ordering and
    `nexttoward`, float.h targets and the va_arg straddle.
  - What the numbers cannot show: whether a high-level design was recalled
    rather than derived. Manual review found the only design-level parallel
    (the GUI helper) to be spec-induced.
- **Small files.** Under about 100 tokens the metrics can't separate dictated
  code from copied code. stdbool, stdnoreturn and the Windows entry stubs
  score high against independent implementations too. These were judged by
  hand.
- **Tooling heuristics.** Tokenization is heuristic. It cannot handle asm
  comments starting with `;`, or preprocessor-heavy code beyond a lexical
  view. The normalized stream overcounts repeated macro lists (tgmath).
  Comment comparison is lexical, so a paraphrased comment would escape it.
  The manual reading covered that gap.
- **Calibration size.** The calibration set is small: 5 known copies and
  about 12 independent pairs from clang, mingw-w64 and musl. The thresholds
  are indicative, not statistical.
- **Spec authorship.** The spec was written with access to the originals, so
  it is the main channel for structural transfer. Section 4 assesses it, but
  this review cannot see what the spec author omitted or chose.
- **Out of scope.** `tests/test_runtime.py`, `scripts/*`, `docs/*` and
  `src/runtime/include/mc/` were not similarity-checked. They are not
  derived from TinyCC runtime sources. The tests derive from the spec's
  "test ideas".
- **Temporary copies.** `similarity.py` writes renamed copies of five TinyCC
  files to `review/calib/` for the known-copy calibration. Those are
  LGPL-derived scratch files. They were deleted after the run (the script
  recreates them), and they must not be committed to mc.
