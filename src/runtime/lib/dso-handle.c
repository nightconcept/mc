// SPDX-License-Identifier: MIT OR Apache-2.0
// __dso_handle for ELF modules linked by tcc (normally from the compiler's crtbegin*.o, which tcc does not use).
//
// glibc's atexit/at_quick_exit/pthread_atfork wrappers pass &__dso_handle to
// identify the module that registered a handler (Itanium C++ ABI, "DSO
// Object Destruction API"). Hidden visibility keeps one private copy per
// executable or shared object. Only the address matters; by convention the
// object points to itself.
//
// The storage is a file-local object and __dso_handle a hidden alias of it,
// so the code below refers to this module's copy without going through the
// global symbol (which a dynamic link could resolve to another module's).

static void *mc_dso_self = &mc_dso_self;
extern void *__dso_handle __attribute__((alias("mc_dso_self"), visibility("hidden")));

// The same ABI has the module call __cxa_finalize(&__dso_handle) when it is
// unloaded, which runs (and drops) the handlers it registered. glibc leaves
// that to the module, so without it a shared object that called atexit and
// was dlclose'd would leave a handler pointing into unmapped code. In an
// executable this runs after exit() has already run every handler, so it
// finds nothing to do.
__attribute__((weak)) void __cxa_finalize(void *dso);

__attribute__((destructor)) static void mc_dso_finalize(void)
{
    if (__cxa_finalize)
        __cxa_finalize(&mc_dso_self);
}
