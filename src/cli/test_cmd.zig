//! `mc test [filter]`: discover test files (default `tests/**/*.c`), build
//! one JIT runner per test file from the project's sources (minus the file
//! that owns `main()`), the test file, and `<mc/test_main.c>` from the
//! embedded runtime, then run it with tcc's `-run`.
//!
//! One runner per test file (rather than one runner for the whole suite)
//! keeps `static` helpers and `TEST` names file-local, and a crash in one
//! file cannot hide the results of another. Each runner is a child
//! `mc tcc ... -run` process whose stdout is streamed through; its last line
//! (`N passed, M failed[, K filtered out]`) is consumed here to print one
//! overall summary.

const std = @import("std");
const Io = std.Io;
const cli = @import("mc.zig");
const toml_pkg = @import("toml");
const packages_pkg = @import("packages");
const fmt_pkg = @import("fmt");

const default_pattern = "tests/**/*.c";

pub fn run(arena: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, args: []const [:0]const u8) !u8 {
    var stderr_buf: [1024]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &stderr_buf);
    const err_w = &stderr.interface;

    if (args.len > 1 or (args.len == 1 and std.mem.startsWith(u8, args[0], "-"))) {
        try err_w.writeAll("Usage: mc test [filter]\n");
        try err_w.flush();
        return 1;
    }
    const filter: ?[]const u8 = if (args.len == 1) args[0] else null;

    const project_root = try cli.findProjectRoot(io, arena);
    const toml_path = try std.fs.path.join(arena, &.{ project_root, "mc.toml" });
    if (!fmt_pkg.fileExists(io, toml_path)) {
        try err_w.writeAll("mc test: no mc.toml found in this directory or its parents\n");
        try err_w.flush();
        return 1;
    }
    const toml_src = try Io.Dir.cwd().readFileAlloc(io, toml_path, arena, .unlimited);
    var doc = toml_pkg.parse(toml_src, arena) catch {
        try err_w.writeAll("mc test: failed to parse mc.toml\n");
        try err_w.flush();
        return 1;
    };
    defer doc.deinit();

    const build_sec = doc.section("build");
    const test_sec = doc.section("test");
    const kind = packages_pkg.projectKind(&doc) catch |err| return cli.packageError(io, "mc test", err);
    const graph = packages_pkg.resolveLockedGraph(io, arena, env, project_root, false) catch |err| {
        return cli.packageError(io, "mc test", err);
    };

    // Test files: [test].sources, else tests/**/*.c. Sorted so runs are
    // deterministic regardless of directory iteration order.
    var test_files: std.ArrayList([]const u8) = .empty;
    const patterns: []const []const u8 = if (test_sec) |t| t.getArray("sources") orelse &.{default_pattern} else &.{default_pattern};
    for (patterns) |pat| try cli.resolveSourcePattern(arena, io, project_root, pat, .include_tests, &test_files);
    std.mem.sort([]const u8, test_files.items, {}, lessThanPath);
    if (test_files.items.len == 0) {
        try err_w.print("mc test: no test files found (checked [test] sources, default {s})\n", .{default_pattern});
        try err_w.flush();
        return 1;
    }

    // Project sources the tests link against: the same set `mc build`
    // would compile, minus whatever owns main() (the runner brings its own).
    var project_sources: std.ArrayList([]const u8) = .empty;
    var include_dirs: std.ArrayList([]const u8) = .empty;
    try include_dirs.appendSlice(arena, graph.include_dirs);
    if (kind == .package) {
        packages_pkg.appendPackageFiles(io, arena, project_root, &doc, &project_sources, &include_dirs) catch |err| {
            return cli.packageError(io, "mc test", err);
        };
    } else {
        try cli.collectSources(arena, io, project_root, .{ .child = build_sec, .parent = null }, &project_sources);
    }
    const explicit_main: ?[]const u8 = if (build_sec) |b| b.getString("main") else null;
    const main_path = if (explicit_main) |m| try cli.joinRelative(arena, project_root, m) else null;
    var linked: std.ArrayList([]const u8) = .empty;
    try linked.appendSlice(arena, graph.sources);
    for (project_sources.items) |s| {
        if (containsPath(test_files.items, s)) continue;
        if (main_path) |m| {
            if (std.mem.eql(u8, m, s)) continue;
        } else if (try cli.countMainDefs(io, s, arena) > 0) continue;
        try linked.append(arena, s);
    }

    const cache = try cli.prepareRuntime(arena, io, env);
    const runner = try std.fs.path.join(arena, &.{ cache, "include", "mc", "test_main.c" });
    if (!fmt_pkg.fileExists(io, runner)) {
        try err_w.print("mc test: runtime is missing {s}; delete the runtime cache and retry\n", .{runner});
        try err_w.flush();
        return 1;
    }
    const self_exe = try std.process.executablePathAlloc(io, arena);

    // [test] may override include_dirs/defines/libs; otherwise [build]'s apply.
    const flags_view: cli.BuildView = .{ .child = test_sec, .parent = build_sec };
    var common: std.ArrayList([:0]const u8) = .empty;
    try common.append(arena, "tcc");
    try common.append(arena, "-bt");
    try cli.appendCompileFlags(arena, io, project_root, flags_view, include_dirs.items, &common);
    for (linked.items) |s| try common.append(arena, try displayPath(arena, project_root, s));

    var stdout_buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &stdout_buf);
    const out_w = &stdout.interface;

    var total: Summary = .{};
    var broken: usize = 0;
    for (test_files.items) |test_file| {
        const shown = try displayPath(arena, project_root, test_file);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(arena, self_exe);
        for (common.items) |a| try argv.append(arena, a);
        try argv.append(arena, shown);
        var libs: std.ArrayList([:0]const u8) = .empty;
        try cli.appendLibs(arena, flags_view, &libs);
        for (libs.items) |a| try argv.append(arena, a);
        try argv.append(arena, "-run");
        try argv.append(arena, runner);
        if (filter) |f| try argv.append(arena, f);

        const result = try runOne(io, out_w, project_root, argv.items);
        if (result.summary) |s| {
            total.passed += s.passed;
            total.failed += s.failed;
            total.filtered += s.filtered;
            if (result.clean_exit) continue;
        }
        broken += 1;
        try out_w.flush();
        try err_w.print("mc test: {s}: did not run to completion (compile error, crash, or exit())\n", .{shown});
        try err_w.flush();
    }

    try out_w.print("\n{d} passed, {d} failed", .{ total.passed, total.failed });
    if (total.filtered > 0) try out_w.print(", {d} filtered out", .{total.filtered});
    if (broken > 0) try out_w.print(", {d} file(s) did not run to completion", .{broken});
    try out_w.writeAll("\n");
    try out_w.flush();
    return if (total.failed > 0 or broken > 0) 1 else 0;
}

const Summary = struct {
    passed: usize = 0,
    failed: usize = 0,
    filtered: usize = 0,
};

const RunResult = struct {
    summary: ?Summary,
    /// Exited with 0 (all passed) or 1 (some failed), as the runner does.
    clean_exit: bool,
};

/// Spawn one runner, forwarding its stdout line by line except the final
/// summary line, which is parsed instead.
fn runOne(io: Io, out_w: *Io.Writer, cwd: []const u8, argv: []const []const u8) !RunResult {
    var child = try std.process.spawn(io, .{ .argv = argv, .cwd = .{ .path = cwd }, .stdout = .pipe });
    var buf: [64 * 1024]u8 = undefined;
    var reader = child.stdout.?.reader(io, &buf);
    const r = &reader.interface;
    var summary: ?Summary = null;
    while (true) {
        const raw_line = r.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                // Overlong line: pass it through in pieces.
                try out_w.writeAll(r.buffered());
                r.tossBuffered();
                continue;
            },
            else => |e| return e,
        } orelse break;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (parseSummary(line)) |s| {
            summary = s;
            continue;
        }
        summary = null; // only the last line counts as the summary
        try out_w.writeAll(line);
        try out_w.writeAll("\n");
        try out_w.flush();
    }
    const term = try child.wait(io);
    const clean = switch (term) {
        .exited => |code| code == 0 or code == 1,
        else => false,
    };
    return .{ .summary = summary, .clean_exit = clean };
}

/// Parse `N passed, M failed` or `N passed, M failed, K filtered out`.
fn parseSummary(line: []const u8) ?Summary {
    var s: Summary = .{};
    var parts = std.mem.splitSequence(u8, line, ", ");
    s.passed = countWith(parts.next() orelse return null, " passed") orelse return null;
    s.failed = countWith(parts.next() orelse return null, " failed") orelse return null;
    if (parts.next()) |p| s.filtered = countWith(p, " filtered out") orelse return null;
    if (parts.next() != null) return null;
    return s;
}

fn countWith(part: []const u8, suffix: []const u8) ?usize {
    if (!std.mem.endsWith(u8, part, suffix)) return null;
    return std.fmt.parseInt(usize, part[0 .. part.len - suffix.len], 10) catch null;
}

/// Paths under the project root are passed relative (with `/`) so that
/// `__FILE__`, failure messages, and tcc diagnostics read `tests/x.c:12:`.
/// The runner's cwd is the project root, so these resolve.
fn displayPath(arena: std.mem.Allocator, root: []const u8, path: []const u8) ![:0]const u8 {
    var rel = path;
    if (path.len > root.len + 1 and std.mem.startsWith(u8, path, root) and std.fs.path.isSep(path[root.len])) {
        rel = path[root.len + 1 ..];
    }
    const out = try arena.dupeZ(u8, rel);
    std.mem.replaceScalar(u8, out, '\\', '/');
    return out;
}

fn containsPath(items: []const []const u8, needle: []const u8) bool {
    for (items) |item| if (std.mem.eql(u8, item, needle)) return true;
    return false;
}

fn lessThanPath(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

test "parseSummary reads the runner's last line" {
    const s = parseSummary("3 passed, 1 failed").?;
    try std.testing.expectEqual(@as(usize, 3), s.passed);
    try std.testing.expectEqual(@as(usize, 1), s.failed);
    const f = parseSummary("0 passed, 0 failed, 4 filtered out").?;
    try std.testing.expectEqual(@as(usize, 4), f.filtered);
    try std.testing.expect(parseSummary("  ok   adds") == null);
    try std.testing.expect(parseSummary("x passed, 1 failed") == null);
    try std.testing.expect(parseSummary("1 passed, 1 failed, 2 skipped") == null);
}

test "displayPath relativizes paths under the project root" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sep = std.fs.path.sep_str;
    const root = "proj";
    try std.testing.expectEqualStrings("tests/a.c", try displayPath(arena, root, "proj" ++ sep ++ "tests" ++ sep ++ "a.c"));
    try std.testing.expectEqualStrings("other/a.c", try displayPath(arena, root, "other/a.c"));
}
