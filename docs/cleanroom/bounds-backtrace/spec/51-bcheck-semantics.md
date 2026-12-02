# `bcheck.o`: required behavior

Interface and data contracts are in 50; messages, environment variables and
fatality rules in 52. This file says what the checker must do. Data
structures and algorithms are the implementer's choice; requirements on them
are stated as observable behavior and complexity.

The method is the classic "object table" approach of Jones and Kelly,
"Backwards-compatible bounds checking for arrays and pointers in C programs"
(AADEBUG 1997), with the one-past-the-end allowance: pointers keep their
normal representation, and a table of live objects decides whether
arithmetic and accesses stay inside the object the base pointer points into.
That paper is a public reference the implementer may read.

## 1. Regions

A *region* is a byte range [start, start + size) with a kind (global, local,
stack block, heap block of a given allocation function, argument/environment
data, mapped memory, system data) and a state (live or freed). Regions come
from:

| Source | Registered when | Unregistered when |
| --- | --- | --- |
| Global/static objects of `-b` code (50 §3.1) | module init (`__bound_init` with the module's table) | `__bound_exit_dll` for that table; program exit |
| Tracked locals (50 §3.2) | `__bound_local_new` | `__bound_local_delete`; longjmp past the frame |
| alloca / VLA blocks | `__bound_new_region` | owning frame's `__bound_local_delete`; replaced by an overlapping block of the same frame; longjmp past the frame |
| Heap blocks | each successful allocation through the checker's allocation functions | free (after quarantine, 51 §4.3), realloc |
| `argv`, `argv[i]`, `envp`, `envp[i]` | `__bound_main_arg` | program exit |
| `mmap` results | `__bound_mmap` | `__bound_munmap` |
| C library data that checked code indexes directly | init (section 5.4) | program exit |

Pointers into memory that is not in any region (memory from unchecked code,
from the C library's own allocations on macOS/Windows, string data the
library returns, stack objects of unchecked functions, ...) are **unchecked**:
every operation on them succeeds. Bounds checking never makes a correct
program fail because some memory is unknown to it; the only false positives
allowed are the documented limitations in section 9.

Registered regions never overlap in practice, because the compiler pads
objects and the allocation functions over-allocate by one byte. The checker
must still behave sanely if asked to register a range whose start lies in an
existing region: the original keeps the existing region and ignores the new
one. The replacement should instead replace the existing region when both
start at the same address and are stack regions (a stale local left behind
by a frame that was abandoned without cleanup, e.g. by `siglongjmp` or
thread exit); otherwise keep the original's behavior.

## 2. Region lookup for a pointer

For a base pointer p, the *region of p* is:

1. the live or freed region R with R.start <= p < R.start + R.size, if any;
2. otherwise the region R with R.start + R.size == p (p is one past its
   end), if any;
3. otherwise none (p is unchecked).

Complexity: lookup, insertion and deletion must be O(log n) (amortised is
fine) in the number of live regions, with no per-call allocation on the
lookup path. Programs keep millions of heap blocks alive; the hot path is
`__bound_ptr_indirN` in tight loops, so a fast path for "same region as the
previous lookup" (or similar locality) is strongly recommended. Performance
target: within about 2x of the original's run time on the throughput tests
of 60 §3 (the original's ratio to unchecked code is roughly 5-7x).

## 3. Pointer checks

### 3.1 `__bound_ptr_add(p, offset)`

Let q = p + offset computed in modulo-2^64 arithmetic.

- If checking is off for the calling thread, or the checker is not
  initialised, or p has no region: return q.
- If p has region R and either R is freed, or q is outside
  [R.start, R.start + R.size] (**end inclusive**: one past the end is a
  valid pointer value): the result is *invalid*. If the pointer-add warning
  is enabled (52), report it. Return the **poison pointer** unless the
  never-fatal counter is positive, in which case return q.
- Otherwise return q.

"Outside" is judged on the unsigned distance from R.start: an offset that
moves q below R.start is invalid even though p + offset is smaller.

The poison pointer must be a value that is in no region, is never a valid
address on any target, and faults when dereferenced with any offset up to a
few KiB in either direction. The original uses the address -2 (all bits set
except bit 0); keep that value (it is visible to programs that print
pointers or compare them, and to the black-box comparison).

Consequences that must hold (they follow from the rule and from the poison
value being unregistered):

- `int a[10]; int *p = a + 10;` is fine; `p - 1` is fine and dereferenceable.
- `int *p = a + 11;` (more than one past) yields the poison pointer; a later
  `p - 5` is arithmetic on an unknown pointer and yields poison − 20, and a
  dereference faults, which the backtrace engine reports as
  `RUNTIME ERROR: invalid memory access` (confirmed on the original). Only
  with `TCC_BOUNDS_WARN_POINTER_ADD` is the arithmetic itself reported.
- `NULL + n` (`offsetof`-style code) is unchecked because NULL is in no
  region.

### 3.2 `__bound_ptr_indirN(p, offset)`

Same lookup and same q. The access [q, q + N) must lie entirely within a
live R: R.start <= q and q + N <= R.start + R.size.

- Checking off / not initialised / no region: return q.
- Freed region or access outside: report the access error (52 §2,
  "outside of the region"), then return the poison pointer unless the
  never-fatal counter is positive (then return q). The report is **not**
  fatal by itself: with the default settings the program then dereferences
  the poison pointer, faults, and `bt-exe.o` prints the `RUNTIME ERROR` line
  and exits with 255. The 126_bound_global expected output (two lines, the
  BCHECK report then the RUNTIME ERROR) depends on this two-step behavior.

### 3.3 Range checks used by the library wrappers

"Check range [a, a + n)" below means: if n is 0, nothing; otherwise apply the
`__bound_ptr_add` rule to (a, n) (so a + n may be one past the end) and, if
the result is invalid, report the invalid-range error naming the function
and argument (52 §2), which is fatal under the default settings.

## 4. Heap

### 4.1 Allocation functions

On Linux and macOS: the interposed `malloc`, `calloc`, `realloc`, `free`,
`memalign`. On Windows: `__bound_malloc`, `__bound_calloc`,
`__bound_realloc`, `__bound_free`, `__bound_memalign`. Both sets behave
alike, using the real C library allocator underneath:

- **malloc(n)**: obtain n + 1 bytes from the real allocator (the extra byte
  keeps blocks apart, so a pointer one past the end of one block is never
  the start of another). On success register [p, p + n) as a live heap
  block of kind malloc. `malloc(0)`: the original registers 1 byte (so
  reading `p[0]` is accepted); keep that or register 0 bytes, see open
  questions. Return p (or NULL on failure, nothing registered).
- **calloc(m, n)**: like malloc of m * n bytes, zero-filled, kind calloc.
  The original does not check the multiplication for overflow; the
  replacement must return NULL when m * n overflows.
- **realloc(p, n)**: n == 0: behave as free(p) and return NULL. Otherwise
  call the real realloc with n + 1; unregister p's region (if p non-NULL),
  register the result's [r, r + n) as kind realloc. A shrink therefore
  makes the tail inaccessible immediately; a grow makes the new bytes
  accessible. Freed-state input: see section 4.3 last bullet.
- **memalign(align, n)**: real `memalign(align, n + 1)` where the C library
  has it (glibc); register [r, r + n). On Windows the original returns NULL
  for any alignment above 4 and otherwise uses malloc; the replacement
  should honor alignments up to the allocator's natural alignment (16 on
  Windows x64) and return NULL above it (or implement over-allocation, if it
  also teaches its `free` about it). On macOS libSystem has no `memalign`;
  return NULL (the original crashes).
- Registration happens only while checking is on for the calling thread and
  the checker is initialised; allocations made with checking off are plain
  allocations (unknown to the checker).

### 4.2 Bootstrap

On Linux/macOS the interposed functions can be called before the real ones
are known, including from inside `dlsym` while the checker looks them up.
Required: the first allocation call initialises the checker (section 5.1);
calls that happen while the real allocator is still unknown are served from
a small static bootstrap pool (the original's is 256 bytes in 16-byte
aligned pieces; exhausting it is a fatal internal error, 52 §4), the memory
is never registered, and freeing it is a no-op.

### 4.3 free and the quarantine

**free(p)**:

- NULL: no-op. Bootstrap-pool memory: no-op.
- p is the start of a live heap region: mark it freed, overwrite its bytes
  with a poison byte (the original uses 0x5A), and put it in a quarantine
  instead of releasing it. The quarantine holds the most recent frees (the
  original: the last 100); when a block falls out, its region is removed and
  the block is released to the real allocator. Use-after-free is therefore
  detected (as an access to a freed region, 3.2) for blocks still in
  quarantine. The quarantine size is a design choice, at least 100 entries.
- p is the start of a freed region (still in quarantine): double free.
  Report `freeing invalid region` (52 §2), fatal by default; if not fatal,
  do nothing else.
- Any other p (not the start of a heap region: interior pointer, stack or
  global address, memory from unchecked code): the original passes it to the
  real `free` unchanged, so the C library detects (or not) the problem;
  observed on Windows: `free(p + 1)` ends in the heap-corruption exception
  0xC0000374 reported by `bt-exe.o`. Recommended: if p lies inside a
  checker region of any kind but is not a heap-block start, report
  `freeing invalid region` instead; if p is unknown, pass it through (it may
  come from unchecked code).
- With checking off or before initialisation: release directly, but never
  release a block that is in quarantine twice.
- realloc of a pointer that is in quarantine: the original hands it to the
  real realloc (silently "reviving" it). Recommended: report
  `freeing invalid region` (it is a use after free).

**Consistency requirement:** every block passed to the real `free` must have
come from the real allocator and must be released exactly once, whether it
went through the quarantine or not. After `__bound_exit` (5.2) frees may
leak instead of releasing memory; that is acceptable (the original returns
without freeing once its table is empty).

### 4.4 strdup

`__bound_strdup(s)`: check range [s, s + strlen(s) + 1) (label `strdup`),
then allocate strlen(s) + 2 bytes from the real allocator, copy the string
(with its terminator) and register [r, r + strlen(s) + 1) as kind strdup.
The result is freed with the program's `free`, which must recognise it.
(The original skips registration in in-memory runs on Linux; optional.)

### 4.5 mmap / munmap (non-Windows)

`__bound_mmap`: call `mmap`; on success register [r, r + size) (the original
also registers on failure because it tests for NULL instead of
`MAP_FAILED`; do not). `__bound_munmap(p, size)`: unregister the region that
starts at p, then call `munmap`. Partial unmapping is not tracked.

## 5. Lifecycle

### 5.1 Initialisation

The checker initialises itself on the first of: `__bound_init`, any
allocation call, the interposed `sigaction` or `signal`, `__bound_main_arg`.
Initialisation is done once and is thread-safe enough for the cases that
occur (it happens before `main`, on the main thread). It:

- reads the environment variables (52 §3);
- on Linux/macOS resolves the real `malloc`, `calloc`, `realloc`, `free`,
  `memalign`, `pthread_create`, `signal`, `sigaction`, `fork` with `dlsym`
  (handle per 50 §2.6); failure to find `malloc`/`free`, `pthread_create`,
  `signal`, `sigaction` or `fork` is a fatal internal error (`memalign` may
  be missing);
- registers the C library data of section 5.4;
- leaves checking off for the duration (so the work it does is not
  checked) and turns it back on at the end.

Every `__bound_init(table, mode)` call, first or not, also registers the
pairs of `table` (if non-null). Before initialisation, all pointer checks
pass (constructors of other objects may run first; they must not see false
positives).

### 5.2 Exit (`__bound_exit`)

Runs at program exit (as a destructor; ordering relative to other
destructors is unspecified) and may also be called by the in-memory host
after a fatal signal. Effects:

- if `TCC_BOUNDS_PRINT_HEAP` is set: on glibc, first ask the C library to
  release its own internal allocations (`__libc_freeres`, a public glibc
  entry point) so they are not reported; then report every heap region
  still live (52 §3);
- checking is turned off for the calling thread; all stack-block and setjmp
  bookkeeping is dropped; the quarantine is flushed (blocks released);
  every region is removed;
- statistics are printed if requested (52 §3);
- afterwards the checker is uninitialised: further calls behave as
  pass-through (allocations are plain, checks pass). A second call is a
  no-op.

### 5.3 Module unload (`__bound_exit_dll`)

Remove the regions whose starts are listed in the table (the module's
globals), so a later load at the same address does not see stale regions.

### 5.4 C library data that checked code indexes directly

Some C library macros expand to array indexing in the user's (checked)
code. Their tables are unknown to the checker and so unchecked, but they can
sit right after a registered region, which would make lookup rule 2 pick the
wrong region and produce a false positive. The original registers them at
init so they have their own regions:

- glibc (not musl): the `ctype` classification and case-mapping tables
  (the pointers returned by `__ctype_b_loc()`, `__ctype_tolower_loc()`,
  `__ctype_toupper_loc()`, each pointer cell itself and the table it points
  to, from index -128 through 255);
- macOS: `_DefaultRuneLocale`;
- Linux and macOS: the calling thread's `errno` (only the main thread's).

The replacement must avoid the false positives; registering the same data
is the straightforward way. (Locale changes are not tracked.)

### 5.5 Program arguments

`__bound_main_arg(argc, argv, envp)` registers each `argv[i]` string
(length + 1), the `argv` array ((argc + 1) pointers), each `envp[i]` string
and the `envp` array including its NULL terminator. Required on Linux and
Windows (narrow entry points). Problem in the original: Windows wide entry
points (`wmain`, `wWinMain`) call constructors with `wchar_t **` arguments,
and the strings are then registered with a byte `strlen`, which makes them
look 1-2 bytes long: confirmed false positive (`argv[1][2]` in a `-b`
`wmain` program is reported out of bounds). The replacement must not do
that: on Windows determine whether the arrays are wide (for example compare
`argv` with the CRT's `__argv`/`__wargv`) and measure accordingly, or skip
registration when unsure (unknown memory is unchecked). Optional on macOS
(the original does not register there).

## 6. Stack objects

### 6.1 Locals

`__bound_local_new(table)`: let fp be the caller's frame pointer (50 §2.2).
Register [fp + offset, fp + offset + size) for every pair. `__bound_local_delete(table)`:
unregister the region starting at fp + offset for every pair, **and** drop
every stack block (6.2) and setjmp record (7) that belongs to frame fp.

### 6.2 alloca / VLA blocks

`__bound_new_region(p, size)`: let fp be the caller's frame pointer. If a
block of the same frame is already registered and its stack extent overlaps
the new block's extent (extent = size + 1 rounded up to 16, the space the
helpers really allocate), unregister it first (a VLA declared in a loop gets
the same stack space each iteration; 122_vla_reuse runs 100000 iterations).
Then register [p, p + size) as a stack block of frame fp.

Note that the extent check must use the 16-byte rounding of mc's targets;
the requested `size` alone is not enough to detect reuse.

### 6.3 Threads and frames

Frame pointers identify frames only within one thread's stack, and stacks of
different threads never overlap, so keying by frame pointer value is safe
across threads.

## 7. setjmp / longjmp

- `__bound_setjmp(env)`: record (env, frame of the caller, a stack position
  just below the caller's frame at the time of the call, calling thread). If
  a record for the same env exists, update it.
- `__bound_longjmp(env, val)` (and `__bound_siglongjmp`): if a record for
  env exists for the **calling thread**:
  - discard the calling thread's setjmp records made after it (newer
    records), keeping it;
  - unregister every stack region (locals and stack blocks) that lies in the
    part of the stack being abandoned: from the current stack position up to
    and including the stack position recorded by `__bound_setjmp` (the
    frames that the jump unwinds, plus stack blocks the setjmp caller
    allocated after the setjmp);
  then perform the jump with the real `longjmp` (or `siglongjmp`). With
  checking off, or with no matching record, just jump.
- A record is also dropped when its frame's `__bound_local_delete` runs.
- Thread identity: use the OS thread id (Linux `gettid`, Windows
  `GetCurrentThreadId`, macOS `pthread_threadid_np` or `pthread_self`). The
  original uses a constant on macOS, so on macOS one thread's longjmp can
  discard another thread's records; do not replicate.

Tests 115_bound_setjmp (nested setjmp, longjmp out of VLAs, re-setjmp) and
116_bound_setjmp2 (10 threads doing setjmp/longjmp) must pass without any
report.

## 8. Signals, threads, fork (Linux, macOS)

- **Handlers run with checking off.** The interposed `signal` and
  `sigaction` install a wrapper for every user handler: the wrapper
  increments the calling thread's checking-off counter, calls the user's
  handler (with the same arguments: `(sig)` or `(sig, info, context)`
  depending on `SA_SIGINFO`), and decrements it. Reason: the checker uses a
  lock, and a handler that interrupts the checker while it holds the lock
  would deadlock if it re-entered it.
- `SIG_DFL` and `SIG_IGN` must be passed through unchanged. (The original
  wraps everything except `SIG_DFL` in `signal` and everything in
  `sigaction`, so `signal(SIGPIPE, SIG_IGN)` makes the wrapper call address
  1 when the signal arrives: crash. Do not replicate; test 60 §2.)
- The previous handler reported to the caller (`signal`'s return value,
  `sigaction`'s `oldact`) must be the user's handler, never the wrapper.
- Index the per-signal tables safely (reject `signum` outside 1..NSIG-1 with
  the real function's error).
- `bt-exe.o`'s fatal handlers are installed through these interposers too
  (same executable) and therefore also run with checking off.
- **Threads**: the interposed `pthread_create` creates the thread so that
  its start routine runs with a fresh per-thread checker state (checking on,
  counter 0) and with the creator's signal mask (the original blocks all
  signals while creating the thread and restores the mask inside the new
  thread before calling the start routine, so no signal arrives while the
  per-thread state is incomplete). Per-thread state is released when the
  start routine returns. Threads created other ways (Windows
  `CreateThread`, `_beginthreadex`) must work too: create per-thread state
  lazily on first use.
- **Locking**: all region bookkeeping is protected by one lock (or an
  equivalent concurrent structure). The original only starts taking the
  lock once a thread has been created with `pthread_create` (and always on
  Windows) to keep single-threaded programs fast; that optimisation is
  allowed only if it is correct (programs that create threads some other way
  on Linux, e.g. `clone` or libraries started before `main`, must not race).
  Simplest correct choice: always lock; use an uncontended-fast lock.
- **fork**: the interposed `fork` takes the lock, forks, and in the child
  re-initialises the lock (another thread of the parent may have held it),
  in the parent releases it. Child state is otherwise inherited.
  (114_bound_signal exercises fork from a thread while other threads hammer
  the checker and signals arrive.)
- Windows: no interposition of signals/threads is required; see 50 §2.7 for
  `signal`.

## 9. Known limitations (accepted; document for users)

- Only code compiled with `-b` is checked; objects of unchecked code are
  unknown.
- A pointer that drifts from one object into an adjacent one without
  passing through a check is attributed to whatever its base points into.
- Use-after-free is detected only while the block is in quarantine.
- Locals of all nested blocks live for the whole function.
- `siglongjmp` out of a frame (not renamed by the compiler) leaves that
  frame's stack regions registered until the address range is reused.
- Thread-local objects are unchecked (50 §3.1).
- Common symbols are not padded (50 §3.1).
- Memory that libc allocates internally is tracked on Linux (process-wide
  interposition) but not on macOS or Windows.
