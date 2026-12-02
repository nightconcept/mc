//! Symbol index for navigation requests (documentSymbol, workspace/symbol,
//! definition, hover). Files are parsed with csyntax.zig on demand and
//! cached; nothing is indexed until the first request that needs it.
//!
//! A cached file is reused while its source is unchanged: open buffers are
//! keyed by document version (the open buffer always wins over the disk
//! copy), files on disk by modification time. The project file list (the
//! `build.sources` files plus headers under the source and include dirs) is
//! rediscovered at most every couple of seconds.
//!
//! Caps keep the single-threaded server responsive: files over
//! `max_file_size` are skipped, the project list stops at
//! `max_project_files`, and the include walk for definition/hover stops after
//! `max_include_files` headers. System (runtime) headers are only reached
//! through `#include` lines, never listed by workspace/symbol.

const std = @import("std");
const builtin = @import("builtin");
const csyntax = @import("csyntax.zig");
const documents = @import("documents.zig");
const uri_mod = @import("uri.zig");
const project = @import("project.zig");

pub const max_file_size = 2 * 1024 * 1024;
pub const max_project_files = 5000;
pub const max_include_files = 64;
/// How long a discovered project file list is trusted.
const discovery_ttl_ns: i96 = 2 * std.time.ns_per_s;

pub const Config = struct {
    /// Absolute project root (the `mc.toml` directory).
    project_root: []const u8,
    /// Absolute include directories (project, then package include roots).
    include_dirs: []const []const u8 = &.{},
    /// Absolute system header directories (the mc runtime's `include`).
    system_include_dirs: []const []const u8 = &.{},
    /// `build.sources` as written in mc.toml; empty means `src/**`.
    source_patterns: []const []const u8 = &.{},
    /// Absolute source files of locked packages.
    package_sources: []const []const u8 = &.{},
};

const Origin = union(enum) {
    disk: i96,
    buffer: i64,
};

/// How long a file on disk is trusted before its modification time is
/// checked again (completion touches every project file per keystroke).
const stat_ttl_ns: i96 = 2 * std.time.ns_per_s;

const Entry = struct {
    file: *csyntax.File,
    /// Native path, or null for an open buffer without one (`untitled:`).
    path: ?[]const u8,
    /// URI used in Locations: the client's own spelling for open buffers.
    uri: []const u8,
    origin: Origin,
    /// When a disk entry's modification time was last checked.
    checked_at: i96 = 0,
};

/// A file as seen by a request: its parse plus where it lives.
pub const View = struct {
    file: *const csyntax.File,
    path: ?[]const u8,
    uri: []const u8,
};

/// A navigation target: a symbol or local declaration somewhere.
pub const Target = struct {
    view: View,
    name_start: u32,
    name_end: u32,
    symbol: ?csyntax.Symbol = null,
    local: ?csyntax.Local = null,
};

pub const Lookup = struct {
    /// The identifier under the cursor (offsets in the requesting file).
    ident: csyntax.Ident,
    /// Best targets: definitions when there are any, else declarations.
    targets: []const Target,
    /// Every match considered (for hover's doc-comment fallback).
    all: []const Target,
};

pub const Index = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    cfg: Config,
    entries: std.StringHashMapUnmanaged(*Entry) = .empty,
    /// Entries replaced during the current request; freed by `beginRequest`
    /// so Views handed out earlier in a request stay valid.
    retired: std.ArrayList(*Entry) = .empty,
    project_files: std.ArrayList([]const u8) = .empty,
    discovered_at: ?i96 = null,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, cfg: Config) Index {
        return .{ .gpa = gpa, .io = io, .cfg = cfg };
    }

    pub fn deinit(self: *Index) void {
        self.beginRequest();
        var it = self.entries.iterator();
        while (it.next()) |kv| {
            self.gpa.free(kv.key_ptr.*);
            self.freeEntry(kv.value_ptr.*);
        }
        self.entries.deinit(self.gpa);
        self.retired.deinit(self.gpa);
        for (self.project_files.items) |p| self.gpa.free(p);
        self.project_files.deinit(self.gpa);
    }

    fn freeEntry(self: *Index, e: *Entry) void {
        e.file.destroy();
        if (e.path) |p| self.gpa.free(p);
        self.gpa.free(e.uri);
        self.gpa.destroy(e);
    }

    /// Release entries replaced during the previous request.
    pub fn beginRequest(self: *Index) void {
        for (self.retired.items) |e| self.freeEntry(e);
        self.retired.clearRetainingCapacity();
    }

    /// Forget the project file list (e.g. a file was created or deleted).
    pub fn invalidateFileList(self: *Index) void {
        self.discovered_at = null;
    }

    fn store(self: *Index, key: []const u8, path: ?[]const u8, uri: []const u8, origin: Origin, text: []const u8) !View {
        const parsed = try csyntax.File.parse(self.gpa, text);
        errdefer parsed.destroy();
        const e = try self.gpa.create(Entry);
        errdefer self.gpa.destroy(e);
        const owned_path = if (path) |p| try self.gpa.dupe(u8, p) else null;
        errdefer if (owned_path) |p| self.gpa.free(p);
        const owned_uri = try self.gpa.dupe(u8, uri);
        errdefer self.gpa.free(owned_uri);
        e.* = .{ .file = parsed, .path = owned_path, .uri = owned_uri, .origin = origin };
        const gop = try self.entries.getOrPut(self.gpa, key);
        if (gop.found_existing) {
            try self.retired.append(self.gpa, gop.value_ptr.*);
        } else {
            gop.key_ptr.* = self.gpa.dupe(u8, key) catch |err| {
                self.entries.removeByPtr(gop.key_ptr);
                return err;
            };
        }
        gop.value_ptr.* = e;
        return viewOf(e);
    }

    fn viewOf(e: *const Entry) View {
        return .{ .file = e.file, .path = e.path, .uri = e.uri };
    }

    /// The parse of an open document.
    pub fn document(self: *Index, arena: std.mem.Allocator, doc: *const documents.Document) !View {
        const key = if (doc.path) |p| try normalize(arena, p) else doc.uri;
        if (self.entries.get(key)) |e| {
            if (e.origin == .buffer and e.origin.buffer == doc.version and std.mem.eql(u8, e.uri, doc.uri)) return viewOf(e);
        }
        return self.store(key, doc.path, doc.uri, .{ .buffer = doc.version }, doc.text);
    }

    /// The parse of `path`: its open buffer if the client has it open,
    /// otherwise the file on disk. Null if it can't be read or is too big.
    pub fn file(self: *Index, arena: std.mem.Allocator, docs: *documents.Store, path: []const u8) !?View {
        const key = try normalize(arena, path);
        for (docs.map.values()) |*doc| {
            const p = doc.path orelse continue;
            if (std.mem.eql(u8, try normalize(arena, p), key)) return try self.document(arena, doc);
        }
        const now = std.Io.Clock.awake.now(self.io).nanoseconds;
        const cached = self.entries.get(key);
        if (cached) |e| {
            if (e.origin == .disk and now - e.checked_at < stat_ttl_ns) return viewOf(e);
        }
        const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch return null;
        if (stat.kind != .file or stat.size > max_file_size) return null;
        const mtime = stat.mtime.nanoseconds;
        if (cached) |e| {
            if (e.origin == .disk and e.origin.disk == mtime) {
                e.checked_at = now;
                return viewOf(e);
            }
        }
        const text = std.Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(max_file_size + 1)) catch return null;
        const uri = try uri_mod.fromPath(arena, path);
        const view = try self.store(key, path, uri, .{ .disk = mtime }, text);
        self.entries.get(key).?.checked_at = now;
        return view;
    }

    fn exists(self: *Index, path: []const u8) bool {
        const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch return false;
        return stat.kind == .file;
    }

    /// Resolve an `#include` of the file at `from` (null for untitled
    /// buffers): the including file's directory first (as the diagnostics
    /// compile does), then the include dirs, then the system headers.
    pub fn resolveInclude(self: *Index, arena: std.mem.Allocator, from: ?[]const u8, inc: csyntax.Include) !?[]const u8 {
        if (std.fs.path.isAbsolute(inc.path)) return if (self.exists(inc.path)) inc.path else null;
        if (from) |f| if (std.fs.path.dirname(f)) |dir| {
            const candidate = try std.fs.path.resolve(arena, &.{ dir, inc.path });
            if (self.exists(candidate)) return candidate;
        };
        for ([_][]const []const u8{ self.cfg.include_dirs, self.cfg.system_include_dirs }) |dirs| {
            for (dirs) |dir| {
                const candidate = try std.fs.path.resolve(arena, &.{ dir, inc.path });
                if (self.exists(candidate)) return candidate;
            }
        }
        return null;
    }

    /// The project's own files (sources, their headers, include-dir
    /// headers, package sources), rediscovered when the list is stale.
    pub fn projectFiles(self: *Index) ![]const []const u8 {
        const now = std.Io.Clock.awake.now(self.io).nanoseconds;
        if (self.discovered_at) |at| {
            if (now - at < discovery_ttl_ns) return self.project_files.items;
        }
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var found: std.ArrayList([]const u8) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        const root = self.cfg.project_root;
        if (self.cfg.source_patterns.len == 0) {
            try self.walk(a, try std.fs.path.join(a, &.{ root, "src" }), true, &found, &seen);
        } else for (self.cfg.source_patterns) |pattern| {
            // Same pattern rules as `mc build`: a `*` walks the directory
            // before it recursively.
            const star = std.mem.indexOfScalar(u8, pattern, '*') orelse {
                try addFile(a, try project.resolveIncludeDir(a, root, pattern), &found, &seen);
                continue;
            };
            const dir_part = if (std.mem.lastIndexOfScalar(u8, pattern[0..star], '/')) |slash| pattern[0..slash] else ".";
            try self.walk(a, try project.resolveIncludeDir(a, root, dir_part), true, &found, &seen);
        }
        for (self.cfg.package_sources) |p| try addFile(a, p, &found, &seen);
        for (self.cfg.include_dirs) |dir| try self.walk(a, dir, false, &found, &seen);

        for (self.project_files.items) |p| self.gpa.free(p);
        self.project_files.clearRetainingCapacity();
        for (found.items[0..@min(found.items.len, max_project_files)]) |p| {
            const owned = try self.gpa.dupe(u8, p);
            errdefer self.gpa.free(owned);
            try self.project_files.append(self.gpa, owned);
        }
        self.discovered_at = now;
        return self.project_files.items;
    }

    /// Collect `.h` (and with `sources`, `.c`) files under `dir`, skipping
    /// hidden and build-output directories.
    fn walk(self: *Index, a: std.mem.Allocator, dir_path: []const u8, sources: bool, found: *std.ArrayList([]const u8), seen: *std.StringHashMapUnmanaged(void)) !void {
        var dir = std.Io.Dir.cwd().openDir(self.io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(self.io);
        var walker = try dir.walkSelectively(a);
        defer walker.deinit();
        while (walker.next(self.io) catch null) |entry| {
            if (found.items.len >= max_project_files) return;
            switch (entry.kind) {
                .directory => {
                    const skip = entry.basename[0] == '.' or
                        std.mem.eql(u8, entry.basename, "build") or std.mem.eql(u8, entry.basename, "bin") or
                        std.mem.eql(u8, entry.basename, "zig-out") or std.mem.eql(u8, entry.basename, "node_modules");
                    if (!skip) walker.enter(self.io, entry) catch {};
                },
                .file => {
                    const want = std.mem.endsWith(u8, entry.basename, ".h") or
                        (sources and std.mem.endsWith(u8, entry.basename, ".c"));
                    if (want) try addFile(a, try std.fs.path.join(a, &.{ dir_path, entry.path }), found, seen);
                },
                else => {},
            }
        }
    }

    /// Find the identifier at `offset` in `cur`: an enclosing function's
    /// locals and parameters first, then symbols in the file itself, the
    /// headers it includes (transitively), and the whole project. A
    /// definition is preferred over a declaration. Null when the cursor is
    /// not on an identifier or nothing matches.
    pub fn lookup(self: *Index, arena: std.mem.Allocator, docs: *documents.Store, cur: View, offset: u32) !?Lookup {
        const f = cur.file;
        const ident = f.identifierAt(offset) orelse return null;
        const name = ident.text(f.text);
        if (isKeyword(name)) return null;

        var ns: Namespace = .ordinary;
        if (ident.token) |tok| {
            if (f.previousToken(tok)) |prev| {
                const t = prev.text(f.text);
                if (std.mem.eql(u8, t, ".") or std.mem.eql(u8, t, "->")) ns = .member;
                if (std.mem.eql(u8, t, "struct") or std.mem.eql(u8, t, "union") or std.mem.eql(u8, t, "enum")) ns = .tag;
            }
            if (ns == .ordinary) {
                if (try f.findLocal(arena, tok)) |local| {
                    const t: Target = .{ .view = cur, .name_start = local.name_start, .name_end = local.name_end, .local = local };
                    const one = try arena.alloc(Target, 1);
                    one[0] = t;
                    return .{ .ident = ident, .targets = one, .all = one };
                }
            }
        }

        var local_count: usize = 0;
        var all = try self.gather(arena, docs, cur, name, ns, &local_count);
        if (all.len == 0 and ns == .ordinary) {
            // Nothing in the ordinary namespace (e.g. a member name used in
            // a macro body): accept any kind.
            all = try self.gather(arena, docs, cur, name, .any, &local_count);
        }
        if (all.len == 0) return null;
        return .{ .ident = ident, .targets = try pick(arena, all, local_count), .all = all };
    }

    /// Matches for `name`: this file and the headers it includes
    /// (`local_count` of them), then, if those hold no definition, the
    /// rest of the project.
    fn gather(self: *Index, arena: std.mem.Allocator, docs: *documents.Store, cur: View, name: []const u8, ns: Namespace, local_count: *usize) ![]const Target {
        var all: std.ArrayList(Target) = .empty;
        const scope = try self.includeClosure(arena, docs, cur);
        for (scope.views) |view| try collect(arena, &all, view, name, ns);
        local_count.* = all.items.len;
        if (!hasDefinition(all.items)) {
            for (try self.restOfProject(arena, docs, scope)) |view| try collect(arena, &all, view, name, ns);
        }
        return all.items;
    }

    /// A file and the headers it includes.
    pub const Scope = struct {
        /// `cur` first, then its headers transitively in BFS order (at
        /// most `max_include_files`).
        views: []const View,
        /// Normalized paths of `views`.
        visited: std.StringHashMapUnmanaged(void),
    };

    pub fn includeClosure(self: *Index, arena: std.mem.Allocator, docs: *documents.Store, cur: View) !Scope {
        var visited: std.StringHashMapUnmanaged(void) = .empty;
        if (cur.path) |p| try visited.put(arena, try normalize(arena, p), {});
        var queue: std.ArrayList(View) = .empty;
        try queue.append(arena, cur);
        var qi: usize = 0;
        while (qi < queue.items.len and visited.count() <= max_include_files) : (qi += 1) {
            const from = queue.items[qi];
            for (from.file.includes) |inc| {
                const path = try self.resolveInclude(arena, from.path, inc) orelse continue;
                const gop = try visited.getOrPut(arena, try normalize(arena, path));
                if (gop.found_existing) continue;
                const view = try self.file(arena, docs, path) orelse continue;
                try queue.append(arena, view);
            }
        }
        return .{ .views = queue.items, .visited = visited };
    }

    /// The project's files that are not in `scope`.
    pub fn restOfProject(self: *Index, arena: std.mem.Allocator, docs: *documents.Store, scope: Scope) ![]const View {
        var visited = try scope.visited.clone(arena);
        var out: std.ArrayList(View) = .empty;
        for (try self.projectFiles()) |path| {
            const gop = try visited.getOrPut(arena, try normalize(arena, path));
            if (gop.found_existing) continue;
            const view = try self.file(arena, docs, path) orelse continue;
            try out.append(arena, view);
        }
        return out.items;
    }

    /// Every project file plus the open buffers outside the project's
    /// source dirs, each once.
    pub fn projectViews(self: *Index, arena: std.mem.Allocator, docs: *documents.Store) ![]View {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var views: std.ArrayList(View) = .empty;
        for (try self.projectFiles()) |path| {
            try seen.put(arena, try normalize(arena, path), {});
            if (try self.file(arena, docs, path)) |v| try views.append(arena, v);
        }
        for (docs.map.values()) |*doc| {
            if (doc.path) |p| if (seen.contains(try normalize(arena, p))) continue;
            try views.append(arena, try self.document(arena, doc));
        }
        return views.items;
    }

    /// Whether `path` belongs to the project itself: under the project
    /// root, outside hidden directories (`.mccache`, `.git`, ...) and the
    /// system header directories. Package caches live outside the root.
    pub fn inProject(self: *const Index, arena: std.mem.Allocator, path: []const u8) !bool {
        const p = try normalize(arena, path);
        for (self.cfg.system_include_dirs) |dir| {
            if (isUnder(p, try normalize(arena, dir))) return false;
        }
        const root = try normalize(arena, self.cfg.project_root);
        if (!isUnder(p, root)) return false;
        var parts = std.mem.tokenizeAny(u8, p[root.len..], "/\\");
        while (parts.next()) |part| if (part[0] == '.') return false;
        return true;
    }

    /// Whether `path` is under one of the system (runtime) include
    /// directories: semantic tokens mark its symbols `defaultLibrary`.
    pub fn isSystemHeader(self: *const Index, arena: std.mem.Allocator, path: []const u8) !bool {
        const p = try normalize(arena, path);
        for (self.cfg.system_include_dirs) |dir| {
            if (isUnder(p, try normalize(arena, dir))) return true;
        }
        return false;
    }

    pub const IncludeEntry = struct {
        name: []const u8,
        directory: bool,
    };

    /// Entries for `#include` completion: the headers (`.h`) and
    /// subdirectories of `typed_dir` (what was typed up to the last `/`)
    /// under each search directory, the first directory winning on
    /// duplicate names. Quoted includes search the including file's
    /// directory first, as `resolveInclude` does; angled ones start at the
    /// include dirs. Hidden entries are skipped; at most `limit` entries.
    pub fn listIncludes(self: *Index, arena: std.mem.Allocator, from: ?[]const u8, typed_dir: []const u8, angled: bool, limit: usize) ![]IncludeEntry {
        var bases: std.ArrayList([]const u8) = .empty;
        if (!angled) if (from) |f| if (std.fs.path.dirname(f)) |dir| try bases.append(arena, dir);
        try bases.appendSlice(arena, self.cfg.include_dirs);
        try bases.appendSlice(arena, self.cfg.system_include_dirs);
        var out: std.ArrayList(IncludeEntry) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (bases.items) |base| {
            const path = if (typed_dir.len == 0) base else try std.fs.path.join(arena, &.{ base, typed_dir });
            var dir = std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true }) catch continue;
            defer dir.close(self.io);
            var it = dir.iterate();
            while (it.next(self.io) catch null) |entry| {
                if (out.items.len >= limit) return out.items;
                if (entry.name.len == 0 or entry.name[0] == '.') continue;
                const directory = switch (entry.kind) {
                    .directory => true,
                    .file => false,
                    .sym_link => (dir.statFile(self.io, entry.name, .{}) catch continue).kind == .directory,
                    else => continue,
                };
                if (!directory and !std.mem.endsWith(u8, entry.name, ".h")) continue;
                const gop = try seen.getOrPut(arena, try arena.dupe(u8, entry.name));
                if (gop.found_existing) continue;
                try out.append(arena, .{ .name = gop.key_ptr.*, .directory = directory });
            }
        }
        return out.items;
    }

    pub const Match = struct {
        view: View,
        symbol: csyntax.Symbol,
        score: u8,
    };

    /// workspace/symbol: fuzzy-ish matches of `query` over every project file.
    pub fn search(self: *Index, arena: std.mem.Allocator, docs: *documents.Store, query: []const u8, limit: usize) ![]Match {
        var matches: std.ArrayList(Match) = .empty;
        for (try self.projectViews(arena, docs)) |v| {
            for (v.file.symbols) |s| {
                const score = fuzzyScore(query, s.name) orelse continue;
                try matches.append(arena, .{ .view = v, .symbol = s, .score = score });
            }
        }
        // A function or variable that has a definition is listed once, at it.
        var defined: std.StringHashMapUnmanaged(void) = .empty;
        for (matches.items) |m| {
            if (m.symbol.definition and (m.symbol.kind == .function or m.symbol.kind == .variable)) try defined.put(arena, m.symbol.name, {});
        }
        var kept: std.ArrayList(Match) = .empty;
        for (matches.items) |m| {
            const redundant = !m.symbol.definition and (m.symbol.kind == .function or m.symbol.kind == .variable) and defined.contains(m.symbol.name);
            if (!redundant) try kept.append(arena, m);
        }
        std.mem.sort(Match, kept.items, {}, struct {
            fn lessThan(_: void, a: Match, b: Match) bool {
                if (a.score != b.score) return a.score < b.score;
                if (a.symbol.name.len != b.symbol.name.len) return a.symbol.name.len < b.symbol.name.len;
                return std.mem.lessThan(u8, a.symbol.name, b.symbol.name);
            }
        }.lessThan);
        return kept.items[0..@min(kept.items.len, limit)];
    }
};

fn addFile(a: std.mem.Allocator, path: []const u8, found: *std.ArrayList([]const u8), seen: *std.StringHashMapUnmanaged(void)) !void {
    if (found.items.len >= max_project_files) return;
    const gop = try seen.getOrPut(a, try normalize(a, path));
    if (gop.found_existing) return;
    try found.append(a, path);
}

/// Which C name space an identifier lives in.
pub const Namespace = enum { ordinary, tag, member, any };

pub fn matchesNamespace(s: csyntax.Symbol, ns: Namespace) bool {
    return switch (ns) {
        .ordinary => !s.tag and s.kind != .field,
        .tag => s.tag,
        .member => s.kind == .field,
        .any => true,
    };
}

fn collect(arena: std.mem.Allocator, out: *std.ArrayList(Target), view: View, name: []const u8, ns: Namespace) !void {
    for (view.file.symbols) |s| {
        if (!std.mem.eql(u8, s.name, name) or !matchesNamespace(s, ns)) continue;
        try out.append(arena, .{ .view = view, .name_start = s.name_start, .name_end = s.name_end, .symbol = s });
    }
}

fn hasDefinition(targets: []const Target) bool {
    for (targets) |t| if (t.symbol.?.definition) return true;
    return false;
}

/// Definitions from the file and its headers, else definitions anywhere,
/// else declarations (nearest tier first).
fn pick(arena: std.mem.Allocator, all: []const Target, local_count: usize) ![]const Target {
    for ([_][]const Target{ all[0..local_count], all[local_count..] }) |tier| {
        var defs: std.ArrayList(Target) = .empty;
        for (tier) |t| if (t.symbol.?.definition) try defs.append(arena, t);
        if (defs.items.len > 0) return defs.items;
    }
    for ([_][]const Target{ all[0..local_count], all[local_count..] }) |tier| {
        if (tier.len > 0) return tier;
    }
    return &.{};
}

/// 0 exact, 1 prefix, 2 substring, 3 subsequence (all case-insensitive);
/// null when `query` doesn't match. An empty query matches everything.
pub fn fuzzyScore(query: []const u8, name: []const u8) ?u8 {
    if (query.len == 0) return 3;
    if (std.ascii.eqlIgnoreCase(query, name)) return 0;
    if (std.ascii.startsWithIgnoreCase(name, query)) return 1;
    if (std.ascii.indexOfIgnoreCase(name, query) != null) return 2;
    var qi: usize = 0;
    for (name) |c| {
        if (qi < query.len and std.ascii.toLower(c) == std.ascii.toLower(query[qi])) qi += 1;
    }
    return if (qi == query.len) 3 else null;
}

/// `path` is `dir` or inside it (both normalized).
fn isUnder(path: []const u8, dir: []const u8) bool {
    if (!std.mem.startsWith(u8, path, dir)) return false;
    if (path.len == dir.len) return true;
    const sep = path[dir.len];
    return sep == '/' or sep == '\\' or (dir.len > 0 and (dir[dir.len - 1] == '/' or dir[dir.len - 1] == '\\'));
}

/// A path key that compares equal for the same file: `..` resolved, and on
/// Windows case-folded with `\` separators.
pub fn normalize(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const resolved = try std.fs.path.resolve(arena, &.{path});
    if (builtin.os.tag == .windows) {
        for (resolved) |*c| c.* = if (c.* == '/') '\\' else std.ascii.toLower(c.*);
    }
    return resolved;
}

pub fn isKeyword(w: []const u8) bool {
    const words = [_][]const u8{
        "auto",   "break",    "case",     "char",     "const", "continue", "default", "do",     "double",
        "else",   "enum",     "extern",   "float",    "for",   "goto",     "if",      "inline", "int",
        "long",   "register", "restrict", "return",   "short", "signed",   "sizeof",  "static", "struct",
        "switch", "typedef",  "union",    "unsigned", "void",  "volatile", "while",   "_Bool",  "bool",
    };
    for (words) |k| if (std.mem.eql(u8, k, w)) return true;
    return false;
}

// ── tests ───────────────────────────────────────────────────────────────────

test "fuzzyScore ranks exact, prefix, substring, subsequence" {
    try std.testing.expectEqual(@as(?u8, 0), fuzzyScore("Point", "point"));
    try std.testing.expectEqual(@as(?u8, 1), fuzzyScore("poi", "Point"));
    try std.testing.expectEqual(@as(?u8, 2), fuzzyScore("int", "Point"));
    try std.testing.expectEqual(@as(?u8, 3), fuzzyScore("pnt", "Point"));
    try std.testing.expectEqual(@as(?u8, null), fuzzyScore("xyz", "Point"));
    try std.testing.expectEqual(@as(?u8, 3), fuzzyScore("", "Point"));
}

test "lookup prefers a definition in the project over a header prototype" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/src");
    try tmp.dir.createDirPath(io, "proj/include");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/include/lib.h", .data = "/** Adds. */\nint add(int a, int b);\nstruct Point { int x; };\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/lib.c", .data = "#include \"lib.h\"\nint add(int a, int b) { return a + b; }\n" });
    const main_src = "#include \"lib.h\"\nint main(void) { struct Point p; p.x = 1; return add(p.x, 2); }\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.c", .data = main_src });

    var arena_state: std.heap.ArenaAllocator = .init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, "proj", arena);
    const inc = try std.fs.path.join(arena, &.{ root, "include" });
    var index: Index = .init(a, io, .{ .project_root = root, .include_dirs = &.{inc} });
    defer index.deinit();
    var docs: documents.Store = .init(a);
    defer docs.deinit();

    const main_path = try std.fs.path.join(arena, &.{ root, "src", "main.c" });
    const doc = try docs.open("file:///main.c", main_path, 1, main_src);
    const cur = try index.document(arena, doc);

    const call = std.mem.indexOf(u8, main_src, "add(").?;
    const found = (try index.lookup(arena, &docs, cur, @intCast(call + 1))).?;
    try std.testing.expectEqual(@as(usize, 1), found.targets.len);
    const target = found.targets[0];
    try std.testing.expect(std.mem.endsWith(u8, target.view.path.?, "lib.c"));
    try std.testing.expect(target.symbol.?.definition);
    try std.testing.expectEqual(@as(usize, 2), found.all.len);

    const member = std.mem.lastIndexOf(u8, main_src, "x,").?;
    const field = (try index.lookup(arena, &docs, cur, @intCast(member))).?;
    try std.testing.expectEqual(csyntax.Kind.field, field.targets[0].symbol.?.kind);

    const tag = std.mem.indexOf(u8, main_src, "Point").?;
    const point = (try index.lookup(arena, &docs, cur, @intCast(tag))).?;
    try std.testing.expectEqual(csyntax.Kind.@"struct", point.targets[0].symbol.?.kind);

    // The open buffer wins over the disk copy.
    const edited = "int add(int a, int b) { return 0; }\nint main(void) { return add(1, 2); }\n";
    _ = try docs.replace("file:///main.c", 2, edited);
    const cur2 = try index.document(arena, docs.get("file:///main.c").?);
    const self_def = (try index.lookup(arena, &docs, cur2, @intCast(std.mem.lastIndexOf(u8, edited, "add").?))).?;
    try std.testing.expectEqualStrings("file:///main.c", self_def.targets[0].view.uri);

    const found_syms = try index.search(arena, &docs, "poin", 10);
    try std.testing.expectEqual(@as(usize, 1), found_syms.len);
    try std.testing.expectEqualStrings("Point", found_syms[0].symbol.name);
    index.beginRequest();
}
