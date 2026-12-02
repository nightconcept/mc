#!/usr/bin/env python3
"""Copy build/mc into dist/ with a platform-stamped filename, plus the license
files every release archive must carry (LICENSE-MIT, LICENSE-APACHE,
THIRD_PARTY_NOTICES). With --source, also write the exact TinyCC source mc was
built from as dist/tinycc-src-<id>.tar.gz (see docs/licensing.md)."""
import argparse
import os
import re
import shutil
import subprocess
import sys
import tarfile
from _env import BUILD_DIR, DIST_DIR, EXE, ROOT, ZIG, artifact_name, package_dir
import notices

# build.py stamps the -mcpu it used. A native-CPU binary is only valid on the
# machine that built it (a release built on an AVX-512 runner SIGILLs on every
# older CPU), so refuse to stage one as a distributable artifact unless the
# caller says it is deliberate.
CPU_STAMP = BUILD_DIR / "cpu.txt"
ALLOW_NATIVE_ENV = "MC_PACKAGE_ALLOW_NATIVE"
# Skips the network lookup that names the TinyCC source archive by commit.
TINYCC_COMMIT_ENV = "MC_TINYCC_COMMIT"
LICENSE_FILES = ["LICENSE-MIT", "LICENSE-APACHE"]


def check_portable():
    if os.environ.get(ALLOW_NATIVE_ENV):
        return
    cpu = CPU_STAMP.read_text().strip() if CPU_STAMP.exists() else "native"
    if cpu == "native":
        sys.exit(
            f"refusing to package a '-mcpu={cpu}' build: it bakes in this machine's "
            "CPU extensions and will crash with SIGILL elsewhere.\n"
            "Run 'just build-portable' (or 'just ci') first, or set "
            f"{ALLOW_NATIVE_ENV}=1 to package a host-only binary anyway."
        )


def stage_licenses():
    for name in LICENSE_FILES:
        shutil.copy(ROOT / name, DIST_DIR / name)
    notices.write(DIST_DIR / "THIRD_PARTY_NOTICES")


def tinycc_pin():
    """(url, hash) of the tinycc dependency in build.zig.zon."""
    text = (ROOT / "build.zig.zon").read_text()
    block = re.search(r"\.tinycc\s*=\s*\.\{(.*?)\}", text, re.S)
    if block is None:
        sys.exit("could not find the tinycc dependency in build.zig.zon")
    url = re.search(r'\.url\s*=\s*"([^"]+)"', block.group(1)).group(1)
    hash_val = re.search(r'\.hash\s*=\s*"([^"]+)"', block.group(1)).group(1)
    return url, hash_val


def tinycc_commit(url, hash_val):
    """The tinycc commit whose source matches the pinned package hash, or None.

    build.zig.zon pins a branch tarball by content hash, not by commit, so look
    up the branch head and confirm it: `zig fetch` of that commit's tarball
    must yield the same package hash. If the branch has moved since the pin,
    return None and the archive is named by package hash instead (it is still
    the exact source that was built)."""
    if os.environ.get(TINYCC_COMMIT_ENV):
        return os.environ[TINYCC_COMMIT_ENV]
    m = re.match(r"https://github\.com/([^/]+/[^/]+)/archive/(?:refs/heads/)?([^/]+)\.tar\.gz$", url)
    if m is None:
        return None
    repo, ref = m.groups()
    if re.fullmatch(r"[0-9a-f]{40}", ref):
        return ref
    try:
        out = subprocess.run(
            ["git", "ls-remote", f"https://github.com/{repo}", f"refs/heads/{ref}"],
            capture_output=True, text=True, check=True,
        ).stdout.split()
        if not out:
            return None
        commit = out[0]
        fetched = subprocess.run(
            [ZIG, "fetch", f"https://github.com/{repo}/archive/{commit}.tar.gz"],
            cwd=ROOT, capture_output=True, text=True, check=True,
        ).stdout.strip()
    except (OSError, subprocess.CalledProcessError) as err:
        print(f"warning: could not resolve the tinycc commit: {err}", file=sys.stderr)
        return None
    if fetched != hash_val:
        print(
            f"warning: tinycc branch '{ref}' head {commit} no longer matches the pinned "
            f"hash {hash_val}; naming the source archive by package hash",
            file=sys.stderr,
        )
        return None
    return commit


def stage_tinycc_source():
    """Archive zig-pkg/<hash>/ (the tree build.py compiled) under that same
    path, so extracting it at the root of an mc checkout lets scripts/build.py
    build against it without fetching anything."""
    url, hash_val = tinycc_pin()
    src = package_dir("tinycc")
    commit = tinycc_commit(url, hash_val)
    ident = commit or hash_val
    dest = DIST_DIR / f"tinycc-src-{ident}.tar.gz"
    for stale in DIST_DIR.glob("tinycc-src-*.tar.gz"):
        stale.unlink()
    info = (
        "TinyCC source used to build mc\n"
        f"url:    {url}\n"
        f"commit: {commit or 'unverified (branch moved since the pin)'}\n"
        f"hash:   {hash_val} (build.zig.zon package hash)\n"
        "\n"
        "Extract this archive at the root of the matching mc source tree, then\n"
        "run `python scripts/build.py`. See docs/licensing.md in mc.\n"
    )
    info_path = BUILD_DIR / "TINYCC-SOURCE.txt"
    info_path.write_text(info, encoding="utf-8", newline="\n")

    def normalize(ti):
        ti.uid = ti.gid = 0
        ti.uname = ti.gname = ""
        return ti

    with tarfile.open(dest, "w:gz") as tar:
        tar.add(info_path, arcname="TINYCC-SOURCE.txt", filter=normalize)
        tar.add(src, arcname=f"zig-pkg/{hash_val}", filter=normalize)
    print(f"wrote {dest.relative_to(ROOT)}")
    return dest


def package(source=False):
    check_portable()
    DIST_DIR.mkdir(exist_ok=True)
    shutil.copy(BUILD_DIR / f"mc{EXE}", DIST_DIR / artifact_name())
    stage_licenses()
    if source:
        stage_tinycc_source()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--source", action="store_true",
        help="also write dist/tinycc-src-<commit>.tar.gz (needs network to name it by commit)",
    )
    package(parser.parse_args().source)
