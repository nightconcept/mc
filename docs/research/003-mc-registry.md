# mc package registry and names

Status: proposed design, 2026-12-01. Decisions needed are collected under
[Open questions](#open-questions).

## Goal

[001](001-mc-packages.md) made a full Git URL the only dependency identity.
That is correct for storage and reproducibility, but it is not how people
*find* or *type* packages. Bun, Deno and Cargo users expect
`mc add json` and `mc search json`. This note proposes how short names map to
URLs **without** a short name ever appearing in `mc.toml` or `mc.lock`, so a
build never depends on the registry existing, being reachable, or telling
the truth.

## Constraints carried over from 001

- `mc.toml` `dependencies` holds full Git URLs, optionally with a `#ref`
  fragment. No aliases are stored.
- `mc.lock` pins `url`, `revision` (full commit) and `tree_hash`
  (`sha256` of `git archive` of that commit); `mc build --locked` re-hashes
  and fails on mismatch.
- Mutable refs are resolved only by `mc add`/`mc update`.
- Packages are source-only and have **no build scripts**: a package
  contributes `.c` files and include roots, nothing runs at fetch or build
  time. This is the single biggest security property of the design and the
  registry must not erode it.
- The TOML reader supports strings, string arrays and integers; `mc.lock`'s
  `[[dependency]]` tables are parsed by a small dedicated reader. Any index
  format should be readable the same way.

## Options

### (a) Git-hosted index repository

A public repo (e.g. `github.com/nightconcept/mc-index`) with one file per
package. `mc` clones/fetches it shallowly into the cache and reads files
locally. Precedents: the original crates.io index (one file per crate, one
line per version, `cksum`, `yanked`), Homebrew taps (formulae in a Git repo,
PR to add), and vcpkg Git registries (a `versions/` tree mapping port
versions to Git tree hashes).

- + Zero servers to run; GitHub hosts it, PRs are the publish workflow, CI
  on the index validates entries.
- + Full history is an audit log; anyone can mirror it with `git clone`.
- + Air-gapped use is `git clone` + `MC_INDEX_URL=file:///...`.
- - Clone size grows with package count (crates.io moved to a sparse HTTP
  protocol at ~100k crates; mc is many years from that).
- - Publish latency is PR review latency.

### (b) Hosted HTTP API service

A web service with accounts, tokens, `PUT /packages`, search, download
counts (crates.io API, npm, JSR).

- + Instant publish, rich search and metadata, per-user ownership.
- - Operational cost: hosting, auth, abuse handling, uptime, backups, an
  on-call human. Disproportionate for a project in 0.x.
- - A second source of truth that must stay consistent with Git tags.

### (c) No registry; search forge topics

`mc search json` queries GitHub for repos tagged `mc-package`; `mc add`
needs a URL or `owner/repo`.

- + Nothing to maintain at all.
- - GitHub-only, contradicting 001's "any host" stance; rate-limited;
  search results are unvetted, so `mc add json` cannot be a safe one-word
  command. Names are not unique.

### Recommendation: (a) for 0.2.0

A Git index is the smallest thing that gives unique names, reviewable
publishing, yanking, and an offline story, and it costs nothing to run. The
file format below is deliberately static so that a later sparse HTTP
mirror (plain files on a CDN, served from the same repo) is a transport
change, not a format change. (c) remains useful as a *fallback* hint:
`mc search` can print "not in the index; try forge topic `mc-package`".

## Index layout

```
mc-index/
  config.toml                 # index format version, display name
  packages/
    st/std.toml
    js/json.toml
    sd/sdl2.toml
    1/z.toml                  # 1- and 2-char names go under 1/ and 2/
  owners/                     # optional: maps forge handles to packages, for CODEOWNERS
  .github/workflows/check.yml # validates every PR (see Publishing)
  CODEOWNERS
```

Sharding by the first two characters keeps directories small and is the
same idea as crates.io's index paths, minus the extra level mc does not
need yet.

### Entry format

```toml
# packages/js/json.toml
name = "json"
repository = "https://github.com/acme/mc-json"
description = "Streaming JSON parser and writer for C99"
license = "MIT"
keywords = ["json", "parser", "serialization"]
owners = ["github:acme", "github:alice"]

[[version]]
version = "1.2.0"
tag = "v1.2.0"
revision = "6af04c1e0f6b2a1c9d6c43c0b8f5e1d2a3b4c5d6"
tree_hash = "sha256:3b1f...e9"
min_mc = "0.2.0"

[[version]]
version = "1.1.0"
tag = "v1.1.0"
revision = "0c9d2e7..."
tree_hash = "sha256:a07c...41"
yanked = "CVE-2027-0001: out-of-bounds read in number parser"
```

Rules enforced by index CI:

- `name` matches the file name and `^[a-z][a-z0-9-]{0,63}$`.
- `repository` passes `validateUrl` and is HTTPS (no `file://`/SSH in a
  public index).
- Each `[[version]]` is append-only: `revision` and `tree_hash` of an
  existing version can never change; CI recomputes both from the repo's
  tag and rejects the PR if the tag does not exist, has moved, or the hash
  differs. The checked-out package must have `kind = "package"`, its
  `project.version` must equal `version`, and it must not define `main()`.
- The only allowed edit to an existing version is adding or removing
  `yanked`.

`tree_hash` uses exactly the algorithm `mc.lock` uses, so the index and the
lock agree byte for byte. (Follow-up: `git archive` output is not
guaranteed stable across Git versions; if that bites, switch both to a
hash over the sorted file list + contents, computed by mc itself.)

## Resolution: name -> URL -> tag -> commit

```
mc add json[@<req>]
  1. refresh index (git fetch, at most once per MC_INDEX_TTL, default 10 min)
  2. read packages/js/json.toml               -> repository URL, versions
  3. pick highest non-yanked version matching <req> (default: latest)
  4. write  "https://github.com/acme/mc-json#^1.2.0"  to mc.toml
  5. git ls-remote tag v1.2.0 -> commit; must equal index revision
  6. fetch into cache, hash; must equal index tree_hash
  7. write url/revision/tree_hash to mc.lock (exactly as today)
```

Steps 5-6 mean the index is **checked against the repository**, not
trusted instead of it; a tampered index or a force-moved tag is caught at
`mc add` time. After step 7 the registry is out of the picture:
`mc build` reads `mc.lock` and the cache only, as today.

### Version requirements in the fragment

001 deferred ranges. A registry makes them worth having, because "give me
compatible updates" is what `mc update` should mean. Proposal: extend the
existing fragment grammar rather than add new TOML syntax (the TOML reader
would need inline tables otherwise).

| Fragment | Meaning | Resolved by |
| --- | --- | --- |
| *(none)* | default branch (today) | `ls-remote HEAD` |
| `#v1.2.0`, `#<sha>` | exact tag or commit (today) | `ls-remote` |
| `#^1.2.0` | `>=1.2.0 <2.0.0` (`>=0.2.0 <0.3.0` for 0.x) | repo tags matching `v?MAJOR.MINOR.PATCH` |
| `#~1.2.0` | `>=1.2.0 <1.3.0` | repo tags |
| `#=1.2.0` | exactly 1.2.0 by semver tag | repo tags |

Key property: **ranges resolve against the repository's own tags**, so they
also work for URLs that are not in any index (npm's `#semver:` does the
same). The index only contributes yank information and the
revision/tree_hash cross-check when the URL happens to be registered.
`mc add <name>` writes `#^X.Y.Z` by default (Cargo's default);
`mc add <name>@=1.2.0` writes an exact pin.

### One version per package

C has one global symbol namespace, so unlike npm the graph can contain
only one copy of a package. Today the lock key is the full URL *including*
the fragment, so `.../mc-json#v1.1.0` and `.../mc-json#v1.2.0` from two
dependents would both be compiled in and fail at link time with duplicate
symbols. Proposal: key packages by URL **base** (no fragment), intersect
all requirements in the graph, choose the highest tag that satisfies all of
them, and fail with both requesters named when the intersection is empty:

```console
$ mc update
error: no version of https://github.com/acme/mc-json satisfies all requirements
  notes (mc.toml)          wants ^1.2.0
  mc-http v0.4.1           wants ^2.0.0
```

`mc.lock` then has exactly one `[[dependency]]` per base URL; its `url`
field keeps the root requirement for display. Go's minimal version
selection (pick the *lowest* satisfying version) is the alternative; it is
more reproducible without a lock, but mc always has a lock, so
highest-compatible matches user expectations from Cargo and npm.

## CLI UX

```console
$ mc search json
json        1.2.0  Streaming JSON parser and writer for C99   github.com/acme/mc-json
jsmn        1.1.0  Minimal JSON tokenizer                      github.com/zserge/jsmn-mc
std         0.1.3  mc standard library                          github.com/nightconcept/mc-std

$ mc add json
resolved json -> https://github.com/acme/mc-json (v1.2.0, 6af04c1)
added "https://github.com/acme/mc-json#^1.2.0" to mc.toml; mc.lock updated

$ mc add json@~1.1
resolved json -> https://github.com/acme/mc-json (v1.1.0, 0c9d2e7)
warning: v1.1.0 is yanked: CVE-2027-0001: out-of-bounds read in number parser
error: no non-yanked version matches ~1.1 (pass --allow-yanked to use it anyway)

$ mc add https://forge.example.com/team/mc-auth#^0.3    # URLs keep working, no index needed
added "https://forge.example.com/team/mc-auth#^0.3"; mc.lock updated

$ mc update                # newest versions within each range; lock rewritten
json  1.2.0 -> 1.2.3
$ mc outdated              # what ranges are holding back
json  1.2.3  (latest 2.0.1, requires editing ^1.2.0)

$ mc info json             # index entry + versions + yanks
```

`mc search` is a substring/keyword match over the local index checkout
(name, description, keywords), ranked name-exact > name-prefix > keyword
> description. It works offline against the last fetched index.

### `mc publish`

`mc publish` never uploads anything; it prepares an index PR using the
user's own Git credentials:

```console
$ git tag v1.2.0 && git push --tags
$ mc publish
checking package... kind=package, version=1.2.0, tag v1.2.0 -> 6af04c1, no main()
tree_hash sha256:3b1f...e9
forking nightconcept/mc-index via gh... done
branch publish/json-1.2.0 pushed to alice/mc-index
opened https://github.com/nightconcept/mc-index/pull/412
```

Steps: verify the working tree is clean and `HEAD` is the pushed tag
matching `project.version`; compute `revision`/`tree_hash`; create or
append to `packages/xx/<name>.toml`; then, if `gh` is on `PATH`, fork, push
a branch and open the PR; otherwise print the file and the URL of the
"new file" page. First-time publication of a name requires review by an
index maintainer; subsequent versions from a listed owner can be
auto-merged once CI passes (GitHub merge queue + CODEOWNERS on the file).
`mc yank json@1.1.0 --reason "..."` produces the same kind of PR.

## Yanking

A yanked version stays in the index (deleting it would break the
cross-check for existing locks). Effects:

- `mc add`/`mc update` skip it when choosing a version.
- `mc build` with a lock that already pins it **still builds** and prints a
  one-line warning when the index is available locally; it never fetches the
  index just to check.
- `mc audit` (later) lists yanked/advisory versions in `mc.lock`.

Yanking cannot remove code from the author's repository; true takedowns
(malware) are handled by the index maintainers removing the `repository`
mapping and marking every version yanked with a reason.

## Names, squatting, and namespacing

| Option | Example | Notes |
| --- | --- | --- |
| Flat, first come | `json` | Best ergonomics; squatting risk; needs a policy |
| Scoped only | `@acme/json` | No squatting fights; every name is longer; who verifies `@acme`? |
| Flat + optional scopes | `json`, `@acme/json` | Most flexible; two rules to explain |

**Recommendation: flat names with human review of new names**, while the
index is small. The PR model makes this cheap: a maintainer approves the
first version of each name. Policy (in the index README): names must
describe the package, no reservations without a published, working
package, no names that differ from an existing one only by `-`/`_`,
digits or a single character transposition. Reserve `std`, `mc`, `mc-*`
and `core` for the project. Revisit scopes when review stops scaling;
because names never reach `mc.toml`, adding scopes later breaks nothing.

## Security

- **Pinned content:** lock = URL + commit + tree_hash; the index cannot
  change what an existing lock builds. A compromised index can at worst
  point *new* `mc add`s at a different repository, which is visible in the
  `mc.toml` diff as a full URL.
- **Tag-move detection:** index `revision`/`tree_hash` are compared against
  the live repository at `mc add`; mismatch is a hard error.
- **No build scripts:** fetching or building a package runs no package
  code. Malicious code can still run when *your program* runs, and
  `#include`d headers can do anything the preprocessor can (but cannot
  execute at compile time). mc should say this plainly in docs rather than
  imply packages are sandboxed.
- **Typosquatting:** index CI flags new names within edit distance 1 of an
  existing name for explicit maintainer sign-off; `mc add` prints the
  resolved URL every time so a surprise host is obvious.
- **Index integrity:** fetch over HTTPS only; optionally pin the index
  repo's expected root commit or require signed commits on `main` later.
- **Paths:** `[package].sources`/`include_dirs` are already validated as
  relative and non-escaping (`validateRelative`); index CI runs the same
  check.

## Offline and air-gapped use

- Builds never touch the index: `mc build --locked` needs only `mc.lock`
  and the package cache (or Git access to the pinned URLs).
- `mc search`/`mc info` work against the last fetched index;
  `mc add --offline` resolves from the local index and the cache only.
- `MC_INDEX_URL` (or `[registry] index = "..."` in a user-level config)
  points at a mirror: `git clone --mirror` of the index onto an internal
  host, or a `file://` path on a USB stick. Package repositories are
  mirrored the same way, with `MC_URL_REWRITE="https://github.com/=https://git.corp/"`
  style rewriting so `mc.toml` keeps canonical URLs (Git's
  `url.<base>.insteadOf` already works today and should be documented first).
- A private company registry is just another index repo with the same
  format; supporting several indexes in priority order is deferred.

## Precedents

- crates.io index: one file per crate, JSON lines per version with
  `cksum` and `yanked`; later served as a sparse HTTP protocol from the
  same layout. [Cargo registry index](https://doc.rust-lang.org/cargo/reference/registry-index.html)
- Homebrew taps: package metadata in Git repos, PR-based contribution,
  CI-validated. [Homebrew taps](https://docs.brew.sh/Taps)
- vcpkg Git registries: a baseline plus per-port version files mapping to
  Git tree hashes -- the closest C/C++ precedent.
  [vcpkg registries](https://learn.microsoft.com/vcpkg/maintainers/registries)
- Go: no name registry; module path is the URL, discovery via pkg.go.dev,
  integrity via `go.sum` and the checksum database.
  [Go module reference](https://go.dev/ref/mod)
- Zig: URL + hash in `build.zig.zon`, no central registry -- what mc has
  today without this proposal.

## Open questions

1. **Flat names with review (recommended) vs scoped `@user/name` from day
   one?** Flat is nicer to type; scopes avoid ever arbitrating disputes.
2. **Ranges in the fragment (`#^1.2.0`)?** Recommended, but it is a change
   to 001's "ranges deferred"; the alternative is exact tags plus
   `mc outdated`/`mc upgrade` rewriting them.
3. **One version per base URL** (required for C linkage) -- confirm, and
   confirm highest-compatible over Go-style minimal version selection.
4. **Who reviews index PRs**, and is auto-merge for existing owners
   acceptable for 0.2.0?
5. **Index home:** `nightconcept/mc-index` on GitHub, and is GitHub-only
   `mc publish` (via `gh`) acceptable while `mc add` stays host-agnostic?
6. **`min_mc` enforcement:** hard error or warning when a package needs a
   newer `mc`?

## Implementation order

1. Lock identity by URL base; requirement intersection; semver tag parsing
   and `#^`/`#~`/`#=` fragments for plain URLs (useful without any index).
2. Index fetch/cache (`MC_INDEX_URL`, TTL), entry parser, `mc add <name>`,
   `mc search`, `mc info`, with a local `file://` index in toolchain tests.
3. Create `mc-index` with `std` and one more real package; CI validator
   (hash recompute, name rules, edit-distance check).
4. `mc publish` and `mc yank` (gh-assisted PR, with a no-gh fallback).
5. Yank warnings in `mc build`, `mc outdated`, docs on mirrors and trust.
