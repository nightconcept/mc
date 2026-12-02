// SPDX-License-Identifier: MIT OR Apache-2.0
// __dso_handle for ELF modules linked by tcc (normally from the compiler's crtbegin*.o, which tcc does not use).
//
// glibc's atexit/at_quick_exit/pthread_atfork wrappers pass &__dso_handle to
// identify the module that registered a handler (Itanium C++ ABI, "DSO
// Object Destruction API"). Hidden visibility keeps one private copy per
// executable or shared object. Only the address matters; by convention the
// object points to itself.

__attribute__((visibility("hidden"))) void *__dso_handle = &__dso_handle;
