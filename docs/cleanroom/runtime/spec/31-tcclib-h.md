# `<tcclib.h>` convenience header (replaces TinyCC top-level `tcclib.h`)

## 1. Purpose and use

Non-standard. A minimal "libc in one header" for quick TinyCC scripts
(`#include <tcclib.h>` instead of the real system headers). `build.py` copies
it into `mc-runtime/include/` on every target. Nothing in mc, its tests or its
documentation uses it, and the compiler does not reference it.

**Recommendation:** stop shipping it (delete the `shutil.copy(... "tcclib.h" ...)`
line in `build.py`) unless a user need is known. If it is kept, replace it as
specified below.

## 2. Required content (if kept)

All declarations use the standard (C99/POSIX) prototypes; parameter names are
free.

1. Includes `<stddef.h>` and `<stdarg.h>`.
2. `<stdlib.h>` subset: `calloc`, `malloc`, `free`, `realloc`, `atoi`,
   `strtol`, `strtoul`, `exit`, plus `void *alloca(size_t)`.
3. `<stdio.h>` subset: an opaque `FILE` type (typedef of an incomplete struct;
   the tag name is free), `#define EOF (-1)`, the three standard streams,
   `fopen`, `fdopen`, `freopen`, `fclose`, `fread`, `fwrite`, `fgetc`,
   `fgets`, `getc`, `getchar`, `ungetc`, `fflush`, `puts`, `putchar`,
   `printf`, `fprintf`, `sprintf`, `snprintf`, `asprintf`, `dprintf`,
   `vprintf`, `vfprintf`, `vsprintf`, `vsnprintf`, `vasprintf`, `vdprintf`,
   `perror`. (The original also declares `gets`, removed in C11; omit it.)
4. `<string.h>` subset: `strcat`, `strchr`, `strrchr`, `strcpy`, `memcpy`,
   `memmove`, `memset`, `strdup`, `strlen`.
5. `<dlfcn.h>` subset: `dlopen`, `dlerror`, `dlsym`, `dlclose`, and the flags
   `RTLD_LAZY`, `RTLD_NOW`, `RTLD_GLOBAL` with the platform's values
   (glibc: 0x001, 0x002, 0x100; macOS: 0x1, 0x2, 0x8). The original uses the
   glibc values everywhere, which is wrong on macOS.
6. Standard streams: on glibc they are `extern FILE *stdin, *stdout, *stderr;`.
   On macOS the libSystem symbols are `__stdinp`, `__stdoutp`, `__stderrp`
   (with `stdin` etc. as macros); on Windows/msvcrt the streams come from
   `__iob_func()`. The original only works on glibc. Either provide correct
   per-platform definitions, or restrict the header to Linux with a clear
   `#error` elsewhere.

## 3. Test ideas

- On Linux: a program using only `<tcclib.h>` that `printf`s, `malloc`s,
  `fopen`s a file, writes and reads it back, and `dlopen`s `libm.so.6` and
  calls `cos` via `dlsym`.
- On each other target: either the same program works, or including the
  header yields the documented `#error`.
- Including `<tcclib.h>` together with `<stdio.h>` is not supported (conflicting
  `FILE`); document it.
