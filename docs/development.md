# Development Build

Building the `mc` tool itself from source (`just build` et al). This is
distinct from the `mc build`/`mc run` CLI commands, which compile a
*user's* C file with the already-built `mc` — see
[Build command](build.md) and [Run command](run.md) for those.

## Commands

- `just build` — runs `scripts/build.py`: self-compiles the TinyCC runtime
  for the host target, then builds `src/cli/mc.zig` into `build/mc` (out of
  tree; repo root and `src/` stay clean). Uses `-mcpu=native` — fastest on
  the machine that built it, not portable off it.
- `just build-portable` — same build with `--cpu baseline`, producing a
  binary that runs on any CPU of the target architecture. This is what
  `just ci` uses for the published release artifacts.
- `just clean` — removes `build/`, `dist/`, `.mccache`, `.zig-cache`,
  `zig-out`
- `just package` — runs `scripts/package.py`, copies `build/mc` into `dist/`
  together with `LICENSE-MIT`, `LICENSE-APACHE` and a generated
  `THIRD_PARTY_NOTICES` (`scripts/notices.py`). `package.py --source` also
  writes `dist/tinycc-src-<commit>.tar.gz` (see `docs/licensing.md`).
  Refuses a `-mcpu=native` build; override with `MC_PACKAGE_ALLOW_NATIVE=1`
  if you deliberately want a host-only binary in `dist/`.
- `just fetch-tools [version]` — installs the Zig toolchain via
  `scripts/fetch_tools.py` (default version `22`)
- `just check` — `zig build check` (typecheck without emitting binaries)
- `just ci` — `build-portable` + `test` + `package`, the full CI sequence

## Versioning

`build.zig.zon`'s `.version` is the single source of truth for mc's own
version. `scripts/build.py` stamps it into the binary (alongside the TinyCC
version from its `VERSION` file), so `mc --version` / `mc -V` prints e.g.
`mc 0.1.0 (tcc 0.9.28rc)`; `mc tcc -v` still reports the raw tcc driver
version. The release workflow reads the same field: merging a version bump
to `main` publishes the `v<version>` GitHub release (see
[Releases](#releases)).

## Releases

`.github/workflows/release.yml` runs on every push to `main` (and on manual
dispatch). It reads `.version` from `build.zig.zon` and, if the tag
`v<version>` does not exist yet, builds the Linux/macOS/Windows artifacts
with `just ci` and publishes them (`mc-v<version>-<platform>.zip`) as the
`v<version>` release targeting that commit. If the tag already exists the
workflow does nothing, so to cut a release bump `.version` in
`build.zig.zon` and merge to `main`.

## Notes

- Recipes call Python through the justfile's `python` variable: `python`
  on Windows (where mise and python.org installs ship no `python3`),
  `python3` elsewhere. `lefthook.yml` hooks run `just gate-fast` /
  `just gate`, so they pick up the same choice.
- Every build path needs at least one prior `just build`: `mc.zig` embeds
  the compiled tcc runtime archive (`build/mc-runtime.tar`) as a Zig
  module, so even `zig build check`/unit tests fail without it.
- On Windows, `scripts/build.py` passes `src/cli/mc.manifest` to the
  `zig build-exe` link of `mc.exe` (native and `--cpu baseline` alike);
  zig embeds it as the exe's manifest resource. It marks mc long-path
  aware, so tcc can open files past 260 characters on machines with
  `LongPathsEnabled=1`, and sets a UTF-8 active code page so tcc opens
  non-ASCII paths (see [Build command](build.md#long-paths-on-windows)
  and [non-ASCII paths](build.md#non-ascii-paths-on-windows)). The standalone
  `build/tcc.exe` (runtime self-compile, legacy tests) does not get it.
- `scripts/build.py` is target-aware (Linux/macOS/Windows,
  x86_64/arm64) — see `docs/architecture.md` for how the runtime is
  assembled and embedded.
- Updating the TinyCC dependency (merging upstream into the fork, re-pinning
  with `just update-tinycc <commit>`, and bringing the language server,
  formatter, runtime, tests and licensing along) follows
  [Updating TinyCC](tinycc-updates.md).
