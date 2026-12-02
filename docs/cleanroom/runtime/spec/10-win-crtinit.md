# Windows: constructor/destructor runner (replaces `win32/lib/crtinit.c`)

## 1. Purpose and use

Not a separate object. The original is a fragment textually included by the
console, GUI and DLL startup sources; it gives each of them two private helpers:
"run all constructors" and "run all destructors". The replacement may be a
shared header with `static` functions, or the logic may be written inline in
each startup object. It must not introduce any new exported symbol (each
startup member must stay self-contained, see 00-overview section 1 rule 3), so
either keep the helpers `static` in each object, or give them a reserved
internal name defined in exactly one archive member that all startup members
reference.

TinyCC (all targets) places a pointer to every function declared with
`__attribute__((constructor))` into an output section named `.init_array`
and every `__attribute__((destructor))` function into `.fini_array`
(tccgen.c, via `add_array`). PE output has no loader support for these
sections, so the startup code walks them itself. The linker
(`tcc_add_linker_symbols` -> `add_init_array_defines` in tccelf.c, also used
for PE) defines four symbols bracketing the sections:

| Object-level symbol | Meaning |
| --- | --- |
| `__init_array_start` | address of the first pointer in `.init_array` |
| `__init_array_end` | one past the last pointer in `.init_array` |
| `__fini_array_start` | address of the first pointer in `.fini_array` |
| `__fini_array_end` | one past the last pointer in `.fini_array` |

If a section is absent, both its start and end symbol are defined to the same
address (so the array is empty). The compiler hard-codes these names.

C declaration guidance: declare them as `extern` arrays of function pointers.
On Windows x86_64 there is no leading underscore, so the C identifiers are the
names above. (On macOS, see 26-runmain.md, the C identifiers lose one leading
underscore.)

## 2. Interface

Imports: the four symbols above. Constructor element type: a function taking
`(int argc, CHAR **argv, CHAR **envp)` and returning `void`, where `CHAR` is
`char` for narrow startup variants and `wchar_t` for wide variants. Constructors
that are declared with no parameters are still called with three arguments;
that is harmless under the Microsoft x64 calling convention. Destructor element
type: `void (*)(void)`.

## 3. Required behavior

1. Run-constructors(argc, argv, envp): call each pointer in the
   `.init_array` range in increasing address order, passing the three
   arguments unchanged. The number of entries is (end - start) / pointer size.
2. Run-destructors(): call each pointer in the `.fini_array` range in
   decreasing address order (last entry first).
3. Null entries: the compiler never emits null entries; the runner may skip
   a null pointer defensively, but must not reorder.
4. Re-entrancy: no locking required (called once, from the startup thread).

## 4. Test ideas

- Two TUs, each with two constructor functions that append a tag to a global
  buffer, and two destructors that append too (print the buffer from the last
  destructor or from an `atexit` handler). Verify constructors run before
  `main` in link order (TU order, declaration order) and destructors run in
  exact reverse order of their array positions.
- A constructor declared as `void f(int argc, char **argv, char **envp)`
  observes the same `argc`/`argv` that `main` receives (console) and
  `(0, NULL, NULL)` in a DLL.
- A program with no constructors/destructors still links and runs (empty
  arrays).
