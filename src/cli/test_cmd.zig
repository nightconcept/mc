//! `mc test [options] [filter...]`: discover tests, build one JIT runner per
//! test file (plus one for inline tests), run them in parallel, and render
//! one report. See docs/test.md for the user-facing design.
//!
//! Tests are `*.test.c` files anywhere in the project (skipping hidden
//! directories, `node_modules`, and `bin/`) and `TEST(name)` blocks inline in
//! ordinary sources. Every runner is a child `mc tcc -bt -DMC_TEST
//! -Dmain=mc__app_main <sources...> -run <mc/test_main.c>` process:
//!
//! - runner 0 compiles the project's sources and runs the inline tests of
//!   the ones that include `<mc/test.h>` (`--tu <file>` per source);
//! - one runner per test file compiles that file plus the project's sources
//!   and runs only that file's tests (`--tu <test file>`), so inline tests
//!   are not run twice and `static` names only need to be unique per file.
//!
//! `-Dmain=mc__app_main` renames the application's `main()` so the file that
//! owns it (and its inline tests) links next to the runner's own `main()`.
//!
//! Each runner frames every test with `@@mc:` marker lines (see
//! test_main.c), which this file parses into results. A runner that dies
//! inside a test, or is killed because one test ran past the timeout, is
//! relaunched with `--start-after <index>`, so a crash or a hang only costs
//! that one test.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const cli = @import("mc.zig");
const watch = @import("watch.zig");
const toml_pkg = @import("toml");
const packages_pkg = @import("packages");
const fmt_pkg = @import("fmt");
const help = @import("help.zig");

pub const Options = struct {
    names: []const []const u8 = &.{},
    paths: []const []const u8 = &.{},
    jobs: usize = 0,
    watch: bool = false,
    junit: ?[]const u8 = null,
    /// `--timeout` in seconds (0: none); null defers to `[test] timeout`.
    timeout: ?u32 = null,
};

/// Seconds one test may run before its runner is killed, unless
/// `--timeout` or `[test] timeout` says otherwise.
pub const default_timeout_s: u32 = 10;

pub fn run(arena: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, args: []const [:0]const u8) !u8 {
    var diag: Diag = .{};
    const opts = parseArgsDiag(arena, args, &diag) catch |err| switch (err) {
        error.Usage => return diag.report(io),
        else => |e| return e,
    };

    const stdout_file = Io.File.stdout();
    const color = env.get("NO_COLOR") == null and (stdout_file.isTty(io) catch false) and
        if (stdout_file.enableAnsiEscapeCodes(io)) |_| true else |_| false;

    if (!opts.watch) return runOnce(arena, io, env, opts, color);

    const root = try cli.findProjectRoot(io, arena);
    // The baseline is taken before the first run, so an edit made while the
    // tests run still triggers the next one.
    var watcher: watch.Watcher = try .init(std.heap.page_allocator, io, .{ .project_root = root });
    defer watcher.deinit();
    while (true) {
        var iter_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer iter_arena.deinit();
        _ = try runOnce(iter_arena.allocator(), io, env, opts, color);

        var out_buf: [256]u8 = undefined;
        var out = stdout_file.writerStreaming(io, &out_buf);
        try out.interface.writeAll("\nWatching for changes (Ctrl+C to exit)...\n");
        try out.interface.flush();

        _ = try watcher.wait(io);
        try out.interface.writeAll(if (color) "\x1b[2J\x1b[3J\x1b[H" else "\n");
        try out.interface.flush();
    }
}

/// Why `mc test` arguments were rejected: a message about one argument.
pub const Diag = struct {
    message: []const u8 = "invalid arguments",
    arg: []const u8 = "",

    fn fail(self: ?*Diag, message: []const u8, arg: []const u8) error{Usage} {
        if (self) |d| d.* = .{ .message = message, .arg = arg };
        return error.Usage;
    }

    fn report(self: Diag, io: Io) !u8 {
        if (self.arg.len == 0) return help.usageError(io, "test", "{s}", .{self.message});
        return help.usageError(io, "test", "{s}'{s}'", .{ self.message, self.arg });
    }
};

/// Parse `mc test` arguments. A filter that looks like a path (has a `/` or
/// `\`, or ends in `.c`/`.h`) selects files; anything else is a test-name
/// substring.
pub fn parseArgs(arena: std.mem.Allocator, args: []const [:0]const u8) !Options {
    return parseArgsDiag(arena, args, null);
}

/// `parseArgs`, recording why the arguments are rejected in `diag`.
pub fn parseArgsDiag(arena: std.mem.Allocator, args: []const [:0]const u8, diag: ?*Diag) !Options {
    var opts: Options = .{};
    var names: std.ArrayList([]const u8) = .empty;
    var paths: std.ArrayList([]const u8) = .empty;
    var reporter = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        if (eql(a, "-w") or eql(a, "--watch")) {
            opts.watch = true;
        } else if (eql(a, "-j") or eql(a, "--jobs")) {
            i += 1;
            if (i >= args.len) return Diag.fail(diag, "missing value for ", a);
            opts.jobs = try parseJobs(args[i], diag);
        } else if (std.mem.startsWith(u8, a, "--jobs=")) {
            opts.jobs = try parseJobs(a["--jobs=".len..], diag);
        } else if (std.mem.startsWith(u8, a, "-j")) {
            opts.jobs = try parseJobs(a[2..], diag);
        } else if (eql(a, "--timeout")) {
            i += 1;
            if (i >= args.len) return Diag.fail(diag, "missing value for ", a);
            opts.timeout = try parseTimeout(args[i], diag);
        } else if (std.mem.startsWith(u8, a, "--timeout=")) {
            opts.timeout = try parseTimeout(a["--timeout=".len..], diag);
        } else if (eql(a, "--reporter")) {
            i += 1;
            if (i >= args.len) return Diag.fail(diag, "missing value for ", a);
            if (!eql(args[i], "junit")) return Diag.fail(diag, "the only --reporter is junit, not ", args[i]);
            reporter = true;
        } else if (eql(a, "--output") or eql(a, "-o")) {
            i += 1;
            if (i >= args.len) return Diag.fail(diag, "missing value for ", a);
            opts.junit = args[i];
        } else if (std.mem.startsWith(u8, a, "-")) {
            return Diag.fail(diag, "unknown flag ", a);
        } else if (isPathFilter(a)) {
            try paths.append(arena, try normalizeFilter(arena, a));
        } else {
            try names.append(arena, a);
        }
    }
    if (reporter and opts.junit == null) return Diag.fail(diag, "--reporter junit needs --output FILE", "");
    if (!reporter and opts.junit != null) return Diag.fail(diag, "--output needs --reporter junit", "");
    opts.names = names.items;
    opts.paths = paths.items;
    return opts;
}

fn parseJobs(text: []const u8, diag: ?*Diag) !usize {
    const n = std.fmt.parseInt(usize, text, 10) catch return Diag.fail(diag, "--jobs needs a positive whole number, not ", text);
    if (n == 0) return Diag.fail(diag, "--jobs needs a positive whole number, not ", text);
    return n;
}

fn parseTimeout(text: []const u8, diag: ?*Diag) !u32 {
    return std.fmt.parseInt(u32, text, 10) catch Diag.fail(diag, "--timeout needs whole seconds, not ", text);
}

fn isPathFilter(arg: []const u8) bool {
    return std.mem.indexOfAny(u8, arg, "/\\") != null or std.mem.endsWith(u8, arg, ".c") or
        std.mem.endsWith(u8, arg, ".h");
}

/// `/`-separated, without a leading `./` or trailing `/`.
fn normalizeFilter(arena: std.mem.Allocator, arg: []const u8) ![]const u8 {
    const out = try arena.dupe(u8, arg);
    std.mem.replaceScalar(u8, out, '\\', '/');
    var s: []const u8 = out;
    while (std.mem.startsWith(u8, s, "./")) s = s[2..];
    while (s.len > 1 and s[s.len - 1] == '/') s = s[0 .. s.len - 1];
    return s;
}

/// Whether a project-relative path is selected by a path filter: the same
/// file, a trailing path component match (`calc.test.c`), or a directory
/// prefix (`src/parser`).
pub fn pathMatches(path: []const u8, filter: []const u8) bool {
    if (eql(path, filter)) return true;
    if (path.len > filter.len and std.mem.endsWith(u8, path, filter) and path[path.len - filter.len - 1] == '/') return true;
    return path.len > filter.len and std.mem.startsWith(u8, path, filter) and path[filter.len] == '/';
}

fn selectedByPaths(path: []const u8, filters: []const []const u8) bool {
    if (filters.len == 0) return true;
    for (filters) |f| if (pathMatches(path, f)) return true;
    return false;
}

// ---------------------------------------------------------------- planning

const Job = struct {
    /// Test file (display path), or the inline-test label.
    label: []const u8,
    argv: []const []const u8,
    arena: std.heap.ArenaAllocator,
    result: FileResult = .{},
    done: std.atomic.Value(bool) = .init(false),
};

const Plan = struct {
    root: []const u8,
    jobs: []*Job,
    /// Per-test limit in seconds; 0 for none.
    timeout_s: u32,
    /// Runner environment, when it differs from mc's own.
    env: ?*const std.process.Environ.Map,
};

const inline_label = "inline tests";

/// Discover tests and build every runner's command line. Prints the reason
/// and returns null when there is nothing to run.
fn buildPlan(arena: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, opts: Options, err_w: *Io.Writer) !?Plan {
    const project_root = try cli.findProjectRoot(io, arena);
    const toml_path = try std.fs.path.join(arena, &.{ project_root, "mc.toml" });
    if (!fmt_pkg.fileExists(io, toml_path)) {
        try err_w.writeAll("mc test: no mc.toml found in this directory or its parents\n");
        return null;
    }
    const toml_src = try Io.Dir.cwd().readFileAlloc(io, toml_path, arena, .unlimited);
    var doc = toml_pkg.parse(toml_src, arena) catch {
        try err_w.writeAll("mc test: failed to parse mc.toml\n");
        return null;
    };
    defer doc.deinit();

    const build_sec = doc.section("build");
    const test_sec = doc.section("test");
    const kind = packages_pkg.projectKind(&doc) catch |err| {
        _ = try cli.packageError(io, "mc test", err);
        return null;
    };
    const graph = packages_pkg.resolveLockedGraph(io, arena, env, project_root, false) catch |err| {
        _ = try cli.packageError(io, "mc test", err);
        return null;
    };
    const timeout_s = opts.timeout orelse configuredTimeout(test_sec) orelse {
        try err_w.writeAll("mc test: [test] timeout must be a whole number of seconds (0: none)\n");
        return null;
    };

    // Test files: [test].sources, else every *.test.c in the project. Sorted
    // so runs are deterministic regardless of directory iteration order.
    var test_files: std.ArrayList([]const u8) = .empty;
    if (if (test_sec) |t| t.getArray("sources") else null) |patterns| {
        for (patterns) |pat| try cli.resolveSourcePattern(arena, io, project_root, pat, .include_tests, &test_files);
    } else {
        try cli.walkSources(arena, io, project_root, true, ".test.c", .include_tests, &test_files);
    }
    std.mem.sort([]const u8, test_files.items, {}, lessThanPath);

    // Project sources: the same set `mc build` compiles (never *.test.c).
    var project_sources: std.ArrayList([]const u8) = .empty;
    var include_dirs: std.ArrayList([]const u8) = .empty;
    try include_dirs.appendSlice(arena, graph.include_dirs);
    if (kind == .package) {
        packages_pkg.appendPackageFiles(io, arena, project_root, &doc, &project_sources, &include_dirs) catch |err| {
            _ = try cli.packageError(io, "mc test", err);
            return null;
        };
    } else {
        try cli.collectSources(arena, io, project_root, .{ .child = build_sec, .parent = null }, &project_sources);
        if (if (build_sec) |b| b.getString("main") else null) |m| {
            const full = try cli.joinRelative(arena, project_root, m);
            if (!containsPath(project_sources.items, full)) try project_sources.append(arena, full);
        }
    }

    var linked: std.ArrayList([:0]const u8) = .empty;
    for (graph.sources) |s| try linked.append(arena, try arena.dupeZ(u8, s));
    var inline_tus: std.ArrayList([]const u8) = .empty;
    for (project_sources.items) |s| {
        if (containsPath(test_files.items, s)) continue; // a [test] pattern may name plain .c files
        const shown = try displayPath(arena, project_root, s);
        try linked.append(arena, shown);
        if (try hasInlineTests(io, arena, s) and selectedByPaths(shown, opts.paths)) try inline_tus.append(arena, shown);
    }

    var selected_files: std.ArrayList([:0]const u8) = .empty;
    for (test_files.items) |f| {
        const shown = try displayPath(arena, project_root, f);
        if (selectedByPaths(shown, opts.paths)) try selected_files.append(arena, shown);
    }
    if (selected_files.items.len == 0 and inline_tus.items.len == 0) {
        if (opts.paths.len > 0) {
            try err_w.writeAll("mc test: no test files match the given path filter\n");
        } else {
            try err_w.writeAll("mc test: no tests found (no *.test.c files or inline TEST()s; see [test] sources)\n");
        }
        return null;
    }

    const cache = try cli.prepareRuntime(arena, io, env);
    const runner = try std.fs.path.join(arena, &.{ cache, "include", "mc", "test_main.c" });
    if (!fmt_pkg.fileExists(io, runner)) {
        try err_w.print("mc test: runtime is missing {s}; delete the runtime cache and retry\n", .{runner});
        return null;
    }
    const self_exe = try std.process.executablePathAlloc(io, arena);

    // [test] may override include_dirs/defines/libs; otherwise [build]'s apply.
    const flags_view: cli.BuildView = .{ .child = test_sec, .parent = build_sec };
    var common: std.ArrayList([:0]const u8) = .empty;
    try common.appendSlice(arena, &.{ "tcc", "-bt", "-DMC_TEST", "-Dmain=mc__app_main" });
    try cli.appendCompileFlags(arena, io, project_root, flags_view, include_dirs.items, &common);
    try common.appendSlice(arena, linked.items);
    var libs: std.ArrayList([:0]const u8) = .empty;
    try cli.appendLibs(arena, flags_view, &libs);

    // As for `mc run`: on Windows tcc's -run loads DLLs by name through PATH,
    // so a runner needs the vendored lib_dirs in front of it.
    var runner_env: ?*const std.process.Environ.Map = null;
    if (builtin.os.tag == .windows) {
        if (try cli.resolveLibDirs(arena, io, project_root, flags_view)) |dirs| if (dirs.len > 0) {
            const map = try arena.create(std.process.Environ.Map);
            map.* = try env.clone(arena);
            try map.put("PATH", try cli.dllSearchPath(arena, env, dirs));
            runner_env = map;
        };
    }

    var jobs: std.ArrayList(*Job) = .empty;
    if (inline_tus.items.len > 0) {
        try jobs.append(arena, try newJob(arena, inline_label, self_exe, common.items, null, libs.items, runner, inline_tus.items, opts.names));
    }
    for (selected_files.items) |f| {
        try jobs.append(arena, try newJob(arena, f, self_exe, common.items, f, libs.items, runner, &.{f}, opts.names));
    }
    return .{ .root = project_root, .jobs = jobs.items, .timeout_s = timeout_s, .env = runner_env };
}

/// `[test] timeout` in seconds, `default_timeout_s` when unset, or null when
/// it is not a non-negative integer.
fn configuredTimeout(test_sec: ?*const toml_pkg.Table) ?u32 {
    const value = (if (test_sec) |t| t.get("timeout") else null) orelse return default_timeout_s;
    const n = value.asInteger() orelse return null;
    return std.math.cast(u32, n);
}

fn newJob(
    arena: std.mem.Allocator,
    label: []const u8,
    self_exe: []const u8,
    common: []const [:0]const u8,
    test_file: ?[]const u8,
    libs: []const [:0]const u8,
    runner: []const u8,
    tus: []const []const u8,
    names: []const []const u8,
) !*Job {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, self_exe);
    for (common) |a| try argv.append(arena, a);
    if (test_file) |f| try argv.append(arena, f);
    for (libs) |a| try argv.append(arena, a);
    try argv.appendSlice(arena, &.{ "-run", runner });
    for (tus) |tu| try argv.appendSlice(arena, &.{ "--tu", tu });
    for (names) |n| try argv.appendSlice(arena, &.{ "--filter", n });
    const job = try arena.create(Job);
    job.* = .{ .label = label, .argv = argv.items, .arena = .init(std.heap.page_allocator) };
    return job;
}

/// Whether a source may hold inline tests (mentions `TEST(`). A false
/// positive only costs runner 0 a compile; the runner reports what is real.
fn hasInlineTests(io: Io, arena: std.mem.Allocator, path: []const u8) !bool {
    const content = Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch return false;
    return std.mem.indexOf(u8, content, "TEST(") != null;
}

// ---------------------------------------------------------------- running

fn runOnce(arena: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, opts: Options, color: bool) !u8 {
    var stderr_buf: [1024]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &stderr_buf);
    const err_w = &stderr.interface;
    var stdout_buf: [16 * 1024]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &stdout_buf);
    const out_w = &stdout.interface;

    const started = Io.Timestamp.now(io, .awake);
    const plan = (try buildPlan(arena, io, env, opts, err_w)) orelse {
        try err_w.flush();
        return 1;
    };
    defer for (plan.jobs) |job| job.arena.deinit();

    const cpus = std.Thread.getCpuCount() catch 1;
    const workers = @max(1, @min(if (opts.jobs > 0) opts.jobs else cpus, plan.jobs.len));
    var pool: Pool = .{ .io = io, .cwd = plan.root, .jobs = plan.jobs, .timeout_s = plan.timeout_s, .env = plan.env };
    const threads = try arena.alloc(std.Thread, workers);
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |t| t.join();
    for (threads) |*t| {
        t.* = try std.Thread.spawn(.{}, Pool.work, .{&pool});
        spawned += 1;
    }

    // Print each file's report whole, in plan order, as soon as it is ready.
    var report: Report = .{ .arena = arena, .color = color };
    for (plan.jobs) |job| {
        while (!job.done.load(.acquire)) try io.sleep(.fromMilliseconds(5), .awake);
        try report.renderJob(out_w, job);
        try out_w.flush();
    }
    const elapsed_us: u64 = @intCast(@max(0, started.durationTo(Io.Timestamp.now(io, .awake)).toMicroseconds()));
    try report.renderSummary(out_w, elapsed_us);
    try out_w.flush();

    if (opts.junit) |path| {
        var xml: Io.Writer.Allocating = .init(arena);
        try writeJunit(&xml.writer, plan.jobs, elapsed_us);
        // Relative to the directory mc test was started in, like any CLI path.
        if (std.fs.path.dirname(path)) |dir| try Io.Dir.createDirPath(.cwd(), io, dir);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = xml.written() });
    }

    if (report.ran == 0 and opts.names.len > 0) {
        try err_w.writeAll("mc test: no tests match the given name filter\n");
        try err_w.flush();
        return 1;
    }
    return if (report.failed > 0 or report.crashed > 0 or report.timed_out > 0 or report.broken > 0) 1 else 0;
}

const Pool = struct {
    io: Io,
    cwd: []const u8,
    jobs: []*Job,
    timeout_s: u32,
    env: ?*const std.process.Environ.Map,
    next: std.atomic.Value(usize) = .init(0),

    fn work(pool: *Pool) void {
        while (true) {
            const i = pool.next.fetchAdd(1, .monotonic);
            if (i >= pool.jobs.len) return;
            const job = pool.jobs[i];
            runJob(pool, job) catch |err| {
                job.result.broken = @errorName(err);
            };
            job.done.store(true, .release);
        }
    }
};

/// Run one runner to completion, relaunching it past any test that kills
/// the process or runs longer than `timeout_s` (0: no limit).
fn runJob(pool: *const Pool, job: *Job) !void {
    const a = job.arena.allocator();
    const timeout_s = pool.timeout_s;
    var start_after: ?usize = null;
    while (true) {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, job.argv);
        if (start_after) |n| try argv.appendSlice(a, &.{ "--start-after", try std.fmt.allocPrint(a, "{d}", .{n}) });
        const res = try runRunner(a, pool.io, argv.items, pool.cwd, pool.env, timeout_s);
        switch (try job.result.consume(a, res.stdout)) {
            .done => {
                try job.result.output.appendSlice(a, res.stderr);
                return;
            },
            .crashed => |i| {
                const t = &job.result.tests.items[i];
                if (res.timed_out) {
                    t.status = .timeout;
                    t.micros = @as(u64, timeout_s) * std.time.us_per_s;
                    t.crash = try std.fmt.allocPrint(a, "timed out after {d} s", .{timeout_s});
                } else {
                    t.crash = try describeTerm(a, res.term);
                }
                try t.output.appendSlice(a, res.stderr);
                start_after = t.index;
            },
            .aborted => {
                job.result.broken = try describeTerm(a, res.term);
                try job.result.output.appendSlice(a, res.stderr);
                return;
            },
        }
    }
}

const RunnerResult = struct {
    term: std.process.Child.Term,
    stdout: []const u8,
    stderr: []const u8,
    /// The runner was killed because a test ran past the timeout.
    timed_out: bool,
};

/// `std.process.run` for one runner process, except that it watches the
/// `@@mc:start`/`@@mc:end` markers as they arrive and kills the process when
/// one test has been running for `timeout_s` seconds (0: never). Compiling
/// the runner does not count: the clock starts at each test's start marker.
fn runRunner(
    a: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    cwd: []const u8,
    env: ?*const std.process.Environ.Map,
    timeout_s: u32,
) !RunnerResult {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    });
    defer child.kill(io);

    var streams: Io.File.MultiReader.Buffer(2) = undefined;
    var multi: Io.File.MultiReader = undefined;
    multi.init(a, io, streams.toStreams(), &.{ child.stdout.?, child.stderr.? });
    // Cancels any read still pending before `wait` closes the pipes.
    var multi_live = true;
    defer if (multi_live) multi.deinit();
    const stdout = multi.reader(0);

    const limit: ?Io.Clock.Duration = if (timeout_s == 0) null else .{
        .raw = .fromSeconds(timeout_s),
        .clock = .awake,
    };
    var deadline: ?Io.Clock.Timestamp = null;
    var scanned: usize = 0;
    var timed_out = false;
    while (true) {
        // After a kill, give the pipes a moment to close; a process the test
        // started may still hold them open.
        const wait: Io.Timeout = if (timed_out)
            .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } }
        else if (deadline) |d| .{ .deadline = d } else .none;
        multi.fill(256, wait) catch |err| switch (err) {
            error.EndOfStream => break,
            error.Timeout => {
                if (timed_out) break;
                timed_out = true;
                terminate(&child);
                continue;
            },
            else => |e| return e,
        };
        // The runner's stdout is unbuffered and never consumed here, so
        // complete lines accumulate from offset 0 of the buffer.
        const out = stdout.buffered();
        while (std.mem.indexOfScalarPos(u8, out, scanned, '\n')) |nl| : (scanned = nl + 1) {
            const line = out[scanned..nl];
            if (std.mem.indexOf(u8, line, "@@mc:start ") != null) {
                deadline = if (limit) |l| .fromNow(io, l) else null;
            } else if (std.mem.indexOf(u8, line, "@@mc:end ") != null) {
                deadline = null;
            }
        }
    }
    const out = try a.dupe(u8, stdout.buffered());
    const err = try a.dupe(u8, multi.reader(1).buffered());
    multi.deinit();
    multi_live = false;
    return .{ .term = try child.wait(io), .stdout = out, .stderr = err, .timed_out = timed_out };
}

/// Kill a runner without closing its pipes, so the rest of its output is
/// still read and `wait` reaps it.
fn terminate(child: *std.process.Child) void {
    const id = child.id orelse return;
    if (builtin.os.tag == .windows) {
        _ = std.os.windows.ntdll.NtTerminateProcess(id, @enumFromInt(1));
    } else {
        std.posix.kill(id, .KILL) catch {};
    }
}

fn describeTerm(a: std.mem.Allocator, term: std.process.Child.Term) ![]const u8 {
    return switch (term) {
        .exited => |code| try std.fmt.allocPrint(a, "exit code {d}", .{code}),
        .signal => |sig| switch (@typeInfo(@TypeOf(sig))) {
            .@"enum" => try std.fmt.allocPrint(a, "signal {d} (SIG{t})", .{ @intFromEnum(sig), sig }),
            else => "killed by a signal",
        },
        .stopped => "stopped",
        .unknown => |code| try std.fmt.allocPrint(a, "exit status 0x{x}", .{code}),
    };
}

// ---------------------------------------------------------------- results

const Status = enum { pass, fail, crash, timeout };

/// What tcc's `-run` says when the runner defines a thread-local variable,
/// and the note `mc test` adds after it (tcc's text doesn't say what to do).
const tls_run_error = "thread-local storage not supported with -run";
const tls_run_note = "note: mc test runs tests in memory (tcc -run), which can't load thread-local variables; `mc build` compiles them\n";

const TestResult = struct {
    index: usize,
    name: []const u8,
    file: []const u8,
    line: usize,
    status: Status = .crash, // until its end marker arrives
    micros: u64 = 0,
    /// Location of the first failed check.
    fail_file: ?[]const u8 = null,
    fail_line: usize = 0,
    /// How the process died, for a crashed or timed-out test.
    crash: ?[]const u8 = null,
    output: std.ArrayList(u8) = .empty,
};

const Consumed = union(enum) {
    /// The runner finished every selected test.
    done,
    /// The process ended inside this test (index into `tests`).
    crashed: usize,
    /// The process ended outside any test: compile error, or a crash before
    /// the first test.
    aborted,
};

const FileResult = struct {
    tests: std.ArrayList(TestResult) = .empty,
    filtered: usize = 0,
    planned: bool = false,
    /// Output outside any test (and the runner's stderr).
    output: std.ArrayList(u8) = .empty,
    /// Why the runner never ran its tests, if it didn't.
    broken: ?[]const u8 = null,

    /// Fold one runner process's stdout into the results.
    fn consume(r: *FileResult, a: std.mem.Allocator, stdout: []const u8) !Consumed {
        var current: ?usize = null;
        var done = false;
        var lines = std.mem.splitScalar(u8, stdout, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            const at = std.mem.indexOf(u8, line, "@@mc:") orelse {
                if (lines.peek() == null and line.len == 0) break; // final newline
                const sink = if (current) |i| &r.tests.items[i].output else &r.output;
                try sink.appendSlice(a, line);
                try sink.append(a, '\n');
                continue;
            };
            if (at > 0) {
                const sink = if (current) |i| &r.tests.items[i].output else &r.output;
                try sink.appendSlice(a, line[0..at]);
                try sink.append(a, '\n');
            }
            var fields = std.mem.splitScalar(u8, line[at + "@@mc:".len ..], ' ');
            const tag = fields.next().?;
            if (eql(tag, "plan")) {
                _ = fields.next();
                const filtered = std.fmt.parseInt(usize, fields.next() orelse "0", 10) catch 0;
                if (!r.planned) r.filtered = filtered;
                r.planned = true;
            } else if (eql(tag, "start")) {
                const index = std.fmt.parseInt(usize, fields.next() orelse continue, 10) catch continue;
                const line_no = std.fmt.parseInt(usize, fields.next() orelse continue, 10) catch continue;
                const name = fields.next() orelse continue;
                try r.tests.append(a, .{
                    .index = index,
                    .name = try a.dupe(u8, name),
                    .file = try a.dupe(u8, fields.rest()),
                    .line = line_no,
                });
                current = r.tests.items.len - 1;
            } else if (eql(tag, "end")) {
                const i = current orelse continue;
                const t = &r.tests.items[i];
                _ = fields.next();
                t.status = if (eql(fields.next() orelse "", "pass")) .pass else .fail;
                t.micros = std.fmt.parseInt(u64, fields.next() orelse "0", 10) catch 0;
                if (t.status == .fail) {
                    t.fail_line = std.fmt.parseInt(usize, fields.next() orelse "0", 10) catch 0;
                    t.fail_file = try a.dupe(u8, fields.rest());
                }
                current = null;
            } else if (eql(tag, "done")) {
                done = true;
            }
        }
        if (done) return .done;
        if (current) |i| return .{ .crashed = i };
        return .aborted;
    }
};

// ---------------------------------------------------------------- report

const Report = struct {
    arena: std.mem.Allocator,
    color: bool,
    passed: usize = 0,
    failed: usize = 0,
    crashed: usize = 0,
    timed_out: usize = 0,
    filtered: usize = 0,
    broken: usize = 0,
    ran: usize = 0,
    files: std.StringHashMapUnmanaged(void) = .empty,
    failures: std.ArrayList([]const u8) = .empty,

    const green = "\x1b[32m";
    const red = "\x1b[31m";
    const dim = "\x1b[2m";
    const bold = "\x1b[1m";
    const reset = "\x1b[0m";

    fn style(self: *const Report, code: []const u8) []const u8 {
        return if (self.color) code else "";
    }

    fn renderJob(self: *Report, w: *Io.Writer, job: *const Job) !void {
        const r = &job.result;
        self.filtered += r.filtered;
        if (r.broken) |why| {
            self.broken += 1;
            try self.files.put(self.arena, job.label, {});
            try w.print("{s}\n  {s}ERROR{s} did not compile or crashed before its first test ({s})\n", .{
                job.label, self.style(red), self.style(reset), why,
            });
            // Unindented, so compiler diagnostics stay `file:line:` lines.
            try writeTrimmed(w, r.output.items, "");
            if (std.mem.indexOf(u8, r.output.items, tls_run_error) != null) try w.writeAll(tls_run_note);
            try self.failures.append(self.arena, try std.fmt.allocPrint(self.arena, "{s}: did not compile or crashed before its first test ({s})", .{ job.label, why }));
            return;
        }
        var header: ?[]const u8 = null;
        for (r.tests.items) |*t| {
            if (header == null or !eql(header.?, t.file)) {
                header = t.file;
                try self.files.put(self.arena, t.file, {});
                try w.print("{s}\n", .{t.file});
            }
            self.ran += 1;
            switch (t.status) {
                .pass => {
                    self.passed += 1;
                    try w.print("  {s}ok{s}   {s} {s}({f}){s}\n", .{ self.style(green), self.style(reset), t.name, self.style(dim), fmtDuration(t.micros), self.style(reset) });
                },
                .fail => {
                    self.failed += 1;
                    try w.print("  {s}FAIL{s} {s} {s}({f}){s}\n", .{ self.style(red), self.style(reset), t.name, self.style(dim), fmtDuration(t.micros), self.style(reset) });
                    try self.failures.append(self.arena, try std.fmt.allocPrint(self.arena, "{s}:{d}: {s}", .{ t.fail_file orelse t.file, if (t.fail_file != null) t.fail_line else t.line, t.name }));
                },
                .crash => {
                    self.crashed += 1;
                    const why = t.crash orelse "crashed";
                    try w.print("  {s}CRASH{s} {s} ({s})\n", .{ self.style(red), self.style(reset), t.name, why });
                    try self.failures.append(self.arena, try std.fmt.allocPrint(self.arena, "{s}:{d}: {s} (crashed: {s})", .{ t.file, t.line, t.name, why }));
                },
                .timeout => {
                    self.timed_out += 1;
                    const why = t.crash orelse "timed out";
                    try w.print("  {s}TIMEOUT{s} {s} ({s})\n", .{ self.style(red), self.style(reset), t.name, why });
                    try self.failures.append(self.arena, try std.fmt.allocPrint(self.arena, "{s}:{d}: {s} ({s})", .{ t.file, t.line, t.name, why }));
                },
            }
            try writeTrimmed(w, t.output.items, "    ");
        }
        if (r.output.items.len > 0 and std.mem.trim(u8, r.output.items, " \r\n\t").len > 0) {
            if (header == null) try w.print("{s}\n", .{job.label});
            try writeTrimmed(w, r.output.items, "  ");
        }
    }

    fn renderSummary(self: *Report, w: *Io.Writer, elapsed_us: u64) !void {
        if (self.failures.items.len > 0) {
            try w.print("\n{s}{s}Failures:{s}\n", .{ self.style(bold), self.style(red), self.style(reset) });
            for (self.failures.items) |f| try w.print("  {s}\n", .{f});
        }
        try w.print("\n{s}{d} passed{s}, {s}{d} failed{s}", .{
            if (self.passed > 0) self.style(green) else "", self.passed, self.style(reset),
            if (self.failed > 0) self.style(red) else "",   self.failed, self.style(reset),
        });
        if (self.crashed > 0) try w.print(", {s}{d} crashed{s}", .{ self.style(red), self.crashed, self.style(reset) });
        if (self.timed_out > 0) try w.print(", {s}{d} timed out{s}", .{ self.style(red), self.timed_out, self.style(reset) });
        if (self.filtered > 0) try w.print(", {d} filtered out", .{self.filtered});
        if (self.broken > 0) try w.print(", {s}{d} file{s} did not run{s}", .{ self.style(red), self.broken, if (self.broken == 1) "" else "s", self.style(reset) });
        const n = self.files.count();
        try w.print(" ({d} file{s}, {f})\n", .{ n, if (n == 1) "" else "s", fmtDuration(elapsed_us) });
    }
};

/// Write `text` line by line with `indent`, dropping trailing blank lines and
/// backtrace frames inside the runner itself.
fn writeTrimmed(w: *Io.Writer, text: []const u8, indent: []const u8) !void {
    const body = std.mem.trimEnd(u8, text, " \r\n\t");
    if (body.len == 0) return;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.indexOf(u8, line, "mc/test_main.c:") != null) continue;
        try w.print("{s}{s}\n", .{ if (line.len > 0) indent else "", line });
    }
}

const Duration = struct {
    micros: u64,
    pub fn format(d: Duration, w: *Io.Writer) Io.Writer.Error!void {
        const us = d.micros;
        if (us < 10_000) {
            try w.print("{d}.{d} ms", .{ us / 1000, us % 1000 / 100 });
        } else if (us < 1_000_000) {
            try w.print("{d} ms", .{us / 1000});
        } else {
            try w.print("{d}.{d:0>2} s", .{ us / 1_000_000, us % 1_000_000 / 10_000 });
        }
    }
};

fn fmtDuration(micros: u64) Duration {
    return .{ .micros = micros };
}

// ---------------------------------------------------------------- junit

fn writeJunit(w: *Io.Writer, jobs: []const *Job, elapsed_us: u64) !void {
    var tests: usize = 0;
    var failures: usize = 0;
    var errors: usize = 0;
    for (jobs) |job| {
        if (job.result.broken != null) errors += 1;
        for (job.result.tests.items) |t| {
            tests += 1;
            switch (t.status) {
                .pass => {},
                .fail => failures += 1,
                .crash, .timeout => errors += 1,
            }
        }
    }
    try w.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
    try w.print("<testsuites name=\"mc test\" tests=\"{d}\" failures=\"{d}\" errors=\"{d}\" time=\"{f}\">\n", .{ tests, failures, errors, secs(elapsed_us) });
    for (jobs) |job| {
        const r = &job.result;
        var f: usize = 0;
        var e: usize = if (r.broken != null) 1 else 0;
        var us: u64 = 0;
        for (r.tests.items) |t| {
            us += t.micros;
            switch (t.status) {
                .pass => {},
                .fail => f += 1,
                .crash, .timeout => e += 1,
            }
        }
        if (r.tests.items.len == 0 and r.broken == null) continue;
        try w.print("  <testsuite name=\"{f}\" tests=\"{d}\" failures=\"{d}\" errors=\"{d}\" time=\"{f}\">\n", .{ xmlText(job.label), r.tests.items.len, f, e, secs(us) });
        if (r.broken) |why| {
            try w.print("    <testcase name=\"(build)\" classname=\"{f}\">\n      <error message=\"did not compile or crashed before its first test ({f})\">{f}</error>\n    </testcase>\n", .{ xmlText(job.label), xmlText(why), xmlText(r.output.items) });
        }
        for (r.tests.items) |t| {
            try w.print("    <testcase name=\"{f}\" classname=\"{f}\" file=\"{f}\" line=\"{d}\" time=\"{f}\"", .{ xmlText(t.name), xmlText(t.file), xmlText(t.file), t.line, secs(t.micros) });
            switch (t.status) {
                .pass => try w.writeAll("/>\n"),
                .fail => try w.print(">\n      <failure message=\"{f}:{d}\">{f}</failure>\n    </testcase>\n", .{ xmlText(t.fail_file orelse t.file), t.fail_line, xmlText(t.output.items) }),
                .crash => try w.print(">\n      <error message=\"crashed: {f}\">{f}</error>\n    </testcase>\n", .{ xmlText(t.crash orelse "crashed"), xmlText(t.output.items) }),
                .timeout => try w.print(">\n      <error type=\"timeout\" message=\"{f}\">{f}</error>\n    </testcase>\n", .{ xmlText(t.crash orelse "timed out"), xmlText(t.output.items) }),
            }
        }
        try w.writeAll("  </testsuite>\n");
    }
    try w.writeAll("</testsuites>\n");
}

const Secs = struct {
    micros: u64,
    pub fn format(s: Secs, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{d}.{d:0>6}", .{ s.micros / 1_000_000, s.micros % 1_000_000 });
    }
};

fn secs(micros: u64) Secs {
    return .{ .micros = micros };
}

const XmlText = struct {
    text: []const u8,
    pub fn format(x: XmlText, w: *Io.Writer) Io.Writer.Error!void {
        for (x.text) |c| switch (c) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            '\t', '\n' => try w.writeByte(c),
            '\r' => {},
            else => if (c < 0x20) try w.print("&#{d};", .{c}) else try w.writeByte(c),
        };
    }
};

fn xmlText(text: []const u8) XmlText {
    return .{ .text = text };
}

// ---------------------------------------------------------------- helpers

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

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

// ---------------------------------------------------------------- tests

test "parseArgs splits name and path filters and reads options" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const o = try parseArgs(arena, &.{ "parse", "-j", "3", "src\\calc.test.c", "./src/", "--watch", "x.c" });
    try std.testing.expectEqual(@as(usize, 3), o.jobs);
    try std.testing.expect(o.watch);
    try std.testing.expectEqual(@as(usize, 1), o.names.len);
    try std.testing.expectEqualStrings("parse", o.names[0]);
    try std.testing.expectEqual(@as(usize, 3), o.paths.len);
    try std.testing.expectEqualStrings("src/calc.test.c", o.paths[0]);
    try std.testing.expectEqualStrings("src", o.paths[1]);
    try std.testing.expectEqualStrings("x.c", o.paths[2]);

    try std.testing.expectEqual(@as(usize, 8), (try parseArgs(arena, &.{"-j8"})).jobs);
    try std.testing.expectEqual(@as(usize, 2), (try parseArgs(arena, &.{"--jobs=2"})).jobs);
    try std.testing.expectEqualStrings("r.xml", (try parseArgs(arena, &.{ "--reporter", "junit", "--output", "r.xml" })).junit.?);
    try std.testing.expectError(error.Usage, parseArgs(arena, &.{"-j0"}));
    try std.testing.expectError(error.Usage, parseArgs(arena, &.{"-j"}));
    try std.testing.expectError(error.Usage, parseArgs(arena, &.{"--bogus"}));
    try std.testing.expectError(error.Usage, parseArgs(arena, &.{ "--reporter", "junit" }));
    try std.testing.expectError(error.Usage, parseArgs(arena, &.{ "--reporter", "tap", "--output", "x" }));

    try std.testing.expectEqual(@as(?u32, null), (try parseArgs(arena, &.{})).timeout);
    try std.testing.expectEqual(@as(?u32, 3), (try parseArgs(arena, &.{ "--timeout", "3" })).timeout);
    try std.testing.expectEqual(@as(?u32, 0), (try parseArgs(arena, &.{"--timeout=0"})).timeout);
    try std.testing.expectError(error.Usage, parseArgs(arena, &.{"--timeout"}));
    try std.testing.expectError(error.Usage, parseArgs(arena, &.{ "--timeout", "-1" }));
    try std.testing.expectError(error.Usage, parseArgs(arena, &.{"--timeout=1.5"}));

    var diag: Diag = .{};
    try std.testing.expectError(error.Usage, parseArgsDiag(arena, &.{ "x", "--bogus" }, &diag));
    try std.testing.expectEqualStrings("unknown flag ", diag.message);
    try std.testing.expectEqualStrings("--bogus", diag.arg);
    try std.testing.expectError(error.Usage, parseArgsDiag(arena, &.{"-j0"}, &diag));
    try std.testing.expectEqualStrings("0", diag.arg);
}

test "configuredTimeout reads [test] timeout" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqual(@as(?u32, default_timeout_s), configuredTimeout(null));
    var doc = try toml_pkg.parse("[test]\ntimeout = 30\n", arena);
    defer doc.deinit();
    try std.testing.expectEqual(@as(?u32, 30), configuredTimeout(doc.section("test")));
    var none = try toml_pkg.parse("[test]\ntimeout = 0\n", arena);
    defer none.deinit();
    try std.testing.expectEqual(@as(?u32, 0), configuredTimeout(none.section("test")));
    var bad = try toml_pkg.parse("[test]\ntimeout = -2\n", arena);
    defer bad.deinit();
    try std.testing.expectEqual(@as(?u32, null), configuredTimeout(bad.section("test")));
    var text = try toml_pkg.parse("[test]\ntimeout = \"10s\"\n", arena);
    defer text.deinit();
    try std.testing.expectEqual(@as(?u32, null), configuredTimeout(text.section("test")));
}

test "a timed-out test is reported, listed, and counted" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var job: Job = .{ .label = "t.test.c", .argv = &.{}, .arena = .init(std.testing.allocator) };
    defer job.arena.deinit();
    const consumed = try job.result.consume(a, "@@mc:plan 2 0\n@@mc:start 0 3 spins t.test.c\nwaiting\n");
    const t = &job.result.tests.items[consumed.crashed];
    t.status = .timeout;
    t.crash = "timed out after 1 s";
    _ = try job.result.consume(a, "@@mc:plan 1 0\n@@mc:start 1 5 after t.test.c\n\n@@mc:end 1 pass 10\n@@mc:done\n");

    var out: Io.Writer.Allocating = .init(a);
    var report: Report = .{ .arena = a, .color = false };
    try report.renderJob(&out.writer, &job);
    try report.renderSummary(&out.writer, 1_000_000);
    try std.testing.expectEqualStrings(
        \\t.test.c
        \\  TIMEOUT spins (timed out after 1 s)
        \\    waiting
        \\  ok   after (0.0 ms)
        \\
        \\Failures:
        \\  t.test.c:3: spins (timed out after 1 s)
        \\
        \\1 passed, 0 failed, 1 timed out (1 file, 1.00 s)
        \\
    , out.written());

    var xml: Io.Writer.Allocating = .init(a);
    try writeJunit(&xml.writer, &.{&job}, 1_000_000);
    try std.testing.expect(std.mem.indexOf(u8, xml.written(), "tests=\"2\" failures=\"0\" errors=\"1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, xml.written(), "<error type=\"timeout\" message=\"timed out after 1 s\">waiting\n</error>") != null);
}

test "pathMatches selects files, basenames, and directories" {
    try std.testing.expect(pathMatches("src/calc.test.c", "src/calc.test.c"));
    try std.testing.expect(pathMatches("src/calc.test.c", "calc.test.c"));
    try std.testing.expect(pathMatches("src/parser/a.test.c", "src"));
    try std.testing.expect(pathMatches("src/parser/a.test.c", "src/parser"));
    try std.testing.expect(!pathMatches("src/xcalc.test.c", "calc.test.c"));
    try std.testing.expect(!pathMatches("srcx/a.test.c", "src"));
    try std.testing.expect(!pathMatches("src/calc.c", "calc.test.c"));
}

test "consume parses markers, output, and a crash" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var r: FileResult = .{};
    const first =
        "@@mc:plan 3 2\n" ++
        "@@mc:start 0 4 adds src/a b.test.c\n" ++
        "\n@@mc:end 0 pass 300\n" ++
        "@@mc:start 1 9 subs src/a b.test.c\n" ++
        "src/a b.test.c:10: EXPECT_EQ(1, 2)\n  actual:   1\n" ++
        "partial@@mc:end 1 fail 120 10 src/a b.test.c\n" ++
        "@@mc:start 4 20 boom src/a b.test.c\n" ++
        "about to crash\n";
    const crashed = try r.consume(a, first);
    try std.testing.expectEqual(@as(usize, 2), crashed.crashed);
    try std.testing.expectEqual(@as(usize, 2), r.filtered);
    try std.testing.expectEqual(Status.pass, r.tests.items[0].status);
    try std.testing.expectEqual(@as(u64, 300), r.tests.items[0].micros);
    try std.testing.expectEqualStrings("src/a b.test.c", r.tests.items[0].file);
    const sub = r.tests.items[1];
    try std.testing.expectEqual(Status.fail, sub.status);
    try std.testing.expectEqual(@as(usize, 10), sub.fail_line);
    try std.testing.expectEqualStrings("src/a b.test.c", sub.fail_file.?);
    try std.testing.expect(std.mem.indexOf(u8, sub.output.items, "actual:   1\npartial\n") != null);
    try std.testing.expectEqual(Status.crash, r.tests.items[2].status);
    try std.testing.expectEqual(@as(usize, 4), r.tests.items[2].index);

    // The relaunch repeats the plan line; the first one's filter count wins.
    const second = "@@mc:plan 1 9\n@@mc:start 5 30 after src/a b.test.c\n\n@@mc:end 5 pass 1\n@@mc:done\n";
    try std.testing.expectEqual(Consumed.done, try r.consume(a, second));
    try std.testing.expectEqual(@as(usize, 2), r.filtered);
    try std.testing.expectEqual(@as(usize, 4), r.tests.items.len);

    var compile_error: FileResult = .{};
    try std.testing.expectEqual(Consumed.aborted, try compile_error.consume(a, ""));
}

test "fmtDuration picks a readable unit" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0.3 ms", try std.fmt.bufPrint(&buf, "{f}", .{fmtDuration(300)}));
    try std.testing.expectEqualStrings("9.9 ms", try std.fmt.bufPrint(&buf, "{f}", .{fmtDuration(9_950)}));
    try std.testing.expectEqualStrings("41 ms", try std.fmt.bufPrint(&buf, "{f}", .{fmtDuration(41_200)}));
    try std.testing.expectEqualStrings("1.25 s", try std.fmt.bufPrint(&buf, "{f}", .{fmtDuration(1_250_000)}));
}

test "report renders results, a failures section, and the summary" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var job: Job = .{ .label = "src/c.test.c", .argv = &.{}, .arena = .init(std.testing.allocator) };
    defer job.arena.deinit();
    _ = try job.result.consume(a, "@@mc:plan 2 0\n@@mc:start 0 3 adds src/c.test.c\n\n@@mc:end 0 pass 300\n" ++
        "@@mc:start 1 7 subs src/c.test.c\nsrc/c.test.c:8: EXPECT_EQ(sub(2, 2), 5)\n  actual:   0\n  expected: 5\n\n" ++
        "@@mc:end 1 fail 100 8 src/c.test.c\n@@mc:done\n");
    var out: Io.Writer.Allocating = .init(a);
    var report: Report = .{ .arena = a, .color = false };
    try report.renderJob(&out.writer, &job);
    try report.renderSummary(&out.writer, 41_000);
    try std.testing.expectEqualStrings(
        \\src/c.test.c
        \\  ok   adds (0.3 ms)
        \\  FAIL subs (0.1 ms)
        \\    src/c.test.c:8: EXPECT_EQ(sub(2, 2), 5)
        \\      actual:   0
        \\      expected: 5
        \\
        \\Failures:
        \\  src/c.test.c:8: subs
        \\
        \\1 passed, 1 failed (1 file, 41 ms)
        \\
    , out.written());
}

test "xmlText escapes markup and control bytes" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a&lt;b&gt;&amp;&quot;&#1;", try std.fmt.bufPrint(&buf, "{f}", .{xmlText("a<b>&\"\x01")}));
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
