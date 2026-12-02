# Clean-room record: backtrace and bounds-checking runtime (2026-12-02)

Provenance for the MIT OR Apache-2.0 replacements of TinyCC's `bt-exe.o`
(the `-bt` backtrace engine linked into executables) and, in round 2,
`bcheck.o` (the `-b` bounds checker). Same three-agent process as the
[first runtime round](../runtime/README.md):

1. **Specification** (`spec/`): one agent read the TinyCC originals and wrote
   behaviour/interface specs (no code). `00-overview.md` ends with the
   decisions adopted for this project (keep tcc's output formats, fix the
   listed defects, `MC_BOUNDS_*` aliases, alternate signal stack, ...).
2. **Implementation**, one fresh agent per round that never opened TinyCC
   sources or staged copies, working from `spec/` and public standards
   (DWARF, stabs, POSIX, Win32, psABIs).
   - Round 1, bt-exe: `impl-log-btexe.md` → `src/runtime/lib/bt-exe.c`,
     `src/runtime/lib/bt/*`.
   - Round 2, bcheck: `impl-log-bcheck.md` → `src/runtime/lib/bcheck.c`,
     `src/runtime/lib/bcheck/*`.
3. **Independent review** per round: `REVIEW-btexe.md` with `similarity.py`
   (calibrated token/k-gram/winnowing/comment similarity plus manual
   function-by-function review). Round 1 verdict: approve, all files clean,
   no remediation. Round 2: `REVIEW-bcheck.md` with `similarity-bcheck.py`;
   verdict approve, all files clean (the region map is an AVL tree, designed
   independently of the original's splay tree).

The `similarity*.py` scripts hold the absolute paths used at review time; its raw output
(which quotes short TinyCC token runs) is deliberately not committed.
