// SPDX-License-Identifier: MIT OR Apache-2.0
// <float.h>: floating-point limits (C99/C11 5.2.4.2.2, 7.7) for mc's tcc.
//
// float and double are IEEE binary32/binary64 everywhere. long double
// depends on the target as compiled by tcc:
//   Windows x86_64, macOS arm64: same format as double (8 bytes),
//   Linux/macOS x86_64:          x87 80-bit extended (64-bit significand),
//   Linux arm64:                 IEEE binary128 (113-bit significand).
// Every value follows the C11 5.2.4.2.2 formulas with b = 2; limits are
// written as exact hexadecimal constants.

#ifndef __MC_FLOAT_H
#define __MC_FLOAT_H

#define FLT_RADIX 2
#define FLT_ROUNDS 1
// tcc evaluates float and double operations in their own type (SSE, A64 FP).
#define FLT_EVAL_METHOD 0

#define FLT_MANT_DIG 24
#define FLT_DIG 6
#define FLT_MIN_EXP (-125)
#define FLT_MIN_10_EXP (-37)
#define FLT_MAX_EXP 128
#define FLT_MAX_10_EXP 38
#define FLT_MAX 0x1.fffffep127F
#define FLT_EPSILON 0x1p-23F
#define FLT_MIN 0x1p-126F

#define DBL_MANT_DIG 53
#define DBL_DIG 15
#define DBL_MIN_EXP (-1021)
#define DBL_MIN_10_EXP (-307)
#define DBL_MAX_EXP 1024
#define DBL_MAX_10_EXP 308
#define DBL_MAX 0x1.fffffffffffffp1023
#define DBL_EPSILON 0x1p-52
#define DBL_MIN 0x1p-1022

#if defined(_WIN32) || (defined(__APPLE__) && defined(__aarch64__))
// long double is double.
#define LDBL_MANT_DIG 53
#define LDBL_DIG 15
#define LDBL_MIN_EXP (-1021)
#define LDBL_MIN_10_EXP (-307)
#define LDBL_MAX_EXP 1024
#define LDBL_MAX_10_EXP 308
#define LDBL_MAX 0x1.fffffffffffffp1023L
#define LDBL_EPSILON 0x1p-52L
#define LDBL_MIN 0x1p-1022L
#define __MC_LDBL_TRUE_MIN 0x1p-1074L
#define __MC_LDBL_DECIMAL_DIG 17
#elif defined(__aarch64__)
// IEEE binary128.
#define LDBL_MANT_DIG 113
#define LDBL_DIG 33
#define LDBL_MIN_EXP (-16381)
#define LDBL_MIN_10_EXP (-4931)
#define LDBL_MAX_EXP 16384
#define LDBL_MAX_10_EXP 4932
#define LDBL_MAX 0x1.ffffffffffffffffffffffffffffp16383L
#define LDBL_EPSILON 0x1p-112L
#define LDBL_MIN 0x1p-16382L
#define __MC_LDBL_TRUE_MIN 0x1p-16494L
#define __MC_LDBL_DECIMAL_DIG 36
#else
// x87 80-bit extended precision.
#define LDBL_MANT_DIG 64
#define LDBL_DIG 18
#define LDBL_MIN_EXP (-16381)
#define LDBL_MIN_10_EXP (-4931)
#define LDBL_MAX_EXP 16384
#define LDBL_MAX_10_EXP 4932
#define LDBL_MAX 0x1.fffffffffffffffep16383L
#define LDBL_EPSILON 0x1p-63L
#define LDBL_MIN 0x1p-16382L
#define __MC_LDBL_TRUE_MIN 0x1p-16445L
#define __MC_LDBL_DECIMAL_DIG 21
#endif

// Decimal digits needed to round-trip the widest type.
#define DECIMAL_DIG __MC_LDBL_DECIMAL_DIG

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
#define FLT_DECIMAL_DIG 9
#define DBL_DECIMAL_DIG 17
#define LDBL_DECIMAL_DIG __MC_LDBL_DECIMAL_DIG
#define FLT_HAS_SUBNORM 1
#define DBL_HAS_SUBNORM 1
#define LDBL_HAS_SUBNORM 1
#define FLT_TRUE_MIN 0x1p-149F
#define DBL_TRUE_MIN 0x1p-1074
#define LDBL_TRUE_MIN __MC_LDBL_TRUE_MIN
#endif

#endif
