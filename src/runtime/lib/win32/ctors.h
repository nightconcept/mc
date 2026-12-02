// SPDX-License-Identifier: MIT OR Apache-2.0
// Constructor/destructor array walkers, compiled privately into each Windows startup object.
//
// PE has no loader support for .init_array/.fini_array, so the startup code
// runs them. The linker brackets each array with the __init_array_start/end
// and __fini_array_start/end symbols (equal when the array is empty).
// Define MC_CTOR_CHAR (char or unsigned short) before including; it is the
// character type of the argv/envp handed to constructors.

#ifndef MC_RT_WIN32_CTORS_H
#define MC_RT_WIN32_CTORS_H

typedef void (*mc_ctor_fn)(int argc, MC_CTOR_CHAR **argv, MC_CTOR_CHAR **envp);
typedef void (*mc_dtor_fn)(void);

extern mc_ctor_fn __init_array_start[];
extern mc_ctor_fn __init_array_end[];
extern mc_dtor_fn __fini_array_start[];
extern mc_dtor_fn __fini_array_end[];

// Constructors in array order; each gets the startup arguments.
static void mc_run_ctors(int argc, MC_CTOR_CHAR **argv, MC_CTOR_CHAR **envp)
{
    mc_ctor_fn *it;
    for (it = __init_array_start; it < __init_array_end; ++it) {
        if (*it)
            (*it)(argc, argv, envp);
    }
}

// Destructors from the last array slot down to the first.
static void mc_run_dtors(void)
{
    mc_dtor_fn *it = __fini_array_end;
    while (it > __fini_array_start) {
        --it;
        if (*it)
            (*it)();
    }
}

#endif
