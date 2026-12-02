#!/usr/bin/env python3
"""Runtime-support tests: programs that exercise mc's own runtime objects and headers.

Covers the first-party replacements in src/runtime/lib/ and
src/runtime/include/: Windows startup (console/GUI/wide/DLL), __chkstk,
alloca and VLAs, __va_arg, the bit builtins, atomics, the standard headers
(float.h, stddef.h, tgmath.h, ...), the -run exit machinery (runmain.o),
test coverage (tcov), tcc_backtrace (bt-log.o/bt-dll.o), the backtrace
engine of -bt executables (bt-exe.o) and the -b bounds checker (bcheck.o).
Every program is compiled with the
built `mc tcc`, so these run against the embedded runtime.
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
# bt-exe.o, the backtrace engine of -bt/-b executables (cleanroom2 spec 40, 41)
#
# Programs are built as executables (the engine in the program, not mc's
# in-memory one) with stabs (-bt) and DWARF (-bt -gdwarf) line info. Expected
# lines are the format TinyCC's engine printed; line numbers come from
# "// @name" markers in the sources.

BT_FORMATS = (("stabs", ["-bt"]), ("dwarf", ["-bt", "-gdwarf"]))


def marks(src):
    """Line number of each '// @name' marker in src (as written to disk)."""
    found = {}
    for number, line in enumerate(src.split("\n"), 1):
        for name in re.findall(r"// @(\w+)", line):
            found[name] = number
    return found


def err_lines(res):
    return [line for line in res.stderr.replace("\r\n", "\n").split("\n") if line]


def bt_build(d, name, src, flags, *extra):
    write(d, f"{name}.c", src)
    exe = d / f"{name}{EXE}"
    compile_ok(d, *flags, f"{name}.c", *extra, "-o", exe)
    return exe


BTX_C = r'''#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <assert.h>
#include <signal.h>
int tcc_backtrace(const char *fmt, ...);
static int sink;
static void f3(int *p)
{
    *p = 1;                          // @store
}
static void f2(int *p)
{
    f3(p);                           // @f2
    sink++;
}
static void f1(int *p)
{
    f2(p);                           // @f1
    sink++;
}
static void hello(void)
{
    tcc_backtrace("hello %d", 5);    // @hello
    sink++;
}
static int divide(int a, int b)
{
    return a / b;                    // @div
}
static int crash_in_big_frame(int *p)
{
    volatile char big[20000];
    big[0] = 1;
    return *p + big[0];              // @big
}
static int recurse(int n, int *p)
{
    if (n == 0)
        f1(p);                       // @rec0
    return recurse(n - 1, p) + 1;    // @rec
}
static int overflow(int n)
{
    volatile char pad[512];
    pad[0] = (char)n;
    return overflow(n + 1) + pad[0]; // @overflow
}
static void long_message(void)
{
    char text[3000];
    memset(text, 'x', sizeof text - 1);
    text[sizeof text - 1] = 0;
    tcc_backtrace("%s", text);
}
int main(int argc, char **argv)
{
    const char *what = argc > 1 ? argv[1] : "";
    printf("before\n");
    if (!strcmp(what, "hello"))
        hello();                     // @mhello
    else if (!strcmp(what, "div"))
        printf("%d\n", divide(7, argc - 2)); // @mdiv
    else if (!strcmp(what, "big"))
        printf("%d\n", crash_in_big_frame(0)); // @mbig
    else if (!strcmp(what, "rec"))
        recurse(12, 0);              // @mrec
    else if (!strcmp(what, "overflow"))
        printf("%d\n", overflow(0));
    else if (!strcmp(what, "abort"))
        abort();
    else if (!strcmp(what, "assert"))
        assert(argc == 1);
    else if (!strcmp(what, "ill"))
        raise(SIGILL);
    else if (!strcmp(what, "bus"))
        raise(SIGBUS);
    else if (!strcmp(what, "long"))
        long_message();
    else
        f1(0);                       // @mcrash
    printf("after\n");
    return 0;
}
'''


def btexe_crash_test(ctx):
    d = ctx.dir("btexe-crash")
    m = marks(BTX_C)
    crash = [f"btx.c:{m['store']}: at f3: RUNTIME ERROR: invalid memory access",
             f"btx.c:{m['f2']}: by f2", f"btx.c:{m['f1']}: by f1"]
    for fmt, flags in BT_FORMATS:
        exe = bt_build(d, "btx", BTX_C, flags)
        # Null store three calls deep: the frames, status 255, and stdout
        # written before the crash still flushed by exit().
        res = run([exe], d)
        assert res.returncode == 255 and res.stdout.split() == ["before"], (fmt, res)
        assert err_lines(res) == crash + [f"btx.c:{m['mcrash']}: by main"], (fmt, res.stderr)
        # tcc_backtrace from a function called by main: two lines, continues.
        res = run([exe, "hello"], d)
        assert res.returncode == 0 and res.stdout.split() == ["before", "after"], (fmt, res)
        assert err_lines(res) == [f"btx.c:{m['hello']}: at hello: hello 5",
                                  f"btx.c:{m['mhello']}: by main"], (fmt, res.stderr)
        # A fault in a function with a 20 KB frame (__chkstk on Windows).
        res = run([exe, "big"], d)
        assert res.returncode == 255, (fmt, res)
        assert err_lines(res) == [f"btx.c:{m['big']}: at crash_in_big_frame: RUNTIME ERROR: invalid memory access",
                                  f"btx.c:{m['mbig']}: by main"], (fmt, res.stderr)
        # Integer division by zero traps on x86_64 only.
        res = run([exe, "div"], d)
        if IS_ARM64:
            assert res.returncode == 0 and not res.stderr, (fmt, res)
        else:
            assert res.returncode == 255, (fmt, res)
            assert err_lines(res) == [f"btx.c:{m['div']}: at divide: RUNTIME ERROR: division by zero",
                                      f"btx.c:{m['mdiv']}: by main"], (fmt, res.stderr)
        # Messages are truncated, never overflow.
        res = run([exe, "long"], d)
        first = err_lines(res)[0]
        assert res.returncode == 0 and ": at long_message: xxx" in first and 200 <= first.count("x") < 3000, (fmt, res)


def btexe_depth_test(ctx):
    d = ctx.dir("btexe-depth")
    m = marks(BTX_C)
    frames = ([f"btx.c:{m['store']}: at f3: RUNTIME ERROR: invalid memory access",
               f"btx.c:{m['f2']}: by f2", f"btx.c:{m['f1']}: by f1", f"btx.c:{m['rec0']}: by recurse"]
              + [f"btx.c:{m['rec']}: by recurse"] * 12 + [f"btx.c:{m['mrec']}: by main"])
    for fmt, flags in BT_FORMATS:
        for depth, count in (("", 6), ("1", 1), ("2", 2), ("10", 10), ("40", len(frames))):
            fl = [flags[0] + depth, *flags[1:]]
            exe = bt_build(d, "btx", BTX_C, fl)
            res = run([exe, "rec"], d)
            assert res.returncode == 255, (fl, res)
            # With 40 the walk ends at main: nothing from the C startup below it.
            assert err_lines(res) == frames[:count], (fl, res.stderr)


BTX_LINES_C = r'''#include <stdio.h>
#include <string.h>
#include "btx_inline.h"
int tcc_backtrace(const char *fmt, ...);
int unit2_crash(int *p);
static int virtual_crash(int *p);
static int sink;
static void leaf(const char *m) { tcc_backtrace("%s", m); } // @leaf
static void call_then_statement(void)
{
    leaf("a");                       // @a
    sink++;
}
static void call_ends_block(int x)
{
    if (x) {
        leaf("b");                   // @b
    }
    sink++;
}
static void one_liner(int x)
{
    if (x) leaf("c");                // @c
    sink++;
}
static void call_ends_function(void)
{
    leaf("d");                       // @d
}
int main(int argc, char **argv)
{
    const char *what = argc > 1 ? argv[1] : "";
    if (!strcmp(what, "inline"))
        return inline_store(0);      // @minline
    if (!strcmp(what, "virtual"))
        return virtual_crash(0);     // @mvirtual
    if (!strcmp(what, "unit2"))
        return unit2_crash(0);       // @munit2
    call_then_statement();           // @ma
    call_ends_block(1);              // @mb
    one_liner(1);                    // @mc
    call_ends_function();            // @md
    return 0;
}
#line 100 "virtual.c"
static int virtual_crash(int *p)
{
    return *p;
}
'''
BTX_INLINE_H = r'''static inline int inline_store(int *p)
{
    *p = 7;                          // @hstore
    return *p;
}
'''
BTX_UNIT2_C = r'''int unit2_crash(int *p)
{
    return *p + 1;                   // @u2
}
'''


def btexe_lines_test(ctx):
    d = ctx.dir("btexe-lines")
    m, h, u = marks(BTX_LINES_C), marks(BTX_INLINE_H), marks(BTX_UNIT2_C)
    write(d, "btx_inline.h", BTX_INLINE_H)
    write(d, "btx_unit2.c", BTX_UNIT2_C)
    av = "RUNTIME ERROR: invalid memory access"
    older_dwarf = (("dwarf4", ["-bt", "-gdwarf-4"]), ("dwarf2", ["-bt", "-gdwarf-2"]))
    for fmt, flags in BT_FORMATS + older_dwarf:
        exe = bt_build(d, "lines", BTX_LINES_C, flags, "btx_unit2.c")
        # Return addresses that start the next statement still name the
        # line of the call.
        res = run([exe], d)
        want = []
        for fn, mark, main_mark, msg in (("call_then_statement", "a", "ma", "a"),
                                         ("call_ends_block", "b", "mb", "b"),
                                         ("one_liner", "c", "mc", "c"),
                                         ("call_ends_function", "d", "md", "d")):
            want += [f"lines.c:{m['leaf']}: at leaf: {msg}", f"lines.c:{m[mark]}: by {fn}",
                     f"lines.c:{m[main_mark]}: by main"]
        assert res.returncode == 0 and err_lines(res) == want, (fmt, res.stderr)
        # A crash in an inline function from a header, after #line, and in
        # the second translation unit of the link.
        res = run([exe, "inline"], d)
        assert err_lines(res) == [f"btx_inline.h:{h['hstore']}: at inline_store: {av}",
                                  f"lines.c:{m['minline']}: by main"], (fmt, res.stderr)
        res = run([exe, "virtual"], d)
        assert err_lines(res) == [f"virtual.c:102: at virtual_crash: {av}",
                                  f"lines.c:{m['mvirtual']}: by main"], (fmt, res.stderr)
        res = run([exe, "unit2"], d)
        assert err_lines(res) == [f"btx_unit2.c:{u['u2']}: at unit2_crash: {av}",
                                  f"lines.c:{m['munit2']}: by main"], (fmt, res.stderr)
    # File names: stabs keeps the path as given to the compiler, DWARF the
    # file entry's name (no directory).
    sub = d / "sub" / "dir"
    sub.mkdir(parents=True, exist_ok=True)
    write(sub, "x.c", BTX_C)
    line = marks(BTX_C)["hello"]
    for fmt, flags, path, shown in (("stabs", ["-bt"], "sub/dir/x.c", "sub/dir/x.c"),
                                    ("dwarf", ["-bt", "-gdwarf"], "sub/dir/x.c", "x.c"),
                                    ("stabs", ["-bt"], (sub / "x.c").as_posix(), (sub / "x.c").as_posix()),
                                    ("dwarf", ["-bt", "-gdwarf"], (sub / "x.c").as_posix(), "x.c")):
        exe = d / f"names{EXE}"
        compile_ok(d, *flags, path, "-o", exe)
        res = run([exe, "hello"], d)
        assert err_lines(res)[0] == f"{shown}:{line}: at hello: hello 5", (fmt, path, res.stderr)


BTX_SKIP_MAIN_C = r'''#include <stdio.h>
void helper(int n);
void one(void);
static void caller(void)
{
    helper(1);                       // @h
}
int main(void)
{
    caller();                        // @mcaller
    one();
    fputs("|END\n", stderr);
    return 0;
}
'''
BTX_SKIP_HELPER_C = r'''int tcc_backtrace(const char *fmt, ...);
void helper(int n)
{
    tcc_backtrace("^skipme^msg %d", n);
}
void one(void)
{
    tcc_backtrace("\001one");        // @one
}
'''


def btexe_skip_test(ctx):
    d = ctx.dir("btexe-skip")
    m, k = marks(BTX_SKIP_MAIN_C), marks(BTX_SKIP_HELPER_C)
    write(d, "helper_skipme.c", BTX_SKIP_HELPER_C)
    for fmt, flags in BT_FORMATS:
        exe = bt_build(d, "skipmain", BTX_SKIP_MAIN_C, flags, "helper_skipme.c")
        res = run([exe], d)
        # "^skipme^": frames from files containing "skipme" are hidden and
        # the next one gets "at" and the message. "\001": one line, no newline.
        assert res.returncode == 0 and err_lines(res) == [
            f"skipmain.c:{m['h']}: at caller: msg 1",
            f"skipmain.c:{m['mcaller']}: by main",
            f"helper_skipme.c:{k['one']}: at one: one|END"], (fmt, res.stderr)


BTX_THREADS_C = ATTR_FIRST + r'''
CTOR static void early(void);
''' + THREADS_H + r'''
#include <stdio.h>
int tcc_backtrace(const char *fmt, ...);
#define NT 4
#define ITERS 300
static void inner(int id, int i) { tcc_backtrace("t%d %d", id, i); }
THREAD_FN(worker) {
    int id = (int)(long long)arg;
    for (int i = 0; i < ITERS; i++)
        inner(id, i);
    THREAD_RET;
}
__attribute__((constructor)) static void early(void) { tcc_backtrace("from constructor"); }
int main(void) {
    thr_t t[NT];
    for (int i = 0; i < NT; i++) thr_start(&t[i], worker, (void *)(long long)i);
    for (int i = 0; i < NT; i++) thr_join(t[i]);
    printf("done\n");
    return 0;
}
'''


def btexe_threads_test(ctx):
    d = ctx.dir("btexe-threads")
    # Two lines per backtrace (-bt2): concurrent backtraces never interleave.
    exe = bt_build(d, "threads", BTX_THREADS_C, ["-bt2"])
    res = run([exe], d)
    assert res.returncode == 0 and res.stdout.strip() == "done", res
    lines = err_lines(res)
    # A constructor may run before the engine has a record: the message is
    # printed either way (with unresolved frames in that case).
    start = next(i for i, line in enumerate(lines) if ": at inner: " in line)
    assert ": from constructor" in lines[0] and all(": by " in line for line in lines[1:start]), lines[:start]
    lines = lines[start:]
    assert len(lines) == 2 * 4 * 300, len(lines)
    seen = set()
    for at, by in zip(lines[0::2], lines[1::2]):
        got = re.fullmatch(r"threads\.c:\d+: at inner: t(\d) (\d+)", at)
        assert got and re.fullmatch(r"threads\.c:\d+: by worker", by), (at, by)
        seen.add(got.groups())
    assert len(seen) == 4 * 300


BTX_POSIX_SIGNALS = (
    ("abort", "abort() called"),
    ("assert", "abort() called"),
    ("ill", "illegal instruction"),
    ("bus", "invalid memory access"),
)


def btexe_fatal_test(ctx):
    d = ctx.dir("btexe-fatal")
    m = marks(BTX_C)
    exe = bt_build(d, "btx", BTX_C, ["-bt"])
    if not IS_WINDOWS:
        # Raised inside the C library: the first frame is a library address.
        for what, reason in BTX_POSIX_SIGNALS:
            res = run([exe, what], d)
            report = [line for line in err_lines(res) if "RUNTIME ERROR" in line]
            assert res.returncode == 255 and len(report) == 1, (what, res)
            assert re.fullmatch(rf"0x[0-9a-f]{{8,}}: at \?\?\?: RUNTIME ERROR: {re.escape(reason)}", report[0]), (what, res)
    # Stack overflow: reported from the alternate stack / stack reserve.
    reason = "stack overflow" if IS_WINDOWS else "invalid memory access"
    res = run([exe, "overflow"], d)
    lines = err_lines(res)
    assert res.returncode == 255 and lines and lines[0].endswith(f": at overflow: RUNTIME ERROR: {reason}"), res.stderr[:500]
    assert lines[1:] == [f"btx.c:{m['overflow']}: by overflow"] * 5, lines


BTX_CORRUPT_C = r'''#include <stdio.h>
#include <stdint.h>
int tcc_backtrace(const char *fmt, ...);
static int sink;
static void victim(int mode)
{
    void **frame = __builtin_frame_address(0);
    void *saved = frame[0];
    /* the caller's frame pointer as saved here: misaligned, unmapped, or
       below this frame */
    frame[0] = mode == 0 ? (void *)0x1235 : mode == 1 ? (void *)(uintptr_t)0x7ffffffff000ull : (void *)(frame - 32);
    tcc_backtrace("corrupt");        // @victim
    frame[0] = saved;
}
static void middle(int mode)
{
    victim(mode);                    // @middle
    sink++;
}
int main(void)
{
    for (int mode = 0; mode < 3; mode++)
        middle(mode);
    printf("survived\n");
    return 0;
}
'''

# A hand-built debug record with random line data, registered through the
# engine's own entry points, then looked up through tcc_backtrace.
BTX_FUZZ_C = r'''#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
int tcc_backtrace(const char *fmt, ...);
struct record {
    void *lines, *lines_end, *strings, *sym, *sym_end, *symstr, *base, *bounds, *top, *next;
    int callers, format;
};
void __bt_init(struct record *r, int is_exe);
void __bt_exit(struct record *r);
static uint64_t seed = 88172645463325252ull;
static unsigned next(void) { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return (unsigned)seed; }
static unsigned char data[4096];
static char strings[256];
static void put32(unsigned char *p, uint32_t v) { p[0] = v; p[1] = v >> 8; p[2] = v >> 16; p[3] = v >> 24; }
static void probe(void) { tcc_backtrace("probe"); }
int main(void)
{
    for (int i = 0; i < 255; i++) strings[i] = (i % 7) ? 'a' + i % 26 : 0;
    for (int round = 0; round < 3000; round++) {
        struct record r;
        int size = 16 + next() % (sizeof data - 16);
        for (int i = 0; i < size; i++) data[i] = (unsigned char)next();
        memset(&r, 0, sizeof r);
        r.lines = data;
        r.lines_end = data + size;
        r.format = (int)(next() % 6);       /* 0 = stabs, 1..5 = DWARF version field */
        if (r.format == 0) {
            /* Structurally random stabs with in-range string offsets and
               addresses near this program's code. */
            r.strings = strings;
            r.base = (void *)((uintptr_t)probe & ~(uintptr_t)0xffffffffu);
            for (int i = 0; i + 12 <= size; i += 12) {
                static const unsigned char types[] = { 0x24, 0x44, 0x64, 0x82, 0x84, 0xa2, 0x00 };
                put32(data + i, next() % sizeof strings);
                data[i + 4] = types[next() % sizeof types];
                put32(data + i + 8, (uint32_t)(uintptr_t)probe + (next() % 512) - 256);
            }
        } else {
            /* A plausible header length and version, random everything else. */
            put32(data, (uint32_t)(size - 4 - next() % 8));
            data[4] = (unsigned char)(2 + next() % 4);
            data[5] = 0;
            if (next() % 2) {
                /* a set_address near this program's code */
                uintptr_t a = (uintptr_t)probe + next() % 64;
                int at = 40 + next() % 64;
                if (at + 11 < size) {
                    data[at] = 0; data[at + 1] = 9; data[at + 2] = 2;
                    memcpy(data + at + 3, &a, 8);
                }
            }
        }
        __bt_init(&r, 0);
        probe();
        __bt_exit(&r);
    }
    printf("survived\n");
    return 0;
}
'''


def btexe_robust_test(ctx):
    d = ctx.dir("btexe-robust")
    exe = bt_build(d, "corrupt", BTX_CORRUPT_C, ["-bt"])
    # A garbage saved frame pointer ends the walk instead of faulting.
    m = marks(BTX_CORRUPT_C)
    res = run([exe], d)
    assert res.returncode == 0 and res.stdout.strip() == "survived", res
    # victim's own record still names its caller; the junk ends the walk.
    assert err_lines(res) == [f"corrupt.c:{m['victim']}: at victim: corrupt",
                              f"corrupt.c:{m['middle']}: by middle"] * 3, res.stderr
    # Random line tables must not crash or hang the decoders.
    exe = bt_build(d, "fuzz", BTX_FUZZ_C, ["-bt"])
    res = run([exe], d, timeout=300)
    assert res.returncode == 0 and res.stdout.strip() == "survived", (res.returncode, res.stdout, res.stderr[-2000:])


BTX_SO_LIB_C = r'''int tcc_backtrace(const char *fmt, ...);
int LIBNAME(int x)
{
    tcc_backtrace("from %s %d", __FILE__, x); // @lib
    return x + 1;
}
int LIBNAME_crash(int *p)
{
    return *p;                       // @libcrash
}
'''
BTX_SO_MAIN_C = r'''#include <stdio.h>
#include <dlfcn.h>
int tcc_backtrace(const char *fmt, ...);
int lib1(int x);
int lib2(int x);
int main(int argc, char **argv)
{
    lib1(1);                         // @m1
    lib2(2);                         // @m2
    void *h = dlopen(argv[1], RTLD_NOW);
    if (!h) { printf("dlopen: %s\n", dlerror()); return 1; }
    int (*crash)(int *) = (int (*)(int *))dlsym(h, "lib3_crash");
    int (*say)(int) = (int (*)(int))dlsym(h, "lib3");
    say(3);                          // @m3
    if (argc > 2)
        return crash(0);             // @mcrash
    dlclose(h);
    tcc_backtrace("after dlclose");  // @mafter
    return 0;
}
'''


def linux_btexe_shared_test(ctx):
    d = ctx.dir("btexe-so")
    lib, m = marks(BTX_SO_LIB_C), marks(BTX_SO_MAIN_C)
    for fmt, flags in BT_FORMATS:
        for n in (1, 2, 3):
            write(d, f"lib{n}.c", BTX_SO_LIB_C.replace("LIBNAME", f"lib{n}"))
            compile_ok(d, *flags, "-shared", "-fPIC", f"lib{n}.c", "-o", f"liblib{n}.so")
        exe = d / "somain"
        write(d, "somain.c", BTX_SO_MAIN_C)
        compile_ok(d, *flags, "somain.c", "-L.", "-llib1", "-llib2", "-ldl", "-o", exe)
        env = dict(os.environ, LD_LIBRARY_PATH=str(d))
        res = run([exe, d / "liblib3.so"], d, env=env)
        want = []
        for n in (1, 2, 3):
            want += [f"lib{n}.c:{lib['lib']}: at lib{n}: from lib{n}.c {n}", f"somain.c:{m[f'm{n}']}: by main"]
        # After dlclose the unloaded library's record is gone.
        want += [f"somain.c:{m['mafter']}: at main: after dlclose"]
        assert res.returncode == 0 and err_lines(res) == want, (fmt, res)
        res = run([exe, d / "liblib3.so", "crash"], d, env=env)
        assert res.returncode == 255 and err_lines(res) == want[:6] + [
            f"lib3.c:{lib['libcrash']}: at lib3_crash: RUNTIME ERROR: invalid memory access",
            f"somain.c:{m['mcrash']}: by main"], (fmt, res)


BTX_WIN_C = r'''#include <windows.h>
#include <stdio.h>
#include <string.h>
static LONG CALLBACK resume(EXCEPTION_POINTERS *info)
{
    return info->ExceptionRecord->ExceptionCode == 0xE0000002 ? EXCEPTION_CONTINUE_EXECUTION : EXCEPTION_CONTINUE_SEARCH;
}
static void act(const char *what)
{
    if (!strcmp(what, "debugstring"))
        OutputDebugStringA("x\n");
    else if (!strcmp(what, "handled")) {
        AddVectoredExceptionHandler(0, resume);
        RaiseException(0xE0000002, 0, 0, NULL);
    } else if (!strcmp(what, "software"))
        RaiseException(0xE0000001, 0, 0, NULL);
    else if (!strcmp(what, "severe"))
        RaiseException(0xC0001234, 0, 0, NULL);
    else if (!strcmp(what, "break"))
        DebugBreak();                // @break
}
int main(int argc, char **argv)
{
    act(argv[1]);                    // @act
    printf("continued\n");
    return 0;
}
'''
BTX_WMAIN_C = r'''#include <stdio.h>
#include <wchar.h>
static int crash(int *p)
{
    return *p;                       // @crash
}
int wmain(int argc, wchar_t **argv)
{
    return crash(0);                 // @wmain
}
'''


def windows_btexe_test(ctx):
    d = ctx.dir("btexe-win")
    m = marks(BTX_WIN_C)
    exe = bt_build(d, "win", BTX_WIN_C, ["-bt"])
    # Only error-severity (0xC...) codes are fatal; debug output, software
    # exceptions and exceptions handled by someone else pass through.
    for what in ("debugstring", "handled"):
        res = run([exe, what], d)
        assert res.returncode == 0 and res.stdout.strip() == "continued" and not res.stderr, (what, res)
    res = run([exe, "software"], d)
    assert res.returncode & 0xFFFFFFFF == 0xE0000001 and not res.stderr, res
    res = run([exe, "severe"], d)
    first = err_lines(res)[0]
    assert res.returncode == 255 and re.fullmatch(r"0x[0-9a-f]{8,}: at \?\?\?: RUNTIME ERROR: caught exception c0001234", first), res
    # Breakpoints are reported, then left to the system.
    res = run([exe, "break"], d)
    assert res.returncode != 0 and err_lines(res)[:2] == [
        f"win.c:{m['break']}: at act: RUNTIME ERROR: breakpoint/single-step exception:",
        f"win.c:{m['act']}: by main"], res
    # The walk ends at wmain like at main.
    wm = marks(BTX_WMAIN_C)
    exe = bt_build(d, "wm", BTX_WMAIN_C, ["-bt"])
    res = run([exe], d)
    assert res.returncode == 255 and err_lines(res) == [
        f"wm.c:{wm['crash']}: at crash: RUNTIME ERROR: invalid memory access", f"wm.c:{wm['wmain']}: by wmain"], res
    # A fault inside a -bt DLL resolves through the DLL's own record. Both
    # DLLs want the same image base, so the loader moves the second one:
    # its stabs addresses go through the base fix-up.
    lib = marks(BTX_SO_LIB_C)
    for n in (1, 2):
        dll = BTX_SO_LIB_C.replace("int LIBNAME", "__declspec(dllexport) int LIBNAME").replace("LIBNAME", f"lib{n}")
        write(d, f"dll{n}.c", dll)
    host = r'''#include <windows.h>
#include <stdio.h>
int main(int argc, char **argv)
{
    HMODULE one = LoadLibraryA("btdll1.dll"), two = LoadLibraryA("btdll2.dll");
    int (*crash)(int *) = (int (*)(int *))GetProcAddress(argc > 1 ? two : one, argc > 1 ? "lib2_crash" : "lib1_crash");
    printf("moved %d\n", one != two && (void *)two != (void *)0x10000000 && two != NULL);
    fflush(stdout);
    return crash(0);                 // @hcrash
}
'''
    for fmt, flags in BT_FORMATS:
        for n in (1, 2):
            compile_ok(d, *flags, "-shared", f"dll{n}.c", "-o", f"btdll{n}.dll")
        hexe = bt_build(d, "host", host, flags)
        for n, args in ((1, []), (2, ["second"])):
            res = run([hexe, *args], d)
            assert res.returncode == 255 and res.stdout.strip() == "moved 1" and err_lines(res) == [
                f"dll{n}.c:{lib['libcrash']}: at lib{n}_crash: RUNTIME ERROR: invalid memory access",
                f"host.c:{marks(host)['hcrash']}: by main"], (fmt, n, res)


BTX_BOUND_C = r'''#include <stdio.h>
int g[10];
static void over(int i)
{
    g[i] = 5;                        // @over
}
int main(void)
{
    printf("start\n");
    over(10);                        // @mover
    printf("end\n");
    return 0;
}
'''


def btexe_bcheck_test(ctx):
    # -b executables: bcheck.o reports through this engine, starting at the
    # user's frame; then the poisoned access faults.
    d = ctx.dir("btexe-bcheck")
    m = marks(BTX_BOUND_C)
    for fmt, flags in BT_FORMATS:
        exe = bt_build(d, "bound", BTX_BOUND_C, ["-b", *flags[1:]])
        res = run([exe], d)
        assert res.returncode == 255 and "end" not in res.stdout, (fmt, res)
        assert [tcc_filter(line) for line in err_lines(res)] == [
            f"bound.c:{m['over']}: at over: BCHECK: ........ (size 4) is outside of the region (..................)",
            f"bound.c:{m['mover']}: by main",
            f"bound.c:{m['over']}: at over: RUNTIME ERROR: invalid memory access",
            f"bound.c:{m['mover']}: by main"], (fmt, res.stderr)


# ---------------------------------------------------------------------------
# bcheck.o, the bounds checker of -b programs (cleanroom3 spec 50-52)
#
# One program, one case per run (argv[1]). Expected lines are the format of
# TinyCC's checker (decision 1) after TinyCC's address filter; line numbers
# come from "// @name" markers.

def tcc_filter(text):
    """TinyCC's test filter: hex/x runs of 5+ become '........', then 0x<hex> becomes '0x?'."""
    return re.sub(r"0x[0-9A-Fa-f]+", "0x?", re.sub(r"[0-9A-Fa-fx]{5,}", "........", text))


BCX_C = r'''#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stddef.h>
#include <setjmp.h>
#include <signal.h>
#ifdef _WIN32
#include <malloc.h>
#else
#include <alloca.h>
#include <pthread.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>
#endif
void __bounds_checking(int delta);
void __bound_never_fatal(int delta);
int g[10];
struct pair { int a, b; };
struct trio { int x[3]; };
static volatile int sink;
static jmp_buf jb;
static volatile int got_sig;
static void on_sig(int s) { got_sig = s; }
static void deep(int n)
{
    char v[n + 8];
    memset(v, 1, n + 8);
    if (n > 0)
        deep(n - 1);
    else
        longjmp(jb, 1);
}
#ifndef _WIN32
static void *worker(void *arg)
{
    int *p = malloc(4 * sizeof(int));
    p[(int)(intptr_t)arg] = 1;                                   // @worker
    free(p);
    return 0;
}
static void *churn(void *arg)
{
    int i;
    for (i = 0; i < 5000; i++) {
        char *p = malloc(32 + i % 64);
        p[0] = 1;
        p[31] = 2;
        free(p);
        {
            int n = 8 + i % 16;
            char v[n];
            v[n - 1] = 1;
            sink += v[n - 1];
        }
        {
            jmp_buf j;
            volatile int k = 0;
            if (!setjmp(j)) {
                k = 1;
                longjmp(j, 1);
            }
            sink += k;
        }
    }
    return arg;
}
static volatile int storm_stop, storm_hits;
static void on_storm(int s)
{
    char local[8];
    char *p = malloc(16);
    p[0] = 1;
    free(p);
    memset(local, 0, sizeof local);
    storm_hits += s == SIGUSR1;
}
static void *storm(void *arg)
{
    while (!storm_stop) {
        char *p = malloc(64);
        p[1] = 2;
        free(p);
        {
            int n = 5 + (storm_hits & 3);
            char v[n];
            v[0] = 1;
        }
    }
    return arg;
}
#endif
int main(int argc, char **argv)
{
    const char *w = argc > 1 ? argv[1] : "";
    printf("start\n");
    fflush(stdout);
    if (!strcmp(w, "global_r")) sink = g[10];                              // @global_r
    else if (!strcmp(w, "global_w")) g[10] = 1;                            // @global_w
    else if (!strcmp(w, "local")) { int a[4]; int i = 4; a[i] = 1; sink = a[0]; } // @local
    else if (!strcmp(w, "addr")) { int x = 1; int *p = &x; sink = p[1]; }  // @addr
    else if (!strcmp(w, "heap")) { int *p = malloc(16); p[4] = 1; }        // @heap
    else if (!strcmp(w, "alloca")) { int n = argc + 5; char *p = alloca(n); p[n] = 1; } // @alloca
    else if (!strcmp(w, "vla")) { int n = argc + 5; char v[n]; v[n] = 1; sink = v[0]; } // @vla
    else if (!strcmp(w, "uaf_r")) { int *p = malloc(16); free(p); sink = p[1]; } // @uaf_r
    else if (!strcmp(w, "uaf_w")) { int *p = malloc(16); free(p); p[1] = 3; }    // @uaf_w
    else if (!strcmp(w, "shrink")) { int *p = malloc(16); int *q = realloc(p, 8); q[2] = 1; } // @shrink
    else if (!strcmp(w, "realloc0")) { char *p = malloc(8); realloc(p, 0); sink = p[0]; } // @realloc0
    else if (!strcmp(w, "malloc0_1")) { char *p = malloc(0); sink = p[1]; } // @malloc0_1
    else if (!strcmp(w, "strdup")) { char *s = strdup("hello"); sink = s[5]; free(s); s = strdup("x"); sink = s[2]; } // @strdup
    else if (!strcmp(w, "argv")) { size_t n = strlen(argv[0]); sink = argv[0][n + 1]; } // @argv
    else if (!strcmp(w, "dfree")) { int *p = malloc(16); free(p); free(p); } // @dfree
    else if (!strcmp(w, "ifree")) { char *p = malloc(16); free(p + 1); }    // @ifree
    else if (!strcmp(w, "lfree")) { int x[2]; free(x); }                    // @lfree
    else if (!strcmp(w, "qrealloc")) { char *p = malloc(16); free(p); p = realloc(p, 32); } // @qrealloc
    else if (!strcmp(w, "strncpy_pad")) { char d[10]; strncpy(d, "ab", 100); } // @strncpy_pad
    else if (!strcmp(w, "memset")) { char *p = malloc(10); memset(p, 0, 11); }  // @memset
    else if (!strcmp(w, "ovl")) { char b[10] = "abcdefghi"; memcpy(b + 1, b, 5); } // @ovl
    else if (!strcmp(w, "struct")) { struct trio *ps = malloc(3 * sizeof *ps); memcpy(&ps[3], &ps[2], sizeof *ps); } // @struct
    else if (!strcmp(w, "poison")) { int a[10]; int *p = a + 11; p -= 5; sink = *p; } // @poison
    else if (!strcmp(w, "grow")) { int *p = malloc(8); int *q = realloc(p, 64); q[15] = 1; free(q); printf("grow ok\n"); }
    else if (!strcmp(w, "calloc_ovf")) { void *p = calloc(SIZE_MAX / 2, 4); printf("calloc %s\n", p ? "nonnull" : "null"); }
    else if (!strcmp(w, "malloc0")) { char *p = malloc(0); sink = p[0]; free(p); printf("malloc0 ok\n"); }
    else if (!strcmp(w, "end_ok")) { int a[10]; int *p = a + 10; p[-1] = 4; printf("end %d\n", a[9]); }
    else if (!strcmp(w, "offsetof")) { printf("offsetof %d\n", (int)(size_t)&((struct pair *)0)->b); }
    else if (!strcmp(w, "off")) { __bounds_checking(1); sink = g[10]; __bounds_checking(-1); printf("off ok\n"); }
    else if (!strcmp(w, "never1")) { char *p = malloc(10); __bound_never_fatal(1); memset(p, 0, 11); printf("never ok\n"); } // @never1
    else if (!strcmp(w, "never_neg")) { char b[10] = "abcdefghi"; __bound_never_fatal(-1); memcpy(b + 1, b, 5); printf("%s\n", b); } // @never_neg
    else if (!strcmp(w, "leak")) { char *p = malloc(10); p[0] = 1; printf("leak ok\n"); }
    else if (!strcmp(w, "setjmp")) {
        if (!setjmp(jb))
            deep(5);
        { char v[argc + 30]; memset(v, 0, sizeof v); }
        printf("setjmp ok\n");
    }
    else if (!strcmp(w, "signal")) { signal(SIGINT, on_sig); raise(SIGINT); printf("signal %d\n", got_sig == SIGINT); }
#ifndef _WIN32
    else if (!strcmp(w, "sigign")) { signal(SIGPIPE, SIG_IGN); raise(SIGPIPE); printf("sigign ok\n"); }
    else if (!strcmp(w, "sigaction")) {
        struct sigaction sa, old;
        memset(&sa, 0, sizeof sa);
        sa.sa_handler = on_sig;
        sigaction(SIGUSR1, &sa, 0);
        sigaction(SIGUSR1, 0, &old);
        raise(SIGUSR1);
        printf("sigaction %d %d %d\n", old.sa_handler == on_sig, signal(SIGUSR1, SIG_DFL) == on_sig, got_sig == SIGUSR1);
    }
    else if (!strcmp(w, "builtin")) { char b[10] = "abcdefghi"; __builtin_memcpy(b + 1, b, 5); } // @builtin
    else if (!strcmp(w, "mmap")) {
        char *m = mmap(0, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        m[4095] = 1;
        m[4096] = 1;                                                       // @mmap
    }
    else if (!strcmp(w, "thread")) { pthread_t t; pthread_create(&t, 0, worker, (void *)(intptr_t)4); pthread_join(t, 0); }
    else if (!strcmp(w, "threads")) {
        pthread_t t[8];
        int i;
        for (i = 0; i < 8; i++)
            pthread_create(&t[i], 0, churn, 0);
        for (i = 0; i < 8; i++)
            pthread_join(t[i], 0);
        printf("threads ok\n");
    }
    else if (!strcmp(w, "sigstorm")) {
        pthread_t t;
        int i;
        signal(SIGUSR1, on_storm);
        pthread_create(&t, 0, storm, 0);
        for (i = 0; i < 20000; i++)
            pthread_kill(t, SIGUSR1);
        storm_stop = 1;
        pthread_join(t, 0);
        printf("sigstorm ok\n");
    }
    else if (!strcmp(w, "fork")) {
        pthread_t t[4];
        int i, st = -1;
        pid_t pid;
        for (i = 0; i < 4; i++)
            pthread_create(&t[i], 0, churn, 0);
        pid = fork();
        if (pid == 0) {
            char *p = malloc(100);
            p[99] = 1;
            free(p);
            _exit(0);
        }
        waitpid(pid, &st, 0);
        for (i = 0; i < 4; i++)
            pthread_join(t[i], 0);
        printf("fork %d\n", st);
    }
#endif
#ifdef __linux__
    else if (!strcmp(w, "getline")) {
        FILE *f = fopen(argv[0], "rb");
        char *line = 0;
        size_t cap = 0;
        getline(&line, &cap, f);
        line[0] = 0;
        free(line);
        fclose(f);
        printf("getline ok\n");
    }
#endif
    else
        printf("unknown case\n");
    printf("end\n");
    return 0;
}
'''

ACCESS = "BCHECK: ........ (size {}) is outside of the region (..................)"
FAULT = "RUNTIME ERROR: invalid memory access"
# Case -> (access size): a BCHECK report at the marked line, then the fault there.
BCX_ACCESS = {"global_r": 4, "global_w": 4, "local": 4, "addr": 4, "heap": 4, "alloca": 1, "vla": 1,
              "uaf_r": 4, "uaf_w": 4, "shrink": 4, "realloc0": 1, "malloc0_1": 1, "strdup": 1, "argv": 1}
# Case -> the one fatal report (status 255, nothing after it).
BCX_FATAL = {
    "dfree": "BCHECK: freeing invalid region",
    "ifree": "BCHECK: freeing invalid region",
    "lfree": "BCHECK: freeing invalid region",
    "qrealloc": "BCHECK: freeing invalid region",
    "strncpy_pad": "BCHECK: invalid pointer ........, size 0x? in strncpy dest",
    "memset": "BCHECK: invalid pointer ........, size 0x? in memset",
    "ovl": "BCHECK: overlapping regions ........(0x?), ........(0x?) in memcpy",
    "struct": "BCHECK: invalid pointer ........, size 0x? in memcpy dest",
}
# Case -> stdout line printed by a run with no report.
BCX_CLEAN = {"grow": "grow ok", "calloc_ovf": "calloc null", "malloc0": "malloc0 ok", "end_ok": "end 4",
             "offsetof": "offsetof 4", "off": "off ok", "leak": "leak ok", "setjmp": "setjmp ok",
             "signal": "signal 1"}
if not IS_WINDOWS:
    BCX_FATAL["builtin"] = "BCHECK: overlapping regions ........(0x?), ........(0x?) in memcpy"
    # sigstorm: handlers that allocate interrupt a thread inside the checker.
    BCX_CLEAN.update({"sigign": "sigign ok", "sigaction": "sigaction 1 1 1", "threads": "threads ok",
                      "sigstorm": "sigstorm ok",
                      "fork": "fork 0"})
if IS_LINUX:
    BCX_CLEAN["getline"] = "getline ok"


def bc_lines(res):
    return [tcc_filter(line) for line in err_lines(res)]


def bc_check_case(m, case, res, how):
    if case in BCX_ACCESS:
        where = f"bcx.c:{m[case]}: at main: "
        assert res.returncode == 255 and "end" not in res.stdout, (how, case, res)
        assert bc_lines(res) == [where + ACCESS.format(BCX_ACCESS[case]), where + FAULT], (how, case, res.stderr)
    elif case in BCX_FATAL:
        assert res.returncode == 255 and "end" not in res.stdout, (how, case, res)
        assert bc_lines(res) == [f"bcx.c:{m[case]}: at main: {BCX_FATAL[case]}"], (how, case, res.stderr)
    else:
        assert res.returncode == 0 and not res.stderr, (how, case, res)
        assert res.stdout.split("\n")[1:3] == [BCX_CLEAN[case], "end"], (how, case, res.stdout)


def bcheck_cases_test(ctx):
    # 60 sec. 2 rows C1-C17, C20-C21, C23-C26, C30-C31, as executables (the
    # program's bt-exe.o reports) and a selection in memory (mc's engine).
    d = ctx.dir("bcheck-cases")
    m = marks(BCX_C)
    exe = bt_build(d, "bcx", BCX_C, ["-b"])
    for case in [*BCX_ACCESS, *BCX_FATAL, *BCX_CLEAN]:
        bc_check_case(m, case, run([exe, case], d), "exe")
    for case in ("global_w", "heap", "uaf_r", "dfree", "memset", "ovl", "setjmp", "end_ok",
                 *(() if IS_WINDOWS else ("threads", "sigign"))):
        bc_check_case(m, case, mc("tcc", "-b", "-run", "bcx.c", case, cwd=d), "-run")
    # One past the end then further away: only the fault, unless pointer
    # arithmetic is reported too.
    res = run([exe, "poison"], d)
    assert res.returncode == 255 and bc_lines(res) == [f"bcx.c:{m['poison']}: at main: {FAULT}"], res
    # never-fatal > 0: reported, performed, continues; < 0: reported, the
    # overlapping copy is not done.
    res = run([exe, "never1"], d)
    assert res.returncode == 0 and "never ok" in res.stdout, res
    assert bc_lines(res) == [f"bcx.c:{m['never1']}: at main: {BCX_FATAL['memset']}"], res.stderr
    res = run([exe, "never_neg"], d)
    assert res.returncode == 0 and "abcdefghi" in res.stdout, res
    assert bc_lines(res) == [f"bcx.c:{m['never_neg']}: at main: {BCX_FATAL['ovl']}"], res.stderr
    if not IS_WINDOWS:
        # A report from a thread starts at the thread's own code.
        res = run([exe, "thread"], d)
        lines = bc_lines(res)
        assert res.returncode == 255 and lines[0] == f"bcx.c:{m['worker']}: at worker: {ACCESS.format(4)}", res
        res = run([exe, "mmap"], d)
        where = f"bcx.c:{m['mmap']}: at main: "
        assert res.returncode == 255 and bc_lines(res) == [where + ACCESS.format(1), where + FAULT], res


def bcheck_env_test(ctx):
    # 52 sec. 5: TCC_BOUNDS_* and the MC_BOUNDS_* aliases; set (even empty)
    # means on. Dump formats are mc's own (decision 6).
    d = ctx.dir("bcheck-env")
    m = marks(BCX_C)
    exe = bt_build(d, "bcx", BCX_C, ["-b"])

    def env_run(var, case):
        env = {k: v for k, v in os.environ.items() if "_BOUNDS_" not in k}
        env[var] = ""
        return run([exe, case], d, env=env)

    for prefix in ("TCC_BOUNDS_", "MC_BOUNDS_"):
        res = env_run(prefix + "WARN_POINTER_ADD", "poison")
        where = f"bcx.c:{m['poison']}: at main: "
        assert res.returncode == 255 and bc_lines(res) == [
            where + "BCHECK: ........ is outside of the region (..................)", where + FAULT], res
        res = env_run(prefix + "NEVER_FATAL", "memset")
        assert res.returncode == 0 and "end" in res.stdout, res
        assert bc_lines(res) == [f"bcx.c:{m['memset']}: at main: {BCX_FATAL['memset']}"], res.stderr
        res = env_run(prefix + "PRINT_HEAP", "leak")
        leaks = [line for line in err_lines(res) if line.startswith("BCHECK: leak: ")]
        assert res.returncode == 0 and any(re.fullmatch(r"BCHECK: leak: malloc 10 bytes at 0x[0-9a-f]+", line)
                                           for line in leaks), res.stderr
        res = env_run(prefix + "PRINT_STATISTIC", "grow")
        # The C library may allocate too (stdio buffers on Linux).
        assert res.returncode == 0 and any(re.fullmatch(r"BCHECK: stat: malloc [1-9]\d*", line)
                                           for line in err_lines(res)), res.stderr
        assert "BCHECK: stat: realloc 1" in err_lines(res), res.stderr
        res = env_run(prefix + "PRINT_CALLS", "heap")
        calls = [line for line in err_lines(res) if "BCHECK call: " in line]
        assert any(line.startswith(f"bcx.c:{m['heap']}: at main: BCHECK call: ") for line in calls), res.stderr
    # Without any of them: no dump.
    res = run([exe, "leak"], d, env={k: v for k, v in os.environ.items() if "_BOUNDS_" not in k})
    assert res.returncode == 0 and not res.stderr, res


# Windows: a wmain program's arguments are UTF-16 (60 sec. 2 row C22).
BC_WMAIN_C = r'''#include <stdio.h>
int wmain(int argc, unsigned short **argv)
{
    printf("%d %c\n", argc, argc > 1 ? (char)argv[1][2] : '-');
    return 0;
}
'''

# A -b DLL/shared object overrunning its own global (row C29).
BC_LIB_C = r'''#include <stdlib.h>
#ifdef _WIN32
#define EXPORT __declspec(dllexport)
#else
#define EXPORT
#endif
int table[4];
EXPORT int lib_poke(int i)
{
    table[i] = i;                    // @poke
    return table[i];
}
EXPORT int lib_alloc(int n)
{
    int *p = calloc(n, sizeof *p);
    int v = p[n - 1];
    free(p);
    return v;
}
'''

BC_HOST_C = r'''#include <stdio.h>
#include <stdlib.h>
#ifdef _WIN32
#include <windows.h>
#define OPEN(name) LoadLibraryA(name)
#define SYM(h, name) (void *)GetProcAddress(h, name)
#define CLOSE(h) FreeLibrary(h)
typedef HMODULE lib_t;
#else
#include <dlfcn.h>
#define OPEN(name) dlopen(name, RTLD_NOW)
#define SYM(h, name) dlsym(h, name)
#define CLOSE(h) dlclose(h)
typedef void *lib_t;
#endif
int main(int argc, char **argv)
{
    int round, i = atoi(argv[2]);
    for (round = 0; round < 2; round++) {
        lib_t h = OPEN(argv[1]);
        int (*poke)(int), (*alloc)(int);
        if (!h) {
            printf("load failed\n");
            return 1;
        }
        poke = (int (*)(int))SYM(h, "lib_poke");
        alloc = (int (*)(int))SYM(h, "lib_alloc");
        printf("round %d: %d %d\n", round, poke(3), alloc(5));
        fflush(stdout);
        if (round == 1)
            poke(i);                 // @hpoke
        CLOSE(h);
    }
    return 0;
}
'''


def bcheck_module_test(ctx):
    d = ctx.dir("bcheck-module")
    if IS_WINDOWS:
        exe = build_exe(d, "wmain", BC_WMAIN_C, "-b")
        res = run([exe, "abcdef"], d)
        assert res.returncode == 0 and res.stdout.split() == ["2", "c"] and not res.stderr, res
    lib = "bclib.dll" if IS_WINDOWS else "libbc.so"
    write(d, "lib.c", BC_LIB_C)
    compile_ok(d, "-b", "-shared", "lib.c", "-o", lib)
    # The host exports its checker to the library it loads (-rdynamic).
    exe = build_exe(d, "host", BC_HOST_C, "-b", *([] if IS_WINDOWS else ["-ldl", "-rdynamic"]))
    target = lib if IS_WINDOWS else f"./{lib}"
    # Loaded, used, unloaded and loaded again (no stale regions in between).
    res = run([exe, target, "3"], d)
    assert res.returncode == 0 and res.stdout.split("\n")[:2] == ["round 0: 3 0", "round 1: 3 0"], res
    assert not res.stderr, res
    res = run([exe, target, "4"], d)
    lines = bc_lines(res)
    assert res.returncode == 255 and lines[:2] == [
        f"lib.c:{marks(BC_LIB_C)['poke']}: at lib_poke: {ACCESS.format(4)}",
        f"host.c:{marks(BC_HOST_C)['hpoke']}: by main"], res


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
             runmain_test, tcov_test, backtrace_test, btexe_crash_test, btexe_depth_test,
             btexe_lines_test, btexe_skip_test, btexe_threads_test, btexe_fatal_test,
             btexe_robust_test, btexe_bcheck_test, bcheck_cases_test, bcheck_env_test, bcheck_module_test]
    if IS_WINDOWS:
        tests += [windows_console_test, windows_gui_test, windows_dll_test, windows_barrier_test,
                  windows_btdll_test, windows_btexe_test]
    if IS_LINUX:
        tests += [linux_dso_test, linux_btexe_shared_test]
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
