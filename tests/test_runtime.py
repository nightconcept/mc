#!/usr/bin/env python3
"""Runtime-support tests: programs that exercise mc's own runtime objects and headers.

Covers the first-party replacements in src/runtime/lib/ and
src/runtime/include/: Windows startup (console/GUI/wide/DLL), __chkstk,
alloca and VLAs, __va_arg, the bit builtins, atomics, the standard headers
(float.h, stddef.h, tgmath.h, ...), the -run exit machinery (runmain.o),
test coverage (tcov) and tcc_backtrace (bt-log.o/bt-dll.o). Every program is
compiled with the built `mc tcc`, so these run against the embedded runtime.
Called from tests/test_toolchain.py; also runnable on its own after a build.
"""
import os
import platform
import re
import shutil
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))
from _env import BUILD_DIR, EXE, IS_LINUX, IS_WINDOWS  # noqa: E402

MC = BUILD_DIR / f"mc{EXE}"
IS_ARM64 = platform.machine().lower() in ("arm64", "aarch64")
# Where build.py staged the runtime objects (our own bt-log.o, for the
# no-engine fallback test).
RUNTIME_LIB = BUILD_DIR / "mc-runtime" / ("lib" if IS_WINDOWS else "")


class Ctx:
    def __init__(self, root):
        self.root = root

    def dir(self, name):
        d = self.root / name
        d.mkdir(parents=True, exist_ok=True)
        return d


def mc(*args, cwd, env=None, timeout=180, **kw):
    return subprocess.run(
        [str(MC), *map(str, args)], cwd=cwd, env=env, capture_output=True, text=True,
        timeout=timeout, stdin=subprocess.DEVNULL, **kw,
    )


def write(d, name, text):
    path = d / name
    path.write_text(text, encoding="utf-8", newline="\n")
    return path


def compile_ok(d, *args):
    res = mc("tcc", *args, cwd=d)
    assert res.returncode == 0, f"mc tcc {' '.join(map(str, args))} failed:\n{res.stdout}{res.stderr}"
    return res


def build_exe(d, name, src, *flags):
    write(d, f"{name}.c", src)
    exe = d / f"{name}{EXE}"
    compile_ok(d, *flags, f"{name}.c", "-o", exe)
    return exe


def run(cmd, cwd, **kw):
    kw.setdefault("timeout", 120)
    return subprocess.run([str(c) for c in cmd], cwd=cwd, capture_output=True, text=True,
                          stdin=subprocess.DEVNULL, **kw)


def expect_ok(res, what):
    assert res.returncode == 0, f"{what}: rc={res.returncode}\nstdout: {res.stdout}\nstderr: {res.stderr}"
    return res.stdout


def run_ok(d, name, src, *flags, args=()):
    exe = build_exe(d, name, src, *flags)
    return expect_ok(run([exe, *args], d), name)


def check_lines_ok(out, what):
    """Programs print 'FAIL ...' lines for failed checks and 'done' at the end."""
    fails = [line for line in out.splitlines() if line.startswith("FAIL")]
    assert not fails and out.rstrip().endswith("done"), f"{what}:\n{out}"


# Shared C prelude: a CHECK macro that prints failures instead of aborting.
CHECK_H = r'''
#include <stdio.h>
#include <string.h>
static int failures;
#define CHECK(c) do { if (!(c)) { printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #c); failures++; } } while (0)
'''


# ---------------------------------------------------------------------------
# Bit builtins (21-builtin.md)

BUILTINS_C = CHECK_H + r'''
#include <limits.h>
typedef unsigned long long u64;
static int n_ffs(u64 v, int w) { for (int i = 0; i < w; i++) if (v >> i & 1) return i + 1; return 0; }
static int n_clz(u64 v, int w) { int n = 0; for (int i = w - 1; i >= 0 && !(v >> i & 1); i--) n++; return n; }
static int n_ctz(u64 v, int w) { int n = 0; for (int i = 0; i < w && !(v >> i & 1); i++) n++; return n; }
static int n_pop(u64 v, int w) { int n = 0; for (int i = 0; i < w; i++) n += v >> i & 1; return n; }
static int n_clrsb(u64 v, int w) { int s = v >> (w - 1) & 1, n = 0; for (int i = w - 2; i >= 0 && (int)(v >> i & 1) == s; i--) n++; return n; }
static u64 rng = 88172645463325252ull;
static u64 next(void) { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return rng; }

static void one(u64 v) {
    unsigned u32 = (unsigned)v; unsigned long ul = (unsigned long)v; int lw = sizeof(long) * 8;
    CHECK(__builtin_ffs((int)u32) == n_ffs(u32, 32));
    CHECK(__builtin_ffsl((long)ul) == n_ffs(ul, lw));
    CHECK(__builtin_ffsll((long long)v) == n_ffs(v, 64));
    if (u32) { CHECK(__builtin_clz(u32) == n_clz(u32, 32)); CHECK(__builtin_ctz(u32) == n_ctz(u32, 32)); }
    if (ul) { CHECK(__builtin_clzl(ul) == n_clz(ul, lw)); CHECK(__builtin_ctzl(ul) == n_ctz(ul, lw)); }
    if (v) { CHECK(__builtin_clzll(v) == n_clz(v, 64)); CHECK(__builtin_ctzll(v) == n_ctz(v, 64)); }
    CHECK(__builtin_clrsb((int)u32) == n_clrsb(u32, 32));
    CHECK(__builtin_clrsbl((long)ul) == n_clrsb(ul, lw));
    CHECK(__builtin_clrsbll((long long)v) == n_clrsb(v, 64));
    CHECK(__builtin_popcount(u32) == n_pop(u32, 32));
    CHECK(__builtin_popcountl(ul) == n_pop(ul, lw));
    CHECK(__builtin_popcountll(v) == n_pop(v, 64));
    CHECK(__builtin_parity(u32) == (n_pop(u32, 32) & 1));
    CHECK(__builtin_parityl(ul) == (n_pop(ul, lw) & 1));
    CHECK(__builtin_parityll(v) == (n_pop(v, 64) & 1));
}

int main(void) {
    u64 fixed[] = { 0, 1, 2, 3, ~0ull, 0x5555555555555555ull, 0xAAAAAAAAAAAAAAAAull,
                    (u64)INT_MIN, (u64)(unsigned)INT_MIN, (u64)LONG_MIN, (u64)LLONG_MIN, (u64)-1 };
    for (unsigned i = 0; i < sizeof fixed / sizeof fixed[0]; i++) one(fixed[i]);
    for (int i = 0; i < 64; i++) { one(1ull << i); one((1ull << i) - 1); one(~(1ull << i)); }
    for (int i = 0; i < 200000; i++) one(next());
    CHECK(__builtin_ffs(0x10) == 5);
    CHECK(__builtin_clz(1) == 31);
    CHECK(__builtin_clzll(1) == 63);
    CHECK(__builtin_ctz(0x80000000u) == 31);
    CHECK(__builtin_popcountll(~0ull) == 64);
    CHECK(__builtin_parity(7) == 1);
    CHECK(__builtin_clrsb(0) == 31);
    CHECK(__builtin_clrsb(-1) == 31);
    CHECK(__builtin_clrsb(1) == 30);
    CHECK(__builtin_clrsb(INT_MIN) == 0);
    CHECK(__builtin_clrsbll(-1) == 63);
    CHECK(__builtin_clzl(1) == (int)(sizeof(long) * 8 - 1));
    /* zero inputs return the width rather than trapping */
    CHECK(__builtin_clz(0) == 32 && __builtin_ctz(0) == 32 && __builtin_clzll(0) == 64);
    printf("done\n");
    return failures != 0;
}
'''


def builtins_test(ctx):
    d = ctx.dir("builtins")
    check_lines_ok(run_ok(d, "builtins", BUILTINS_C), "builtins")


# ---------------------------------------------------------------------------
# Atomics (22-stdatomic.md)

THREADS_H = r'''
#ifdef _WIN32
#include <windows.h>
typedef HANDLE thr_t;
#define THREAD_FN(name) static DWORD WINAPI name(LPVOID arg)
#define THREAD_RET return 0
static void thr_start(thr_t *t, LPTHREAD_START_ROUTINE fn, void *arg) { *t = CreateThread(NULL, 0, fn, arg, 0, NULL); }
static void thr_join(thr_t t) { WaitForSingleObject(t, INFINITE); CloseHandle(t); }
#else
#include <pthread.h>
typedef pthread_t thr_t;
#define THREAD_FN(name) static void *name(void *arg)
#define THREAD_RET return 0
static void thr_start(thr_t *t, void *(*fn)(void *), void *arg) { pthread_create(t, NULL, fn, arg); }
static void thr_join(thr_t t) { pthread_join(t, NULL); }
#endif
'''

ATOMICS_C = CHECK_H + THREADS_H + r'''
#include <stdatomic.h>
#include <stdint.h>
#define NT 8
#define ITERS 200000
static atomic_int ci; static _Atomic long long cll; static _Atomic short cs; static _Atomic char cc;
static atomic_uint mask; static atomic_int lock; static long plain;

THREAD_FN(worker) {
    int id = (int)(intptr_t)arg;
    for (int i = 0; i < ITERS; i++) {
        atomic_fetch_add(&ci, 1);
        atomic_fetch_add(&cll, 2);
        atomic_fetch_sub(&cs, 1);
        atomic_fetch_add(&cc, 1);
        while (atomic_exchange(&lock, 1)) {}
        plain++;
        atomic_store(&lock, 0);
    }
    atomic_fetch_or(&mask, 1u << id);
    THREAD_RET;
}

int main(void) {
    unsigned char u8 = 255; unsigned short u16 = 0; unsigned int u32 = 5; unsigned long long u64 = 1;
    CHECK(__atomic_fetch_add(&u8, 1, 5) == 255 && u8 == 0);
    CHECK(__atomic_sub_fetch(&u16, 1, 5) == 0xffff && u16 == 0xffff);
    u8 = 0xF0;
    CHECK(__atomic_nand_fetch(&u8, 0x3C, 5) == 0xCF && u8 == 0xCF);
    CHECK(__atomic_fetch_nand(&u32, 3, 5) == 5 && u32 == ~1u);
    _Atomic unsigned long long ax = 1;
    CHECK(atomic_exchange(&ax, 7ull) == 1 && ax == 7);
    u64 = 7;
    CHECK(__atomic_xor_fetch(&u64, 5ull, 5) == 2);
    CHECK(__atomic_and_fetch(&u32, 0xff, 5) == 0xfe);
    CHECK(__atomic_or_fetch(&u16, 0, 5) == 0xffff);
    CHECK(__atomic_fetch_xor(&u16, 0xff00, 5) == 0xffff && u16 == 0x00ff);
    CHECK(__atomic_fetch_and(&u64, 0, 5) == 2 && u64 == 0);
    CHECK(__atomic_add_fetch(&u64, 1ull << 40, 5) == 1ull << 40);
    CHECK(__atomic_fetch_or(&u8, 0x30, 5) == 0xCF && u8 == 0xFF);
    _Atomic signed char sc = -1;
    CHECK(atomic_fetch_add(&sc, 1) == -1 && sc == 0);
    CHECK(atomic_fetch_sub(&sc, 1) == 0 && sc == -1);
    int a = 1, b = 2; _Atomic(int *) p = &a;
    CHECK(atomic_exchange(&p, &b) == &a && p == &b);
    CHECK(atomic_is_lock_free(&cc) && atomic_is_lock_free(&cs) && atomic_is_lock_free(&ci) && atomic_is_lock_free(&cll));
    CHECK(__atomic_is_lock_free(16, 0) == 0);
    CHECK(__atomic_is_lock_free(8, 0) == 1);

    thr_t t[NT];
    for (int i = 0; i < NT; i++) thr_start(&t[i], worker, (void *)(intptr_t)i);
    for (int i = 0; i < NT; i++) thr_join(t[i]);
    CHECK(ci == NT * ITERS);
    CHECK(cll == 2LL * NT * ITERS);
    CHECK(cs == (short)(-NT * ITERS));
    CHECK(cc == (char)(NT * ITERS));
    CHECK(mask == (1u << NT) - 1);
    CHECK(plain == (long)NT * ITERS);
    printf("done\n");
    return failures != 0;
}
'''


def atomics_test(ctx):
    d = ctx.dir("atomics")
    flags = [] if IS_WINDOWS else ["-pthread"]
    check_lines_ok(run_ok(d, "atomics", ATOMICS_C, *flags), "atomics")


# ---------------------------------------------------------------------------
# alloca and VLAs (23-alloca.md), large frames (14-win-chkstk.md)

ALLOCA_C = CHECK_H + r'''
#include <stdint.h>
#ifdef _WIN32
#include <malloc.h>
#else
#include <alloca.h>
#endif
static int sink;
static __attribute__((noinline)) int use_stack(int depth) { volatile char pad[256]; pad[0] = (char)depth; return depth ? use_stack(depth - 1) + pad[0] : 0; }
static int g6(int a, int b, int c, int d, int e, int f, int g, int h) { return a + b + c + d + e + f + g + h; }

static int args_after_alloca(int a, int b, int c, int d) {
    char *p = alloca(40);
    memset(p, 1, 40);
    return a * 1000 + b * 100 + c * 10 + d + g6(1, 2, 3, 4, 5, 6, 7, 8) + p[39];
}
static void loop_alloc(void) { for (int i = 0; i < 1000; i++) { char *p = alloca(64); p[0] = 1; sink += p[0]; } }

static int vla_loop(void) {
    int total = 0;
    for (int i = 0; i < 300; i++) { char v[i + 1]; memset(v, i & 0x7f, i + 1); total += v[i] + v[0]; }
    return total;
}

int main(void) {
    char *p = alloca(100);
    memset(p, 0xAB, 100);
    use_stack(20);
    int intact = 1;
    for (int i = 0; i < 100; i++) intact &= (unsigned char)p[i] == 0xAB;
    CHECK(intact);
    for (int n = 1; n <= 64; n++) CHECK(((uintptr_t)alloca(n) & 15) == 0);
    char *q1 = alloca(40), *q2 = alloca(24);
    CHECK(q2 < q1 && q2 + 24 <= q1);
    for (int i = 0; i < 100000; i++) loop_alloc();
    CHECK(args_after_alloca(1, 2, 3, 4) == 1234 + 36 + 1);
    char *z1 = alloca(0); char *z2 = alloca(0);
    CHECK(z1 != NULL && z1 == z2);
    /* many pages at once (the default stack reserve on Windows is 1 MiB) */
    char *big = alloca(1 << 19);
    big[0] = 1; big[(1 << 19) - 1] = 2;
    CHECK(big[0] + big[(1 << 19) - 1] == 3);
    int n = 300000;
    char v[n];
    v[0] = 3; v[n - 1] = 4;
    CHECK(v[0] + v[n - 1] == 7);
    int expect = 0;
    for (int i = 0; i < 300; i++) expect += 2 * (i & 0x7f);
    CHECK(vla_loop() == expect);
    printf("done\n");
    return failures != 0;
}
'''

FRAMES_C = CHECK_H + r'''
#define BIG(name, size) \
    static __attribute__((noinline)) int name(int k) { volatile char buf[size]; buf[0] = (char)k; buf[sizeof buf - 1] = (char)(k + 1); return buf[0] + buf[sizeof buf - 1]; }
BIG(f4096, 4096) BIG(f4100, 4100) BIG(f8192, 8192) BIG(f100000, 100000) BIG(f64k, 64 * 1024) BIG(f1m, 1024 * 1024 - 64 * 1024)

static __attribute__((noinline)) double params(int a, int b, int c, int d, double e, double f, double g, double h) {
    volatile char buf[20000];
    buf[0] = 1; buf[19999] = 1;
    return a + b * 10 + c * 100 + d * 1000 + e + f * 10 + g * 100 + h * 1000 + buf[0] + buf[19999] - 2;
}
static __attribute__((noinline)) double fparams(double a, double b, double c, double d) {
    volatile char buf[9000]; buf[100] = 0;
    return a + b * 10 + c * 100 + d * 1000 + buf[100];
}
static __attribute__((noinline)) long recurse(int depth) {
    volatile char frame[5000];
    frame[0] = (char)depth; frame[4999] = 1;
    if (depth == 0) return frame[0] + frame[4999];
    return recurse(depth - 1) + frame[0] + frame[4999];
}
static void *seen_frame, *seen_ret;
static __attribute__((noinline)) int framecheck(void) {
    volatile char buf[10000]; buf[0] = 0;
    seen_frame = __builtin_frame_address(0);
    seen_ret = __builtin_return_address(0);
    return buf[0];
}
static int after_call(void) { return 1; }

int main(void) {
    CHECK(f4096(1) == 3); CHECK(f4100(2) == 5); CHECK(f8192(3) == 7);
    CHECK(f100000(4) == 9); CHECK(f64k(5) == 11); CHECK(f1m(6) == 13);
    CHECK(params(1, 2, 3, 4, 5.5, 6.5, 7.5, 8.5) == 4321 + 5.5 + 65 + 750 + 8500);
    CHECK(fparams(1.25, 2.5, 3.75, 4.5) == 1.25 + 25 + 375 + 4500);
    long want = 1;
    for (int i = 1; i <= 100; i++) want += (char)i + 1;
    CHECK(recurse(100) == want + 0);
    framecheck();
    CHECK(seen_frame != 0);
    CHECK(*(void **)((char *)seen_frame + sizeof(void *)) == seen_ret);
    CHECK(after_call());
    printf("done\n");
    return failures != 0;
}
'''


def alloca_test(ctx):
    d = ctx.dir("alloca")
    check_lines_ok(run_ok(d, "alloca", ALLOCA_C), "alloca/VLA")
    check_lines_ok(run_ok(d, "frames", FRAMES_C), "large frames")
    # Same programs in memory (mc run / -run).
    res = mc("tcc", "-run", "frames.c", cwd=d)
    check_lines_ok(expect_ok(res, "frames -run"), "large frames -run")
    # Bounds checking (-b) routes alloca and VLAs through __bound_alloca:
    # in-bounds use works, one byte past the alloca block is reported.
    if IS_ARM64:
        return  # bcheck's arm64 support is not exercised here
    write(d, "bound.c", BOUND_C)
    res = mc("tcc", "-b", "-run", "bound.c", cwd=d)
    assert res.returncode == 0 and "in bounds 2" in res.stdout, f"-b alloca: {res.stdout}{res.stderr}"
    res = mc("tcc", "-b", "-run", "bound.c", "oob", cwd=d)
    assert res.returncode != 0 and "after oob" not in res.stdout and "BCHECK" in res.stderr, (
        f"-b alloca overflow not caught: rc={res.returncode}\n{res.stdout}{res.stderr}")


BOUND_C = r'''
#include <stdio.h>
#include <string.h>
#ifdef _WIN32
#include <malloc.h>
#else
#include <alloca.h>
#endif
int main(int argc, char **argv) {
    int n = 10 + argc;
    char *p = alloca(n);
    memset(p, 1, n);
    char v[n + 5];
    memset(v, 1, n + 5);
    printf("in bounds %d\n", p[n - 1] + v[n + 4]);
    fflush(stdout);
    if (argc > 1) p[n] = 1;
    if (argc > 1) printf("after oob\n");
    return 0;
}
'''


# ---------------------------------------------------------------------------
# va_arg (20-va_list.md, and the stdarg.h part of 30-headers-standard.md)

VAARG_C = CHECK_H + r'''
#include <stdarg.h>
#include <stddef.h>
#include <stdlib.h>
struct dd { double a, b; };
struct fff { float a, b, c; };
struct ld { long a; double b; };
struct big { char c[40]; };

static long sum_ints(int n, ...) { va_list ap; long s = 0; va_start(ap, n); for (int i = 0; i < n; i++) s += va_arg(ap, int); va_end(ap); return s; }
static double sum_doubles(int n, ...) { va_list ap; double s = 0; va_start(ap, n); for (int i = 0; i < n; i++) s += va_arg(ap, double) * (i + 1); va_end(ap); return s; }
static double mixed(int n, ...) {
    va_list ap; double s = 0; va_start(ap, n);
    for (int i = 0; i < n; i++) { s += va_arg(ap, int) * (i + 1); s += va_arg(ap, double) * (i + 2); }
    va_end(ap); return s;
}
static int anchor;
static int wide(int n, ...) {
    va_list ap; va_start(ap, n);
    long long a = va_arg(ap, long long); void *p = va_arg(ap, void *); size_t z = va_arg(ap, size_t);
    va_end(ap);
    return a == 0x123456789abcLL && p == (void *)&anchor && z == (size_t)-5;
}
static double pairs(int n, ...) {
    va_list ap; double s = 0; va_start(ap, n);
    for (int i = 0; i < n; i++) { struct dd v = va_arg(ap, struct dd); s += v.a * (i + 1) + v.b * 100 * (i + 1); }
    va_end(ap); return s;
}
/* seven lone doubles, a two-double struct (on the stack), then one more double (XMM7) */
static int straddle(int n, ...) {
    va_list ap; int ok = 1; va_start(ap, n);
    for (int i = 1; i <= 7; i++) ok &= va_arg(ap, double) == i;
    struct dd v = va_arg(ap, struct dd);
    ok &= v.a == 10.5 && v.b == 20.25;
    ok &= va_arg(ap, double) == 8;
    va_end(ap); return ok;
}
static int structs(int n, ...) {
    va_list ap; int ok = 1; va_start(ap, n);
    struct fff f = va_arg(ap, struct fff); ok &= f.a == 1.5f && f.b == 2.5f && f.c == 3.5f;
    struct ld m = va_arg(ap, struct ld); ok &= m.a == -7 && m.b == 0.125;
    struct big b = va_arg(ap, struct big); ok &= b.c[0] == 'x' && b.c[39] == 'y';
    long double l = va_arg(ap, long double); ok &= l == 1.5L;
    ok &= va_arg(ap, int) == 99;
    va_end(ap); return ok;
}
static int copies(int n, ...) {
    va_list ap, cp; int ok = 1; long s1 = 0, s2 = 0;
    va_start(ap, n);
    va_copy(cp, ap);
    for (int i = 0; i < n; i++) s1 += va_arg(cp, int);
    va_end(cp);
    va_copy(cp, ap);
    for (int i = 0; i < n / 2; i++) s2 += va_arg(cp, int);
    va_end(cp);
    for (int i = 0; i < n; i++) s2 -= va_arg(ap, int);
    va_end(ap);
    ok &= s1 == 210 && s2 == -(210 - 55);
    return ok;
}
static int vfmt(char *buf, size_t n, const char *fmt, ...) { va_list ap; va_start(ap, fmt); int r = vsnprintf(buf, n, fmt, ap); va_end(ap); return r; }
static long vsum(int n, va_list ap) { long s = 0; for (int i = 0; i < n; i++) s += va_arg(ap, long); return s; }
static long vsum_wrap(int n, ...) { va_list ap; va_start(ap, n); long s = vsum(n, ap); va_end(ap); return s; }

int main(void) {
    CHECK(sum_ints(20, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20) == 210);
    double want = 0; for (int i = 1; i <= 20; i++) want += (i + 0.5) * i;
    CHECK(sum_doubles(20, 1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, 8.5, 9.5, 10.5, 11.5, 12.5, 13.5, 14.5, 15.5, 16.5, 17.5, 18.5, 19.5, 20.5) == want);
    want = 0; for (int i = 0; i < 15; i++) want += (i + 1) * (i + 1) + (i + 0.25) * (i + 2);
    CHECK(mixed(15, 1, 0.25, 2, 1.25, 3, 2.25, 4, 3.25, 5, 4.25, 6, 5.25, 7, 6.25, 8, 7.25, 9, 8.25, 10, 9.25, 11, 10.25, 12, 11.25, 13, 12.25, 14, 13.25, 15, 14.25) == want);
    CHECK(wide(0, 0x123456789abcLL, (void *)&anchor, (size_t)-5));
    struct dd p[6] = { {1, 2}, {3, 4}, {5, 6}, {7, 8}, {9, 10}, {11, 12} };
    want = 0; for (int i = 0; i < 6; i++) want += p[i].a * (i + 1) + p[i].b * 100 * (i + 1);
    CHECK(pairs(6, p[0], p[1], p[2], p[3], p[4], p[5]) == want);
    struct dd pr = { 10.5, 20.25 };
    CHECK(straddle(0, 1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, pr, 8.0));
    struct fff f = { 1.5f, 2.5f, 3.5f }; struct ld m = { -7, 0.125 }; struct big b; memset(&b, 0, sizeof b); b.c[0] = 'x'; b.c[39] = 'y';
    CHECK(structs(0, f, m, b, 1.5L, 99));
    CHECK(copies(20, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20));
    char buf[128];
    vfmt(buf, sizeof buf, "%d %.2f %s %ld %c", 42, 2.5, "str", 123456789L, 'z');
    CHECK(strcmp(buf, "42 2.50 str 123456789 z") == 0);
    CHECK(vsum_wrap(9, 1L, 2L, 3L, 4L, 5L, 6L, 7L, 8L, 9L) == 45);
    snprintf(buf, sizeof buf, "%d %f %s %.3Lf", 7, 0.5, "ok", 2.25L);
    CHECK(strcmp(buf, "7 0.500000 ok 2.250") == 0);
    printf("done\n");
    return failures != 0;
}
'''


def vaarg_test(ctx):
    d = ctx.dir("vaarg")
    check_lines_ok(run_ok(d, "vaarg", VAARG_C), "va_arg")
    check_lines_ok(expect_ok(mc("tcc", "-run", "vaarg.c", cwd=d), "va_arg -run"), "va_arg -run")


# ---------------------------------------------------------------------------
# Standard headers (30-headers-standard.md)

FLOAT_C = CHECK_H + r'''
#include <float.h>
#include <math.h>
#include <stdlib.h>
static volatile float vf; static volatile double vd; static volatile long double vl;
int main(void) {
    CHECK(FLT_RADIX == 2 && FLT_ROUNDS == 1 && FLT_EVAL_METHOD == 0);
    CHECK(FLT_MAX == nextafterf(INFINITY, 0));
    CHECK(DBL_MAX == nextafter(INFINITY, 0));
    CHECK(LDBL_MAX == nextafterl(INFINITY, 0));
    vf = 1.0f + FLT_EPSILON; CHECK(vf != 1.0f); vf = 1.0f + FLT_EPSILON / 2; CHECK(vf == 1.0f);
    vd = 1.0 + DBL_EPSILON; CHECK(vd != 1.0); vd = 1.0 + DBL_EPSILON / 2; CHECK(vd == 1.0);
    vl = 1.0L + LDBL_EPSILON; CHECK(vl != 1.0L); vl = 1.0L + LDBL_EPSILON / 2; CHECK(vl == 1.0L);
    CHECK(fpclassify(DBL_MIN) == FP_NORMAL && fpclassify(DBL_MIN / 2) == FP_SUBNORMAL);
    CHECK(fpclassify(FLT_MIN) == FP_NORMAL && fpclassify(FLT_MIN / 2) == FP_SUBNORMAL);
    vd = DBL_TRUE_MIN / 2; CHECK(vd == 0 && DBL_TRUE_MIN > 0);
    vf = FLT_TRUE_MIN / 2; CHECK(vf == 0 && FLT_TRUE_MIN > 0);
    vl = LDBL_TRUE_MIN; CHECK(vl > 0); vl = vl / 2; CHECK(vl == 0);
    vl = LDBL_MIN; CHECK(vl / 2 > 0 && LDBL_MIN > 0);
#if defined(_WIN32) || (defined(__APPLE__) && defined(__aarch64__))
    CHECK(sizeof(long double) == 8 && LDBL_MANT_DIG == 53 && LDBL_MAX_EXP == 1024);
#elif defined(__aarch64__)
    CHECK(sizeof(long double) == 16 && LDBL_MANT_DIG == 113);
#else
    CHECK(LDBL_MANT_DIG == 64 && LDBL_MAX_EXP == 16384);
#endif
    CHECK(DECIMAL_DIG == LDBL_DECIMAL_DIG && FLT_DECIMAL_DIG == 9 && DBL_DECIMAL_DIG == 17);
    CHECK(FLT_HAS_SUBNORM == 1 && DBL_HAS_SUBNORM == 1 && LDBL_HAS_SUBNORM == 1);
    CHECK(FLT_DIG == 6 && DBL_DIG == 15 && FLT_MANT_DIG == 24 && DBL_MANT_DIG == 53);
    CHECK(FLT_MIN_10_EXP == -37 && FLT_MAX_10_EXP == 38 && DBL_MIN_10_EXP == -307 && DBL_MAX_10_EXP == 308);
    double vals[] = { 0.1, 1.0 / 3, 2.0 / 3e300, DBL_MAX, DBL_MIN, DBL_TRUE_MIN };
    for (unsigned i = 0; i < sizeof vals / sizeof vals[0]; i++) {
        char buf[64]; double back;
        snprintf(buf, sizeof buf, "%.*g", DBL_DECIMAL_DIG, vals[i]);
        back = strtod(buf, 0);
        CHECK(back == vals[i]);
    }
    printf("done\n");
    return failures != 0;
}
'''

HEADERS_C = CHECK_H + r'''
#include <stddef.h>
#include <stdbool.h>
#include <stdalign.h>
#include <stdnoreturn.h>
#include <stdarg.h>
#include <stdlib.h>
#if !(true == 1 && false == 0 && __bool_true_false_are_defined && __alignas_is_defined && __alignof_is_defined)
#error stdbool/stdalign macros
#endif
#ifndef _VA_LIST_DEFINED
#error _VA_LIST_DEFINED
#endif
_Static_assert(sizeof(size_t) == sizeof(void *), "size_t");
_Static_assert(sizeof(ptrdiff_t) == sizeof(void *), "ptrdiff_t");
_Static_assert(sizeof(intptr_t) == sizeof(void *) && sizeof(uintptr_t) == sizeof(void *), "intptr_t");
struct s { char a; double b; };
static char by_offset[offsetof(struct s, b)];
_Static_assert(sizeof by_offset == 8, "offsetof");
static __gnuc_va_list gva;
noreturn static void bye(void) { exit(0); }
static int tg(void);
int main(void) {
    CHECK(NULL == (void *)0);
#ifdef _WIN32
    CHECK(sizeof(wchar_t) == 2);
#else
    CHECK(sizeof(wchar_t) == 4);
#endif
#if __STDC_VERSION__ >= 201112L
# if defined(_WIN32) || defined(__APPLE__)
    CHECK(_Alignof(max_align_t) == 8);
# else
    CHECK(_Alignof(max_align_t) == 16);
# endif
#endif
    bool b = 5; CHECK(b == 1);
    alignas(16) char buf[16]; CHECK(((uintptr_t)buf & 15) == 0);
    CHECK(alignof(double) == 8);
    (void)gva;
    CHECK(tg());
    printf("done\n");
    fflush(stdout);
    bye();
}
#include <tgmath.h>
#define T(e) _Generic((e), float: 'f', double: 'd', long double: 'l', default: '?')
static int tg(void) {
    int ok = 1, i = 4;
    ok &= T(sqrt(2.0f)) == 'f' && T(sqrt(2.0)) == 'd' && T(sqrt(2)) == 'd';
    ok &= T(pow(2.0f, 3)) == 'd' && T(pow(2.0f, 3.0f)) == 'f' && T(pow(2.0L, 1.0f)) == 'l';
    ok &= T(ldexp(1.0f, 3)) == 'f' && T(nexttoward(1.0f, 2.0L)) == 'f' && T(fma(1.0f, 2.0f, 3)) == 'd';
    ok &= T(fabs(-1.0L)) == 'l' && T(atan2(1.0f, 1.0f)) == 'f' && T(remquo(1.0f, 2.0f, &i)) == 'f';
    ok &= sqrt(16.0f) == 4.0f && pow(2.0, 10) == 1024.0 && ldexp(1.0f, 3) == 8.0f && fabs(-2) == 2.0;
    i = 4;
    double r = sqrt(i++);
    ok &= r == 2.0 && i == 5;
    return ok;
}
'''

ORDER_C = r'''
#include <stdarg.h>
#include <stdio.h>
#include <wchar.h>
int main(void) { va_list ap; (void)ap; printf("done\n"); return 0; }
'''


def headers_test(ctx):
    d = ctx.dir("headers")
    lm = [] if IS_WINDOWS else ["-lm"]
    # The C11 additions (*_DECIMAL_DIG, *_TRUE_MIN, *_HAS_SUBNORM) need -std=c11.
    check_lines_ok(run_ok(d, "float_c11", FLOAT_C, "-std=c11", *lm), "float.h")
    check_lines_ok(run_ok(d, "headers", HEADERS_C, "-std=c11", *lm), "std headers (c11)")
    check_lines_ok(run_ok(d, "headers99", HEADERS_C, *lm), "std headers (c99)")
    # Include order with the C library's headers, both ways round.
    check_lines_ok(run_ok(d, "order1", ORDER_C), "stdarg then stdio")
    check_lines_ok(run_ok(d, "order2", ORDER_C.replace("#include <stdarg.h>\n#include <stdio.h>",
                                                       "#include <stdio.h>\n#include <stdarg.h>")), "stdio then stdarg")
    if IS_WINDOWS:
        src = '#include <windows.h>\n#include <stdint.h>\n#include <stddef.h>\n#include <stdio.h>\nint main(void){ MemoryBarrier(); printf("done\\n"); return 0; }\n'
        check_lines_ok(run_ok(d, "winhdr", src), "windows.h + stdint.h")
    if IS_LINUX:
        for name, pre in (("wint1", ""), ("wint2", "#include <stddef.h>\n")):
            src = pre + '#include <wchar.h>\n#include <stdio.h>\nint main(void){ wint_t w = L\'a\'; printf(w == 97 ? "done\\n" : "FAIL\\n"); return 0; }\n'
            check_lines_ok(run_ok(d, name, src), f"wchar.h wint_t ({name})")


# ---------------------------------------------------------------------------
# Constructors/destructors across TUs (10-win-crtinit.md; all targets)

# Programs that use __attribute__ declare those functions before including any
# C library header: on Linux, glibc's <sys/cdefs.h> defines __attribute__ to
# nothing for compilers that do not define __GNUC__ (tcc does not), so an
# attribute after a glibc header is silently dropped (a pre-existing tcc/glibc
# interaction, not a runtime matter).
ATTR_FIRST = r'''
#define CTOR __attribute__((constructor))
#define DTOR __attribute__((destructor))
'''

CTORS_A = ATTR_FIRST + r'''
CTOR static void ca1(int argc, char **argv, char **envp);
CTOR static void ca2(void);
DTOR static void da1(void);
DTOR static void da2(void);
#include <stdio.h>
#include <string.h>
char order[256];
void add(const char *t) { strcat(order, t); strcat(order, " "); }
static int ctor_argc = -1; static char **ctor_argv;
__attribute__((constructor)) static void ca1(int argc, char **argv, char **envp) { add("ca1"); ctor_argc = argc; ctor_argv = argv; (void)envp; }
__attribute__((constructor)) static void ca2(void) { add("ca2"); }
__attribute__((destructor)) static void da1(void) { add("da1"); printf("%s\n", order); fflush(stdout); }
__attribute__((destructor)) static void da2(void) { add("da2"); }
int main(int argc, char **argv) {
    add("main");
    printf("argc %d same %d\n", argc, ctor_argc == argc && ctor_argv == argv);
    return 0;
}
'''
CTORS_B = r'''
void add(const char *t);
__attribute__((constructor)) static void cb1(void) { add("cb1"); }
__attribute__((constructor)) static void cb2(void) { add("cb2"); }
__attribute__((destructor)) static void db1(void) { add("db1"); }
__attribute__((destructor)) static void db2(void) { add("db2"); }
'''


def ctors_test(ctx):
    d = ctx.dir("ctors")
    write(d, "a.c", CTORS_A)
    write(d, "b.c", CTORS_B)
    exe = d / f"ctors{EXE}"
    compile_ok(d, "a.c", "b.c", "-o", exe)
    out = expect_ok(run([exe, "x", "y"], d), "ctors").split("\n")
    assert out[0] == "argc 3 same 1", out
    assert out[1] == "ca1 ca2 cb1 cb2 main db2 db1 da2 da1 ", out
    write(d, "empty.c", "int main(void){return 0;}\n")
    compile_ok(d, "empty.c", "-o", d / f"empty{EXE}")
    expect_ok(run([d / f"empty{EXE}"], d), "no ctors")


# ---------------------------------------------------------------------------
# -run exit machinery (26-runmain.md)

RUNMAIN_C = ATTR_FIRST + r'''
DTOR static void dtor(void);
CTOR static void ctor(int argc, char **argv);
#include <stdio.h>
#include <stdlib.h>
int on_exit(void (*fn)(int, void *), void *arg);
static void h1(void) { printf("1"); }
static void h2(void) { printf("2"); }
static void hx(void) { printf("x"); exit(1); }
static void ho(int status, void *arg) { printf("%d %p|", status, arg); }
static void noop(void) {}
__attribute__((destructor)) static void dtor(void) { printf("D"); }
static int seen_argc;
__attribute__((constructor)) static void ctor(int argc, char **argv) { seen_argc = argc; (void)argv; }
static void nested(int code) { exit(code); }
int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "ret";
    if (!strcmp(mode, "ret3")) return 3;
    if (!strcmp(mode, "exit5")) nested(5);
    if (!strcmp(mode, "exit0")) { printf("zero"); exit(0); }
    if (!strcmp(mode, "order")) { atexit(h1); atexit(h2); return 0; }
    if (!strcmp(mode, "orderexit")) { atexit(h1); atexit(h2); exit(0); }
    if (!strcmp(mode, "onexit")) { on_exit(ho, (void *)0x1234); exit(9); }
    if (!strcmp(mode, "many")) {
        int ok = 0, r33;
        for (int i = 0; i < 32; i++) ok += atexit(noop) == 0;
        r33 = atexit(noop);
        printf("%d %d|", ok, r33 != 0);
        return 0;
    }
    if (!strcmp(mode, "reexit")) { atexit(hx); return 0; }
    if (!strcmp(mode, "ctor")) { printf("ctor %d|", seen_argc == argc); return 0; }
    if (!strcmp(mode, "noflush")) { printf("tail-no-newline"); return 0; }
    return 0;
}
'''


def runmain_test(ctx):
    d = ctx.dir("runmain")
    write(d, "rm.c", RUNMAIN_C.replace("#include <stdlib.h>", "#include <stdlib.h>\n#include <string.h>"))

    def r(mode):
        return mc("tcc", "-run", "rm.c", mode, cwd=d)

    res = r("ret3"); assert res.returncode == 3, res
    res = r("exit5"); assert res.returncode == 5 and res.stdout == "D", res
    res = r("exit0"); assert res.returncode == 0 and res.stdout == "zeroD", res
    res = r("order"); assert res.returncode == 0 and res.stdout == "D21", res
    res = r("orderexit"); assert res.returncode == 0 and res.stdout == "D21", res
    res = r("onexit"); assert res.returncode == 9, res
    assert re.fullmatch(r"D9 (0x)?0*1234\|", res.stdout, re.I), res
    res = r("many"); assert res.returncode == 0 and res.stdout == "32 1|D", res
    res = r("reexit"); assert res.returncode in (0, 1) and res.stdout.startswith("Dx"), res
    res = r("ctor"); assert res.stdout == "ctor 1|D", res
    res = r("noflush"); assert res.stdout == "tail-no-newlineD", res
    # mc run reports the status and keeps working afterwards.
    res = mc("run", "rm.c", "--", "ret3", cwd=d)
    assert res.returncode == 3, res
    res = mc("run", "rm.c", "--", "order", cwd=d)
    assert res.returncode == 0 and res.stdout == "D21", res


# ---------------------------------------------------------------------------
# Coverage (27-tcov.md)

TCOV_MAIN = r'''#include <stdio.h>
int helper(int x);

static int unused(int x) {
    return x * 2;
}

int main(int argc, char **argv) {
    int total = 0;
    for (int i = 0; i < 10; i++) {
        total += i;
    }
    if (argc > 5) {
        total = -1;
    } else {
        total += 1;
    }
    if (argc > 5) total = 0; else total += helper(1);
    printf("%d\n", total);
    return 0;
}
'''
TCOV_HELPER = r'''int helper(int x) {
    return x + 1;
}
'''


def tcov_lines(path):
    """{lineno: count-field} of the main.c section and the header fields."""
    text = path.read_text()
    sections, cur = {}, None
    header = {}
    for line in text.splitlines():
        m = re.match(r"^(.{9}):(.{5}):(.*)$", line)
        assert m, f"bad tcov line {line!r} in\n{text}"
        count, no, rest = m.group(1).strip(), int(m.group(2)), m.group(3)
        if no == 0:
            if rest.startswith("File:"):
                cur = rest[5:].split(" Functions:")[0]
                sections[cur] = {}
            elif cur is None:
                key = rest.split(":")[0]
                header[key] = rest
            continue
        sections[cur][no] = count
    return header, sections, text


def tcov_test(ctx):
    d = ctx.dir("tcov")
    write(d, "main.c", TCOV_MAIN)
    write(d, "helper.c", TCOV_HELPER)
    # A relative -o: given an absolute Windows path, the compiler prefixes the
    # working directory to it when it names the .tcov file.
    exe = d / f"cov{EXE}"

    def build():
        compile_ok(d, "-ftest-coverage", "main.c", "helper.c", "-o", exe.name)

    def runs(n):
        for _ in range(n):
            expect_ok(run([exe], d), "tcov run")

    def report():
        found = list(d.glob("*.tcov"))
        assert len(found) == 1, f"expected one .tcov file, found {found}"
        return tcov_lines(found[0])

    build()
    runs(1)
    header, sections, text = report()
    assert header["Runs"] == "Runs:1", text
    assert header["All"].startswith("All:") and "Files:2" in header["All"] and "Functions:3" in header["All"], text
    main_key = next(k for k in sections if k.endswith("main.c"))
    helper_key = next(k for k in sections if k.endswith("helper.c"))
    assert list(sections) == [main_key, helper_key], f"file order: {list(sections)}"
    if IS_WINDOWS:
        assert "\\" not in main_key, main_key
    m = sections[main_key]
    assert m[1] == "-" and m[2] == "-", text            # include and prototype
    assert m[5] == "#####", text                        # unused function body
    assert m[11] == "10", text                          # loop body
    assert m[14] == "#####", text                       # untaken branch
    assert m[16] == "1", text                           # taken branch
    assert m[18].endswith("*"), text                    # one-line if/else, one side never ran
    assert sections[helper_key][2] == "1", text
    assert "Function:unused 0.00%" in text and "Function:main" in text, text

    runs(2)
    header, sections, text = report()
    assert header["Runs"] == "Runs:3", text
    assert sections[main_key][11] == "30", text
    assert sections[main_key][14] == "#####", text

    # A report rewritten shorter than what is on disk is truncated.
    found = next(d.glob("*.tcov"))
    with open(found, "a", encoding="utf-8") as f:
        f.write("        -:    0:stale trailing text\n" * 50)
    runs(1)
    header, sections, text = report()
    assert header["Runs"] == "Runs:4" and "stale trailing text" not in text, text

    # Concurrent runs serialize on the file lock.
    procs = [subprocess.Popen([str(exe)], cwd=d, stdout=subprocess.DEVNULL) for _ in range(8)]
    for p in procs:
        assert p.wait(timeout=120) == 0
    header, sections, text = report()
    assert header["Runs"] == "Runs:12" and sections[main_key][11] == "120", text

    # Relinking resets the counts.
    build()
    runs(1)
    header, sections, text = report()
    assert header["Runs"] == "Runs:1" and sections[main_key][11] == "10", text


# ---------------------------------------------------------------------------
# Backtraces (28-backtrace.md)

BT_C = r'''
#include <stdio.h>
int tcc_backtrace(const char *fmt, ...);
static __attribute__((noinline)) void inner(void) { tcc_backtrace("hello %d", 5); }
int main(int argc, char **argv) {
    if (argc > 1 && argv[1][0] == 'c') { tcc_backtrace("^x.c^msg"); tcc_backtrace("\001one"); tcc_backtrace("two"); return 0; }
    inner();
    return 0;
}
'''

BT_CRASH_C = r'''
#include <stdio.h>
static __attribute__((noinline)) int crash_in_big_frame(int *p) {
    volatile char big[20000];
    big[0] = 1;
    return *p + big[0];
}
static __attribute__((noinline)) int middle_caller(int *p) { return crash_in_big_frame(p) + 1; }
int main(void) { printf("%d\n", middle_caller((int *)0)); return 0; }
'''


def backtrace_test(ctx):
    d = ctx.dir("bt")
    write(d, "bt.c", BT_C)
    # In memory: tcc's own engine.
    res = mc("tcc", "-bt", "-run", "bt.c", cwd=d)
    assert res.returncode == 0, res
    assert "hello 5" in res.stderr and "inner" in res.stderr and "main" in res.stderr, res.stderr
    assert re.search(r"bt\.c:\d+", res.stderr), res.stderr
    # Executable built with -bt (bt-exe.o + bt-log.o).
    exe = d / f"bt{EXE}"
    compile_ok(d, "-bt", "bt.c", "-o", exe)
    res = run([exe], d)
    assert res.returncode == 0 and "hello 5" in res.stderr and "main" in res.stderr, res
    # No engine linked: bt-log.o alone prints the bare message.
    fb = d / f"fallback{EXE}"
    compile_ok(d, "bt.c", RUNTIME_LIB / "bt-log.o", "-o", fb)
    res = run([fb], d)
    assert res.returncode == 0 and res.stderr.replace("\r\n", "\n") == "hello 5\n", res
    res = run([fb, "c"], d)
    assert res.stderr.replace("\r\n", "\n") == "msg\nonetwo\n", res
    # A fault inside a __chkstk frame: the backtrace still reaches the callers.
    write(d, "crash.c", BT_CRASH_C)
    res = mc("tcc", "-bt", "-run", "crash.c", cwd=d)
    assert res.returncode != 0, res
    assert "crash_in_big_frame" in res.stderr and "middle_caller" in res.stderr and "main" in res.stderr, res.stderr


# ---------------------------------------------------------------------------
# Windows: console startup (11), GUI (12), DLL (13), MemoryBarrier (15)

def pe_subsystem(path):
    data = Path(path).read_bytes()
    opt = struct.unpack_from("<I", data, 0x3C)[0] + 24
    return struct.unpack_from("<H", data, opt + 68)[0]


CONSOLE_C = r'''
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <signal.h>
static void on_signal(int sig) { printf("signal %d\n", sig); fflush(stdout); exit(3); }
static void at_exit(void) { printf("A\n"); }
__attribute__((constructor)) static void c(void) { printf("C\n"); }
__attribute__((destructor)) static void dtor(void) { printf("D\n"); }
int main(int c, char **v, char **e) {
    if (c > 1 && !strcmp(v[1], "ret42")) return 42;
    if (c > 1 && !strcmp(v[1], "exit7")) exit(7);
    if (c > 1 && !strcmp(v[1], "segv")) { signal(SIGSEGV, on_signal); *(volatile int *)0 = 1; return 0; }
    /* msvcrt maps floating-point (not integer) divide faults to SIGFPE */
    if (c > 1 && !strcmp(v[1], "fpe")) { signal(SIGFPE, on_signal); RaiseException(0xC000008E, 0, 0, NULL); return 0; }
    if (c > 1 && !strcmp(v[1], "order")) { atexit(at_exit); printf("M\n"); return 0; }
    printf("argc %d\n", c);
    for (int i = 0; i < c; i++) printf("argv[%d]=%s\n", i, v[i]);
    printf("null %d env %d\n", v[c] == NULL, e && e[0] != NULL);
    return 0;
}
'''

WMAIN_C = r'''
#include <stdio.h>
#include <wchar.h>
int wmain(int c, wchar_t **v) {
    printf("argc %d", c);
    for (int i = 1; i < c; i++) { printf(" |"); for (wchar_t *p = v[i]; *p; p++) printf("%04x", (unsigned)*p); }
    printf("\n");
    return 0;
}
'''

WILD_C = r'''
#include <stdio.h>
int _dowildcard = 1;
int main(int c, char **v) { for (int i = 1; i < c; i++) printf("%s\n", v[i]); return 0; }
'''


def windows_console_test(ctx):
    d = ctx.dir("win-console")
    exe = build_exe(d, "console", CONSOLE_C)
    out = expect_ok(run([exe, "a", "b c", "d"], d), "console args")
    lines = out.splitlines()
    assert lines[0] == "C" and lines[1] == "argc 4", out
    assert lines[3:6] == ["argv[1]=a", "argv[2]=b c", "argv[3]=d"], out
    assert lines[6] == "null 1 env 1" and lines[7] == "D", out
    assert pe_subsystem(exe) == 3, "console subsystem"
    assert run([exe, "ret42"], d).returncode == 42
    assert run([exe, "exit7"], d).returncode == 7
    res = run([exe, "order"], d)
    assert res.stdout.split() == ["C", "M", "D", "A"], res
    res = run([exe, "segv"], d)
    assert res.returncode == 3 and "signal 11" in res.stdout, res
    res = run([exe, "fpe"], d)
    assert res.returncode == 3 and "signal 8" in res.stdout, res

    wexe = build_exe(d, "wide", WMAIN_C)
    out = expect_ok(run([wexe, "\u00e9", "ab"], d), "wmain")
    assert out.strip() == "argc 3 |00e9 |00610062", out
    assert pe_subsystem(wexe) == 3

    # _dowildcard
    wild = d / "wild"
    wild.mkdir()
    for n in ("one.c", "two.c"):
        write(wild, n, "")
    wexe2 = build_exe(d, "wildcard", WILD_C)
    out = expect_ok(run([wexe2, "*.c"], wild), "wildcard on")
    assert sorted(out.split()) == ["one.c", "two.c"], out
    nexe = build_exe(d, "nowild", WILD_C.replace("int _dowildcard = 1;", ""))
    out = expect_ok(run([nexe, "*.c"], wild), "wildcard off")
    assert out.split() == ["*.c"], out

    # -run: arguments, unterminated output flushed, atexit handlers run.
    res = mc("run", "console.c", "--", "x", "y", cwd=d)
    assert res.returncode == 0 and "argc 3" in res.stdout and "argv[1]=x" in res.stdout, res
    assert re.search(r"argv\[0\]=.*console\.c", res.stdout), res
    res = mc("run", "console.c", "--", "order", cwd=d)
    assert res.stdout.split() == ["C", "M", "D", "A"], res
    write(d, "partial.c", '#include <stdio.h>\nint main(void){ printf("no newline"); return 0; }\n')
    res = mc("run", "partial.c", cwd=d)
    assert res.stdout == "no newline", res
    res = mc("run", "wide.c", "--", "x", "y", cwd=d)
    assert res.stdout.strip() == "argc 3 |0078 |0079", res


GUI_C = r'''
#include <windows.h>
#include <stdio.h>
static FILE *out;
__attribute__((constructor)) static void c(void) { out = fopen("gui.out", "w"); fprintf(out, "ctor\n"); }
__attribute__((destructor)) static void d(void) { fprintf(out, "dtor\n"); fclose(out); }
int WINAPI WinMain(HINSTANCE inst, HINSTANCE prev, LPSTR cmd, int show) {
    fprintf(out, "cmd=[%s]\nshow=%d\ninst=%d prev=%d\n", cmd ? cmd : "(null)", show,
            inst == GetModuleHandle(NULL), prev == NULL);
    return 5;
}
'''

WGUI_C = r'''
#include <windows.h>
#include <stdio.h>
int WINAPI wWinMain(HINSTANCE inst, HINSTANCE prev, LPWSTR cmd, int show) {
    FILE *out = fopen("wgui.out", "w");
    fprintf(out, "cmd=");
    for (wchar_t *p = cmd; *p; p++) fprintf(out, "%04x", (unsigned)*p);
    fprintf(out, "\nshow=%d\n", show);
    fclose(out);
    return 6;
}
'''


def windows_gui_test(ctx):
    d = ctx.dir("win-gui")
    exe = build_exe(d, "gui", GUI_C)
    assert pe_subsystem(exe) == 2, "GUI subsystem"
    out_file = d / "gui.out"

    def launch(args, startupinfo=None):
        out_file.unlink(missing_ok=True)
        rc = subprocess.run([str(exe), *args], cwd=d, startupinfo=startupinfo, timeout=60).returncode
        return rc, out_file.read_text().splitlines()

    rc, lines = launch(["one", "two three"])
    assert rc == 5, rc
    assert lines == ["ctor", 'cmd=[one "two three"]', "show=10", "inst=1 prev=1", "dtor"], lines
    rc, lines = launch([])
    assert lines[1] == "cmd=[]", lines
    rc, lines = launch(["quoted arg", "x"])
    assert lines[1] == 'cmd=["quoted arg" x]', lines
    si = subprocess.STARTUPINFO()
    si.dwFlags = subprocess.STARTF_USESHOWWINDOW
    si.wShowWindow = 2  # SW_SHOWMINIMIZED
    rc, lines = launch(["x"], si)
    assert lines[2] == "show=2", lines

    wexe = build_exe(d, "wgui", WGUI_C)
    assert pe_subsystem(wexe) == 2
    rc = subprocess.run([str(wexe), "\u00e9", "z"], cwd=d, timeout=60).returncode
    assert rc == 6
    text = (d / "wgui.out").read_text().splitlines()
    assert text[0] == "cmd=00e9007a" or text[0] == "cmd=00e90020007a", text

    # -run: lpCmdLine starts at the program's first argument.
    out_file.unlink(missing_ok=True)
    res = mc("run", "gui.c", "--", "arg1", "arg2", cwd=d)
    assert res.returncode == 5, res
    lines = out_file.read_text().splitlines()
    assert lines[1].startswith("cmd=[arg1"), lines


DLL_C = r'''
#include <windows.h>
#include <stdio.h>
static int value;
static void note(const char *s) { FILE *f = fopen("dll.log", "a"); fputs(s, f); fclose(f); }
__attribute__((constructor)) static void c(void) { value = 42; note("C"); }
__attribute__((destructor)) static void d(void) { note("D"); }
__declspec(dllexport) int get_value(void) { return value; }
#ifdef WITH_DLLMAIN
BOOL WINAPI DllMain(HINSTANCE h, DWORD reason, LPVOID r) {
    char buf[8]; sprintf(buf, "%lu", reason); note(buf);
#ifdef FAIL_ATTACH
    if (reason == DLL_PROCESS_ATTACH) return FALSE;
#endif
    return TRUE;
}
#endif
'''

DLL_HOST_C = r'''
#include <windows.h>
#include <stdio.h>
static DWORD WINAPI thread(LPVOID arg) { return 0; }
int main(int argc, char **argv) {
    HMODULE h = LoadLibraryA(argv[1]);
    if (!h) { printf("load failed\n"); return 0; }
    int (*get)(void) = (int (*)(void))GetProcAddress(h, "get_value");
    printf("value %d\n", get());
    HANDLE t = CreateThread(NULL, 0, thread, NULL, 0, NULL);
    WaitForSingleObject(t, INFINITE);
    CloseHandle(t);
    FreeLibrary(h);
    return 0;
}
'''


def windows_dll_test(ctx):
    d = ctx.dir("win-dll")
    write(d, "dll.c", DLL_C)
    host = build_exe(d, "host", DLL_HOST_C)
    log = d / "dll.log"

    def load(dll):
        log.unlink(missing_ok=True)
        out = expect_ok(run([host, dll], d), "dll host")
        return out.strip(), log.read_text() if log.exists() else ""

    compile_ok(d, "-shared", "dll.c", "-o", "plain.dll")
    out, text = load("plain.dll")
    assert out == "value 42" and text == "CD", (out, text)

    compile_ok(d, "-shared", "-DWITH_DLLMAIN", "dll.c", "-o", "withmain.dll")
    out, text = load("withmain.dll")
    assert out == "value 42", out
    assert text.startswith("C1") and text.endswith("0D") and "2" in text and "3" in text, text
    assert text.count("C") == 1 and text.count("D") == 1, text

    compile_ok(d, "-shared", "-DWITH_DLLMAIN", "-DFAIL_ATTACH", "dll.c", "-o", "fail.dll")
    out, text = load("fail.dll")
    assert out == "load failed", out


BARRIER_C = THREADS_H + r'''
#include <stdio.h>
#define N 100000
static volatile LONG x, y, r1, r2, go1, go2, done1, done2;
THREAD_FN(t1) { for (LONG i = 1; i <= N; i++) { while (go1 != i) {} x = 1; MemoryBarrier(); r1 = y; done1 = i; } THREAD_RET; }
THREAD_FN(t2) { for (LONG i = 1; i <= N; i++) { while (go2 != i) {} y = 1; MemoryBarrier(); r2 = x; done2 = i; } THREAD_RET; }
int main(void) {
    thr_t a, b; int bad = 0;
    thr_start(&a, t1, 0); thr_start(&b, t2, 0);
    for (LONG i = 1; i <= N; i++) {
        x = y = 0; MemoryBarrier();
        go1 = i; go2 = i;
        while (done1 != i || done2 != i) {}
        if (r1 == 0 && r2 == 0) bad++;
    }
    thr_join(a); thr_join(b);
    printf("bad %d\n", bad);
    return 0;
}
'''


def windows_barrier_test(ctx):
    d = ctx.dir("win-barrier")
    out = run_ok(d, "barrier", BARRIER_C)
    assert out.strip() == "bad 0", out


BTDLL_LIB_C = r'''
int tcc_backtrace(const char *fmt, ...);
__declspec(dllexport) int dll_func(int x) { tcc_backtrace("from dll %d", x); return x + 1; }
'''
BTDLL_HOST_C = r'''
#include <windows.h>
#include <stdio.h>
int main(int argc, char **argv) {
    HMODULE h = LoadLibraryA(argv[1]);
    if (!h) { printf("load failed\n"); return 0; }
    int (*f)(int) = (int (*)(int))GetProcAddress(h, "dll_func");
    printf("got %d\n", f(41));
    return 0;
}
'''


def windows_btdll_test(ctx):
    d = ctx.dir("win-btdll")
    write(d, "lib.c", BTDLL_LIB_C)
    write(d, "host.c", BTDLL_HOST_C)
    compile_ok(d, "-bt", "-shared", "lib.c", "-o", "btlib.dll")
    compile_ok(d, "-bt", "host.c", "-o", f"host_bt{EXE}")
    compile_ok(d, "host.c", "-o", f"host_plain{EXE}")
    res = run([d / f"host_bt{EXE}", "btlib.dll"], d)
    assert res.returncode == 0 and "got 42" in res.stdout and "from dll 41" in res.stderr, res
    res = run([d / f"host_plain{EXE}", "btlib.dll"], d)
    assert res.returncode == 1 and "__bt_init" in res.stderr, res


# ---------------------------------------------------------------------------
# Linux: __dso_handle (24-dsohandle.md); arm64 __clear_cache (25-armflush.md)

DSO_LIB_C = ATTR_FIRST + r'''
CTOR static void init(void);
#include <stdio.h>
#include <stdlib.h>
extern void *__dso_handle;
static void bye(void) { printf("lib handler\n"); fflush(stdout); }
__attribute__((constructor)) static void init(void) { atexit(bye); }
void *lib_handle(void) { return &__dso_handle; }
'''
DSO_HOST_C = r'''
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
static void main_bye(void) { printf("main handler\n"); }
int main(int argc, char **argv) {
    atexit(main_bye);
    void *a = dlopen(argv[1], RTLD_NOW), *b = dlopen(argv[2], RTLD_NOW);
    if (!a || !b) { printf("dlopen: %s\n", dlerror()); return 1; }
    void *(*ha)(void) = (void *(*)(void))dlsym(a, "lib_handle");
    void *(*hb)(void) = (void *(*)(void))dlsym(b, "lib_handle");
    printf("distinct %d exported %d\n", ha() != hb(), dlsym(a, "__dso_handle") != NULL);
    fflush(stdout);
    dlclose(a);
    printf("after dlclose\n");
    return 0;
}
'''


def elf_symbol_visibility(path, name):
    """st_other visibility (0 default, 2 hidden, ...) of `name` in an ELF64 object's .symtab."""
    data = Path(path).read_bytes()
    shoff, = struct.unpack_from("<Q", data, 0x28)
    shentsize, shnum = struct.unpack_from("<HH", data, 0x3A)
    sections = [struct.unpack_from("<IIQQQQIIQQ", data, shoff + i * shentsize) for i in range(shnum)]
    for sh in sections:
        if sh[1] != 2:  # SHT_SYMTAB
            continue
        strtab = sections[sh[6]]
        for off in range(sh[4], sh[4] + sh[5], 24):
            st_name, _info, st_other = struct.unpack_from("<IBB", data, off)
            start = strtab[4] + st_name
            if data[start:data.index(b"\0", start)].decode() == name:
                return st_other & 3
    raise AssertionError(f"{name} not in {path}")


def linux_dso_test(ctx):
    d = ctx.dir("dso")
    # The runtime object defines it hidden. (tcc's linker still lists it in a
    # shared object's dynamic symbols; that is the linker's behaviour, as it
    # was before mc had its own runtime.)
    assert elf_symbol_visibility(BUILD_DIR / "runtime" / "dso-handle.o", "__dso_handle") == 2
    write(d, "lib.c", DSO_LIB_C)
    compile_ok(d, "-shared", "-fPIC", "lib.c", "-o", "liba.so")
    compile_ok(d, "-shared", "-fPIC", "lib.c", "-o", "libb.so")
    exe = build_exe(d, "host", DSO_HOST_C, "-ldl")
    out = expect_ok(run([exe, d / "liba.so", d / "libb.so"], d), "dso host").splitlines()
    assert out[0].startswith("distinct 1 "), out
    assert out[1:3] == ["lib handler", "after dlclose"], out
    # libb's handler (registered after main's) runs first at exit.
    assert out[-2:] == ["lib handler", "main handler"], out


CLEAR_CACHE_C = r'''
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <stdint.h>
void __clear_cache(void *b, void *e);
int main(void) {
    uint32_t *code = mmap(0, 8192, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    code[0] = 0x52800540; code[1] = 0xd65f03c0;   /* mov w0, #42; ret */
    __clear_cache(code, code + 2);
    int a = ((int (*)(void))code)();
    code[0] = 0x52800560;                          /* mov w0, #43 */
    __clear_cache(code, code + 1);
    int b = ((int (*)(void))code)();
    __clear_cache(code, code);
    __clear_cache(code, (char *)code + 8192);
    printf("%d %d\n", a, b);
    return 0;
}
'''


def linux_arm64_clear_cache_test(ctx):
    d = ctx.dir("clear-cache")
    out = run_ok(d, "cc", CLEAR_CACHE_C)
    assert out.strip() == "42 43", out


# ---------------------------------------------------------------------------

def runtime_tests():
    tests = [builtins_test, atomics_test, alloca_test, vaarg_test, headers_test, ctors_test,
             runmain_test, tcov_test, backtrace_test]
    if IS_WINDOWS:
        tests += [windows_console_test, windows_gui_test, windows_dll_test, windows_barrier_test,
                  windows_btdll_test]
    if IS_LINUX:
        tests += [linux_dso_test]
        if IS_ARM64:
            tests += [linux_arm64_clear_cache_test]
    root = Path(tempfile.mkdtemp(prefix="mc-runtime-"))
    failed = []
    try:
        ctx = Ctx(root)
        for t in tests:
            try:
                t(ctx)
                print(f"runtime: {t.__name__} ok", flush=True)
            except (AssertionError, subprocess.TimeoutExpired) as e:
                print(f"runtime: {t.__name__} FAILED\n{e}", flush=True)
                failed.append(t.__name__)
    finally:
        if not failed or not os.environ.get("MC_KEEP_RUNTIME_TMP"):
            shutil.rmtree(root, ignore_errors=True)
        else:
            print(f"runtime: kept {root}")
    if failed:
        sys.exit(f"runtime tests failed: {', '.join(failed)}")


if __name__ == "__main__":
    runtime_tests()
