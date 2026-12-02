# Clean-room record: first-party runtime (2026-12-02)

Provenance for the MIT OR Apache-2.0 runtime in `src/runtime/lib/` and the
standard headers in `src/runtime/include/*.h`, which replace TinyCC runtime
objects and headers that carried no license header (so LGPL-2.1). See
[docs/licensing.md](../../licensing.md) for what they replace and what is
still TinyCC's.

Process, three separate agents:

1. **Specification** (`spec/`): written by an agent that read the TinyCC
   originals. Behaviour, ABI and interface only; no code beyond required
   prototypes, compiler data layouts and standard-dictated header lines.
2. **Implementation** (`impl-log.md`): a fresh agent that never opened TinyCC
   sources or the build's staged copies, working from `spec/` plus public
   standards (ISO C, SysV psABI, AAPCS64, Microsoft x64/PE/CRT docs, GCC
   manual). The log records the references per file and one disclosed,
   immaterial breach (a `readelf -s` of one compiled original object).
3. **Independent review** (`REVIEW.md`, `similarity.py`): token, normalized
   token, k-gram, winnowing and comment similarity of every new file against
   every original and of the spec against the originals, calibrated on known
   copies and known-independent code, plus a manual side-by-side review.
   Verdict: approve; no must-fix. The two optional cosmetic changes it
   suggested were applied by the implementer.

`similarity.py` contains the absolute paths used at review time; its raw
output (which quotes short TinyCC token runs) is deliberately not committed.
Run it again against a checkout of the pinned TinyCC sources to reproduce.
