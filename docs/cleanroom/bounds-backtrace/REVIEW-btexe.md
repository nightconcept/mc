# Clean-room review, round 2 part A: first-party `bt-exe.o` (`wip/btexe`) vs TinyCC

Reviewer: independent agent, read-only on all repositories (writes only to this
directory). Date: 2026-12-02.

- **Reviewed:** `D:/git/mc-wt/btexe`, branch `wip/btexe` (5 commits on top of
  `dev/0.1.0` 03840e0): `src/runtime/lib/bt-exe.c` and
  `src/runtime/lib/bt/{engine.h,stabs.c,dwarf.c,posix.c,windows.c}`. Also
  looked at the `docs/licensing.md` wording and the new C programs in
  `tests/test_runtime.py`.
- **Originals:** TinyCC as pinned by `build.zig.zon` (`.tinycc` hash
  `N-V-__8AANAIRwCJgwor8QOPYpQqHecFUMqRlyqE1-E7_Eqp`, commit e54ac521):
  `lib/bt-exe.c`, `tccrun.c` (backtrace part L26-73 and L600-1536), the
  `dwarf_read_*` helpers in `tcc.h` (L1865-1911), and `lib/bt-log.c`.
- **Spec and log:** `../spec/{00,40,41,60}`, `../impl-log.md`.
- **Artifacts:**
  - `similarity.py`: stdlib only. Run it as
    `python -I similarity.py > similarity-report.txt`.
  - `similarity-report.txt`: the raw numbers.
  - This file.

No TinyCC-derived file was ever written to disk. The script slices the
originals and builds its renamed calibration copies in memory.

## Verdict

**Approve to merge. Every file is CLEAN. There is no MUST-FIX and no code MINOR.**

The new engine is not a copy, translation or close paraphrase of
`tccrun.c`/`bt-exe.c`. Its token-level similarity to the originals is at the
measured noise floor. Its architecture differs from the original's in every
component: the decoders, the frame walk, the output path, the registry and the
handlers. It also fixes or avoids several defects that a copy would have
carried. The overlaps that remain are all dictated:

- the record layout and entry points that the compiler emits and calls;
- the DWARF and stabs encodings;
- the POSIX, Win32 and ucontext names;
- the output strings and format kept by decision 1;
- the requirement order fixed by the spec.

Two documentation-only notes on the spec are listed under §5 (optional).

## 1. Provenance check of the originals

- **The spec's note is stale.** The spec (00 §1) says it was written from pin
  `08476b73a6e9`, and that `lib/bt-exe.c`/`tccrun.c` are byte-identical in
  all 13 `zig-pkg` copies. The repository has since moved to pin `e54ac521`.
  In that package, the two files differ from the 13 others.
- **The differences:**
  - `bt-exe.c` defines `ONE_SOURCE 0` (1 elsewhere).
  - `tccrun.c` adds a TLS check in the relocation code (~L388).
  - `tccrun.c` adds a Windows `FlushInstructionCache` branch in
    `protect_pages` (~L492-503).
- **The differences don't matter here.** All three are outside the backtrace
  code. I confirmed with `diff` that the header (L1-75) and the whole
  backtrace part (pinned L596-1536 vs older L588-1528) are byte-identical. So
  the spec, the implementer's tests and this review all refer to the same
  backtrace engine. This review compares against the pinned copy.

## 2. Method

### 2.1 Automated

`similarity.py` is adapted from round 1. It uses the same tokenizer and the
same raw and normalized streams (identifiers become `ID`, literals become
`LIT`, keywords and directives are kept). It computes the same metrics:

- k-gram (8, 12) Jaccard and containment;
- winnowing (k 8, window 4);
- maximal common normalized token runs (LCR), with line ranges on both sides
  and raw-identical counts;
- comment phrases of 5 or more words.

It adds the following:

| Section | What it compares |
| --- | --- |
| S1 | Each new file against the original **function ranges** it replaces (for example `dwarf.c` vs `rt_printline_dwarf` L806-1105) |
| S2a | Each new file, and all new files concatenated, against whole `bt-exe.c`, whole `tccrun.c`, the backtrace range, the `tcc.h` readers and `bt-log.c` |
| S2b | Each new file against every original function range (cross pairs) |
| S2c | New files against each other |
| S2d | Comment phrases |
| S2e | Shared string literals |
| S2f | Identifiers shared with the originals that the spec never mentions (leaked internal names) |
| S2g | The new test file against TinyCC's `112_backtrace.c`, `113_btdll.c` and `126_bound_global.c` |
| S3 | Spec 00/40/41/60, tokenized as code, against the originals. Spec prose against original comments (6 or more words) |
| S4 | Calibration (§2.2) |

### 2.2 Calibration

| Comparison | norm C8 | raw C8 | LCR | Meaning |
| --- | --- | --- | --- | --- |
| **Known copy**: original range vs itself, comments stripped and all identifiers renamed (stabs, DWARF, `_tcc_backtrace`, POSIX handler, `__bt_init`/`__bt_exit`) | **1.000** | 0.002-0.019 | whole range (327-1853) | A renamed copy is unmistakable. Raw scores alone don't detect renaming. |
| **Transplant**: new `dwarf.c` plus a renamed copy of only the original opcode loop (L986-1093) | 0.224 | 0.003 | **610** | Copying one ~100-line loop into a 480-line file shows up as a 600-token run and lifts containment by about 10 times. |
| **Transplant**: new `stabs.c` plus the renamed original stab scan loop (L719-793) | 0.342 | 0.001 | **331** | Same, for stabs. |
| **Independent**: Zig std `runLineNumberProgram` (MIT) vs `rt_printline_dwarf` | 0.019 | 0.002 | 0 | Two independent decoders of the same DWARF section. |
| **Independent**: Go `debug/dwarf` LineReader (BSD-3) vs `rt_printline_dwarf` | 0.005 | 0 | 0 | Same. |
| **Independent**: Zig vs Go | 0.014 | 0 | 12 | Same. |
| **Noise floor**: round-1 `coverage.c`, `bt-dll.c`, `atomic-rmw.c` (unrelated first-party C) vs the backtrace range | 0.022-0.072 | ≤0.003 | 0-21 | Unrelated C code reaches about 0.07 containment and an LCR of about 20 by chance (struct field assignments, `fputs`/`fflush`). |
| **Noise floor**: each new file vs the **unrelated** part of `tccrun.c` (L76-599, relocation code) | 0.040-0.058 | ≤0.008 | 13-19 | Same floor, measured with the new files themselves. |

Caveat: Go and Zig are not C, which pushes 4c/4d down. Treat those rows as a
lower bound. The round-1 noise floor and the "unrelated part" floor are
same-language and are the better yardstick.

### 2.3 Manual

I read every function of the six new files side by side with the original
range it replaces, and against the spec paragraph that requires it. For each
overlap I classified the cause:

- **D (dictated):** the compiler's record layout and calls, the DWARF/stabs
  encodings and state-machine semantics, POSIX/Win32/ucontext APIs, output
  strings and format (decision 1), or an order the spec requires.
- **E (expressive):** decomposition, ordering, data structures, local names,
  idioms or comments that could have been written otherwise.

I paid particular attention to the stabs and DWARF decoders and to the frame
walk.

## 3. Results

### 3.1 Numbers (S1: intended pairs)

| New file (tokens) | Original range | raw C8 | norm C8 | norm C12 | winnow | LCR | LCR content |
| --- | --- | --- | --- | --- | --- | --- | --- |
| bt-exe.c (1647) | `_tcc_backtrace`+`rt_error` L1106-1212 | 0.007 | 0.055 | 0.012 | 0.042 | 17 | `vformat(msg, sizeof msg, fmt, ap); lock(); trace(` (D: spec 40 §4.2) |
| bt-exe.c | `bt-exe.c` L10-87 | 0.008 | 0.048 | 0.012 | 0.042 | 20 | weak `__bound_exit_dll(bounds)` call, then lock and list unlink (D: 40 §4.1) |
| bt-exe.c | `rt_get_caller_pc` L1440-1527 | 0.001 | 0.004 | 0 | 0.004 | 0 | none |
| bt/engine.h (530) | `rt_context` L26-73 | 0.000 | 0.044 | 0.033 | 0.050 | 26 | record field list (D: 40 §2 linker layout) |
| bt/engine.h | `tcc.h` `dwarf_read_*` | 0.002 | 0.014 | 0 | 0.013 | 0 | none |
| bt/stabs.c (704) | `rt_printline` L701-804 | 0.000 | 0.053 | 0.012 | 0.048 | 14 | `case N_BINCL: if (depth < MAX) files[depth]` (D: 41 §1.3) |
| bt/dwarf.c (2722) | `rt_printline_dwarf` L806-1105 | 0.001 | 0.022 | 0.003 | 0.014 | 15 | `header_length = take(r, offset_size); if (r` (D: DWARF header) |
| bt/posix.c (944) | `sig_error`+installer L1318-1394 | 0.010 | 0.074 | 0.023 | 0.076 | 22 | `sigemptyset; sigaddset(sig); unblock` (D: 40 §4.5) |
| bt/posix.c | `rt_getcontext` L1214-1316 | 0.028 | 0.043 | 0.020 | 0.045 | 20 | `uc->uc_mcontext.gregs[REG_RBP]; #elif defined(...)` (D: system headers, listed in 40 §4.5) |
| bt/windows.c (921) | `cpu_exception_handler` L1396-1438 | 0.000 | 0.018 | 0.005 | 0.017 | 14 | `exit(255); return CONTINUE_SEARCH; } static void install(void) {` (trivial) |
| bt/windows.c | `bt-exe.c` L10-87 | 0.000 | 0.022 | 0.002 | 0.020 | 13 | a `(char *buf, size_t size, const char *fmt` prototype |

Whole-file and cross-pair results:

- **All new files concatenated** vs the backtrace range: norm C8 0.091, raw
  C8 0.007, LCR 26 (the record layout). The unrelated-code floor is 0.04-0.07.
- **Whole `tccrun.c`** inflates containment because it is a large target:
  new files score 0.11-0.22 against it.
  - The highest, `posix.c` at 0.220, comes from the ucontext `#elif` ladder
    and the sigset calls, all D.
  - The same files score 0.04-0.06 against `tccrun.c`'s unrelated half.
- **No cross pair** exceeds norm C8 0.074 (S2b).
- **The two cross runs ≥16 are normalization artifacts:**
  - `dwarf.c` `row->x = s->x;` lines vs `rc->ip = uc->...` (LCR 24);
  - `windows.c` `_vsnprintf` prototype (LCR 17).
- **Raw containment is ≤0.010 for every pair except `posix.c` vs
  `rt_getcontext` (0.028).** That pair shares real header field names, which
  is dictated.

Other passes:

- **Comment phrases (5 or more words) shared with any original:** none.
- **Shared string literals:**
  - the reason strings (`"invalid memory access"`, `"division by zero"`,
    `"floating point exception"`, `"illegal instruction"`, `"abort() called"`,
    `"stack overflow"`, `"breakpoint/single-step exception:"`);
  - `"???"` and `"\n"`.

  All of them are part of the output format kept by decision 1, and each is
  listed in spec 40 §4.4/§4.5. The format strings `"%s:%d"`, `": %s %s"` and
  `"0x%08llx"` are not reused: the new code assembles lines with its own
  appenders.
- **Leaked identifiers (S2f):** none of TinyCC's internal names appear. The
  shared identifiers are all:
  - libc, POSIX or ucontext names (`sa_sigaction`, `ss_sp`, `SIG_UNBLOCK`,
    `_SC_PAGESIZE`, `sigset_t`, ...);
  - standard types;
  - generic short locals (`buf`, `len`, `addr`, `r`, `t`, `op`).

  Absent from the new code:
  - type and struct names: `rt_context`, `bt_info`, `Stab_Sym`;
  - global and variable names: `g_rc`, `prog_base`, `num_callers`,
    `top_func`, `incl_files`, `incl_index`, `last_pc`, `func_addr`;
  - DWARF decoder names: `filename_table`, `entry_format`,
    `opcode_length`;
  - labels: `abs_pc`, `rel_pc`, `check_pc`, `reset_func`;
  - helper names: `dwarf_ignore_type`, `dwarf_read_*`, `rt_get_caller_pc`,
    `sig_error`, `cpu_exception_handler`;
  - sizes: `INCLUDE_STACK_SIZE`, `FILE_TABLE_SIZE`.
- **Tests (S2g):** the longest overlaps with `112_backtrace.c` are:
  - an AArch64 `mov w0,#42; ret` encoding from a pre-existing round-1 test
    (commit 256b8ce, not in this diff);
  - `int main(int argc, char **argv) {`.

  The two expected lines of `126_bound_global.expect` that the implementer
  saw do not appear in the tests.

### 3.2 Manual side-by-side: per function

Line numbers: new code is cited per file; originals are cited as `tccrun.c` or
`bt-exe.c` line numbers in the pinned copy.

**`bt/stabs.c`: `mcbt_stabs_lookup` L56-155 vs `rt_printline` L701-804.**
This is the closest structural parallel in the submission, so it gets the
most detail.

- **Shared shape:** both make one pass over the entries. Each entry is
  handled in two steps: (1) for address-bearing types, compute the entry's
  address and test the wanted address against the pending line range; (2)
  update the file, function and line state.
- **This shape is D.** Spec 41 §1.3 defines the answer as "the previous
  boundary ... up to the next address-bearing entry". Testing before updating
  is the only correct order for a single pass. Spec 41 §1.1-1.2 dictates:
  - which types carry addresses;
  - that N_SLINE is function-relative inside a function and absolute outside;
  - that an empty N_FUN is relative.
- **Everything expressive differs:**
  - *Control flow.* The original's first switch is a fall-through and `goto`
    lattice (`abs_pc`/`rel_pc`/`check_pc`/`found`, a `case` that falls into a
    label inside another case). The new code computes `at` directly per case
    with ternaries, keeps a `closes` flag (L87-103), and does the test once,
    outside the switch (L105-115).
  - *Case order.* Both switches use different case orders (original update
    switch: FUN, SLINE, BINCL, EINCL, SO, SOL; new: SO, BINCL, EINCL, SOL,
    FUN, SLINE).
  - *File state.* The original keeps an index into a pointer array and copies
    names out at the end. The new code captures the file pointer at mark time
    (`mark_file`, L146-150) and keeps a depth counter that keeps counting past
    the array (L126-130). The original caps the push.
  - *Entry access.* The original uses a `Stab_Sym` struct. The new code
    decodes 12-byte little-endian entries by hand (L80-84) and finds names by
    bounded scans (L37-54) instead of `strchr`/`strlen`.
  - *Range semantics.* The new ranges are half-open, with `addr - 1` for
    return addresses decided in `bt-exe.c`. The original's check is
    inclusive at both ends.
  - *Unattributed code.* The new code refuses to attribute code outside a
    function (L107-108). The original falls through to `found` with empty
    names.
  - *SOL at depth 0.* The new code handles it (L135-140). The original
    ignores it.
  - *Directory entries.* The new code detects them with a helper; the
    original uses an inline `len > 0 && str[len-1] != '/'`.
- The S1 runs (`case BINCL: if (depth < MAX) files[depth]`,
  `case EINCL: if (depth > 1) --depth`) are one-line encodings of spec 41
  §1.3's "N_BINCL pushes; N_EINCL pops but never removes the unit's main
  file". They are D.
- **Verdict: CLEAN.**

**`bt/dwarf.c` (all) vs `rt_printline_dwarf` L806-1105 and `tcc.h` L1865-1911.**
This file is a different design throughout.

- **Decomposition.**
  - *Original:* one 300-line function with fixed tables
    (`entry_format[256]`, `filename_table[512]`), a skip macro, header
    parsing inline, and a `check_pc` label inside the special-opcode branch
    that other cases jump into.
  - *New:* a unit descriptor (L58-76), form skipping (L79-127), entry
    skipping (L130-147), a header reader (L151-218), lazy file-name lookup
    from the raw header (L222-272), a state/row model with open/close helpers
    (L275-329), an interpreter (L331-452) and a unit walker (L454-484).
- **Matching model.**
  - *Original:* tests on every address advance (`pc >= wanted && wanted >=
    last_pc`) and uses the line before the advance.
  - *New:* the standard DWARF row model. It keeps the pending row and closes
    it when the next row is emitted or at `end_sequence`.
- **Differences a copy would not show:**
  - The original skips `header_length` without reading it (`ln += length`)
    and finds the program by parsing sequentially. The new code reads
    `header_length` and uses it to locate the program (L161-164), then
    checks consistency (L217).
  - The original's skip macro advances `DW_FORM_data4` by **3** bytes (a
    defect). The new `mcbt_dw_skip_form` advances 4 and supports more forms
    (`flag`, `sdata`, `string`, `strp`, `block*`).
  - The original requires `DW_FORM_line_strp` for v5 directory paths and
    stores directories nowhere. The new code skips directory entries
    generically.
  - The new code renames the pending row when tcc's 0xfe marker follows the
    function's first row (L384-394). The implementer found this by probing
    compiler output. The original has no such logic because of its
    different matching model.
  - The new code validates `line_range`/`opcode_base` ≠ 0 (L173), handles
    `max_ops == 0` (L167) and rejects reserved `unit_length` values (L472).
  - `DW_LNE_define_file` names go into a 16-entry side array. The original
    appends them to its 512-entry table.
- **Dictated overlap:**
  - the header field order (DWARF §6.2.4);
  - the opcode numbers and their semantics;
  - the VLIW `op_index` formula (DWARF §6.2.5.1, in a helper at L304-313
    instead of the original's four inline copies);
  - `(255 - opcode_base) / line_range` for `const_add_pc`;
  - the 64-bit `0xffffffff` escape;
  - 0xFE as tcc's function marker (compiler contract, 41 §2.3);
  - the Mach-O `+ base` on `set_address` (41 §2.3).
- **Verdict: CLEAN.**

**`bt/engine.h` vs `rt_context` L26-73 and `tcc.h` readers.**

- The record struct (L15-28) has the same field order and widths as the
  original. That layout is fixed by the linker (40 §2). Every field name
  differs (`lines/lines_end/strings/elf_symtab/.../base/bounds/top/next/
  callers/format`).
- The original has a union of stabs and DWARF names. The new struct has one
  neutral set of names.
- The reader is the implementer's own design: a sticky-error bounded reader
  (L41-116). The original uses macros plus a pointer-to-pointer ULEB reader
  with a fixed iteration cap.
- The ULEB/SLEB algorithm is the textbook one (DWARF §7.6 and Appendix C).
- **Verdict: CLEAN.**

**`bt-exe.c` vs `_tcc_backtrace` L1106-1201, `rt_get_caller_pc` L1440-1527, `bt-exe.c` L14-87.**

- **Parsing `^token^` and `\001` (L254-272).** The behavior is D (40 §4.2).
  The original copies the token unbounded into `skip[40]`. The new code
  bounds the copy and treats an empty token as no skip.
- **Formatting before locking (L274-278).** Same order as the original. The
  new code does it for a stated reason: a bad argument should fault as a
  user fault. It is a natural choice and a single line, so it is not
  protectable.
- **Walk (L171-230).**
  - *Original:* restarts from the top of the chain for every level
    (`rt_get_caller_pc(level)` loops `--level` from `rc->fp`, giving
    quadratic work) and has four per-architecture copies.
  - *New:* one iterative loop that carries `pc`/`fp`/`newer`. It adds
    alignment, monotonic and readability checks (L222-227).
  - The reads `[fp+0]` and `[fp+8]` and the 0x1000 floor are D (psABI and
    AAPCS64; 40 §4.3).
- **Module lookup (L137-150).** Each module's own format is used (the spec's
  recommended change). The original picks one decoder from the first record
  and has an ELF-symtab fallback, which the new code drops (40 §2: those
  fields are 0 in executables).
- **Output (L183-213).** The new code builds each line with its own bounded
  appenders and `put_hex`/`put_decimal` (L69-115), then writes it with one
  `fputs`. The original issues several `rt_printf` calls with printf
  formats. The bytes match because 40 §4.4 dictates them.
- **Stop condition.**
  - The new `mcbt_is_top` runs even for skipped frames and adds the Windows
    entry names (decision 8).
  - In the original, skipped frames `continue` past the top check.
  - The new code returns after the first line in one-line mode; the
    original breaks before the newline. Same bytes.
- **`__bt_init` (L283-308).**
  - The step order (bounds init, then base fix-up, then registration, then
    handlers for the executable) is D (40 §4.1, "in this order", justified
    by `sigaction` interposition).
  - New: duplicate-registration guard, remembering the executable, and
    setting `top` before taking the lock.
- **`__bt_exit` (L310-328).** It uses the standard pointer-to-pointer unlink
  idiom, as the original does. This is a generic C idiom (scènes à faire)
  expressed differently: `link = &(*link)->next` vs a comma expression in
  the loop condition. New: clearing `next` and forgetting the executable.
- **Weak declarations (L30-32).** `main`, `__bound_init` and
  `__bound_exit_dll` are ABI names (40 §3.3). The original declares them
  inside function bodies; the new code declares them at file scope before
  any header, for a documented glibc reason.
- **Verdict: CLEAN.**

**`bt/posix.c` vs `sig_error`/`set_exception_handler` L1318-1394 and `rt_getcontext` L1226-1316.**

- **Reason table (L113-136).** The strings and the `si_code` test are D
  (40 §4.5 table). The case order follows the spec's table (SEGV before
  BUS), not the original's (BUS before SEGV).
  - The new code uses a ternary where the original uses a nested switch.
  - The new code builds `caught signal N` without printf.
- **Unblock and `exit(255)` (L141-145).** D (40 §4.5). The new code uses
  `pthread_sigmask`; the original uses `sigprocmask`.
- **Installer (L152-175).** It loops over a constant array instead of five
  calls. The signal order FPE, ILL, SEGV, BUS, ABRT matches the original,
  but it is also the order in which spec 40 §4.5 lists them. It has no
  functional meaning.
  - `memset` of `sa` is new.
  - `SA_ONSTACK` with a 64 KiB static alternate stack, installed only if
    none exists, is new (decision 7). The original has a disabled
    `#if 0` variant with a different design.
- **Context extraction (L85-103).** It covers only the four mc targets, with
  an `#error` fallback. The original covers about 20 OS/arch combinations,
  ordered by architecture first. The field names are D (system headers,
  enumerated in 40 §4.5).
- **Implementer's own design:**
  - the lock with a holder id and the `_exit(255)` guard on re-entry
    (L21-41);
  - `mincore`-based frame readability (L65-82).
- **Verdict: CLEAN.**

**`bt/windows.c` vs `cpu_exception_handler` L1399-1436 and `bt_init_pe_prog_base` (bt-exe.c L14-27).**

- **Declarations.** The Win32 structs and prototypes (L13-61) are written
  from the documented x64 layouts. The original includes `<windows.h>`.
- **Base fix-up (L110-119).** It implements the formula in 40 §2.1 and
  queries the record's own address, as that section requires. The
  arithmetic and the two early returns are the same as the original's, but
  the spec states them as a functional requirement: a math formula plus one
  API call. Under merger there is no other way to express this short
  requirement.
- **Handler (L150-193).**
  - Breakpoint and single-step are handled first.
  - The new code adds a severity filter (decision 2) and a lock re-entry
    guard.
  - The switch order (AV, stack overflow, /0, default) is the spec table's
    order.
  - The new code builds `caught exception %08x` with `put_hex`.
  - `exit(255)` and the `[Rsp]` return address for breakpoints are D
    (40 §4.5).
- **New in this file:** the SRW lock, `VirtualQuery` readability, entry-name
  matching and `SetThreadStackGuarantee`.
- **Verdict: CLEAN.**

### 3.3 Per-file table

| File | Lines | Replaces (orig lines) | norm C8 (intended) | LCR | Verdict | Evidence |
| --- | --- | --- | --- | --- | --- | --- |
| `src/runtime/lib/bt-exe.c` | 328 | `tccrun.c` 1106-1212, 1440-1527, 659-699; `lib/bt-exe.c` 10-87 | 0.055 / 0.048 / 0.004 / 0.016 | 20 | **CLEAN** | §3.2: different walk, output path and registry. Overlaps are entry-point contracts and spec-ordered steps. |
| `src/runtime/lib/bt/engine.h` | 118 | `tccrun.c` 26-73; `tcc.h` 1865-1911 | 0.044 / 0.014 | 26 | **CLEAN** | Layout is dictated by the linker. Names and reader design are new. |
| `src/runtime/lib/bt/stabs.c` | 155 | `tccrun.c` 701-804 | 0.053 | 14 | **CLEAN** | The two-step per-entry scan is dictated by 41 §1.3. Control flow, state, names and order differ. |
| `src/runtime/lib/bt/dwarf.c` | 484 | `tccrun.c` 806-1105; `tcc.h` 1865-1911 | 0.022 / 0.003 | 15 | **CLEAN** | Row model, lazy file lookup, header_length use. Avoids the original's data4 defect. |
| `src/runtime/lib/bt/posix.c` | 174 | `tccrun.c` 1214-1394 | 0.074 / 0.043 | 22 | **CLEAN** | API, ucontext and message strings are dictated. Lock, alternate stack and `mincore` are new. |
| `src/runtime/lib/bt/windows.c` | 203 | `tccrun.c` 1396-1438; `lib/bt-exe.c` 14-27 | 0.018 / 0.022 | 14 | **CLEAN** | Hand-written Win32 declarations, severity filter and SRW lock. The base formula is a spec requirement (merger). |

Not runtime code, reviewed for completeness:

- `tests/test_runtime.py`: the new C programs were written by the
  implementer. They contain no TinyCC test code or expected text.
- `docs/licensing.md`: the statement that the engine was "written from a
  specification by an implementer who did not see TinyCC's sources" is
  consistent with the evidence. CLEAN.

## 4. Remediation list

None required.

## 5. Spec audit (00, 40, 41; 60 briefly)

**Transcribed code.** None.

- S3 finds no raw 8-gram shared with any original, and no normalized run
  longer than 12 tokens.
- The only runs are:
  - the public prototype `int _tcc_backtrace(void *frame, const char *fmt,
    va_list ap)` (ABI, 40 §3.1);
  - test-idea one-liners in 60 (`signal(SIGPIPE, SIG_IGN); raise(SIGPIPE);`)
    that match only after normalization.
- No spec prose phrase of 6 or more words matches an original comment.
- The spec tables state the struct layout (40 §2) as offsets and contents.
  They are not C, and they don't reuse the original's field names or its
  comments ("tccelf.c:tcc_add_btstub() wants these in that order").

**Original identifiers.** The spec names only these:

- dictated ones: `__rt_info` (the symbol the linker emits), `__bt_init`,
  `__bt_exit`, `_tcc_backtrace`, `__bound_init`, `__bound_exit_dll`;
- standard ones: `DW_LNE_hi_user`, DWARF, stab, POSIX and Win32 names;
- the `ONE_SOURCE` macro, in a provenance remark.

It doesn't use any internal identifier: `rt_*`, `bt_info`, `g_rc`,
`prog_base`, `num_callers`, `incl_*` and the label names are all absent
(grep confirmed).

**Paraphrase.** The spec describes behavior, contracts and data, not the
original's code organization.

- The stabs (41 §1.3) and DWARF (41 §2.4) matching rules are given as
  semantics (inclusive ranges, "line before that opcode's own line advance",
  restated in row terms). They don't follow the original's control flow:
  there are no gotos, no two-switch layout and no table arrays.
- The frame walk is described by the ABI.
- The output format and messages are kept by decision 1.

**Original internals mentioned (ideas or numbers, not expression).**

- 40 §2.1 states the Windows base fix-up as a formula and says to query the
  record's own address. This is a functional requirement of the compiler's
  32-bit stab values, and the implementer needed it. Acceptable.
- 40 §4.1 gives the order of `__bt_init`'s steps. It is functionally
  justified. Acceptable.
- Buffer sizes are stated as compatibility minimums: 39-byte skip token,
  200-byte message, 99-byte names. Acceptable. The implementer chose
  63/511/255.
- Optional (spec hygiene for future rounds): three other mentions give
  design detail that isn't needed:
  - "the original kept a list with newest first" (40 §4.1);
  - "the original used it as a list link" (40 §2);
  - "the original keeps at most 512 file entries per unit" (41 §2.4).

  They don't affect this code. The implementer used an intrusive list (which
  40 §2 allows) and a different file-table design.

**Doc fix (optional).** 00 §1's provenance paragraph names the old pin and
hash and says the files are identical in all 13 copies. Update it to say that
pin e54ac521 (`N-V-__8AANAIRw...`) differs only outside the backtrace code
(§1 of this review).

**Spec 60.** A behavioral test matrix with no code from the originals.

## 6. Access statement assessment (`impl-log.md`)

**Declared inputs.** The spec, mc's first-party code, round-1 docs and specs,
and public standards and APIs recalled from knowledge (no web fetches). The
implementer declares that it did not open any TinyCC source, header, test,
Makefile or document, and did not run `readelf`, `objdump` or `nm` on any
object. The evidence is consistent with this:

- there are no TinyCC identifiers, comments or format strings;
- the architecture differs in every component;
- the original's defects are absent (data4 = 3, the unbounded skip copy, the
  quadratic walk, ignoring `header_length`, the deadlock on a nested fault);
- the memorable features of `tccrun.c` (goto lattice, `dwarf_ignore_type`,
  `entry_format`/`filename_table`, per-architecture `rt_get_caller_pc`) are
  all absent. This matters because the original is widely mirrored and might
  be recalled from training data.

**Black-box steps.**

1. **Running a baseline executable that contains the original `bt-exe.o`.**
   This is the black-box comparison that spec 60 §1 prescribes. It observes
   only behavior, which is not protected expression. *Immaterial.*
2. **Reading the section table and stab entry 0 of its own `-bt` probe
   executable.** That object was compiled without debug info, so it adds no
   stabs of its own. The section headers and the stab header entry come from
   the linker and the compiler: they describe the data contract (40 §2,
   41 §1.1), not the runtime's code. The finding ("entry 0 is all zero, so
   string reads cannot be bounded") is a fact about the format. Dumping the
   stabs and DWARF of its own probe programs is interface discovery on
   compiler output. It produced independent design choices, such as the
   row-rename for the 0xFE marker. *Immaterial and legitimate.*
3. **Seeing the two expected-output lines of `126_bound_global.expect`** in
   a test-failure diff. This is program output: an output format the spec
   already dictates. It doesn't appear in the code or tests and doesn't
   concern the engine's code. *Immaterial.*

**Disclosures.** The implementer discloses the untested platforms (macOS,
Linux arm64) and its interpretation choices (the 0xC severity filter, the
empty skip token, `strp` paths). These are functional choices, not provenance
issues.

**Conclusion.** The access statement is credible and complete for the
purposes of this review. No breach affects the verdict.

## 7. Limitations

- Line-range slicing of the originals is by hand. The ranges are listed in
  `similarity.py` and cover every backtrace function.
- The tokenizer is C-oriented. The Go and Zig calibration decoders are
  therefore scored across languages, which understates their similarity
  (§2.2). No independent C DWARF line decoder was found on this machine.
  The same-language noise floors are the main yardstick.
- The metrics detect copied token sequences and renamed copies (the
  calibration shows both clearly). They don't detect a reimplementation of
  the same algorithm in a different syntax. That question was answered by
  the manual review (§3.2), which found different algorithms and data
  structures, except where the standard or the spec fixes them.
- Whether the implementer (a language model) recalled training data can't
  be proven either way. The absence of every distinctive feature and defect
  of the original is the best available evidence.
- I didn't build or run the code. This review is about provenance, not
  correctness.
