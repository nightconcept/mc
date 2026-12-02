#!/usr/bin/env python3
"""Generate THIRD_PARTY_NOTICES: the license texts for everything mc ships.

The TinyCC LGPL-2.1 text and the zig-toml MIT text are read from the pinned
dependency sources (zig-pkg/<hash>/), so they always match the code that was
built. Texts that no pinned dependency carries are checked in under
licenses/third-party/. See docs/licensing.md for the audit behind this list.
"""
import sys
from pathlib import Path
from _env import ROOT, package_dir, tinycc_dir

THIRD_PARTY = ROOT / "licenses" / "third-party"
RULE = "=" * 78

HEADER = """\
THIRD-PARTY NOTICES FOR mc (ModC)

mc itself is licensed under MIT OR Apache-2.0 (LICENSE-MIT, LICENSE-APACHE).
The mc binary and the runtime it embeds also contain the third-party
components listed below. Their full license texts follow. The audit, the
per-file source pointers, and what applies to programs you compile with mc
are in docs/licensing.md in the mc source repository.

TinyCC (https://github.com/nightconcept/tinycc, the commit pinned in
build.zig.zon; upstream
https://repo.or.cz/tinycc.git) is licensed under the GNU Lesser General
Public License version 2.1 (or, per its file headers, any later version).
mc statically links TinyCC. The exact TinyCC source mc was built from is
published next to each release as tinycc-src-<id>.tar.gz, and the complete
mc source plus build scripts (scripts/build.py) are published with every
release tag, so you can rebuild mc against a modified TinyCC; see
docs/licensing.md, "Relinking mc against a modified TinyCC".

Component                       License                         Where
------------------------------  ------------------------------  --------------------------
TinyCC compiler (tcc.c, libtcc) LGPL-2.1-or-later               mc binary
TinyCC runtime pieces           LGPL-2.1-or-later (default for  mc embedded runtime
  (lib/bcheck.c, lib/bt-exe.c     files without their own         (bcheck.o, bt-exe.o:
  with src/tccrun.c,              header; see below)              linked only with -b/-bt;
  include/tccdefs.h)                                              tccdefs.h header)
  lib/libtcc1.c                 GPL-2.0-or-later with a         libtcc1.a
                                  libgcc-style linking exception
  lib/atomic.S                  GPL-3.0-or-later WITH           libtcc1.a
                                  GCC-exception-3.1
  lib/lib-arm64.c               FSF all-permissive              libtcc1.a (arm64 only)
  include/stdatomic.h           Apache-2.0 WITH LLVM-exception  runtime headers
  win32/include (mingw-w64)     Public domain                   runtime headers (Windows)
  win32/include/tcc/tcc_libm.h  MIT (musl) + LGPL-2.1           runtime headers (Windows)
The rest of the embedded runtime (startup code, libtcc1.a helpers, runmain.o,
bt-log.o, bt-dll.o and the standard headers) is mc's own code, under mc's
license (MIT OR Apache-2.0).
zig-toml                       MIT                             mc binary
Zig standard library and        MIT                             mc binary
  compiler_rt
mingw-w64 runtime (via Zig)     ZPL-2.1 (+ PD/BSD parts)        mc binary (Windows only)
glibc startup files (via Zig)   LGPL-2.1-or-later with          mc binary (Linux only)
                                  linking exception
"""

# (title, path to text, note). Paths are resolved lazily so a missing
# dependency fails with a clear message.
def sections():
    tinycc = tinycc_dir()
    toml = package_dir("toml")
    return [
        ("TinyCC: GNU Lesser General Public License, version 2.1",
         tinycc / "COPYING",
         "From src/COPYING of the pinned TinyCC source."),
        ("TinyCC lib/libtcc1.c: GNU General Public License, version 2",
         THIRD_PARTY / "GPL-2.0.txt",
         "lib/libtcc1.c is GPL-2.0-or-later with an additional permission to link\n"
         "it into other programs without restriction (see its file header)."),
        ("TinyCC lib/atomic.S: GNU General Public License, version 3",
         THIRD_PARTY / "GPL-3.0.txt",
         "lib/atomic.S is extracted from GCC's libatomic:\n"
         "GPL-3.0-or-later WITH GCC-exception-3.1, Copyright (C) 2012-2025 Free\n"
         "Software Foundation, Inc."),
        ("GCC Runtime Library Exception, version 3.1",
         THIRD_PARTY / "GCC-exception-3.1.txt", None),
        ("TinyCC include/stdatomic.h: LLVM Exceptions to the Apache 2.0 License",
         THIRD_PARTY / "LLVM-exception.txt",
         "Derived from clang's stdatomic.h; Apache-2.0 WITH LLVM-exception. The\n"
         "Apache License 2.0 text is in LICENSE-APACHE."),
        ("TinyCC win32/include/tcc/tcc_libm.h: musl MIT license",
         THIRD_PARTY / "musl-MIT.txt", None),
        ("zig-toml (https://github.com/sam701/zig-toml)",
         toml / "LICENSE", None),
        ("Zig standard library and compiler_rt (https://ziglang.org)",
         THIRD_PARTY / "zig-MIT.txt", None),
        ("mingw-w64 runtime (Windows mc binary, linked by Zig)",
         THIRD_PARTY / "mingw-w64-COPYING.txt", None),
    ]


def render():
    parts = [HEADER]
    for title, path, note in sections():
        if not path.is_file():
            sys.exit(f"license text not found: {path}")
        text = path.read_text(encoding="utf-8").replace("\r\n", "\n").rstrip("\n")
        block = [RULE, title, RULE, ""]
        if note:
            block += [note, ""]
        block.append(text)
        parts.append("\n".join(block) + "\n")
    return "\n".join(parts)


def write(dest: Path):
    dest.write_text(render(), encoding="utf-8", newline="\n")


if __name__ == "__main__":
    write(Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "THIRD_PARTY_NOTICES")
