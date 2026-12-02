//! `mc lsp --clangd` — the legacy clangd bridge: writes
//! .mccache/compile_commands.json from mc.toml, spawns clangd and proxies
//! JSON-RPC stdio bidirectionally. Kept until the native server (server.zig)
//! reaches parity; see docs/lsp.md.

const std = @import("std");
const fmt_pkg = @import("fmt"); // for findTool
const project = @import("project.zig");

/// Entry point for `mc lsp --clangd`.
pub fn run(io: std.Io, allocator: std.mem.Allocator, env: *const std.process.Environ.Map) !u8 {
    const project_root = try project.findProjectRoot(io, allocator);
    defer allocator.free(project_root);

    const build_cfg = try project.loadBuildConfig(io, project_root, allocator, env);
    defer build_cfg.deinit(allocator);

    const cache_dir = try std.fs.path.join(allocator, &.{ project_root, ".mccache" });
    defer allocator.free(cache_dir);
    std.Io.Dir.cwd().createDirPath(io, cache_dir) catch {};

    try generateCompileCommands(io, project_root, &build_cfg, cache_dir, allocator);

    const clangd = fmt_pkg.findTool(io, "clangd", allocator, env) catch {
        var buffer: [512]u8 = undefined;
        var stdout = std.Io.File.stdout().writer(io, &buffer);
        const msg =
            \\{"jsonrpc":"2.0","method":"window/showMessage","params":{"type":1,"message":"mc lsp: clangd not found. Run: just fetch-tools"}}
        ;
        try stdout.interface.print("Content-Length: {d}\r\n\r\n{s}", .{ msg.len, msg });
        try stdout.interface.flush();
        return 1;
    };
    defer allocator.free(clangd);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, clangd);
    const db_arg = try std.fmt.allocPrint(allocator, "--compile-commands-dir={s}", .{cache_dir});
    defer allocator.free(db_arg);
    try argv.append(allocator, db_arg);
    for (build_cfg.clangd_args) |arg| try argv.append(allocator, arg);

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });

    const stdin_to_clangd = try std.Thread.spawn(.{}, pumpStream, .{ io, std.Io.File.stdin(), child.stdin.? });
    const clangd_to_stdout = try std.Thread.spawn(.{}, pumpStream, .{ io, child.stdout.?, std.Io.File.stdout() });

    stdin_to_clangd.join();
    clangd_to_stdout.join();

    const term = try child.wait(io);
    return switch (term) {
        .exited => |c| c,
        else => 1,
    };
}

fn pumpStream(io: std.Io, src: std.Io.File, dst: std.Io.File) void {
    var read_buf: [4096]u8 = undefined;
    var write_buf: [4096]u8 = undefined;
    var r = src.reader(io, &read_buf);
    var w = dst.writer(io, &write_buf);
    while (true) {
        const n = r.interface.readSliceShort(&read_buf) catch break;
        if (n == 0) break;
        w.interface.writeAll(read_buf[0..n]) catch break;
        w.interface.flush() catch break;
    }
}

fn normalizePath(path: []const u8, allocator: std.mem.Allocator) ![]const u8 {
    const dup = try allocator.dupe(u8, path);
    for (dup) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return dup;
}

fn generateCompileCommands(
    io: std.Io,
    project_root: []const u8,
    cfg: *const project.BuildConfig,
    cache_dir: []const u8,
    allocator: std.mem.Allocator,
) !void {
    var sources: std.ArrayList([]const u8) = .empty;
    defer {
        for (sources.items) |s| allocator.free(s);
        sources.deinit(allocator);
    }

    if (cfg.sources.len > 0) {
        for (cfg.sources) |pattern| {
            try expandSources(io, project_root, pattern, &sources, allocator);
        }
    } else {
        try expandSources(io, project_root, "**/*.c", &sources, allocator);
    }
    for (cfg.package_sources) |source| try sources.append(allocator, try allocator.dupe(u8, source));

    var cmd_base: std.ArrayList(u8) = .empty;
    defer cmd_base.deinit(allocator);

    const std_flag = try std.fmt.allocPrint(allocator, "clang -std={s}", .{cfg.c_standard});
    defer allocator.free(std_flag);
    try cmd_base.appendSlice(allocator, std_flag);

    for (cfg.include_dirs) |dir| {
        const inc_flag = try std.fmt.allocPrint(allocator, " -I{s}", .{dir});
        defer allocator.free(inc_flag);
        try cmd_base.appendSlice(allocator, inc_flag);
    }
    for (cfg.defines) |def| {
        const def_flag = try std.fmt.allocPrint(allocator, " -D{s}", .{def});
        defer allocator.free(def_flag);
        try cmd_base.appendSlice(allocator, def_flag);
    }

    const tmp_path = try std.fs.path.join(allocator, &.{ cache_dir, "compile_commands.json.tmp" });
    defer allocator.free(tmp_path);
    const final_path = try std.fs.path.join(allocator, &.{ cache_dir, "compile_commands.json" });
    defer allocator.free(final_path);

    const file = try std.Io.Dir.cwd().createFile(io, tmp_path, .{});
    defer file.close(io);

    const norm_root = try normalizePath(project_root, allocator);
    defer allocator.free(norm_root);

    var file_buf: [4096]u8 = undefined;
    var w = file.writer(io, &file_buf);
    try w.interface.writeAll("[\n");
    for (sources.items, 0..) |src, idx| {
        const norm_src = try normalizePath(src, allocator);
        defer allocator.free(norm_src);

        try w.interface.writeAll("  {\n");
        const formatted = try std.fmt.allocPrint(allocator,
            \\    "directory": "{s}",
            \\    "file": "{s}",
            \\    "command": "{s} -c {s}"
            \\
        , .{ norm_root, norm_src, cmd_base.items, norm_src });
        defer allocator.free(formatted);
        try w.interface.writeAll(formatted);
        if (idx + 1 < sources.items.len) {
            try w.interface.writeAll("  },\n");
        } else {
            try w.interface.writeAll("  }\n");
        }
    }
    try w.interface.writeAll("]\n");
    try w.interface.flush();

    try std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), final_path, io);
}

fn expandSources(
    io: std.Io,
    project_root: []const u8,
    pattern: []const u8,
    out: *std.ArrayList([]const u8),
    allocator: std.mem.Allocator,
) !void {
    _ = pattern;
    var dir = std.Io.Dir.cwd().openDir(io, project_root, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".c")) continue;
        if (std.mem.startsWith(u8, entry.path, "build/")) continue;
        if (std.mem.startsWith(u8, entry.path, "vendor/")) continue;
        if (std.mem.startsWith(u8, entry.path, ".mccache/")) continue;
        const full = try std.fs.path.join(allocator, &.{ project_root, entry.path });
        try out.append(allocator, full);
    }
}
