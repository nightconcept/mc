# Clean-room review, round 3: first-party `bcheck.o` (`wip/bcheck`) vs TinyCC

Reviewer: independent agent, read-only on all repositories (writes only to this
directory). Date: 2026-12-02.

- **Reviewed:** `D:/git/mc-wt/bcheck`, branch `wip/bcheck`, HEAD 87a8c30
  (on `dev/0.1.0` 66a8856):
  - `src/runtime/lib/bcheck.c`;
  - `src/runtime/lib/bcheck/{map,heap,strings,posix,windows}.c`;
  - the 2-name change to `src/runtime/lib/win32/bt-dll.c`;
  - the new C programs and harness changes in `tests/test_runtime.py` and
    `tests/test_legacy.py`;
  - for wording only: `scripts/build.py`, `scripts/notices.py` and the docs.
- **Original:** TinyCC `lib/bcheck.c` (2266 lines), as pinned by
  `build.zig.zon` (`.tinycc` hash `N-V-__8AANAIRwCJgwor8QOPYpQqHecFUMqRlyqE1-E7_Eqp`,
  commit e54ac521). For the bt-dll change, `lib/bt-dll.c`. For the tests,
  TinyCC's `tests/boundtest.c`, `tests2/112-117,121,122,126,132` and their
  `.expect` files.
- **Spec and log:** `../spec/{00,50,51,52,60}` (40 and 41 for context),
  `../impl-log.md`.
- **Artifacts in this directory:**
  - `similarity.py`: stdlib only. Run it as
    `python -I similarity.py > similarity-report.txt`.
  - `similarity-report.txt`: the raw numbers (sections S1-S4 below).
  - This file.

No TinyCC-derived text was written to disk. The script slices the original
and builds its renamed and transplanted calibration copies in memory.

## Verdict

**Approve to merge. Every file is CLEAN. There is no MUST-FIX and no MINOR.**

The new checker is not a copy, translation or close paraphrase of
`lib/bcheck.c`.

- **Similarity is at the noise floor.** Measured against the original
  function each file replaces, normalized 8-gram containment is between
  0.002 and 0.130. Raw-token containment is at most 0.020.
- **A one-function paste would show.** Pasting a single renamed original
  function into a new file raises the longest common run from 17-20 tokens
  to 163-293, and roughly doubles or triples the containment.
- **The highest-risk part is independently designed.** That part is the
  region map. The original uses Sleator's top-down splay tree with
  `splay`/`splay_end`/`splay_insert`/`splay_delete`. The new map is an
  iterative AVL tree. It also has an address-ordered neighbour chain, a
  lookup hint, a slab record pool and a per-thread lookup cache invalidated
  by an epoch counter. None of this appears in the original.
  - The new map is closer to musl's independent AVL `tsearch` (normalized
    C8 0.077, LCR 28) than to the original splay code (C8 0.032, LCR 17).
- **The heap hooks, string wrappers, init/exit and signal/thread layer
  differ in decomposition, control flow and naming.** What overlaps is
  dictated:
  - the `__bound_*` prototypes and interposed libc names (spec 50);
  - the report strings and labels (decision 1, spec 52);
  - the poison value -2;
  - the size+1 over-allocation and 16-byte VLA rounding;
  - the `{routine, arg, mask}` thread start record (spec 51 §8);
  - the ctype table extents (51 §5.4);
  - libc, POSIX and Win32 APIs.

## 1. Provenance of the original

- **The pinned copy differs from the other 12 `zig-pkg` copies.** The pinned
  `lib/bcheck.c` (sha1 3ab948cb...) differs from the other 12 (sha1
  68d7d60a..., identical to each other) in two places, 11 diff lines:
  - `FASTCALL` is defined only under `__i386__`;
  - the TLS-variable configuration is forced off (`#if 0`, "TLS never
    supported with -run").
- **The difference doesn't matter here.** Both are configuration macros,
  and the new code uses neither construct. This review compares against
  the pinned copy.
- **The spec's provenance note is stale.** Spec 00 §1 still names pin
  08476b73a6e9 and calls `bcheck.c` "byte-identical in all 13 copies". The
  same staleness was noted in round 2 (doc-only note N1 below).

## 2. Method

### 2.1 Automated (`similarity.py`)

The script is adapted from round 2. It uses the same tokenizer and the same
raw and normalized streams (identifiers become `ID`, literals become `LIT`,
keywords and directives are kept). It computes the same metrics:

- k-gram (8, 12) Jaccard and containment;
- winnowing (k 8, window 4);
- maximal common normalized token runs (LCR), with line ranges on both sides
  and raw-identical counts;
- shared comment phrases of 5 or more words.

The original is split into 20 function ranges. The splay tree is
L2023-2266.

| Section | Content |
| --- | --- |
| S1 | Each new file vs the original ranges it replaces |
| S2a | Each new file, and all of them concatenated, vs whole `bcheck.c`; `bt-dll.c` vs TinyCC `lib/bt-dll.c` |
| S2b | Every new file vs every range (flags normC8 ≥ 0.10 or LCR ≥ 16) |
| S2c | New vs new |
| S2d | Comment phrases |
| S2e | Shared string literals, and original format-string fragments found inside new literals |
| S2f | Leaked identifiers: (i) a hand-built list of 119 `bcheck.c` internal names (statics, macros, typedefs, node fields such as `is_invalid`, `tree_free_list`, `alloca_list`, `*_redir`, `no_checking`, `use_sem`, `splay*`, `TCC_TYPE_*`, `INVALID_POINTER`, ...); (ii) every identifier shared with `bcheck.c` that the spec never mentions; (iii) a case-insensitive substring search for the most distinctive names, comments included |
| S2g | The C programs embedded in `test_runtime.py` vs TinyCC's bound tests, plus a search for `.expect` lines copied verbatim |
| S3 | Spec 00/50/51/52/60 vs `bcheck.c`: code runs, prose phrases of 6 or more words, and internal names mentioned |
| S4 | Calibration (2.2) |

### 2.2 Calibration (S4)

| Control | normC8 | normC12 | LCR |
| --- | --- | --- | --- |
| Known copy: each range renamed and comment-stripped (splay, heap, str*, signal, setjmp, init, whole file) | 1.000 | 1.000 | = length (491-13154) |
| Partial paste: `map.c` + renamed `splay()` vs splay range | 0.127 (from 0.032) | 0.108 (from 0.004) | 293 (from 17) |
| Partial paste: `map.c` + renamed `splay_insert()` | 0.118 | 0.095 | 228 |
| Partial paste: `strings.c` + renamed `__bound_strncat` vs str* | 0.287 (from 0.130) | 0.193 (from 0.040) | 163 (from 18) |
| Partial paste: `heap.c` + renamed `free()` vs malloc..calloc | 0.208 (from 0.080) | 0.142 (from 0.010) | 230 (from 18) |
| Partial paste: `posix.c` + renamed `sigaction()` vs signal/sigaction | 0.093 (from 0.037) | 0.071 (from 0.010) | 225 (from 20) |
| Independent: musl AVL `tsearch`+`tdelete` (MIT) vs original splay | 0.035 | 0.008 | 19 |
| Independent: mingw `tsearch` (public domain BST) vs original splay | 0.073 | 0.010 | 13 |
| Independent: ThreadSanitizer POSIX interceptors (Apache-2.0) containing the original's malloc/signal/pthread_create/fork ranges | 0.18-0.41 | 0.00-0.14 | 13-21 |
| Noise floor: unrelated mc C (`coverage.c`, `bt-log.c`, `atomic-rmw.c`, `runmain.c`, `bt-exe.c`, `bt/*.c`) vs whole `bcheck.c` | 0.075-0.253 | 0.000-0.051 | 0-30 |
| Original's ARM EABI wrappers (L1790-1841, which the new code does not implement) vs new `strings.c` | 0.096 | 0.036 | 20 |

How to read these numbers:

- **Whole-file containment is inflated.** Containment against the whole
  13154-token file rises for small or wrapper-shaped files: `bt-log.c` (259
  tokens) scores 0.253. So whole-file C8 alone doesn't discriminate.
- **The discriminating signals:**
  - normalized C12;
  - LCR with its raw-identical count;
  - and above all how far one pasted function moves both.
- **Each pasted function was 17-49 source lines.** Every paste produced an
  LCR above 160 and at least doubled C12. The real files have no run above
  39 tokens except dictated prototype lists.
- **The wrapper shape alone scores about 0.10.** The EABI row shows that
  shape: an `ID ( ID , ID , LIT ) ;` check sequence that ends in the libc
  call. Code that was never reimplemented scores 0.096 against `strings.c`.

### 2.3 Manual

I read the whole original and the whole new code, side by side, function by
function. For each element I separated what is DICTATED from what is
EXPRESSIVE:

- **DICTATED:**
  - compiler, host and user entry points with their argument contracts;
  - `.bounds`/`.lbounds` layouts;
  - libc, POSIX and Win32 APIs;
  - the report format kept by decision 1;
  - behaviour the spec states as a requirement.
- **EXPRESSIVE:**
  - decomposition, data structures, control-flow idioms and ordering;
  - names, comments and non-required constants.

## 3. Results

### 3.1 Automated highlights

**S1/S2b (pairs).**

- **Range of scores.** Normalized C8 runs from 0.002 (`posix.c` vs `fork`)
  to 0.130 (`strings.c` vs str*). Raw C8 is at most 0.020. normC12 is at
  most 0.047. All of these are at or below the controls.
- **The 10 longest runs.** Each was inspected, and every one is dictated:
  - **LCR 146, 94, 83, 80, 70, 67, 57, 56** (`bcheck.c` L53-80 vs original
    L270-318): the `__bound_*` prototype block. The names and prototypes
    come from spec 50 §2. The order follows spec 50's own table and
    sections, not the original's declaration order:
    - the new block is ptr checks, then local new/delete, new_region,
      setjmp/longjmp, then memcpy, memmove, memset, memcmp, ...;
    - the original's is ptr checks, then local new/delete, init/exit,
      mmap, then new_region, setjmp, longjmp, then memcpy, memcmp,
      memmove, memset, ....

    The common tail strlen..strdup is the order of spec 50's table, which
    is also the original's order.
  - **LCR 39 and 36** (`posix.c` L17-22): the run of
    `#include <ctype.h> <dlfcn.h> <errno.h> <pthread.h> <signal.h> <sys/...>`.
    It is alphabetical in the new file. The bt-exe noise row shows the same
    kind of include-list run (30).
  - **LCR 32 and 27** (`posix.c` L335, L654): the `pthread_create`
    prototype.
  - **LCR 27** (`bcheck.c` L602-607): the instantiation list
    `X(1) X(2) X(4) X(8) X(12) X(16)`. The sizes are dictated (50 §2.1).
    Generating six same-shaped functions with a `##` macro is the standard
    C idiom. The macro bodies share nothing: the new one is a 4-line
    delegation to `bc_check_access`, the original's a 45-line inline
    splay lookup.
  - **LCR 24** (`heap.c` L336-347): the `__bound_mmap` prototype and the
    `mmap(addr, len, prot, flags, fd, offset)` call.
  - **LCR 22** (`bcheck.c` L121-124): `bc_kind_names`. The kind words and
    their order are the allocation-kind list of spec 52 §5. The new table
    also holds `global`, `local`, `alloca`, `args`, `mmap` and `libc`,
    which the original's `alloc_type[]` lacks. Its index enum is
    unrelated.
  - **LCR 18** (`heap.c` L40-42 vs L1580-1582): `ring[next] = p;
    next = (next + 1) % SIZE;`. This is the canonical ring-buffer step, and
    the "most recent frees" quarantine is specified in 51 §4.3. The new
    ring keeps a count, flushes oldest-first, holds 256 entries rather than
    100, and stores addresses, not pointers.
  - **LCR 18-20** (`strings.c`): wrapper prototypes plus `BC_HERE ( at`.
    Only the prototype part matches.
  - **LCR 17** (`map.c` L338-341): `r->lo = lo; r->len = len; r->kind =`,
    a record fill. The original's L2217-2219 is `new->start = addr;
    new->size = size; new->type = ...`. It matches only after
    normalization.
- **No run anywhere** reproduces original control flow beyond trivial
  statements.

**S2d (comment phrases).**

- **One 5-word hit**, "is not in the tree":
  - new `map.c` L135: "Insert a record whose start is not in the tree yet";
  - original L2023-2059, inside the quoted Sleator splay header.
- **It is generic English.** The independent controls produce chance hits
  of the same size: TSan's "before the new thread starts" against
  `posix.c`, and `bt-exe.c`'s "the frame pointer of the" against the
  original.
- **No 6-word phrase** is shared anywhere.

**S2e (strings).**

- **Every shared literal is dictated:**
  - the message fragments of spec 52 §3 (`is outside of the region`,
    `invalid pointer `, `, size 0x`, `overlapping regions `,
    `freeing invalid region`);
  - the 27 range-check labels of 52 §3;
  - libc function names, used as `dlsym` keys and in trace output.
- **No internal debug format was reused.** None of the original's
  `dprintf` formats, `"%s, %s(): ..."` strings, statistic names
  (`bound_*_count`), its `"%s found size %lu"` heap line or its `FATAL`
  reasons appear.

**S2f (identifiers).**

- **(i) Internal names:** 0 of the 119 original internal names occur in any
  new file.
- **(iii) Distinctive substrings:** 0 hits for `splay`, `alloca_list`,
  `jmp_list`, `free_reuse`, `no_checking`, `is_invalid`, `initial_pool`,
  `_redir`, `use_sem` and `tree_free`, comments included.
- **(ii) Shared names the spec never mentions:** only the following, all
  harmless:
  - libc, POSIX and platform names: `SIG_ERR`, `SIG_SETMASK`,
    `pthread_*`, `sa_flags`, `sa_handler`, `sa_sigaction`, `sigfillset`,
    `sigset_t`, `getenv`, `__builtin_return_address`, `__GLIBC__`,
    `_WIN32`, `__APPLE__`, `__linux__`, and header names;
  - the `mmap` parameter names `addr`, `prot` and `fd`;
  - the generic one-letter or short names `t`, `l`, `y`, `act`, `arg`,
    `attr` and `fmt`.

**S2g (tests).**

- **The embedded programs score at the noise floor** against every TinyCC
  bound test: `BCX_C`, `BC_LIB_C`, `BC_HOST_C` and `BC_WMAIN_C` all have
  normC8 ≤ 0.08 except one row.
- **That row is `BC_HOST_C` vs `boundtest.c` (0.180).** It is a 272-token
  program, scored by containment against a 1155-token file. Its runs are
  `for (round = 0; round < 2; round++)` against unrelated
  `for (i = 0; ...)` loops: a normalization artifact.
- **The longest runs are generic code:** `#include` lists, `int main(int
  argc, char **argv) {`, and `malloc(..); memset(p, 0, 11)`.
- **No `.expect` line** of 20 or more characters appears verbatim in
  `test_runtime.py`.

### 3.2 Manual side-by-side, by component

| Component | Original (bcheck.c) | New | Dictated overlap | Assessment |
| --- | --- | --- | --- | --- |
| Region map | One global splay tree (`Tree`: left/right, start, size, type, is_invalid); Sleator top-down `splay` and `splay_end` with `compare*` macros, link-left/right/assemble; insert splits at the root; delete splays the left subtree; node recycling through `left` (L2023-2266) | AVL (`kid[2]`, `height`), single-rotation helper `bc_rotate(r, down)` plus `bc_rebalance` (double rotation as two singles); iterative insert with an explicit path stack and early stop; recursive delete with in-order successor; address-ordered `prev`/`next` chain; `bc_floor` with a two-step hint; slab pool; epoch (map.c L18-383) | Lookup rule ("containing, else one past the end") is 51 §2. Record fields lo/len/kind/freed are the spec's region model | Independent design. Closer to the musl AVL control than to the original. The free list through a child pointer (`kid[0]` vs `left`) is a stock intrusive-free-list idiom. **CLEAN** |
| Pointer checks | Inline splay lookup in `__bound_ptr_add` and a 45-line `BOUND_PTR_INDIR` macro body; global lock around everything; `addr <= size` then `addr + offset + dsize > size` (L518-621) | Per-thread 4-entry cache macro, `bc_find` (cache, then lock, then `bc_floor`), `q - lo <= len` / `d < len && len - d >= size`; frame capture via `BC_HERE` for reports (bcheck.c L274-607) | Poison −2, end-inclusive add rule, never-fatal return rule (51 §3, 52 §4) | **CLEAN** |
| Locals / alloca / VLA | `__bound_local_delete` walks `alloca_list` and `jmp_list` by `fp`; `__bound_new_region` scans `alloca_list` for an overlapping same-`fp` block with `(size + align) & -align` (L640-800) | No alloca list. Blocks are regions with a `frame` field. Local delete removes `[own frame, fp)` by address range from the ordered chain. Insert runs `bc_sweep_stack` (stale stack regions plus same-frame extent overlap) (bcheck.c L613-693, map.c L284-373) | Caller frame = `__builtin_frame_address(1)` (50 §2.2); extent = size+1 rounded to 16 (51 §6.2) | Different algorithm. **CLEAN** |
| setjmp / longjmp | Global `jmp_list` with tid; `__bound_long_jump` deletes newer same-tid records, then repeatedly searches the tree for nodes in `[start_fp, end_fp]` and cross-deletes the alloca list (L802-927) | Per-thread newest-first list in thread state; setjmp moves a record to the front; unwind pops newer records, restores the handler depth, then one `bc_remove_range(here, mark, LOCAL\|BLOCK)` (bcheck.c L628-771) | Record contents and unwind range are 51 §7; `__builtin_frame_address(0)` as "just below the caller's frame" is the only way to get it in tcc | **CLEAN** |
| Heap hooks | `#if MALLOC_REDIR` dual-named functions (`malloc`/`__bound_malloc` with a `caller` parameter); per-function bodies; bootstrap 256-byte bump pool tested by `malloc_redir == NULL`; `free` splays, checks `is_invalid`, memset 0x5a, 100-entry ring; `realloc` with `size==0` → free (L1466-1670) | One `bc_allocate(n, kind, align)` and `bc_allocate_zeroed` with an overflow check; `bc_release` (quarantine, double free, interior/local pointer, unchecked-thread and re-entry handling); `bc_resize` (bootstrap, freed and interior cases); platform `bc_real_*` layer; 8 KiB pool with size headers; 256-entry counted ring (heap.c, posix.c L99-196, windows.c L29-71) | size+1 (51 §4.1), poison byte 0x5A and quarantine (51 §4.3, value given by spec), `malloc(0)` = 1 byte (decision 4), realloc n==0 (51 §4.1), entry names (50 §2.5/2.7) | Restructured and extended beyond the original. **CLEAN** |
| String/memory wrappers | Hand loops (`while (*p++)`, `(ssize_t)--n == -1`) and `__bound_check` through `__bound_ptr_add`; `check_overlap` with two half-open cases (L1707-1997) | libc `strlen` plus helpers `bc_length_upto`, `bc_taken`, `bc_compared`; `bc_check_range` on a region snapshot; single-expression disjointness test; added strncpy-padding and strncat-terminator checks (strings.c) | Labels, check order, spans and overlap semantics (52 §3, §4) | Expression differs throughout. **CLEAN** |
| Init / env / exit | `__bound_init` does everything: TLS key, five `getenv`s, `INIT_SEM`, inline `dlsym` sequence with `dprintf`, `/proc/self/comm` and `/proc/self/maps` dlopen detection, ctype/errno, static table under a `goto add_bounds`; exit prints `%s found size %lu` and 33 `fprintf` statistics lines (L933-1298) | Phase enum (`NONE/BOOTING/READY/DONE`); `bc_env` builds `TCC_`/`MC_` names; `bc_resolve` helper (RTLD_NEXT then RTLD_DEFAULT, rejecting itself); no /proc probing; `bc_add_ctype_table` helper; in-order `bc_each` leak listing in mc's format; table-driven statistics (bcheck.c L780-951, posix.c L323-420) | Env var names, ctype cell plus table −128..255 (51 §5.4), errno, `__libc_freeres` (51 §5.2), RTLD handle choice (50 §2.6) | **CLEAN** |
| Signals | Wraps every non-NULL handler in `signal` and all in `sigaction`; `bound_sig_used[]`/`bound_sig_data[]` union; wrappers bracket with `__bounds_checking(±1)` (L1351-1449) | Two handler arrays; `bc_is_disposition` passes SIG_DFL/IGN/ERR through; range check; rollback on failure; previous-handler mapping; **deferred delivery** (per-thread busy count, 8-slot queue, mask/errno handling) (posix.c L422-589) | Wrapper concept, previous-handler rule (51 §8) | Different and substantially more elaborate. **CLEAN** |
| Threads / fork / locks | Spinlock enabled by `use_sem` (set by `pthread_create` or /proc detection); `bound_thread_create_type{start_routine,arg,old_mask}`; `fork` takes the lock, `INIT_SEM` in the child (L141-155, L1300-1464) | Mutex with holder and re-entry detection; "solo" mode ended by `pthread_create` or by lazy thread-state creation; separate report lock; `struct bc_start{start,arg,mask}` copied by value; `fork` also handles the report lock and the re-entrant case; pthread key with destructor (posix.c L198-318, L591-677) | Start-record fields and sigmask sequence are specified in 51 §8; the original's lock-only-after-pthread_create optimisation is described and permitted there | **CLEAN** |
| Windows | `CRITICAL_SECTION`; `TlsAlloc` with `LocalAlloc`; `signal` defined but calls a NULL pointer; memalign >4 → NULL | SRW locks; FLS with a destructor plus a fast first-thread slot; Get/SetLastError preservation; `atexit` hook; `__wargv` wide-argument detection; memalign up to 16 (windows.c) | 50 §2.7, 51 §4.1, §5.5 | **CLEAN** |
| Reporting | `bound_warning` macro → `tcc_backtrace("^bcheck.c^BCHECK: " ...)` under the lock | `bc_report` → weak `_tcc_backtrace(frame-record, fmt, va_list)` from the user's frame, with its own report lock; formats `%lx` through its own hex printer (`bc_hex`), so Windows is 64-bit correct | Message texts (52 §3); option (b) of 52 §2 | **CLEAN** |

**Comments.** All comments in the new files are original explanatory prose.
They cite the spec sections and public references (Jones and Kelly, Knuth
TAOCP, ISO C, POSIX, glibc, Microsoft Learn). None paraphrases an original
comment. For example, the new heap.c header gives the size+1 rationale in
different words, which follow spec 51 §4.1, not the original's L1489-1491
comment.

**bt-dll.c.** The change is 2 lines: `B(__bound_calloc) B(__bound_memalign)`
added to the existing first-party forwarder list. The names are dictated
(50 §2.5, flagged there as a follow-up). Against TinyCC's `lib/bt-dll.c`:
C8 0.031, LCR 11 (a `MessageBoxA` call). **CLEAN.**

**Tests and harness.**

- **The embedded programs are new.** `BCX_C` is a case-per-`argv[1]` program
  in the style of mc's existing bt tests; `BC_LIB_C`, `BC_HOST_C` and
  `BC_WMAIN_C` likewise. Expected strings are built from the spec 52 message
  formats and the `// @marker` line numbers, not taken from `.expect` files.
- **The `test_legacy.py` changes are dictated by spec 60 §3.** They are:
  - the -b flags for 114/115/116/121/122/132;
  - running 126 and 114 as executables;
  - the 117 recipe;
  - taking 112 out of `KNOWN_SELFHOST_GAPS`;
  - the address filter, whose character class `[0-9A-Fa-fx]`, 5+ is stated
    in spec 60 L15-16.

**CLEAN.**

### 3.3 Per-file table

| File | Verdict | Evidence (new vs original lines) |
| --- | --- | --- |
| `src/runtime/lib/bcheck.c` | CLEAN | Only dictated runs: prototypes L53-94 vs L267-306; `BC_INDIR` list L602-607 vs L616-621 (sizes dictated, bodies unrelated); `__bound_main_arg` / `__bound_checking_lock` prototypes; `bc_kind_names` L123-125 (spec 52 §5 words). normC8 ≤ 0.047 per range, normC12 ≤ 0.036 |
| `src/runtime/lib/bcheck/map.c` | CLEAN | vs splay L2023-2266: normC8 0.032, C12 0.004, LCR 17 (record fill L338-341). AVL design; 0 internal names |
| `src/runtime/lib/bcheck/heap.c` | CLEAN | vs L1466-1670: normC8 0.080, C12 0.010, LCR 18 (ring step L40-42); vs mmap L1672-1705: LCR 24 (prototype and `mmap` call); `MAP_FAILED` test instead of the original's NULL test (51 §4.5) |
| `src/runtime/lib/bcheck/strings.c` | CLEAN | vs L1707-1997: normC8 0.124/0.130, C12 0.047/0.040, LCR ≤ 20 (prototypes). Same order as the never-reimplemented EABI range (0.096) |
| `src/runtime/lib/bcheck/posix.c` | CLEAN | LCR 39 includes, 32 `pthread_create` prototype, 20 `{start, arg, mask}` (51 §8), 20 `sigaction` prototype; normC8 ≤ 0.042 per range |
| `src/runtime/lib/bcheck/windows.c` | CLEAN | normC8 ≤ 0.031 per range, LCR ≤ 15 (a list-pop idiom vs splay code) |
| `src/runtime/lib/win32/bt-dll.c` (2 lines) | CLEAN | Dictated names added to a first-party list |
| `tests/test_runtime.py` (bcheck parts) | CLEAN | Programs at the noise floor; no `.expect` lines copied |
| `tests/test_legacy.py` | CLEAN | Changes implement spec 60 §3 |
| `scripts/build.py`, `scripts/notices.py`, docs | CLEAN | First-party wording; no TinyCC text |

### 3.4 Remediation list

**MUST-FIX:** none. **MINOR:** none.

Optional notes. None is needed for merging, and none affects the verdict.

- **O1** (`bcheck.c` L593-607). The pointer-access entry points come from a
  `##` macro plus a six-line instantiation list. This is the only place
  where the new file's *shape* matches the original's (not its content).
  It is a standard idiom, and the sizes are dictated. To remove even that
  surface resemblance, write the six 4-line wrappers out explicitly. Not
  recommended for its own sake.
- **O2** (`map.c` L135). "whose start is not in the tree yet" shares a
  generic 5-word phrase with the original's quoted splay header. It is a
  chance hit at the controls' level. Rewording to "that has no record at
  its start yet" would drop it from automated reports. Cosmetic.

Documentation notes (not about the code):

- **N1.** Spec 00 §1 still names pin 08476b73a6e9 and calls `bcheck.c`
  byte-identical in all copies. The pinned e54ac521 copy differs in two
  configuration macros (§1 above).
- **N2.** `docs/licensing.md` on the branch points the clean-room record
  to `cleanroom/bounds-backtrace/README.md`. When this round's material
  (spec 50-52, the implementer log, this review) is archived, add or link
  it there so the `bcheck.o` claim has its record.

## 4. Spec audit (50, 51, 52; 60 briefly)

- **No transcribed code.**
  - **Spec 50** contains only prototypes, the forwarder and rename tables,
    and data-table layouts, all of which the compiler, host or users
    dictate.
  - **Spec 50 vs `bcheck.c` (S3):** C8 0.030. Its runs (LCR ≤ 23) are those
    prototypes.
  - **Specs 51 and 52:** C8 0.003 each. Their only runs are comma lists of
    libc names.
  - **No spec prose phrase** of 6 or more words matches an original
    comment.
- **No line-by-line paraphrase.**
  - **What spec 51 holds:** requirements and observable behaviour, with
    original facts quoted only where they define compatibility or motivate
    a change:
    - −2 poison;
    - size+1;
    - 0x5A and the 100-entry quarantine;
    - the 256-byte bootstrap pool;
    - ctype extents;
    - the start-record mask sequence;
    - the lock-after-pthread_create optimisation;
    - the original's defects (SIG_IGN, NULL vs `MAP_FAILED`, Windows
      `signal`, macOS tid, Windows memalign, wide argv).
  - **Data structures and algorithms** are expressly left to the
    implementer (51 preamble). The spec never mentions splaying. It points
    to general literature (balanced trees, skip lists, page tables).
  - **Spec 52** describes the original's `strncpy`/`strncat` span
    arithmetic in prose (min(n, strlen+1)). That is behaviour the kept
    output depends on (112_backtrace case 117), so it is dictated.
- **No unnecessary internal identifiers.**
  - Of the 119 internal names, the only one that occurs in the spec is
    `compare`, as the English verb ("compare `argv` with `__wargv`").
  - The spec mentions the original's `^bcheck.c^` skip token to explain
    why reports showed checker frames. The new code does not use it.
  - It says the original "leaks one debugging helper" without naming it.
- **Constants the implementer could have avoided but chose:** 0x5A. The
  spec gives it as the original's value without requiring it ("a poison
  byte"). The value is observable to programs that read freed memory, so
  keeping it is a compatibility choice. It is a single byte constant with
  no expressive content.
- **Spec 60:** test matrix, harness recipes and the address filter regex.
  No test source is reproduced. **Spec verdict: CLEAN.**

## 5. Access statement and disclosed exposures

The implementer states that they read only the spec, mc first-party code,
docs and public references. They state that they did not open, list, grep
or diff any TinyCC source, header, test or Makefile, any staged runtime or
cache, or any review material, and did not disassemble TinyCC objects.

The code is consistent with that statement:

- **No trace of the original's code in the code:**
  - zero internal identifiers;
  - none of its debug strings or statistic names;
  - none of its /proc probing;
  - none of its `caller` parameter (spec 50 told them not to read it);
  - a lock and thread design with no analogue in the original.
- **None of the original's defects:** where the spec did not mention an
  original quirk, the new code doesn't reproduce it. Examples:
  - the original unregisters the old block even when the real `realloc`
    fails (L1617-1618); the new code unregisters only on success;
  - the original leaks the start record when `pthread_create` fails; the
    new code frees it.

Disclosed exposures, assessed:

| Exposure | Content seen | Risk |
| --- | --- | --- |
| `.expect` output of 126_bound_global and 117_builtins printed by the failing harness | Program output, not code. 126's two lines are already in spec 52 §2. 117's output (builtin test results) carries no checker expression | None. It informed only the harness recipe's concatenation order, which spec 60 already describes (`-run` then `-b -run`) |
| `boundtest.c` compiled and run by known path | Exit statuses only, no source | None |
| `tcctest.c` build failure naming `config.h`/`tcclib.h` | Two header file names | None |
| `.zig-cache` hash files listing TinyCC paths and sizes | Paths only | None. No `bcheck.c` content |
| `/proc/<pid>/task/*/{stat,wchan}` and `status` of the hung 114 test, plus SIGSEGV to it | Kernel thread states (futex waits) of a compiled TinyCC test program running the implementer's own `bcheck.o` | None. Black-box observation of the implementer's own code; it led to the deferred-signal design, which is unlike the original's |
| Baseline black-box runs (60 §1) | Behaviour and messages of TinyCC's `bcheck.o`, for example the `PRINT_HEAP` line with a build path | Permitted by the spec. The new formats deliberately differ |

**Access assessment: credible. No undisclosed exposure is indicated.**

## 6. Limitations

- **Similarity metrics don't detect everything.** They cannot rule out
  copying of *structure* expressed in completely different tokens. The
  manual side-by-side (§3.2) covers that, and found the architectures
  different in every component.
- **The calibration sources aren't perfect peers.**
  - There is no independent *splay*-tree implementation on this machine,
    so the map was calibrated with an independent AVL (musl), a plain BST
    (mingw) and the partial-paste controls.
  - The TSan interceptor control is C++ and much larger, which inflates
    containment. It only bounds what heap- and signal-hook code shares by
    nature.
- **Only the pinned TinyCC version was compared.** Upstream history and
  other forks may contain different expressions; the other 12 local copies
  differ only in two macros.
- **This review covers copyright similarity only.** It doesn't cover
  functional correctness, performance or the implementer's test results.
  I didn't build or run the branch.
- **The access statement is self-reported.** It is consistent with the
  evidence, but it can't be independently verified beyond that.
