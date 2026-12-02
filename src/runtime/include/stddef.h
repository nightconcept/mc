// SPDX-License-Identifier: MIT OR Apache-2.0
// <stddef.h>: common definitions (C99 7.17, C11 7.19) for mc's tcc.
//
// The underlying types come from the compiler's predefined __SIZE_TYPE__,
// __PTRDIFF_TYPE__, __WCHAR_TYPE__ and __WINT_TYPE__. ssize_t, intptr_t and
// uintptr_t are not standard <stddef.h> names; the Windows headers shipped
// with mc expect this header to provide them, and on Linux/macOS they name
// the same types the system headers use.

#ifndef __MC_STDDEF_H
#define __MC_STDDEF_H

typedef __SIZE_TYPE__ size_t;
typedef __PTRDIFF_TYPE__ ptrdiff_t;
typedef __WCHAR_TYPE__ wchar_t;

typedef __PTRDIFF_TYPE__ ssize_t;
typedef __PTRDIFF_TYPE__ intptr_t;
typedef __SIZE_TYPE__ uintptr_t;

#ifndef NULL
#define NULL ((void *)0)
#endif

#undef offsetof
#define offsetof(type, member) __builtin_offsetof(type, member)

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
// A union of the most strictly aligned scalar types: its alignment is the
// largest fundamental alignment of the target.
typedef union {
    long long __mc_ll;
    long double __mc_ld;
    double __mc_d;
    void *__mc_p;
} max_align_t;
#endif

#endif

// Older glibc <wchar.h> asks for wint_t alone; serve that on every inclusion.
#ifdef __need_wint_t
#ifndef _WINT_T
#define _WINT_T
typedef __WINT_TYPE__ wint_t;
#endif
#undef __need_wint_t
#endif

#undef __need_size_t
#undef __need_ptrdiff_t
#undef __need_wchar_t
#undef __need_NULL
