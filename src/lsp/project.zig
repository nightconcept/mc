//! Project discovery for `mc lsp`: locates the `mc.toml` root and reads the
//! compile configuration (include dirs, defines, sources) plus the
//! exported include roots and sources of locked URL packages. Shared by the
//! native server and the clangd bridge so both see the same project.

const std = @import("std");
const uri_mod = @import("uri.zig");
const toml = @import("toml");
const fmt_pkg = @import("fmt"); // for fileExists
const packages = @import("packages");

/// Walk up from the current directory looking for `mc.toml`. Falls back to
/// the last directory examined (the filesystem root) when none is found.
pub fn findProjectRoot(io: std.Io, allocator: std.mem.Allocator) ![]const u8 {
    // Real on-disk spelling (8.3 short names and symlinks resolved), so paths
    // found by walking the project match the paths of buffers the editor opens.
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    const cur: []const u8 = try uri_mod.canonicalPath(io, allocator, cwd);
    var dir: []const u8 = cur;
    var attempts: u8 = 20;
    while (attempts > 0) : (attempts -= 1) {
        const toml_path = try std.fs.path.join(allocator, &.{ dir, "mc.toml" });
        defer allocator.free(toml_path);
        if (fmt_pkg.fileExists(io, toml_path)) return dir;
        const parent = std.fs.path.dirname(dir) orelse break;
        const new_dir = try allocator.dupe(u8, parent);
        allocator.free(dir);
        dir = new_dir;
    }
    return dir;
}

pub const BuildConfig = struct {
    /// `build.include_dirs` as written in mc.toml (relative to the project
    /// root, `/`-separated), followed by absolute package include roots.
    /// Use `resolveIncludeDir` to get an absolute path.
    include_dirs: []const []const u8,
    defines: []const []const u8,
    sources: []const []const u8,
    package_sources: []const []const u8,
    clangd_args: []const []const u8,

    pub fn deinit(self: *const BuildConfig, allocator: std.mem.Allocator) void {
        for (self.include_dirs) |d| allocator.free(d);
        allocator.free(self.include_dirs);
        for (self.defines) |d| allocator.free(d);
        allocator.free(self.defines);
        for (self.sources) |s| allocator.free(s);
        allocator.free(self.sources);
        for (self.package_sources) |s| allocator.free(s);
        allocator.free(self.package_sources);
        for (self.clangd_args) |a| allocator.free(a);
        allocator.free(self.clangd_args);
    }
};

fn dupeStringArray(allocator: std.mem.Allocator, arr: ?[]const []const u8) ![]const []const u8 {
    const items = arr orelse return try allocator.alloc([]const u8, 0);
    const out = try allocator.alloc([]const u8, items.len);
    for (items, 0..) |item, i| {
        out[i] = try allocator.dupe(u8, item);
    }
    return out;
}

pub fn loadBuildConfig(io: std.Io, project_root: []const u8, allocator: std.mem.Allocator, env: *const std.process.Environ.Map) !BuildConfig {
    const toml_path = try std.fs.path.join(allocator, &.{ project_root, "mc.toml" });
    defer allocator.free(toml_path);

    if (std.Io.Dir.cwd().readFileAlloc(io, toml_path, allocator, .unlimited)) |src| {
        defer allocator.free(src);
        if (toml.parse(src, allocator)) |*doc| {
            defer @constCast(doc).deinit();

            const build_sec = doc.section("build");
            const lsp_sec = doc.section("lsp");

            const inc_val = if (build_sec) |s| s.getArray("include_dirs") else null;
            const def_val = if (build_sec) |s| s.getArray("defines") else null;
            const src_val = if (build_sec) |s| s.getArray("sources") else null;
            const lsp_val = if (lsp_sec) |s| s.getArray("clangd_args") else null;

            var cfg = BuildConfig{
                .include_dirs = try dupeStringArray(allocator, inc_val),
                .defines = try dupeStringArray(allocator, def_val),
                .sources = try dupeStringArray(allocator, src_val),
                .package_sources = try allocator.alloc([]const u8, 0),
                .clangd_args = try dupeStringArray(allocator, lsp_val),
            };
            errdefer cfg.deinit(allocator);
            const graph = packages.resolveLockedGraph(io, allocator, env, project_root, false) catch |err| switch (err) {
                error.MissingLockfile => return cfg,
                else => return err,
            };
            defer graph.deinit(allocator);
            const merged = try allocator.alloc([]const u8, cfg.include_dirs.len + graph.include_dirs.len);
            for (cfg.include_dirs, 0..) |dir, index| merged[index] = dir;
            for (graph.include_dirs, 0..) |dir, index| merged[cfg.include_dirs.len + index] = try allocator.dupe(u8, dir);
            allocator.free(cfg.include_dirs);
            cfg.include_dirs = merged;
            allocator.free(cfg.package_sources);
            var package_sources = try allocator.alloc([]const u8, graph.sources.len);
            for (graph.sources, 0..) |source, index| package_sources[index] = try allocator.dupe(u8, source);
            cfg.package_sources = package_sources;
            return cfg;
        } else |_| {}
    } else |_| {}

    return .{
        .include_dirs = try allocator.alloc([]const u8, 0),
        .defines = try allocator.alloc([]const u8, 0),
        .sources = try allocator.alloc([]const u8, 0),
        .package_sources = try allocator.alloc([]const u8, 0),
        .clangd_args = try allocator.alloc([]const u8, 0),
    };
}

/// Resolve one `BuildConfig.include_dirs` entry to an absolute path. Entries
/// from mc.toml are project-root-relative and always `/`-separated (TOML
/// convention, matching `mc build`); package include roots are already
/// absolute and are returned as-is.
pub fn resolveIncludeDir(allocator: std.mem.Allocator, project_root: []const u8, dir: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(dir)) return allocator.dupe(u8, dir);
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);
    try parts.append(allocator, project_root);
    var it = std.mem.splitScalar(u8, dir, '/');
    while (it.next()) |part| {
        if (part.len == 0) continue;
        try parts.append(allocator, part);
    }
    return std.fs.path.join(allocator, parts.items);
}

test "resolveIncludeDir joins relative mc.toml paths and keeps absolute ones" {
    const allocator = std.testing.allocator;
    const root = if (@import("builtin").os.tag == .windows) "C:\\proj" else "/proj";
    const rel = try resolveIncludeDir(allocator, root, "third_party/inc");
    defer allocator.free(rel);
    const expected = try std.fs.path.join(allocator, &.{ root, "third_party", "inc" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, rel);

    const abs_in = if (@import("builtin").os.tag == .windows) "D:\\pkg\\include" else "/pkg/include";
    const abs = try resolveIncludeDir(allocator, root, abs_in);
    defer allocator.free(abs);
    try std.testing.expectEqualStrings(abs_in, abs);
}
