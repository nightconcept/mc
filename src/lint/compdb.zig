//! The compile database `mc lint` hands clang-tidy: writes
//! `<project>/.mccache/compile_commands.json` so clang-tidy parses each file
//! with the project's `mc.toml` include dirs and defines.

const std = @import("std");

/// What one compile database describes. Paths in `sources` are absolute;
/// `include_dirs` may be project-root-relative (`/`-separated, as written in
/// mc.toml), since every entry's directory is the project root.
pub const CompileDb = struct {
    sources: []const []const u8,
    include_dirs: []const []const u8,
    defines: []const []const u8,
};

/// Write `<project_root>/.mccache/compile_commands.json` (via a temp file
/// and rename) and return the directory holding it, for clang-tidy's `-p`.
pub fn write(io: std.Io, allocator: std.mem.Allocator, project_root: []const u8, db: CompileDb) ![]const u8 {
    const cache_dir = try std.fs.path.join(allocator, &.{ project_root, ".mccache" });
    errdefer allocator.free(cache_dir);
    try std.Io.Dir.cwd().createDirPath(io, cache_dir);

    var cmd_base: std.ArrayList(u8) = .empty;
    defer cmd_base.deinit(allocator);

    // tcc's language level is fixed (C99 plus the C11 keywords it accepts).
    try cmd_base.appendSlice(allocator, "clang -std=c99");
    for (db.include_dirs) |dir| {
        const norm = try normalizePath(dir, allocator);
        defer allocator.free(norm);
        try cmd_base.print(allocator, " -I{s}", .{norm});
    }
    for (db.defines) |def| try cmd_base.print(allocator, " -D{s}", .{def});

    const tmp_path = try std.fs.path.join(allocator, &.{ cache_dir, "compile_commands.json.tmp" });
    defer allocator.free(tmp_path);
    const final_path = try std.fs.path.join(allocator, &.{ cache_dir, "compile_commands.json" });
    defer allocator.free(final_path);

    const norm_root = try normalizePath(project_root, allocator);
    defer allocator.free(norm_root);

    {
        const file = try std.Io.Dir.cwd().createFile(io, tmp_path, .{});
        defer file.close(io);
        var file_buf: [4096]u8 = undefined;
        var w = file.writer(io, &file_buf);
        try w.interface.writeAll("[\n");
        for (db.sources, 0..) |src, idx| {
            const norm_src = try normalizePath(src, allocator);
            defer allocator.free(norm_src);
            try w.interface.print(
                \\  {{
                \\    "directory": "{s}",
                \\    "file": "{s}",
                \\    "command": "{s} -c {s}"
                \\  }}{s}
                \\
            , .{ norm_root, norm_src, cmd_base.items, norm_src, if (idx + 1 < db.sources.len) "," else "" });
        }
        try w.interface.writeAll("]\n");
        try w.interface.flush();
    }

    try std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), final_path, io);
    return cache_dir;
}

/// `/`-separated, so Windows paths need no JSON escaping.
fn normalizePath(path: []const u8, allocator: std.mem.Allocator) ![]const u8 {
    const dup = try allocator.dupe(u8, path);
    for (dup) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return dup;
}

test "write emits one entry per source with the project flags" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);

    const a = try std.fs.path.join(allocator, &.{ root, "a.c" });
    defer allocator.free(a);
    const b = try std.fs.path.join(allocator, &.{ root, "b.c" });
    defer allocator.free(b);

    const dir = try write(io, allocator, root, .{
        .sources = &.{ a, b },
        .include_dirs = &.{"include"},
        .defines = &.{"APP_VER=1"},
    });
    defer allocator.free(dir);

    const text = try tmp.dir.readFileAlloc(io, ".mccache/compile_commands.json", allocator, .unlimited);
    defer allocator.free(text);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    const entries = parsed.value.array.items;
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    const cmd = entries[0].object.get("command").?.string;
    try std.testing.expect(std.mem.indexOf(u8, cmd, "-std=c99 -Iinclude -DAPP_VER=1 -c ") != null);
}
