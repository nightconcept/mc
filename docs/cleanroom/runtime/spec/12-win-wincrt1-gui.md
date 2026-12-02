# Windows: GUI startup (replaces `win32/lib/wincrt1.c` and `wincrt1w.c`)

Target: windows x86_64.

## 1. Purpose and when it is linked

`pe_add_runtime` (tccpe.c) checks the program's symbols: if `WinMain` is
defined the entry is `_winstart` (run entry `_runwinmain`), else if `wWinMain`
is defined the entry is `_wwinstart` (run entry `_runwwinmain`). Both give the
PE GUI subsystem, and `user32`/`gdi32` are added to the import libraries. For
`-run` the run entry is called as `int f(int argc, char **argv, char **envp)`.

Hard-coded names: `_winstart`, `_wwinstart`, `_runwinmain`, `_runwwinmain`;
user entry points `WinMain`, `wWinMain`.

## 2. Interface

### Exports (one archive member per entry symbol preferred; at minimum
narrow and wide in separate members)

| Symbol | Prototype |
| --- | --- |
| `_winstart` | `int _winstart(void)`; never returns (calls `exit`) |
| `_wwinstart` | `int _wwinstart(void)`; never returns |
| `_runwinmain` | `int _runwinmain(int argc, char **argv, char **envp)` |
| `_runwwinmain` | `int _runwwinmain(int argc, char **argv, char **envp)` |

### Imports

User program: `int WINAPI WinMain(HINSTANCE, HINSTANCE, LPSTR, int)` or
`int WINAPI wWinMain(HINSTANCE, HINSTANCE, LPWSTR, int)` (WINAPI is the normal
x64 convention).

msvcrt: `__getmainargs` / `__wgetmainargs`, `__set_app_type`, `_controlfp`,
`_XcptFilter`, `exit`, `strstr`/`wcsstr`, `_strdup`/`_wcsdup`, globals
`__argc`, `__argv`/`__wargv`, `_environ`/`_wenviron` (see
11-win-crt1-console.md for signatures and constants).

kernel32: `SetUnhandledExceptionFilter`, `GetStartupInfoA`/`GetStartupInfoW`,
`GetCommandLineA`/`GetCommandLineW`, `GetModuleHandleA`/`GetModuleHandleW`.

## 3. Required behavior

### 3.1 Shared "call WinMain" step, given `first_arg` (may be null)

1. Get the startup info (`GetStartupInfo`). `nCmdShow` is the `wShowWindow`
   field if `dwFlags` has `STARTF_USESHOWWINDOW`, else `SW_SHOWDEFAULT`.
2. Compute `lpCmdLine`, which is the process command line without the program
   name:
   - Let `full` = `GetCommandLine()` (narrow or wide to match the variant).
   - If `first_arg` is non-null, search `full` for the first occurrence of the
     text of `first_arg`. If found, and the character immediately before the
     match is a double quote, include that quote (start one character
     earlier). The command line is the rest of `full` from that point.
   - Otherwise (no arguments, or not found) the command line is a freshly
     allocated empty string.
   This is a heuristic (it can mismatch if `argv[1]` text also appears inside
   the program path); keep it, since programs may depend on getting the
   original quoting of the remaining arguments.
3. Call `_controlfp(0x00010000, 0x00030000)`.
4. Run constructors with `(__argc, argv-global, environ-global)` (narrow or
   wide globals to match the variant).
5. `r = WinMain(GetModuleHandle(NULL), NULL, lpCmdLine, nCmdShow)` (or
   `wWinMain` with the wide command line).
6. Run destructors.
7. Result is `r`.

### 3.2 `_winstart` / `_wwinstart`

1. Install the `_XcptFilter` unhandled-exception filter (as console 3.1 step 1).
2. `__set_app_type(2)` (GUI).
3. `__getmainargs(&__argc, &__argv, &_environ, 0, &si)` (wide:
   `__wgetmainargs` into `__wargv`, `_wenviron`), `si` zeroed, wildcard
   expansion always off.
4. Run 3.1 with `first_arg = argv[1]` if `__argc > 1`, else null.
5. `exit(r)`.

### 3.3 `_runwinmain(argc, argv, envp)` (narrow, `-run`)

1. `__argc = argc`, `__argv = argv`.
2. Return the result of 3.1 with `first_arg = argv[1]` if `argc > 1`, else
   null. (Under `-run`, `GetCommandLine` is mc's command line; the search in
   3.1 step 2 then finds the program's first argument in it.)
3. Unlike the console `-run` entry, no stream flush and no `__run_on_exit`
   call are made (existing behavior). An implementation may add both for
   consistency with 11-win-crt1-console.md 3.3; if so, note it.

### 3.4 `_runwwinmain(argc, argv, envp)` (wide, `-run`)

1. `__wgetmainargs(&__argc, &__wargv, &_wenviron, 0, &si)`.
2. If `argc < __argc`: advance `__wargv` by `__argc - argc` and set
   `__argc = argc`.
3. Return the result of 3.1 (wide) with `first_arg = __wargv[1]` if
   `__argc > 1`, else null.

## 4. Test ideas

- GUI program whose `WinMain` writes `lpCmdLine`, `nCmdShow` and whether
  `hInstance == GetModuleHandle(NULL)` and `hPrev == NULL` to a file, then
  returns 5. Launch with `prog.exe one "two three"`: the file shows
  `one "two three"`; exit code 5; the PE header subsystem is 2 (GUI).
- Same program launched with no arguments: `lpCmdLine` is `""` (non-null).
- Launch with `prog.exe "quoted arg" x`: command line starts with the quote.
- `STARTF_USESHOWWINDOW`: launch via `CreateProcess` with
  `wShowWindow = SW_SHOWMINIMIZED`; `nCmdShow` equals it. Without the flag,
  `SW_SHOWDEFAULT` (10).
- `wWinMain` variant with a non-ASCII argument: wide command line intact.
- Constructor/destructor in a GUI program write to a file in the right order
  around `WinMain`.
- `mc run gui.c arg1`: `WinMain` gets `lpCmdLine` starting with `arg1`.
