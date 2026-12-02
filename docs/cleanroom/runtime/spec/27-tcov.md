# Test coverage writer `__store_test_coverage` (replaces `lib/tcov.c`)

Targets: all (COMMON_ARCHIVE). Pulled in only when a program is compiled with
`-ftest-coverage` (tcc option; not used by mc's own commands, but reachable via
`mc tcc` / pass-through flags).

## 1. Purpose and when it is linked

With `-ftest-coverage`, TinyCC (tccdbg.c coverage functions, tccgen.c hooks)
instruments every basic block with a 64-bit counter increment and records the
block's source line range in a data section named `.tcov`. At link time
(tccelf.c, when adding each output file) it:

1. appends a terminator and the name of the coverage output file to `.tcov`,
   and stores that name's offset in the first 4 bytes of the section;
2. deletes any existing coverage file of that name at *link* time (so a fresh
   build starts counting from zero; the runtime itself deletes nothing);
3. compiles a generated destructor, equivalent to
   `__attribute__((destructor)) static void f(void) { __store_test_coverage(<start of .tcov>); }`,
   where the section start is made available through a local symbol named
   `__tcov_data` (object level; the generated code declares it as
   `extern char *__tcov_data[]`).

So the runtime is invoked once per executable or shared object, at
destructor time (Windows: by the startup object's destructor runner; Linux/
macOS: by the dynamic loader's `.fini_array`/termination; `-run`: by
`runmain.o`).

Hard-coded: symbol `__store_test_coverage`, its single pointer argument, and
the data layout below.

## 2. Interface

```
void __store_test_coverage(unsigned char *data);
```

Imports: standard C library (`fopen`/`fdopen`, `open`, `fgets`, `fprintf`,
`fseek`, `fclose`, `malloc`/`realloc`/`free`, `qsort`, `strcmp`, ...); POSIX
`fcntl(F_SETLKW)` record locking on Linux/macOS; on Windows `_get_osfhandle`
and `LockFileEx` from kernel32.

### 2.1 Input data layout (defined by the compiler; all integers little-endian)

The section is a byte string; offsets are from its start.

```
u32   name_offset            ; offset of the coverage file name (see end)
FILE* (repeated)             ; one or more file records
u8    0                      ; end of file records
char  cov_file_name[]        ; NUL-terminated; at name_offset
```

FILE record:

```
char  source_path[]          ; NUL-terminated, absolute path of the source file
FUNC* (repeated)             ; one or more function records
u8    0                      ; end of function records
```

FUNC record:

```
char  function_name[]        ; NUL-terminated
u8    pad[]                  ; zero bytes until the offset is a multiple of 8
u64   function_start_line
BLOCK* (repeated)            ; zero or more 16-byte block records
u8    0                      ; end of block records
```

BLOCK record (16 bytes, 8-aligned):

```
u64   descriptor             ; bits 0..7 = 0xFF (marker, never 0)
                             ; bits 8..35 = first line of the block (28 bits)
                             ; bits 36..63 = last line of the block (28 bits)
u64   count                  ; execution counter, incremented by generated code
```

Because a block descriptor's low byte is 0xFF, a 0 byte at a position where a
block could start unambiguously ends the block list. The same source path may
appear in several FILE records (for example code from a header between two
parts of a `.c` file), and the same function name may appear in several FUNC
records of one file; records with equal paths/names must be merged.

Paths: absolute; on Windows, backslashes have been normalized to forward
slashes. `cov_file_name` is `<output path>.tcov` (absolute, or relative to the
working directory at link time made absolute).

## 3. Required behavior

1. Open (create if missing) `cov_file_name` for reading and writing, and take
   an exclusive whole-file lock, waiting for it (POSIX `F_SETLKW` with
   `F_WRLCK`, retrying on `EINTR`; Windows `LockFileEx` with
   `LOCKFILE_EXCLUSIVE_LOCK`). This serializes concurrent processes writing the
   same file. If the file cannot be opened, print
   `Cannot create coverage file: <name>` to stderr and return.
2. Parse the data into: files (in first-appearance order) -> functions
   (merged by name) -> blocks `(first_line, last_line, count)`.
3. Sort each file's functions by start line; sort each function's blocks by
   first line, and for equal first lines by descending count.
4. If the existing coverage file has content produced by a previous run (see
   output format), merge it: the new `Runs` value is the previous `Runs` + 1
   (1 if there was no previous content), and previous per-line counts are
   added to this run's counts for the same file and line. Exact merge rule
   for lines with several blocks (recommended, deterministic): if the previous
   line was not marked partial (`*`), add the previous count to every block
   starting on that line; if it was marked partial, add it only to the block
   with the largest count. Lines shown as `-` or `#####` contribute 0. Stop
   merging a file (keep this run's counts) when the previous content does not
   match (different file order or names).
5. Rewrite the coverage file from the start in the text format of 3.1, then
   close it (releasing the lock). Truncate it to the new length (the original
   only rewinds and overwrites, which can leave stale trailing text when the
   new output is shorter; truncating is a deliberate fix).
6. Free all memory allocated.
7. On allocation failure print a short message to stderr and write what was
   gathered so far, or nothing; never crash.

### 3.1 Output format (gcov-like text, one line per source line)

Each line is `<count field>:<line field>:<text>`. Count field is 9 characters
wide, line field 5 characters wide, both right-aligned.

1. Header lines (line number 0, count field `-` right-aligned in 9 columns):
   - `Runs:<n>`
   - `All:<cov_file_name> Files:<number of files> Functions:<number of functions> <percent>%`
     where percent = 100 * (blocks with non-zero count) / (all blocks) with two
     decimals (if there are no blocks use 1 as divisor).
2. For each file whose source can be opened (skip files that cannot be read):
   - `File:<path> Functions:<n> <percent>%` (line 0).
   - The source text, line by line, numbered from 1. Before each function's
     first source line insert `Function:<name> <percent>%` (line 0) with that
     function's block coverage.
   - Line count column:
     - `-` for lines covered by no block;
     - `#####` for lines covered by a block whose (merged) count is 0;
     - the count, as a decimal number, for executed lines; when several blocks
       start on the same line, show the largest count, and if any block on
       that line has count 0, show the count followed by `*` (count
       right-aligned in 8 columns plus `*`).
     The recorded `last_line` is the line on which the *next* block started,
     so it is exclusive: a block covers lines `first_line` up to
     `last_line - 1`; a block whose first and last line are equal covers just
     that line. Blocks that start on the same line are shown together: their
     range runs from that line to the end line of the last of them (same
     exclusive/equal rule).
   - All remaining source lines after the last block get `-`.
   Source text is copied verbatim including its newline.

## 4. Test ideas

- Program with an `if/else`, a loop executed 10 times and an unused function;
  build with `-ftest-coverage`, run once: `<exe>.tcov` shows `Runs:1`, the
  loop body line count 10, the untaken branch `#####`, the unused function's
  lines `#####`, non-code lines `-`.
- Run the program three times: `Runs:3`, loop count 30.
- Rebuild: the `.tcov` file is reset (the compiler removes it at link time),
  next run shows `Runs:1`.
- Two TUs: both files appear with their own `File:` sections, in link order.
- Concurrency: run 8 instances in parallel; the final file shows `Runs:8` and
  summed counts (locking works).
- Line with two blocks where one never runs (`if (x) a(); else b();` on one
  line): count shown with `*`.
- Windows: paths use `/`; the coverage file is created next to the exe.
