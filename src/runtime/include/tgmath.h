// SPDX-License-Identifier: MIT OR Apache-2.0
// <tgmath.h>: type-generic math macros (C99 7.22, C11 7.25), real types only.
//
// Selection follows C99 7.22p3: if any generic argument is long double the
// l-suffixed function is called, else if any is double or an integer type
// the unsuffixed one, else (all float) the f-suffixed one. The decision is
// made per argument with nested _Generic selections on +(arg) (unary plus
// drops qualifiers and keeps float/long double as they are); arithmetic on
// the arguments is avoided because tcc folds long double into double in
// mixed expressions on targets where both have the same size. _Generic does
// not evaluate its controlling expression and only the chosen branch is
// evaluated, so every argument is evaluated exactly once. tcc has no complex
// types, so the complex-only macros are not provided.

#ifndef __MC_TGMATH_H
#define __MC_TGMATH_H

#include <math.h>

// Pick fcall/dcall/lcall from one, two or three generic arguments.
#define __MC_TG_SEL1(x, fcall, dcall, lcall) \
    _Generic(+(x), float: fcall, long double: lcall, default: dcall)
#define __MC_TG_SEL2(x, y, fcall, dcall, lcall) \
    _Generic(+(x), \
        long double: lcall, \
        float: __MC_TG_SEL1(y, fcall, dcall, lcall), \
        default: _Generic(+(y), long double: lcall, default: dcall))
#define __MC_TG_SEL3(x, y, z, fcall, dcall, lcall) \
    _Generic(+(x), \
        long double: lcall, \
        float: __MC_TG_SEL2(y, z, fcall, dcall, lcall), \
        default: _Generic(+(y), \
            long double: lcall, \
            default: _Generic(+(z), long double: lcall, default: dcall)))

// One generic argument (and possibly a non-generic trailing one).
#define __MC_TG_1(fn, x) __MC_TG_SEL1(x, fn##f(x), fn(x), fn##l(x))
#define __MC_TG_1X(fn, x, a) __MC_TG_SEL1(x, fn##f(x, a), fn(x, a), fn##l(x, a))

// Two generic arguments (and possibly a non-generic trailing one).
#define __MC_TG_2(fn, x, y) __MC_TG_SEL2(x, y, fn##f(x, y), fn(x, y), fn##l(x, y))
#define __MC_TG_2X(fn, x, y, a) \
    __MC_TG_SEL2(x, y, fn##f(x, y, a), fn(x, y, a), fn##l(x, y, a))

// Three generic arguments.
#define __MC_TG_3(fn, x, y, z) \
    __MC_TG_SEL3(x, y, z, fn##f(x, y, z), fn(x, y, z), fn##l(x, y, z))

#define acos(x) __MC_TG_1(acos, x)
#define asin(x) __MC_TG_1(asin, x)
#define atan(x) __MC_TG_1(atan, x)
#define acosh(x) __MC_TG_1(acosh, x)
#define asinh(x) __MC_TG_1(asinh, x)
#define atanh(x) __MC_TG_1(atanh, x)
#define cos(x) __MC_TG_1(cos, x)
#define sin(x) __MC_TG_1(sin, x)
#define tan(x) __MC_TG_1(tan, x)
#define cosh(x) __MC_TG_1(cosh, x)
#define sinh(x) __MC_TG_1(sinh, x)
#define tanh(x) __MC_TG_1(tanh, x)
#define exp(x) __MC_TG_1(exp, x)
#define log(x) __MC_TG_1(log, x)
#define sqrt(x) __MC_TG_1(sqrt, x)
#define fabs(x) __MC_TG_1(fabs, x)
#define cbrt(x) __MC_TG_1(cbrt, x)
#define ceil(x) __MC_TG_1(ceil, x)
#define erf(x) __MC_TG_1(erf, x)
#define erfc(x) __MC_TG_1(erfc, x)
#define exp2(x) __MC_TG_1(exp2, x)
#define expm1(x) __MC_TG_1(expm1, x)
#define floor(x) __MC_TG_1(floor, x)
#define ilogb(x) __MC_TG_1(ilogb, x)
#define lgamma(x) __MC_TG_1(lgamma, x)
#define llrint(x) __MC_TG_1(llrint, x)
#define llround(x) __MC_TG_1(llround, x)
#define log10(x) __MC_TG_1(log10, x)
#define log1p(x) __MC_TG_1(log1p, x)
#define log2(x) __MC_TG_1(log2, x)
#define logb(x) __MC_TG_1(logb, x)
#define lrint(x) __MC_TG_1(lrint, x)
#define lround(x) __MC_TG_1(lround, x)
#define nearbyint(x) __MC_TG_1(nearbyint, x)
#define rint(x) __MC_TG_1(rint, x)
#define round(x) __MC_TG_1(round, x)
#define tgamma(x) __MC_TG_1(tgamma, x)
#define trunc(x) __MC_TG_1(trunc, x)

#define frexp(x, e) __MC_TG_1X(frexp, x, e)
#define ldexp(x, e) __MC_TG_1X(ldexp, x, e)
#define scalbn(x, n) __MC_TG_1X(scalbn, x, n)
#define scalbln(x, n) __MC_TG_1X(scalbln, x, n)
#define nexttoward(x, y) __MC_TG_1X(nexttoward, x, y)

#define atan2(y, x) __MC_TG_2(atan2, y, x)
#define copysign(x, y) __MC_TG_2(copysign, x, y)
#define fdim(x, y) __MC_TG_2(fdim, x, y)
#define fmax(x, y) __MC_TG_2(fmax, x, y)
#define fmin(x, y) __MC_TG_2(fmin, x, y)
#define fmod(x, y) __MC_TG_2(fmod, x, y)
#define hypot(x, y) __MC_TG_2(hypot, x, y)
#define nextafter(x, y) __MC_TG_2(nextafter, x, y)
#define pow(x, y) __MC_TG_2(pow, x, y)
#define remainder(x, y) __MC_TG_2(remainder, x, y)
#define remquo(x, y, q) __MC_TG_2X(remquo, x, y, q)

#define fma(x, y, z) __MC_TG_3(fma, x, y, z)

#endif
