#!/usr/bin/env python3
"""Compile TinyCC (C) and the mc Zig frontend into build/."""
import argparse
import platform
import re
import shutil
import subprocess
import sys
import tarfile
from pathlib import Path
from _env import (
    BUILD_DIR, CLI_SRC, EXE, IS_WINDOWS, TCC_LIBS, OBJ, ROOT, ZIG, mc_version, package_dir,
    run, tinycc_dir,
)

# Runtime-support object sources, per target. Split into:
#  - archive: objects packed into libtcc1.a (embedded in mc, extracted via -B)
#  - loose: objects shipped unarchived alongside libtcc1.a (used by tcc at
#    runtime for -run's main-wrapper, backtraces, and bounds checking)
# Most are mc's own MIT OR Apache-2.0 sources under src/runtime/lib/ (paths
# relative to it). The names in TINYCC_RUNTIME_SOURCES are taken from
# TinyCC's lib/ instead: permissively or exception-licensed helpers
# (libtcc1.c, atomic.S, lib-arm64.c) and the LGPL bounds checker (bcheck.c),
# which is only linked with -b. bt-exe.c (the -bt backtrace engine) is mc's
# own and #includes its helpers from src/runtime/lib/bt/.
# Object names come from the source stem, so stems must stay unique, and the
# loose objects keep the exact names tcc asks for (runmain.o, bt-log.o, ...).
RUNTIME_LIB_DIR = ROOT / "src" / "runtime" / "lib"
TINYCC_RUNTIME_SOURCES = {"libtcc1.c", "atomic.S", "lib-arm64.c", "bcheck.c"}
COMMON_ARCHIVE = [
    "atomic-rmw.c", "atomic.S", "bitops.c", "stackalloc.S", "stackalloc-bound.S", "coverage.c",
]
COMMON_LOOSE = ["runmain.c", "bt-exe.c", "bt-log.c", "bcheck.c"]
# Windows startup: one archive member per entry symbol, so a link pulls in
# exactly the entry it needs, and the default DllMain on its own so that a
# DLL's own DllMain wins.
WINDOWS_ARCHIVE = [
    "libtcc1.c", "win32/stack-probe.S", "win32/fence.c",
    "win32/console-start.c", "win32/console-wstart.c", "win32/console-run.c", "win32/console-wrun.c",
    "win32/gui-start.c", "win32/gui-wstart.c", "win32/gui-run.c", "win32/gui-wrun.c",
    "win32/dll-start.c", "win32/dll-main.c",
]

# Zig defaults to -mcpu=native, which bakes the *build machine's* ISA extensions
# into the binary. That is fine for a developer building for their own box, but
# fatal for a published artifact: a release built on a CI runner with AVX-512
# dies with SIGILL on any older CPU. `just build` keeps the fast native default;
# `just build-portable` (used by `just ci`, which produces the release artifacts)
# passes --cpu baseline for a generic, runs-anywhere binary.
DEFAULT_CPU = "native"
# Written by build(), read by package.py to refuse shipping a native-CPU binary.
CPU_STAMP = "cpu.txt"


def host_arch():
    machine = platform.machine().lower()
    if machine in ("x86_64", "amd64"):
        return "x86_64"
    if machine in ("arm64", "aarch64"):
        return "arm64"
    sys.exit(f"unsupported host arch for tinycc runtime: {machine}")


def runtime_sources(os_name, arch):
    archive = list(COMMON_ARCHIVE)
    loose = list(COMMON_LOOSE)
    if os_name == "windows":
        archive += WINDOWS_ARCHIVE
        loose += ["win32/bt-dll.c"]
    elif arch == "x86_64":
        archive += ["libtcc1.c", "sysv-va-arg.c"]
        if os_name == "linux":
            archive += ["dso-handle.c"]
    elif arch == "arm64":
        archive += ["lib-arm64.c"]
        if os_name == "linux":
            archive += ["clear-cache.c", "dso-handle.c"]
    else:
        sys.exit(f"unsupported arch for tinycc runtime: {arch}")
    return archive, loose


def find_source(compiler_dir, name):
    if name not in TINYCC_RUNTIME_SOURCES:
        candidate = RUNTIME_LIB_DIR / name
        if candidate.exists():
            return candidate
        sys.exit(f"mc runtime source not found: {candidate}")
    candidate = compiler_dir / "lib" / name
    if candidate.exists():
        return candidate
    sys.exit(f"tinycc runtime source not found: {name}")


def ensure_zig_mingw_mm_malloc():
    # zig cc compiles tcc.c against its bundled mingw-w64 headers
    # (any-windows-any). malloc.h in that tree #includes <mm_malloc.h>, which the
    # any-windows-any set is missing, so drop zig's own shim copy into it (from
    # zig's generic include/ dir) before the driver compile below.
    out = subprocess.run([ZIG, "env"], cwd=ROOT, capture_output=True, text=True, check=True).stdout
    lib_dir = Path(re.search(r'\.lib_dir = "([^"]+)"', out).group(1))
    mingw_dir = lib_dir / "libc" / "include" / "any-windows-any"
    mm_malloc = mingw_dir / "mm_malloc.h"
    if not mm_malloc.exists():
        shutil.copy(lib_dir / "include" / "mm_malloc.h", mm_malloc)


def build(cpu=DEFAULT_CPU):
    if BUILD_DIR.exists():
        shutil.rmtree(BUILD_DIR)
    BUILD_DIR.mkdir(parents=True)
    (BUILD_DIR / CPU_STAMP).write_text(cpu + "\n")

    # Applies to every zig-driven compile/link below. The runtime-support objects
    # are self-compiled by tcc, whose x86-64 backend emits only baseline
    # instructions, so they need no equivalent flag.
    cpu_flags = [f"-mcpu={cpu}"]

    compiler_dir = tinycc_dir()
    os_name = "windows" if IS_WINDOWS else platform.system().lower()
    arch = host_arch()

    # Minimal config.h: tcc.h #include "config.h" unconditionally, but every
    # macro it defines has an #ifndef-guarded fallback except TCC_VERSION.
    # TCC_TARGET_*/TCC_TARGET_PE/TCC_TARGET_MACHO are auto-detected from host
    # compiler builtins (__x86_64__/__aarch64__/_WIN32/__APPLE__) when unset.
    config_dir = BUILD_DIR / "tcc-config"
    config_dir.mkdir(parents=True)
    version = (compiler_dir / "VERSION").read_text().strip()
    (config_dir / "config.h").write_text(f'#define TCC_VERSION "{version}"\n')
    (BUILD_DIR / "tcc-version.txt").write_text(version)
    (BUILD_DIR / "mc-version.txt").write_text(mc_version())

    # @embedFile can't escape its module's root directory, so the runtime
    # archive is exposed through a tiny module rooted in build/ itself
    # (see the "runtime" --dep wired into the build-exe/zig-test commands
    # below) rather than embedded directly from src/cli/mc.zig.
    (BUILD_DIR / "runtime_embed.zig").write_text(
        'pub const archive = @embedFile("mc-runtime.tar");\n'
        'pub const version = @embedFile("tcc-version.txt");\n'
        'pub const mc_version = @embedFile("mc-version.txt");\n'
    )

    # tcc.c is compiled with zig cc (clang), so it must see a complete,
    # clang-compilable system header set. On Windows that means zig's bundled
    # mingw-w64 headers (any-windows-any) — NOT TinyCC's win32/include, which is
    # a stripped set that relies on tcc's own built-in type predefinitions
    # (intptr_t/uintptr_t) and fails to compile under clang. win32/include is
    # still shipped in mc-runtime for tcc's own use at runtime (see below).
    include_flags = ["-I", str(config_dir), "-I", str(compiler_dir)]

    def compile_obj(src, obj, extra_flags=()):
        run([
            ZIG, "cc", "-c", str(src), "-o", str(obj),
            *include_flags, "-O2", *cpu_flags, *extra_flags,
        ])

    # On multiarch Linux (Debian/Ubuntu) libc's headers and shared objects live
    # in per-triplet subdirs (/usr/include/<triplet>, /usr/lib/<triplet>) rather
    # than directly under /usr/include and /usr/lib. tcc only searches those
    # subdirs when CONFIG_TRIPLET is defined (see ALSO_TRIPLET in tcc.h); our
    # minimal config.h doesn't define it. Bake it in so both the standalone tcc
    # that self-compiles the runtime lib below AND the tcc linked into mc can
    # find <bits/libc-header-start.h> at compile time and libc at link time.
    # Not applicable to Windows (PE) or macOS (SDK-path based).
    driver_defines = []
    if os_name == "linux":
        triplet = {"x86_64": "x86_64-linux-gnu", "arm64": "aarch64-linux-gnu"}[arch]
        driver_defines = [f'-DCONFIG_TRIPLET="{triplet}"']
    elif os_name == "darwin":
        # Current macOS dyld refuses to load an unsigned dylib ("missing code
        # signature"), so tcc must sign what it links. CONFIG_CODESIGN makes
        # tccmacho.c run `codesign -f -s -` (ad-hoc, no identity) on every
        # Mach-O it writes; /usr/bin/codesign ships with base macOS.
        driver_defines = ["-DCONFIG_CODESIGN"]

    # On Windows the runtime lib is self-compiled below by tcc, which (PE target)
    # only searches {B}/include (= compiler_dir/include, tcc's arch headers:
    # stdarg.h/stddef.h/...) for system headers and so can't find the CRT headers
    # (stdio.h etc). Feed it TinyCC's own win32/include set — NOT zig's mingw-w64
    # headers, whose vadefs.h #errors unless __GNUC__/_MSC_VER is defined (tcc
    # defines neither on _WIN32; see tccdefs.h). win32/include ships a
    # tcc-compatible vadefs.h and is the same header set shipped in mc-runtime
    # for tcc's own use at runtime (see header_dir below), so the runtime lib is
    # built against exactly the headers it will later be linked against.
    # <windows.h> lives in the winapi/ subdir, so both dirs are needed.
    runtime_sysinclude = []
    if IS_WINDOWS:
        ensure_zig_mingw_mm_malloc()
        win32_include = compiler_dir / "win32" / "include"
        runtime_sysinclude = [win32_include.as_posix(), (win32_include / "winapi").as_posix()]

    # Plain tcc driver. tcc.c is itself a unity ("ONE_SOURCE") build that
    # #includes libtcc.c (which in turn pulls in tccpp.c/tccgen.c/tccdbg.c/
    # tccasm.c/tccelf.c/tccrun.c and the arch backend) — analogous to MIR's
    # mir.c/mir-gen.c/c2mir.c triple, but as a single translation unit. Built
    # first so it can self-host the runtime-library compile below.
    driver_plain = BUILD_DIR / f"tcc-driver-plain{OBJ}"
    compile_obj(compiler_dir / "tcc.c", driver_plain, driver_defines)
    tcc_exe = BUILD_DIR / f"tcc{EXE}"
    run([ZIG, "cc", str(driver_plain), "-o", str(tcc_exe), *cpu_flags, *TCC_LIBS])

    # Runtime-support library (libtcc1.a + loose objects), from mc's own
    # src/runtime/lib/ and the TinyCC sources listed in
    # TINYCC_RUNTIME_SOURCES. tcc's own object loader (tcc_object_type in
    # tccelf.c) only recognizes ELF/AR magic for externally-supplied .o files —
    # it can't load a foreign Mach-O (or likely COFF) object at all. So the
    # runtime must be self-hosted with the freshly-built tcc above (upstream's
    # default, non-"usegcc" path), not compiled with zig cc directly; mc's
    # sources (C and .S) are written for tcc's compiler and assembler.
    archive_srcs, loose_srcs = runtime_sources(os_name, arch)
    runtime_stage = BUILD_DIR / "runtime"
    runtime_stage.mkdir(parents=True)

    # mc's own standard headers (stdarg.h, stddef.h, float.h, ...) come first,
    # so the runtime is built against the same headers it ships with (they
    # replace TinyCC's copies in the staged include dir below).
    first_party_include = ROOT / "src" / "runtime" / "include"

    def self_compile(name):
        src = find_source(compiler_dir, name)
        obj = runtime_stage / (Path(name).stem + OBJ)
        run([
            str(tcc_exe), "-c", str(src), "-o", str(obj),
            "-B", str(compiler_dir), "-I", str(first_party_include),
            "-I", str(compiler_dir), "-I", str(config_dir),
            *[arg for path in runtime_sysinclude for arg in ("-I", path)],
        ])
        return obj

    archive_objs = [self_compile(name) for name in archive_srcs]
    libtcc1 = runtime_stage / "libtcc1.a"
    run([str(tcc_exe), "-ar", "rcs", str(libtcc1), *[str(o) for o in archive_objs]])

    loose_objs = [self_compile(name) for name in loose_srcs]

    # Stage the embedded runtime archive: headers + libtcc1.a + loose
    # objects, extracted by mc.zig at first run via `-B<cache>`.
    #
    # On non-Windows the shipped headers are just tcc's own arch/predef set
    # (include/*.h: tccdefs.h, stdarg.h, stddef.h, ...); system CRT headers come
    # from the host (/usr/include, macOS SDK). On Windows there is no host libc
    # to lean on, so tcc ships the whole CRT header set (win32/include, including
    # its winapi/, sys/, sec_api/ subdirs) AND the arch/predef headers merged in
    # on top — matching upstream's Windows install (Makefile install-win / win32
    # build-tcc.bat). tccdefs.h in particular must be present: our minimal
    # config.h doesn't compile the predefs in, so tcc reads {B}/include/tccdefs.h
    # at runtime.
    runtime_root = BUILD_DIR / "mc-runtime"
    include_dst = runtime_root / "include"
    include_dst.mkdir(parents=True)
    if IS_WINDOWS:
        shutil.copytree(compiler_dir / "win32" / "include", include_dst, dirs_exist_ok=True)
    for header in (compiler_dir / "include").glob("*.h"):
        shutil.copy(header, include_dst / header.name)
    # mc's own first-party runtime headers, on every platform, copied last so
    # they replace TinyCC's files of the same name: the standard headers
    # (stdarg.h, stddef.h, float.h, stdbool.h, stdalign.h, stdnoreturn.h,
    # tgmath.h) plus <mc/test.h> and the mc/test_main.c runner used by
    # `mc test`, and the sys/cdefs.h shim that keeps glibc < 2.43 from
    # defining __attribute__ away (it has no TinyCC counterpart). tccdefs.h, stdatomic.h and varargs.h stay TinyCC's.
    # TinyCC's tcclib.h is not shipped (nothing in mc uses it).
    shutil.copytree(first_party_include, include_dst, dirs_exist_ok=True)
    # libtcc1.a and the loose support objects (runmain/bt-*/bcheck) are found
    # via tcc's library search path at runtime. On ELF/Mach-O targets that path
    # is {B} itself, but on PE it is {B}/lib (CONFIG_TCC_LIBPATHS in tcc.h), so
    # nest them under lib/ on Windows. tcc also requests the support objects by
    # their .o name (tcc_add_support "runmain.o", "bt-exe.o", ...), so rename the
    # Windows .obj outputs to .o.
    lib_dst = runtime_root / "lib" if IS_WINDOWS else runtime_root
    lib_dst.mkdir(exist_ok=True)
    shutil.copy(libtcc1, lib_dst / "libtcc1.a")
    for obj in loose_objs:
        shutil.copy(obj, lib_dst / (obj.stem + ".o" if IS_WINDOWS else obj.name))

    # On Windows the C math functions live in msvcrt (auto-linked by tcc's PE
    # backend), so there is no separate libm — but portable code still links
    # -lm. Ship an empty libm.a stub so -lm resolves, exactly as mingw-w64 does;
    # the math symbols themselves come from msvcrt. (On ELF/Mach-O the host libc
    # provides a real libm, so this is Windows-only.)
    if IS_WINDOWS:
        run([str(tcc_exe), "-ar", "rcs", str(lib_dst / "libm.a")])

    runtime_tar = BUILD_DIR / "mc-runtime.tar"
    with tarfile.open(runtime_tar, "w") as tar:
        for item in sorted(runtime_root.iterdir()):
            tar.add(item, arcname=item.name)

    # Renamed driver (main -> tcc_main) linked into the mc.zig frontend
    driver_renamed = BUILD_DIR / f"tcc-driver{OBJ}"
    compile_obj(compiler_dir / "tcc.c", driver_renamed, [*driver_defines, "-Dmain=tcc_main"])

    # Build mc frontend linking Zig packages. On Windows, zig embeds a
    # positional .manifest file as the exe's RT_MANIFEST resource; ours marks
    # mc long-path aware so tcc's C-runtime file calls work past MAX_PATH.
    toml_pkg = package_dir("toml") / "src" / "root.zig"
    manifest = [str(CLI_SRC.parent / "mc.manifest")] if IS_WINDOWS else []
    run([
        ZIG, "build-exe", "-O", "ReleaseSafe", *cpu_flags, f"-femit-bin=build/mc{EXE}",
        "--dep", "fmt", "--dep", "lint", "--dep", "lsp", "--dep", "runtime", "--dep", "toml", "--dep", "packages",
        "--dep", "stdio", f"-Mroot={CLI_SRC}",
        "--dep", "toml", "--dep", "stdio", f"-Mfmt={ROOT / 'src' / 'fmt' / 'format.zig'}",
        "--dep", "toml", "--dep", "fmt", "--dep", "stdio", "--dep", "cparse", f"-Mlint={ROOT / 'src' / 'lint' / 'lint.zig'}",
        "--dep", "toml", "--dep", "fmt", "--dep", "packages", "--dep", "stdio", "--dep", "cparse", "--dep", "lint",
        f"-Mlsp={ROOT / 'src' / 'lsp' / 'lsp.zig'}",
        f"-Mcparse={ROOT / 'src' / 'cparse' / 'cparse.zig'}",
        "--dep", "toml=toml_ext", f"-Mtoml={ROOT / 'src' / 'toml' / 'toml.zig'}",
        f"-Mtoml_ext={toml_pkg}",
        f"-Mstdio={ROOT / 'src' / 'stdio' / 'stdio.zig'}",
        "--dep", "toml", f"-Mpackages={ROOT / 'src' / 'packages' / 'packages.zig'}",
        f"-Mruntime={BUILD_DIR / 'runtime_embed.zig'}",
        str(driver_renamed), *manifest, *include_flags, "-lc", *TCC_LIBS,
    ])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--cpu", default=DEFAULT_CPU,
        help="Zig -mcpu value (default: native). Use 'baseline' for a portable, "
             "runs-on-any-CPU binary — required for published artifacts.",
    )
    build(parser.parse_args().cpu)
