#!/usr/bin/env python3
"""Run TinyCC's vendored tests2 suite (tests/tests2/*.c + *.expect) against build/tcc.

Each NN_name.c has a matching NN_name.expect; the common case is
`tcc -run NN_name.c [ARGS]` with stdout compared byte-for-byte against the
.expect file. A handful of upstream tests need non-default flags/args or a
multi-step/non-`-run` invocation (see src/tests/tests2/Makefile) — those are
mirrored below where simple (FLAGS/ARGS/NORUN) and skipped where the
Makefile uses a custom multi-file/T1 recipe we haven't ported.
"""
import platform
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))
from _env import BUILD_DIR, EXE, IS_WINDOWS, tinycc_dir

# Tests whose Makefile recipe is a custom multi-step/multi-file build (T1/GEN
# overrides in tests/tests2/Makefile) rather than a plain `tcc -run` — not
# ported here.
SKIP_CUSTOM_RECIPE = {
    "95_bitfields_ms",
    "104_inline",
    "106_versym",
    "108_constructor",
    "113_btdll",
    "120_alias",
    "144_tls",
    "146_tls_extern",
}

# Architecture/OS-specific gaps, mirrored from tests/tests2/Makefile's SKIP
# variable (upstream test-suite gaps, not regressions from mc's wiring).
SKIP_NON_STANDARD = {"34_array_assignment"}
SKIP_NON_I386 = {"98_al_ax_extend", "99_fastcall"}
SKIP_NON_X86_ARM64_RISCV = {"146_tls_extern"}
SKIP_NON_ARM64 = {"138_arm64_encoding", "139_arm64_errors", "140_arm64_extasm"}
SKIP_NON_RISCV64 = {"141_riscv_asm"}
# Upstream also skips the bounds-checking tests on Windows; with mc's own
# bcheck.o 112, 115, 116, 126 and 132 pass there too. 114 needs <pthread.h>;
# 117 relies on the __builtin_* renames of non-Windows targets.
SKIP_WINDOWS = {
    "106_versym", "113_btdll", "114_bound_signal", "117_builtins", "124_atomic_counter",
    "144_tls", "146_tls_extern", "148_linker_symbols",
}
SKIP_OSX = {"144_tls", "146_tls_extern", "148_linker_symbols"}

# Per-test flags/args, mirrored from tests/tests2/Makefile.
EXTRA_FLAGS = {
    "22_floating_point": ["-lm"],
    "24_math_library": ["-lm"],
    "60_errors_and_warnings": ["-dt"],
    "76_dollars_in_identifiers": ["-fdollars-in-identifiers"],
    "96_nodata_wanted": ["-dt"],
    "112_backtrace": ["-dt", "-b"],
    "114_bound_signal": ["-b"],
    "115_bound_setjmp": ["-b"],
    "116_bound_setjmp2": ["-b"],
    "121_struct_return": ["-b"],
    "122_vla_reuse": ["-b"],
    "125_atomic_misc": ["-dt"],
    "126_bound_global": ["-b"],
    "128_run_atexit": ["-dt"],
    "132_bound_test": ["-b"],
    "139_arm64_errors": ["-dt"],
    "156_typeof_unqual": ["-Wall", "-Werror"],
    "158_const_member_assignment": ["-dt"],
}
EXTRA_ARGS = {
    "31_args": ["arg1", "arg2", "arg3", "arg4", "arg5"],
    "46_grep": ["[^* ]*[:a:d: ]+\\:\\*-/: $"],  # + its own source file, appended below
}
NORUN = {"42_function_pointer"}
# Built into an executable and run (as upstream does), instead of -run.
EXE_RUN = {"114_bound_signal", "126_bound_global"}

# TinyCC's ARM64 backend gap: some x86 asm-syntax tests hardcode instructions
# ('jmp', ...) tcc's own arm64 assembler doesn't implement — an upstream
# limitation, not a regression from mc's wiring.
KNOWN_ARM64_GAPS = {"127_asm_goto"}

# Tests that cannot pass with mc's self-hosted runtime (none at the moment;
# 112_backtrace needed the first-party bcheck.o, which starts its reports at
# the user's frame).
KNOWN_SELFHOST_GAPS = set()

CUSTOM_RECIPES = {"117_builtins", "148_linker_symbols"}


def run_custom_recipe(name, tcc, runtime, tests_dir):
    """Run T1 multi-step build recipes from tests/tests2/Makefile."""
    if name == "148_linker_symbols":
        # ELF linker symbols: for each case, link an executable against an
        # object and a shared library built from the same source.
        base = [str(tcc), f"-B{runtime}", "-I", "."]
        src = "148_linker_symbols.c"
        out = ""
        for t in range(1, 7):
            f = f"148_linker_symbols-{t}"
            out += f"\n--- TEST {t} ---\n"
            steps = [
                [*base, src, f"-DTEST={t}+100", "-c", "-fcommon", "-o", f"{f}.o"],
                [*base, src, f"-DTEST={t}+200", "-shared", "-o", f"{f}.so", "-fPIC"],
                [*base, src, f"-DTEST={t}", "-Wl,-rpath=.", "-o", f"{f}.exe", f"{f}.o", f"{f}.so", "-no-pie"],
                [f"./{f}.exe"],
            ]
            for cmd in steps:
                r = subprocess.run(cmd, cwd=tests_dir, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
                out += r.stdout
                if r.returncode != 0:
                    break
        return 0, out

    if name == "117_builtins":
        # Runs in memory twice, without and with bounds checking; both runs
        # must print the expected output.
        outs = []
        for flags in ([], ["-b"]):
            r = subprocess.run([str(tcc), f"-B{runtime}", "-I", ".", *flags, "-run", f"{name}.c"], cwd=tests_dir,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            if r.returncode != 0:
                return r.returncode, r.stdout
            outs.append(r.stdout)
        return 0, outs[0] if outs[0] == outs[1] else outs[0] + "\n--- with -b ---\n" + outs[1]

    raise ValueError(f"Unknown custom recipe for test {name}")


def host_arch():
    machine = platform.machine().lower()
    if machine in ("x86_64", "amd64"):
        return "x86_64"
    if machine in ("arm64", "aarch64"):
        return "arm64"
    return machine


def skip_set():
    skip = set(SKIP_NON_STANDARD) | set(SKIP_CUSTOM_RECIPE) | set(KNOWN_SELFHOST_GAPS)
    arch = host_arch()
    if arch != "i386":
        skip |= SKIP_NON_I386
    if arch not in ("x86_64", "arm64", "riscv64", "i386"):
        skip |= SKIP_NON_X86_ARM64_RISCV
    if arch != "arm64":
        skip |= SKIP_NON_ARM64
    else:
        skip |= KNOWN_ARM64_GAPS
    if arch != "riscv64":
        skip |= SKIP_NON_RISCV64
    if not (arch == "arm64" and IS_WINDOWS):
        skip.add("145_winarm64_interlocked")
    if IS_WINDOWS:
        skip |= SKIP_WINDOWS
    elif platform.system() == "Darwin":
        skip |= SKIP_OSX
    return skip


def test_legacy(only=()):
    """Run the suite; `only` (test names) runs just those, even if normally skipped."""
    tcc = BUILD_DIR / f"tcc{EXE}"
    runtime = BUILD_DIR / "mc-runtime"
    tests_dir = tinycc_dir() / "tests" / "tests2"

    cases = sorted(p for p in tests_dir.glob("*.c") if re.match(r"^\d\d_", p.stem) or re.match(r"^\d\d\d_", p.stem))
    skip = skip_set()
    if only:
        cases = [c for c in cases if c.stem in only]
        skip = set()

    # Address-like tokens the real Makefile normalizes away for tests whose
    # output embeds pointer values (backtraces / bounds-checker reports).
    FILTER_ADDRS = {"112_backtrace", "126_bound_global"}

    total = 0
    passed = 0
    unexpected = []
    for case in cases:
        name = case.stem
        expect = case.with_suffix(".expect")
        if not expect.exists() or name in skip:
            continue
        total += 1

        if name in CUSTOM_RECIPES:
            rc, actual = run_custom_recipe(name, tcc, runtime, tests_dir)
            expected = expect.read_text()
            normalize = lambda s: "\n".join(line.rstrip() for line in s.splitlines())
            ok = rc == 0 and normalize(actual) == normalize(expected)
            if ok:
                passed += 1
            else:
                detail = f"--- expected ---\n{expected!r}\n--- actual ---\n{actual!r}"
                unexpected.append(f"{name}: rc={rc}\n{detail}")
            continue

        # Invoked with cwd=tests_dir and a bare filename so tcc's diagnostics
        # print short names ("03_struct.c:14: ...") matching .expect, same
        # as the real Makefile (which relies on VPATH + a relative filename).
        cmd = [str(tcc), f"-B{runtime}", "-I", ".", *EXTRA_FLAGS.get(name, [])]
        if name in EXE_RUN:
            exe = BUILD_DIR / f"{name}.legacy{EXE}"
            result = subprocess.run([*cmd, case.name, "-o", str(exe)], cwd=tests_dir, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, text=True)
            if result.returncode == 0:
                result = subprocess.run([str(exe), *EXTRA_ARGS.get(name, [])], cwd=tests_dir, stdout=subprocess.PIPE,
                                        stderr=subprocess.STDOUT, text=True, timeout=300)
        else:
            cmd += ["-run", case.name] if name not in NORUN else ["-c", case.name, "-o", str(BUILD_DIR / f"{name}.discard.o")]
            cmd += EXTRA_ARGS.get(name, [])
            if name == "46_grep":
                cmd.append(case.name)
            result = subprocess.run(cmd, cwd=tests_dir, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        expected = expect.read_text()
        actual = result.stdout if name not in NORUN else ""
        if name in FILTER_ADDRS:
            # TinyCC's filter: runs of 5+ hex digits or x (so "0x1234..0x5678"
            # collapses whole), then any remaining 0x<hex>.
            actual = re.sub(r"[0-9A-Fa-fx]{5,}", "........", actual)
            actual = re.sub(r"0x[0-9A-Fa-f]+", "0x?", actual)
        if name in NORUN:
            ok = result.returncode == 0
        else:
            # Trailing-whitespace/final-newline noise, not a real mismatch.
            normalize = lambda s: "\n".join(line.rstrip() for line in s.splitlines())
            ok = normalize(actual) == normalize(expected)
        if ok:
            passed += 1
        else:
            detail = "" if name in NORUN else f"--- expected ---\n{expected!r}\n--- actual ---\n{actual!r}"
            unexpected.append(f"{name}: rc={result.returncode}\n{detail}")

    summary = f"legacy tests2 suite: {passed}/{total} test files passed ({len(skip)} skipped)"
    print(summary)
    if unexpected:
        sys.exit(f"legacy tests2 suite: {len(unexpected)} unexpected failure(s):\n" + "\n".join(unexpected))


if __name__ == "__main__":
    test_legacy(sys.argv[1:])
