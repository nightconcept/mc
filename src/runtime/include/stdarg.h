// SPDX-License-Identifier: MIT OR Apache-2.0
// <stdarg.h>: variable argument lists (C99 7.15, C11 7.16) for mc's tcc.
//
// The va_list type and the four operations come from the compiler
// (__builtin_va_* are predefined by tcc for every target), so this header
// only gives them their standard names. It always defines everything, even
// when a system header includes it with __need___va_list set.

#ifndef __MC_STDARG_H
#define __MC_STDARG_H

typedef __builtin_va_list va_list;

#define va_start(ap, last) __builtin_va_start(ap, last)
#define va_arg(ap, type) __builtin_va_arg(ap, type)
#define va_end(ap) __builtin_va_end(ap)
#define va_copy(dest, src) __builtin_va_copy(dest, src)

// glibc's <stdio.h>/<wchar.h> (and the Windows headers) name the type this way.
typedef va_list __gnuc_va_list;

// Tells the Windows headers that va_list already exists.
#define _VA_LIST_DEFINED

#endif

#undef __need___va_list
