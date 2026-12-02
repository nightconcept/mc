# `bcheck.o`: interface dictated by the compiler, the host and users

(replaces `lib/bcheck.c`, the bounds-checking runtime used with `-b`)

This file lists everything about `bcheck.o` that is **not** a design choice:
symbol names, prototypes, calling conventions, which compiled constructs call
which entry point, and the data tables the compiler emits. Required behavior
is in [51-bcheck-semantics.md](51-bcheck-semantics.md), messages and
environment variables in [52-bcheck-reporting.md](52-bcheck-reporting.md).

## 1. When it is linked

`-b` turns on bounds checking. It implies `-bt` (backtraces, so `bt-exe.o`,
`bt-log.o`, the generated stub) and debug line info. The compiler requests the
loose object `bcheck.o` by exact name for every output type **except shared
objects/DLLs**: executables and in-memory runs (`-run`, `mc run`). A shared
object or DLL built with `-b` uses the executable's checker (on Windows
through `bt-dll.o` forwarders, see `docs/cleanroom/runtime/spec/28-backtrace.md`
§3; on ELF through normal dynamic symbol resolution), so the executable must
also be built with `-b`.

On ELF the compiler also links `-ldl` and `-lpthread` when `-b` is given, so
`bcheck.o` may use `dlsym`/`RTLD_NEXT` and pthreads. On Windows it may use
kernel32 and msvcrt.

The compiler predefines `__TCC_BCHECK__` in code compiled with `-b`.
`bcheck.o` itself is compiled **without** `-b` (it must not check itself).

## 2. Entry points

All are ordinary C functions in the platform ABI (SysV x86_64, Microsoft x64,
AAPCS64). Object-level names below; on macOS add one leading underscore
(automatic for C). "DLL-forwarded" names must be **exported from the
executable on Windows** (dllexport), because `bt-dll.o` in a `-b` DLL
resolves them with `GetProcAddress`.

### 2.1 Pointer checks (emitted by code generation)

```
void *__bound_ptr_add(void *p, size_t offset);
void *__bound_ptr_indir1(void *p, size_t offset);
void *__bound_ptr_indir2(void *p, size_t offset);
void *__bound_ptr_indir4(void *p, size_t offset);
void *__bound_ptr_indir8(void *p, size_t offset);
void *__bound_ptr_indir12(void *p, size_t offset);
void *__bound_ptr_indir16(void *p, size_t offset);
```

DLL-forwarded. Contract with the compiler:

- For every `pointer + integer` and `pointer - integer` in checked code
  (including `p[i]`, `p++`, `&a[i]`, member access through a pointer, and the
  implicit address arithmetic of struct members), the compiler computes the
  byte offset (scaled by the element size; for subtraction it negates it, so
  `offset` is a two's-complement negative number as `size_t`) and calls
  `__bound_ptr_add(p, offset)`. The **return value replaces the sum**: the
  program uses whatever pointer the runtime returns.
- When that sum is immediately used for a load or store of an object of size
  1, 2, 4, 8, 12 or 16 bytes, the compiler retargets the same call to
  `__bound_ptr_indirN(p, offset)` with N the access size (12 is x87 `long
  double` storage on x86_64; 16 covers `long double` on AArch64, 16-byte
  structs and vectors). Only one of the two functions is called per access.
- For other access sizes (struct copies of other sizes, bit-field
  containers, ...) the `__bound_ptr_add` call stays.
- Plain dereferences `*p` and lvalues not produced by arithmetic are checked
  the same way with `offset` 0.
- `p` is always the **base pointer** of the arithmetic, so the region is
  chosen by `p`, not by `p + offset`. This is what lets a pointer one past
  the end be moved back into the object.
- Constant expressions and code in `sizeof`/unevaluated contexts are not
  instrumented. Pointer differences (`p - q`) and comparisons are not
  instrumented.

### 2.2 Stack objects (emitted by prologue/epilogue code)

```
void __bound_local_new(void *table);
void __bound_local_delete(void *table);
```

DLL-forwarded.

- `table` points at the function's local-object table in the read-only
  section `.lbounds` (section 3.2).
- `__bound_local_new` is called right after the function prologue (frame
  pointer set up, before user code), only if the table is non-empty.
- `__bound_local_delete` is called in the epilogue before the frame is torn
  down if the table is non-empty **or** the function called `alloca` (any
  call whose callee is the `alloca` identifier, which includes the calls the
  compiler itself makes for VLAs) or `setjmp`-family functions. In the latter
  case the table may be empty (just its terminator).
- The compiler preserves the function's return value around the
  `__bound_local_delete` call itself (x86_64: RAX, RDX, XMM0, XMM1; AArch64:
  X0, X1, Q0), so the runtime is an ordinary C function.
- Frame association: entries are relative to the **caller's frame pointer at
  the time of the call** (RBP on x86_64, X29 on AArch64). The runtime
  obtains it as the frame address one level up (`__builtin_frame_address(1)`
  inside a function compiled by tcc, which always keeps frame pointers).
  The same "caller's frame pointer" identifies the frame for alloca/VLA
  blocks and setjmp records.

### 2.3 alloca and VLA blocks

```
void __bound_new_region(void *p, size_t size);
```

DLL-forwarded. Registers a stack block `[p, p + size)` that belongs to the
frame identified by the frame-pointer register value at the call. Callers:

- the first-party helpers `__bound_alloca` (x86_64 SysV, AArch64) and
  `__bound_alloca_nr` (Windows x64) in `libtcc1.a` (see
  `docs/cleanroom/runtime/spec/23-alloca.md` §3.4). They do not set up a
  frame of their own, so the frame-pointer register at the call is that of
  the function that called `alloca`. The block itself is `size + 1` bytes
  rounded up to 16 (the extra byte keeps neighbours apart); `size` passed
  here is the requested size.
- AArch64 code generation calls it directly after an inline VLA
  allocation, with p = the new stack pointer and the requested size.
- Under `-b` the compiler renames user calls of `alloca` to
  `__bound_alloca` and routes x86_64 VLAs through it, and flags the function
  so its epilogue calls `__bound_local_delete`.

### 2.4 setjmp / longjmp

```
void __bound_setjmp(jmp_buf env);              /* called with the env pointer */
void __bound_longjmp(jmp_buf env, int val);    /* does not return */
void __bound_siglongjmp(sigjmp_buf env, int val); /* non-Windows; see below */
```

- Before every call to a function named `setjmp`, `_setjmp` (and on
  non-Windows also `sigsetjmp`, `__sigsetjmp`) the compiler emits
  `__bound_setjmp(<first argument>)` and flags the function for
  `__bound_local_delete`. DLL-forwarded.
- `tccdefs.h` renames `longjmp` to `__bound_longjmp` under `-b` (all
  targets), so the checker performs the jump. DLL-forwarded.
- `siglongjmp` is **not** renamed by the compiler for mc's targets; the
  original exports `__bound_siglongjmp` anyway (non-Windows). Keep exporting
  it for source compatibility; it behaves like `__bound_longjmp` but jumps
  with `siglongjmp`.

### 2.5 C library functions renamed by `tccdefs.h`

Under `-b`, the kept `tccdefs.h` declares these with assembler labels, so a
call in checked code goes to the `__bound_` name. On non-Windows targets the
`__builtin_` spelling is renamed too; on Windows only the plain name.
Compiler-generated helper calls use the same names: struct assignment calls
`memmove` (so `__bound_memmove` under `-b`) and zero-initialisation of local
aggregates calls `memset` (so `__bound_memset`).

| Name in user code | Object-level target | Prototype | Targets | DLL-forwarded |
| --- | --- | --- | --- | --- |
| memcpy | `__bound_memcpy` | `void *(void *, const void *, size_t)` | all | yes |
| memmove | `__bound_memmove` | `void *(void *, const void *, size_t)` | all | yes |
| memset | `__bound_memset` | `void *(void *, int, size_t)` | all | yes |
| memcmp | `__bound_memcmp` | `int (const void *, const void *, size_t)` | all | yes |
| strlen | `__bound_strlen` | `size_t (const char *)` (the original returns `int`; return `size_t` as declared) | all | yes |
| strcpy | `__bound_strcpy` | `char *(char *, const char *)` | all | yes |
| strncpy | `__bound_strncpy` | `char *(char *, const char *, size_t)` | all | yes |
| strcmp | `__bound_strcmp` | `int (const char *, const char *)` | all | yes |
| strncmp | `__bound_strncmp` | `int (const char *, const char *, size_t)` | all | yes |
| strcat | `__bound_strcat` | `char *(char *, const char *)` | all | yes |
| strncat | `__bound_strncat` | `char *(char *, const char *, size_t)` | all | yes |
| strchr | `__bound_strchr` | `char *(const char *, int)` | all | yes |
| strrchr | `__bound_strrchr` | `char *(const char *, int)` | all | yes |
| strdup | `__bound_strdup` | `char *(const char *)` | all | yes |
| longjmp | `__bound_longjmp` | see 2.4 | all | yes |
| alloca | `__bound_alloca` | (first-party, libtcc1.a) | all | n/a |
| malloc | `__bound_malloc` | `void *(size_t)` | Windows only | yes |
| free | `__bound_free` | `void (void *)` | Windows only | yes |
| realloc | `__bound_realloc` | `void *(void *, size_t)` | Windows only | yes |
| calloc | `__bound_calloc` | `void *(size_t, size_t)` | Windows only | not in bt-dll today (see note) |
| memalign | `__bound_memalign` | `void *(size_t alignment, size_t size)` | Windows only | not in bt-dll today (see note) |
| mmap | `__bound_mmap` | `void *(void *, size_t, int, int, int, off_t)` | non-Windows | no |
| munmap | `__bound_munmap` | `int (void *, size_t)` | non-Windows | no |

Notes:

- The original declares `__bound_malloc`, `__bound_free`, `__bound_realloc`
  and `__bound_memalign` with an extra trailing "caller" parameter. Compiled
  code never passes it (the renamed declaration has the standard
  prototype), so the replacement must not read it; use the standard
  prototypes.
- A DLL built with `-b` that calls `calloc` or `memalign` references
  `__bound_calloc`/`__bound_memalign`, which `bt-dll.o` does not forward
  today (link failure). If the replacement exports them from the executable,
  the first-party `bt-dll.o` should add them to its bcheck group. Flagged in
  00 as a follow-up.
- On Linux and macOS, `malloc`, `calloc`, `realloc`, `free` and `memalign`
  are **not** renamed (the header only renames the `__builtin_` spellings to
  the plain names). The checker intercepts them by defining the standard
  names itself, section 2.7.

### 2.6 Lifecycle (dictated by `bt-exe.o` and the host)

```
void __bound_init(size_t *globals_table, int mode);
void __bound_exit(void);
void __bound_exit_dll(size_t *globals_table);
void __bound_main_arg(int argc, char **argv, char **envp);
```

- `__bound_init(table, mode)`: callers are `bt-exe.o`'s `__bt_init` for each
  module (exe and `-b` DLLs/shared objects) with mode -1, and the host (mc's
  in-memory runner, kept TinyCC code) with mode 1 right after relocating an
  in-memory program and before running anything in it. The host finds it
  by the name `__bound_init` in the in-memory program. `table` may be null.
  Mode 1 means "the program lives in memory allocated by the host, not in a
  file mapped by the dynamic loader": on Linux/macOS the real allocator must
  then be looked up in the global scope (`RTLD_DEFAULT`), because
  `RTLD_NEXT` from code the dynamic loader does not know fails or crashes
  (notably on macOS). Mode -1 (and 0) means normal executable: look up the
  next definition (`RTLD_NEXT`), falling back to the global scope.
- `__bound_exit()`: the end-of-program processing. The original runs it as a
  destructor of `bcheck.o`. The in-memory host also looks it up by name and
  calls it when the program dies from a fatal signal (before unwinding back
  into mc), so it must be callable from a signal-handler context and more
  than once.
- `__bound_exit_dll(table)`: unregister one module's global objects; called
  by `bt-exe.o`'s `__bt_exit`.
- `__bound_main_arg(argc, argv, envp)`: registers the program arguments and
  environment (51 §5.5). The compiler does not call it: the original makes
  it a constructor where constructors receive `(argc, argv, envp)` (glibc
  `.init_array`, and the Windows startup objects of mc, see
  `docs/cleanroom/runtime/spec/10-win-crtinit.md`), and on in-memory runs the
  run-main object calls constructors with the same arguments. Not a
  constructor on macOS in the original. The name is not referenced by the
  compiler; keep it exported for compatibility.

### 2.7 Interposed standard functions (Linux and macOS only)

`bcheck.o` defines these standard names, which take precedence over the C
library's in the executable. On Linux this is process-wide: tcc's ELF linker
exports an executable definition whose name a linked shared library also
defines (it even assigns such symbols the library's version, a detail its
sources tie to the checker's `signal` interposition), so libc's own internal
calls to `malloc`/`free` bind to the executable's definitions. Verify with a
baseline run (e.g. `getline` buffer freed by the program) rather than
assuming.

```
void *malloc(size_t);
void *calloc(size_t, size_t);
void *realloc(void *, size_t);
void  free(void *);
void *memalign(size_t, size_t);
void (*signal(int, void (*)(int)))(int);
int   sigaction(int, const struct sigaction *, struct sigaction *);
pid_t fork(void);
int   pthread_create(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *);
```

Each must call the real implementation found with `dlsym` (section 2.6 for
which handle). On macOS (two-level namespace) only the program's own calls
reach these; libSystem's internal allocations do not.

The original also defines `signal` on Windows, where it calls a pointer that
is never set, so any `-b` program calling `signal()` on Windows crashes
(confirmed: `RUNTIME ERROR: invalid memory access` at the `signal` call).
The replacement must not crash: on Windows either do not define `signal` at
all or forward it to msvcrt's `signal` (with handler wrapping as in 51 §8).

### 2.8 Public user API (documented TinyCC API, keep the names)

```
void __bounds_checking(int delta);
void __bound_never_fatal(int delta);
void __bound_checking_lock(void);
void __bound_checking_unlock(void);
```

- `__bounds_checking(delta)` adds `delta` to the calling thread's
  "checking off" counter. Checks run only while the counter is 0. Users
  write `__bounds_checking(1)` / `__bounds_checking(-1)` around code to
  exempt (TinyCC documents the macros `BOUNDS_CHECKING_OFF` /
  `BOUNDS_CHECKING_ON` for this). Starts at 0 in every thread.
- `__bound_never_fatal(delta)` adds `delta` to the process-wide never-fatal
  counter (52 §3).
- `__bound_checking_lock()` / `unlock()` acquire and release the checker's
  internal lock (for programs that need the checker quiescent, e.g. around
  `fork` in exotic setups). Must be balanced; the lock is not recursive in
  the original.

Not part of the interface: any other global symbol the original happens to
export (it leaks one debugging helper). Keep the replacement's internals
`static`.

## 3. Data tables emitted by the compiler

Word = pointer-sized unsigned integer (8 bytes on all mc targets). Little
endian.

### 3.1 Global objects: `.bounds`

- For every object with static storage duration that a translation unit
  compiled with `-b` **defines**, named or anonymous (globals, `static`
  variables at any scope, string literals, file-scope compound literals),
  the compiler appends two words to the module's `.bounds` section: the
  object's absolute address (a data relocation the linker/loader resolves)
  and its size in bytes.
- Thread-local (`__thread`/`_Thread_local`) objects also get an entry, but
  its address is the link-time address of the TLS initialisation image, not
  any thread's instance. The checker must tolerate such entries (they
  register an otherwise unused range); accesses to thread-local variables
  are effectively unchecked.
- At link time one terminating zero word is appended after all pairs.
- The debug context record's bounds field points at the start of `.bounds`
  of the module (40 §2). The section is read-only after relocation on ELF
  (RELRO).
- The compiler leaves at least one byte of padding after every such object
  in its section, so two registered globals never touch. Exception: common
  symbols (`-fcommon` tentative definitions) are allocated by the linker
  without that padding.
- Objects defined in translation units compiled without `-b` (and library
  data) are not in the table and are therefore unchecked (51 §1).

### 3.2 Local objects: `.lbounds`

- Per function with tracked locals: a sequence of word pairs (frame offset,
  size) followed by a single zero word. Frame offset is a signed
  displacement from the function's frame pointer (stored as a word,
  two's complement); the object occupies [fp + offset, fp + offset + size).
- Tracked locals: every local array, every local struct/union, and every
  local scalar whose address is taken; this includes parameters whose
  address is taken. All tracked objects of all nested blocks of the function
  appear in one table and are registered for the function's whole lifetime.
- The compiler leaves padding (at least the object's alignment) between
  tracked locals, and allocates struct-return temporaries one byte apart.
- A table can be empty (just the zero word) when the function needs
  `__bound_local_delete` only for alloca/setjmp bookkeeping.
- The zero offset never occurs as a real entry (no object sits exactly at
  the frame pointer), which is why it can terminate the table.

## 4. Index of required names

| Name | Kind | Required by |
| --- | --- | --- |
| `bcheck.o` | file name | compiler (`tcc_add_support`) |
| `__bound_ptr_add`, `__bound_ptr_indir{1,2,4,8,12,16}` | functions | code generation |
| `__bound_local_new`, `__bound_local_delete` | functions | prologue/epilogue |
| `__bound_new_region` | function | alloca helpers, AArch64 VLAs |
| `__bound_setjmp`, `__bound_longjmp` | functions | code generation, `tccdefs.h` |
| `__bound_siglongjmp` | function | compatibility only |
| `__bound_mem{cpy,move,set,cmp}`, `__bound_str{len,cpy,ncpy,cmp,ncmp,cat,ncat,chr,rchr,dup}` | functions | `tccdefs.h` renames, compiler helpers |
| `__bound_malloc`, `__bound_free`, `__bound_realloc`, `__bound_calloc`, `__bound_memalign` | functions | `tccdefs.h` renames (Windows) |
| `__bound_mmap`, `__bound_munmap` | functions | `tccdefs.h` renames (non-Windows) |
| `malloc`, `calloc`, `realloc`, `free`, `memalign`, `signal`, `sigaction`, `fork`, `pthread_create` | interposers | Linux/macOS |
| `__bound_init`, `__bound_exit`, `__bound_exit_dll`, `__bound_main_arg` | functions | `bt-exe.o`, host, constructor |
| `__bounds_checking`, `__bound_never_fatal`, `__bound_checking_lock`, `__bound_checking_unlock` | functions | user programs |
| `tcc_backtrace` (import), `_tcc_backtrace` (optional weak import) | functions | reporting (52) |
| `.bounds`, `.lbounds` | sections | compiler |
| `TCC_BOUNDS_WARN_POINTER_ADD`, `TCC_BOUNDS_PRINT_CALLS`, `TCC_BOUNDS_PRINT_HEAP`, `TCC_BOUNDS_PRINT_STATISTIC`, `TCC_BOUNDS_NEVER_FATAL` | environment variables | documented user interface (52) |
