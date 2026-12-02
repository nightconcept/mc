/* sys/cdefs.h -- a shim in front of the C library's own <sys/cdefs.h>.
 *
 * glibc before 2.43 does
 *
 *   #if !(defined __GNUC__ || defined __clang__)
 *   # define __attribute__(xyz)  // Ignore
 *   #endif
 *
 * and tcc defines neither on Linux, so once any glibc header was included
 * every later __attribute__ in the program -- packed, aligned, constructor,
 * cleanup, ... -- expanded to nothing, silently. tcc implements those
 * attributes; glibc 2.43 exempts it (commit 3ac0112b5daa, "cdefs: allow
 * __attribute__ on tcc", which adds `|| defined __TINYC__`). This shim gives
 * older glibc the same behavior: if including the real header is what
 * defined __attribute__, undefine it again. A definition the program made
 * itself before the include is left alone, and C libraries that never
 * define it (glibc >= 2.43, macOS, the BSDs) are unaffected.
 *
 * mc's runtime include/ is searched before the system directories, so
 * <features.h> (and anything else) reaches the real header through here.
 */
#ifndef __attribute__
#define __MC_CDEFS_OWNS_ATTRIBUTE 1
#endif

#include_next <sys/cdefs.h>

#ifdef __MC_CDEFS_OWNS_ATTRIBUTE
#undef __MC_CDEFS_OWNS_ATTRIBUTE
#undef __attribute__
#endif
