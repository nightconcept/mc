# Linux: `__dso_handle` (replaces `lib/dsohandle.c`)

Targets: linux x86_64, linux arm64 (in `libtcc1.a`). Not on Windows or macOS.

## 1. Purpose and when it is linked

On ELF platforms each executable and shared object needs a unique, hidden
symbol `__dso_handle` whose address identifies that module. It is normally
supplied by the compiler's start files (`crtbegin*.o`), which TinyCC does not
link (tccelf.c `tccelf_add_crtbegin` only adds libc's `crt1.o`/`crti.o`). It is
referenced by glibc's `libc_nonshared.a` (pulled in through the `libc.so`
linker script): glibc's `atexit`, `at_quick_exit` and `pthread_atfork` are
small static wrappers that pass `__dso_handle` to `__cxa_atexit`,
`__cxa_at_quick_exit` and `__register_atfork`, so that handlers registered by a
shared object can be run or dropped when it is unloaded (Itanium C++ ABI,
"DSO Object Destruction API"). So every Linux program that calls `atexit`
pulls this member in.

The name is fixed by the platform ABI.

## 2. Interface

| Symbol | Type | Binding | Visibility | Section |
| --- | --- | --- | --- | --- |
| `__dso_handle` | `void *` (one pointer-sized data object) | global | hidden (`STV_HIDDEN`) | initialized data |

Hidden visibility is required so that each module (the executable and every
shared object built with mc) resolves its own copy and the symbol is not
exported/interposed.

## 3. Required behavior

1. Define the object with hidden visibility, initialized to its own address
   (the value is irrelevant to glibc, only the address is used, but a
   self-pointer is the conventional value; zero is used by some start files
   for executables and is also acceptable).
2. No code.

## 4. Test ideas

- `atexit(handler)` in a program built by mc on Linux links (no undefined
  `__dso_handle`) and the handler runs at exit.
- Shared library built by mc (`-shared`) that calls `atexit` from a
  constructor; the host `dlopen`s and `dlclose`s it: the handler runs at
  `dlclose` (glibc runs DSO-registered handlers on unload) and the process
  does not crash at exit.
- `readelf --dyn-syms` on the executable and on the shared object:
  `__dso_handle` is not exported. Two shared objects built by mc, each
  printing `&__dso_handle` (declared `extern void *__dso_handle;`), print
  different addresses.
