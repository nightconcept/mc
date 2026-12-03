//! mc fmt — format C/H files.
//!
//! The formatter is native (engine.zig): a clang-format work-alike that
//! reads `.clang-format` files and `[fmt]` in mc.toml (config.zig). Setting
//! `MC_FMT_ENGINE=clang-format` runs the external clang-format instead, with
//! the same configuration, during the transition (docs/exec-plans/active/
//! 002-native-fmt.md).

const std = @import("std");
const stdio = @import("stdio");
const builtin = @import("builtin");
const toml = @import("toml");
pub const engine = @import("engine.zig");
pub const style = @import("style.zig");
pub const config = @import("config.zig");
pub const verify = @import("verify.zig");
pub const includes = @import("includes.zig");
pub const yaml = @import("yaml.zig");

pub const RunArgs = struct {
    args: []const [:0]const u8,
    project_root: []const u8,
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: ?*const std.process.Environ.Map = null,
};

pub const Engine = enum { native, clang_format };

/// `MC_FMT_ENGINE=clang-format` selects the external clang-format; anything
/// else (or nothing) the native formatter.
pub fn engineFromEnv(env: ?*const std.process.Environ.Map) Engine {
    const e = env orelse return .native;
    const v = e.get("MC_FMT_ENGINE") orelse return .native;
    if (std.mem.eql(u8, v, "clang-format")) return .clang_format;
    return .native;
}

/// Entry point called by mc.zig for `mc fmt`, which has checked the
/// arguments and handled `--help` (src/cli/help.zig).
pub fn run(ra: RunArgs) !u8 {
    const alloc = ra.allocator;
    var check_only = false;
    var to_stdout = false;
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(alloc);

    for (ra.args) |arg| {
        if (std.mem.eql(u8, arg, "--check")) {
            check_only = true;
        } else if (std.mem.eql(u8, arg, "--stdout")) {
            to_stdout = true;
        } else {
            try paths.append(alloc, arg);
        }
    }

    if (paths.items.len == 0 or (paths.items.len == 1 and std.mem.eql(u8, paths.items[0], "."))) {
        paths.clearRetainingCapacity();
        try collectCFiles(ra.io, ra.project_root, &paths, alloc);
    }

    if (paths.items.len == 0) {
        return 0;
    }

    if (engineFromEnv(ra.environ_map) == .clang_format) {
        const style_text = try resolveStyle(ra.io, ra.project_root, alloc);
        return runClangFormat(ra.io, paths.items, style_text, check_only, to_stdout, alloc, ra.environ_map);
    }
    const debug = if (ra.environ_map) |env| env.get("MC_FMT_DEBUG") != null else false;
    return runNative(ra.io, ra.project_root, paths.items, check_only, to_stdout, debug, alloc);
}

fn collectCFiles(io: std.Io, root: []const u8, out: *std.ArrayList([]const u8), alloc: std.mem.Allocator) !void {
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var walker = try dir.walk(alloc);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const name = entry.basename;
        if (std.mem.endsWith(u8, name, ".c") or std.mem.endsWith(u8, name, ".h")) {
            const full = try std.fs.path.join(alloc, &.{ root, entry.path });
            try out.append(alloc, full);
        }
    }
}

// ── native engine ───────────────────────────────────────────────────────────

pub const SourceOutcome = union(enum) {
    /// The formatted text (possibly equal to the input).
    formatted: struct {
        text: []const u8,
        /// Lines left longer than ColumnLimit (no line breaking yet).
        overflow_lines: u32,
    },
    /// The safety check failed: the formatter would have changed the code.
    unsafe: struct { offset: u32, text: []const u8 },
};

/// Format `text` (the contents of `path`, which need not exist) with
/// `style_value`. `lines` restricts formatting to a 1-based line range.
pub fn formatWithStyle(arena: std.mem.Allocator, text: []const u8, path: []const u8, s: style.Style, lines: ?[2]u32) error{OutOfMemory}!SourceOutcome {
    // Sorting includes reorders lines; it runs first and the token check
    // compares the formatted text with the sorted one.
    const sorted = if (s.sort_includes and lines == null) try includes.sort(arena, text, path, s) else text;
    const result = try engine.format(arena, sorted, s, .{ .lines = lines });
    if (try verify.check(arena, sorted, result.text)) |m| return .{ .unsafe = .{ .offset = m.before, .text = result.text } };
    return .{ .formatted = .{ .text = result.text, .overflow_lines = result.overflow_lines } };
}

/// Format `text` with the style `mc fmt` would use for `path` in the project
/// at `project_root` (used by `mc lsp`). Configuration problems are ignored
/// here: `mc fmt` reports them.
pub fn formatSource(io: std.Io, arena: std.mem.Allocator, project_root: []const u8, path: []const u8, text: []const u8, lines: ?[2]u32) error{OutOfMemory}!SourceOutcome {
    var msgs = config.Messages.init(arena);
    const resolved = try config.resolve(io, arena, project_root, path, &msgs);
    return formatWithStyle(arena, text, path, resolved.style, lines);
}

fn runNative(io: std.Io, project_root: []const u8, paths: []const []const u8, check_only: bool, to_stdout: bool, debug: bool, gpa: std.mem.Allocator) !u8 {
    var stderr_buf: [1024]u8 = undefined;
    var stderr_w = stdio.stderr(io, &stderr_buf);
    const stderr = &stderr_w.interface;
    var stdout_buf: [4096]u8 = undefined;
    var stdout_w = stdio.stdout(io, &stdout_buf);
    const stdout = &stdout_w.interface;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const run_arena = arena_state.allocator();
    var msgs = config.Messages.init(run_arena);

    var status: u8 = 0;
    var overflow_lines: u32 = 0;
    var overflow_files: u32 = 0;
    for (paths) |path| {
        var file_arena: std.heap.ArenaAllocator = .init(gpa);
        defer file_arena.deinit();
        const arena = file_arena.allocator();
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256 << 20)) catch |err| {
            try stderr.print("mc fmt: {s}: cannot read: {s}\n", .{ path, @errorName(err) });
            status = 1;
            continue;
        };
        const resolved = try config.resolve(io, run_arena, project_root, path, &msgs);
        const outcome = try formatWithStyle(arena, text, path, resolved.style, null);
        switch (outcome) {
            .unsafe => |u| {
                const line = 1 + std.mem.count(u8, text[0..@min(u.offset, text.len)], "\n");
                try stderr.print("mc fmt: {s}:{d}: internal error: formatting would change the code here; " ++
                    "the file is left unchanged (please report this)\n", .{ path, line });
                status = 1;
                // MC_FMT_DEBUG shows the rejected output (for bug reports).
                if (to_stdout) try stdout.writeAll(if (debug) u.text else text);
            },
            .formatted => |f| {
                if (f.overflow_lines > 0) {
                    overflow_lines += f.overflow_lines;
                    overflow_files += 1;
                }
                if (to_stdout) {
                    try stdout.writeAll(f.text);
                } else if (!std.mem.eql(u8, f.text, text)) {
                    if (check_only) {
                        try stderr.print("{s}: would be reformatted\n", .{path});
                        status = 1;
                    } else {
                        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = f.text }) catch |err| {
                            try stderr.print("mc fmt: {s}: cannot write: {s}\n", .{ path, @errorName(err) });
                            status = 1;
                        };
                    }
                }
            },
        }
    }
    try stdout.flush();
    for (msgs.errors.items) |m| try stderr.print("mc fmt: {s}\n", .{m});
    for (msgs.report.bad_values.items) |m| try stderr.print("mc fmt: invalid value '{s}', using the default\n", .{m});
    if (msgs.report.unsupported.items.len > 0) {
        try stderr.writeAll("mc fmt: note: options not supported by the native formatter were ignored: ");
        for (msgs.report.unsupported.items, 0..) |k, n| {
            if (n > 0) try stderr.writeAll(", ");
            try stderr.writeAll(k);
        }
        try stderr.writeAll(" (MC_FMT_ENGINE=clang-format uses clang-format instead)\n");
    }
    if (overflow_lines > 0) {
        try stderr.print("mc fmt: note: {d} line(s) in {d} file(s) exceed ColumnLimit: they could not be broken " ++
            "to fit (long tokens, or lines the native formatter keeps as written)\n", .{ overflow_lines, overflow_files });
    }
    try stderr.flush();
    return status;
}

// ── clang-format engine (MC_FMT_ENGINE=clang-format) ────────────────────────

/// The clang-format `--style` value for the project at `project_root`, with
/// the native formatter's precedence: `[fmt]` in mc.toml (laid over a
/// `.clang-format` in the root, if any) as an explicit style; else `file`
/// when the root has a `.clang-format`; else mc's default.
pub fn resolveStyle(io: std.Io, project_root: []const u8, alloc: std.mem.Allocator) ![]const u8 {
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var msgs = config.Messages.init(arena);
    const probe = try std.fs.path.join(arena, &.{ project_root, "x.c" });
    const resolved = try config.resolve(io, arena, project_root, probe, &msgs);
    if (resolved.has_fmt_table) return alloc.dupe(u8, try config.toClangFormat(arena, resolved.style));
    if (resolved.clang_format != null) return alloc.dupe(u8, "file");
    return alloc.dupe(u8, config.default_style_text);
}

pub fn fileExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn runClangFormat(
    io: std.Io,
    paths: []const []const u8,
    style_text: []const u8,
    check_only: bool,
    to_stdout: bool,
    alloc: std.mem.Allocator,
    environ_map: ?*const std.process.Environ.Map,
) !u8 {
    const clang_fmt = findTool(io, "clang-format", alloc, environ_map) catch {
        var buffer: [512]u8 = undefined;
        var stderr = stdio.stderr(io, &buffer);
        try stderr.interface.writeAll("mc fmt: clang-format not found on PATH or .tools/ (MC_FMT_ENGINE=clang-format)\n" ++
            "Run: just fetch-tools, or unset MC_FMT_ENGINE to use the native formatter\n");
        try stderr.interface.flush();
        return 1;
    };
    defer alloc.free(clang_fmt);

    const style_arg = try std.fmt.allocPrint(alloc, "--style={s}", .{style_text});
    defer alloc.free(style_arg);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);

    try argv.append(alloc, clang_fmt);
    try argv.append(alloc, style_arg);
    if (check_only) {
        try argv.append(alloc, "--dry-run");
        try argv.append(alloc, "--Werror");
    } else if (!to_stdout) {
        try argv.append(alloc, "-i");
    }
    for (paths) |p| try argv.append(alloc, p);

    var child = try std.process.spawn(io, .{ .argv = argv.items });
    const term = try child.wait(io);
    return switch (term) {
        .exited => |code| code,
        else => 1,
    };
}

pub fn findTool(io: std.Io, name: []const u8, alloc: std.mem.Allocator, env: ?*const std.process.Environ.Map) ![]const u8 {
    // Executables carry a .exe suffix on Windows; the fetched tools in .tools/
    // (and anything on PATH) are e.g. clang-format.exe, so look for that name.
    const exe_name = if (builtin.os.tag == .windows)
        try std.fmt.allocPrint(alloc, "{s}.exe", .{name})
    else
        name;
    defer if (builtin.os.tag == .windows) alloc.free(exe_name);

    if (env) |e| {
        if (e.get("PATH")) |path_env| {
            var it = std.mem.splitScalar(u8, path_env, if (std.fs.path.sep == '\\') ';' else ':');
            while (it.next()) |dir| {
                const candidate = try std.fs.path.join(alloc, &.{ dir, exe_name });
                defer alloc.free(candidate);
                if (fileExists(io, candidate)) return alloc.dupe(u8, candidate);
            }
        }
    }

    const exe_path = try std.process.executablePathAlloc(io, alloc);
    defer alloc.free(exe_path);
    const exe_dir = std.fs.path.dirname(exe_path) orelse ".";

    var dir = exe_dir;
    var attempts: u8 = 0;
    while (attempts < 5) : (attempts += 1) {
        const tools_path = try std.fs.path.join(alloc, &.{ dir, ".tools", exe_name });
        defer alloc.free(tools_path);
        if (fileExists(io, tools_path)) return alloc.dupe(u8, tools_path);

        const vendor_path = try std.fs.path.join(alloc, &.{ dir, "vendor", "tools", exe_name });
        defer alloc.free(vendor_path);
        if (fileExists(io, vendor_path)) return alloc.dupe(u8, vendor_path);

        dir = std.fs.path.dirname(dir) orelse break;
    }

    return error.NotFound;
}

test {
    _ = @import("yaml.zig");
    _ = style;
    _ = config;
    _ = @import("lex.zig");
    _ = engine;
    _ = verify;
    _ = includes;
    _ = @import("tests.zig");
}
