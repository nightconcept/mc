# Windows: DLL startup and default DllMain (replaces `win32/lib/dllcrt1.c` and `dllmain.c`)

Target: windows x86_64.

## 1. Purpose and when it is linked

For DLL output (`-shared`), `pe_add_runtime` (tccpe.c) uses entry symbol
`_dllstart` (on x86_64 there is no stdcall decoration), forces it undefined so
it is pulled from `libtcc1.a`, and makes it the PE entry point. The DLL entry
calls the user's `DllMain`; if the user defines none, the default `DllMain`
member is pulled in from the same archive to satisfy the reference.

Hard-coded names: `_dllstart`, `DllMain`.

## 2. Interface

Two separate archive members (required, so that a user-defined `DllMain`
takes precedence and the default member is never pulled in then):

| Member | Export | Prototype |
| --- | --- | --- |
| DLL entry | `_dllstart` | `BOOL WINAPI _dllstart(HINSTANCE hinst, DWORD reason, LPVOID reserved)` |
| default DllMain | `DllMain` | `BOOL WINAPI DllMain(HINSTANCE hinst, DWORD reason, LPVOID reserved)` |

`WINAPI` is the standard x64 convention. The loader calls `_dllstart` exactly
as it would call a DllMain (Microsoft "DllMain entry point" documentation).

Imports of the entry member: `DllMain`, the four `.init_array`/`.fini_array`
bracket symbols (10-win-crtinit.md). No CRT imports are required.

## 3. Required behavior

### `_dllstart`

1. If `reason == DLL_PROCESS_ATTACH` (1): run constructors with
   `(0, NULL, NULL)` before calling `DllMain`.
2. Call `DllMain(hinst, reason, reserved)` for every reason (process attach,
   thread attach, thread detach, process detach) and keep its result.
3. If `reason == DLL_PROCESS_DETACH` (0): run destructors after `DllMain`
   returns.
4. Thread attach/detach (2, 3) run neither constructors nor destructors.
5. Return `DllMain`'s result unchanged (a FALSE result on process attach makes
   the load fail, per Windows semantics).

### Default `DllMain`

Ignores its arguments and returns TRUE (1).

## 4. Test ideas

- DLL with a constructor that sets a global to 42 and an exported getter; the
  EXE loads it (`LoadLibrary` or import), calls the getter: 42.
- DLL with a destructor that writes a marker file; `FreeLibrary` creates the
  file.
- DLL without `DllMain` builds and loads (default member used).
- DLL whose `DllMain` records each `reason` into a shared buffer; create and
  join a thread in the host: sequence 1, 2, 3, then 0 at `FreeLibrary`;
  constructors ran exactly once (before reason 1 was recorded) and destructors
  exactly once (after reason 0 was recorded).
- DLL whose `DllMain` returns FALSE on attach: `LoadLibrary` returns NULL.
- Inspect the DLL: its entry point RVA is `_dllstart`.
