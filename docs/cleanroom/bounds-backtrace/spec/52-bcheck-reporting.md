# `bcheck.o`: reports, fatality, environment variables

## 1. Where reports go

Every report is a backtrace whose first line carries the message, printed to
`stderr` through the backtrace engine (`bt-exe.o` in executables, mc's
in-memory engine under `-run`) via `tcc_backtrace` (`bt-log.o`). The message
text always starts with `BCHECK: `. Format of the backtrace lines: 40 §4.4.

Reports from different threads must not interleave (serialise them; the
engine also serialises whole backtraces).

## 2. The first printed frame must be user code

The report must start at the checked code that made the faulty call or
access, as in the expected outputs:

```
112_backtrace.c:107: at main: BCHECK: invalid pointer ........, size 0x? in memcpy dest
112_backtrace.c:38: at f1: BCHECK: invalid pointer ........, size 0x? in memmove dest
112_backtrace.c:43: by main
126_bound_global.c:11: at main: BCHECK: ........ (size 4) is outside of the region (..................)
```

(addresses filtered by the test harness: hex runs of 5+ characters become
`........`, `0x<hex>` becomes `0x?`). The checker's own frames must not
appear, and they must not count toward the frame limit.

The original relies on the engine's skip token: it prefixes every format with
`^bcheck.c^`, and it is meant to be compiled with debug info (`-bt`) so that
its frames carry the file name `.../bcheck.c` and are skipped. mc's
`scripts/build.py` compiles runtime objects without debug info, so today the
checker's frames do show (`0x004025b8: at ???: BCHECK: ...` followed by `by`
lines; this is why mc's legacy harness lists 112_backtrace in
`KNOWN_SELFHOST_GAPS`). The replacement must make the output match the
expected files. Either:

- (a) build `bcheck.o` with line info and use a skip token that is a
  substring of its source file name (and unlikely in user file names); this
  needs a per-file flag in `build.py`; or
- (b) start the walk at the user frame directly: at each public entry point,
  capture the return address into the caller and the caller's frame pointer
  and pass them as the frame descriptor to `_tcc_backtrace` (weak reference;
  available in every configuration that links `bcheck.o`, because `-b`
  implies `-bt`), falling back to `tcc_backtrace` when it is absent.

Option (b) is preferred: it does not depend on build flags or file names.
Errors detected in helper code called from several entry points must carry
the entry point's frame down to the reporting code.

## 3. Messages (output format, dictated by compatibility)

`%p` is the C library's pointer format (glibc `0x55d0c...`, msvcrt
`0000000000412098`: 16 uppercase digits, no prefix); `%lx`/`0x%lx` lower-case
hex of the address as an unsigned long (64-bit on mc targets; on Windows use
a 64-bit format, `unsigned long` is 32 bits there and the original truncates
the region bounds). Spelling, spacing and punctuation must match.

| Situation | Message (after `BCHECK: `) | Fatal by default |
| --- | --- | --- |
| Access outside its region, or into a freed region (`__bound_ptr_indirN`) | `<p+offset as %p> (size <N as %d>) is outside of the region (0x<start as %lx>..0x<start+size-1 as %lx>)` | no (returns poison; the fault that follows ends the program) |
| Pointer arithmetic leaving its region, only if `TCC_BOUNDS_WARN_POINTER_ADD` is set | `<p+offset as %p> is outside of the region (0x<start>..0x<start+size-1>)` | no |
| Library wrapper range error | `invalid pointer <a as %p>, size 0x<n as %lx> in <label>` | yes |
| Overlapping source/destination | `overlapping regions <dst as %p>(0x<n1 as %lx>), <src as %p>(0x<n2 as %lx>) in <name>` | yes |
| free of a freed block | `freeing invalid region` | yes |

Labels for the range error, by function and argument (checked in this
order; the first failing check is the one reported):

| Function | Checks, in order | Overlap check (after range checks) |
| --- | --- | --- |
| memcpy | `memcpy dest` n, `memcpy src` n | `memcpy`: [dst,dst+n) vs [src,src+n) |
| memmove | `memmove dest` n, `memmove src` n | none |
| memset | `memset` n | none |
| memcmp | `memcmp s1`, `memcmp s2`: the bytes examined (up to and including the first difference, else n) | none |
| strlen | `strlen`: length + 1 | none |
| strcpy | `strcpy dest`, `strcpy src`: strlen(src) + 1 each | `strcpy` |
| strncpy | `strncpy dest`, `strncpy src` | `strncpy` |
| strcmp | `strcmp s1`, `strcmp s2`: up to and including the first difference or terminator | none |
| strncmp | `strncmp s1`, `strncmp s2`: same, capped at n | none |
| strcat | `strcat dest`: strlen(dst) + strlen(src) + 1; `strcat src`: strlen(src) + 1 | `strcat`: the dest span vs the src span |
| strncat | `strncat dest`, `strncat src` | `strncat` |
| strchr | `strchr`: up to and including the match or the terminator | none |
| strrchr | `strrchr`: strlen + 1 | none |
| strdup | `strdup`: strlen + 1 | none |

Spans for `strncpy` and `strncat`: the original checks the destination for
min(n, strlen(src) + 1) bytes in `strncpy` (but `strncpy` writes n bytes)
and for strlen(dst) + min(n, strlen(src) + 1) bytes in `strncat` (one short
when the source is truncated, because the terminator is still written).
Keep those spans, the check order and the overlap check exactly as
described (test_bcheck_117 of 112_backtrace, `strncpy(&a[2], &a[0], 10)`,
must report `overlapping regions`; checking the destination for n bytes
first would report `strncpy dest` instead). Then, as an addition that the
replacement should make: after the overlap check passes, check the bytes
the function writes beyond those spans and report them with the same
`dest` label (`invalid pointer <dst>, size 0x<n> in strncpy dest` for the
zero padding up to n; for `strncat`, one more byte for the terminator).
None of the 112_backtrace cases reaches the added check, so their expected
lines are unchanged; it only adds detections such as
`strncpy(dst10, "ab", 100)`.

The wrapper performs the real operation after the checks pass (and when the
error was not fatal, see 4).

The overlap report's sizes are the spans used for the range checks of the
two arguments.

## 4. Fatality and the never-fatal counter

A process-wide integer, *never-fatal*, starts at 1 if
`TCC_BOUNDS_NEVER_FATAL` is set and 0 otherwise; `__bound_never_fatal(d)`
adds d.

- never-fatal == 0 (default): fatal errors print the report and terminate
  with `exit(255)` (normal exit processing, so stdio buffers are flushed and
  destructors run). Access errors print the report and return the poison
  pointer.
- never-fatal > 0: nothing terminates; pointer checks return the real
  pointer (the program continues with the bad access); wrappers perform the
  operation anyway.
- never-fatal < 0: nothing terminates on reports, pointer checks still
  return the poison pointer, and an overlapping `memcpy`/`strcpy`/`strncpy`/
  `strcat`/`strncat` is **not** performed (the wrapper returns its
  destination argument unchanged). Range errors in wrappers do not prevent
  the operation. (This mode is unusual; keep it for compatibility.)

Internal failures (cannot resolve the real allocator, bootstrap pool
exhausted, cannot allocate bookkeeping memory) print `FATAL: <reason>` and a
newline to `stderr` and terminate with status 1. Reasons are free text.

## 5. Environment variables (documented TinyCC interface)

Read once at initialisation. A variable is "set" if it exists in the
environment, whatever its value (even empty).

| Variable | Effect |
| --- | --- |
| `TCC_BOUNDS_WARN_POINTER_ADD` | Report pointer arithmetic that leaves its region (3, second row), in addition to returning the poison pointer. |
| `TCC_BOUNDS_PRINT_CALLS` | Trace every checker entry point on `stderr` (debugging aid). The original prints one engine line per call (single-line mode, 40 §4.2) followed by the checker's source file and function name and the arguments. Format is free; keep it one line per call and prefixed so it can be grepped. |
| `TCC_BOUNDS_PRINT_HEAP` | At exit, report heap blocks still allocated: one line per block with its allocation kind (`malloc`, `calloc`, `realloc`, `memalign`, `strdup`) and size. The original's line is `<checker source path>, __bound_exit(): <kind> found size <n>`, which embeds a build path; mc should define its own stable format (open question in 00). |
| `TCC_BOUNDS_PRINT_STATISTIC` | At exit, print counters of each kind of checker call (pointer adds, accesses by size, local new/delete, each allocation function, mmap/munmap, alloca, setjmp/longjmp, each string function, lookups that found no region). Format free (the original prints `name<padding>count` lines with internal names). |
| `TCC_BOUNDS_NEVER_FATAL` | Set never-fatal to 1 (section 4). |

The original also prints, under `PRINT_CALLS` on Linux, the program name from
`/proc/self/comm` in "not found" traces. Not required.

## 6. Tests (see 60 for the full matrix)

- Every `test_bcheck_*` case of 112_backtrace (build with `-b`, run each
  `#if defined test_bcheck_N` variant, `-run` and as an executable), with the
  expected lines of `112_backtrace.expect` after address filtering, exit
  status 255.
- 126_bound_global as an executable: exactly its two expected lines.
- Each environment variable on a small program: presence changes behavior,
  value does not matter (`TCC_BOUNDS_NEVER_FATAL=` empty still enables).
- never-fatal counter: `__bound_never_fatal(1)` then an out-of-bounds
  `memset`: report printed, program continues, exit 0; `__bound_never_fatal
  (-1)` then an overlapping `memcpy`: report, no copy, continues.
- `__bounds_checking(1)` around an out-of-bounds read: no report.
- Report from a worker thread: correct user frames.
