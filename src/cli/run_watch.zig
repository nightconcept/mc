//! `mc run --watch`: rebuild and rerun on change, like `bun --watch` or
//! `node --watch`. See docs/run.md.
//!
//! `mc run` runs the program inside the mc process (tcc's `-run`), so a
//! watch cannot restart it in place. Instead this process supervises: it
//! runs `mc run <the same arguments, minus --watch>` as a child process
//! with the terminal's stdin/stdout/stderr, polls the files that build
//! depends on (watch.zig), and when one changes kills the child, whether
//! it is still running (a server) or has exited, and starts a new one.
//!
//! Stopping: Ctrl+C (and SIGTERM/SIGHUP on POSIX) kills the child and
//! exits 130. On Windows the child also lives in a job object that is
//! closed, killing it, whenever this process ends, however it ends.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const cli = @import("mc.zig");
const watch = @import("watch.zig");
const toml_pkg = @import("toml");
const fmt_pkg = @import("fmt");

const windows = std.os.windows;

/// Exit code after Ctrl+C, as a shell reports a SIGINT death.
const interrupted_exit: u8 = 130;

/// If `args` (everything after `mc run`) asks for a watch, the same
/// arguments without `--watch`; otherwise null. Only arguments before the
/// program's own count: before `--`, and in single-file mode before the
/// source file (after it, the shorthand form passes everything on).
pub fn stripWatchFlag(arena: std.mem.Allocator, args: []const [:0]const u8, io: ?Io) !?[]const [:0]const u8 {
    var rest: std.ArrayList([:0]const u8) = .empty;
    var found = false;
    for (args, 0..) |a, i| {
        if (std.mem.eql(u8, a, "--watch")) {
            found = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--") or cli.isRunSourceArg(a, io)) {
            try rest.appendSlice(arena, args[i..]);
            break;
        }
        try rest.append(arena, a);
    }
    return if (found) rest.items else null;
}

/// What `mc run --watch` runs and watches.
const Target = union(enum) {
    /// `mc run --watch file.c`: the file and the headers it includes.
    file: []const u8,
    /// `mc run --watch`: the mc.toml project at this root.
    project: []const u8,
};

pub fn run(arena: std.mem.Allocator, io: Io, args: []const [:0]const u8) !u8 {
    var err_buf: [1024]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &err_buf);
    const err_w = &stderr.interface;

    const self_exe = try std.process.executablePathAlloc(io, arena);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ self_exe, "run" });
    for (args) |a| try argv.append(arena, a);

    const target: Target = switch (cli.parseRunArgs(args, io) catch {
        try err_w.writeAll(cli.run_usage);
        try err_w.flush();
        return 1;
    }) {
        .file => .{ .file = sourceArg(args, io) orelse {
            try err_w.writeAll(cli.run_usage);
            try err_w.flush();
            return 1;
        } },
        .project => blk: {
            const root = try cli.findProjectRoot(io, arena);
            const toml_path = try std.fs.path.join(arena, &.{ root, "mc.toml" });
            // No project: nothing to watch. One plain run prints why.
            if (!fmt_pkg.fileExists(io, toml_path)) return runOnce(io, argv.items);
            break :blk .{ .project = root };
        },
    };

    installInterruptHandler();
    var job: Job = .init();
    defer job.deinit();

    const stdout_file = Io.File.stdout();
    const clear_screen = (stdout_file.isTty(io) catch false) and
        if (stdout_file.enableAnsiEscapeCodes(io)) |_| true else |_| false;

    var spec_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer spec_arena.deinit();
    var watcher: watch.Watcher = try .init(std.heap.page_allocator, io, try watchSpec(spec_arena.allocator(), io, target));
    defer watcher.deinit();

    while (true) {
        var child = try std.process.spawn(io, .{ .argv = argv.items });
        const in_job = job.assign(child.id.?);
        var waiter: Waiter = .{ .io = io, .child = &child, .id = child.id.?, .in_job = in_job };
        const thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});

        const changed = (try supervise(io, &watcher, &waiter, err_w)) orelse {
            waiter.kill(&job);
            thread.join();
            return interrupted_exit;
        };
        waiter.kill(&job);
        thread.join();

        if (clear_screen) {
            var out_buf: [32]u8 = undefined;
            var out = stdout_file.writerStreaming(io, &out_buf);
            try out.interface.writeAll("\x1b[2J\x1b[3J\x1b[H");
            try out.interface.flush();
        }
        try err_w.print("[mc] restarting ({s} changed)\n", .{changed});
        try err_w.flush();

        // mc.toml or an #include may have changed what to watch.
        var next_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        const spec = watchSpec(next_arena.allocator(), io, target) catch |err| {
            next_arena.deinit();
            return err;
        };
        watcher.reset(io, spec) catch |err| {
            next_arena.deinit();
            return err;
        };
        spec_arena.deinit();
        spec_arena = next_arena;
    }
}

/// Wait while the child runs (or has exited) until a watched file changes,
/// which is returned, or the user interrupts (null).
fn supervise(io: Io, watcher: *watch.Watcher, waiter: *const Waiter, err_w: *Io.Writer) !?[]const u8 {
    const tick: Io.Duration = .fromMilliseconds(100);
    const ticks_per_poll = @max(1, @divFloor(watch.poll_interval.nanoseconds, tick.nanoseconds));
    var ticks: i96 = 0;
    // The tick at which the child was first seen to have exited; its status
    // is reported one tick later, so a Ctrl+C that ended it is seen first.
    var exited_at: ?i96 = null;
    var reported = false;
    while (true) : (ticks += 1) {
        if (interrupted.load(.acquire)) return null;
        if (!reported and waiter.done.load(.acquire)) {
            if (exited_at) |t| {
                if (ticks > t) {
                    reported = true;
                    try reportExit(err_w, waiter.term);
                }
            } else exited_at = ticks;
        }
        if (@mod(ticks, ticks_per_poll) == 0) if (try watcher.poll(io)) |path| return path;
        try io.sleep(tick, .awake);
    }
}

fn reportExit(w: *Io.Writer, term: ?std.process.Child.Term) !void {
    const t = term orelse {
        try w.writeAll("[mc] program ended; waiting for changes...\n");
        return w.flush();
    };
    switch (t) {
        .exited => |code| try w.print("[mc] exited with code {d}; waiting for changes...\n", .{code}),
        .signal => |sig| switch (@typeInfo(@TypeOf(sig))) {
            .@"enum" => {
                if (sig == .INT) return; // Ctrl+C: the interrupt is about to be seen
                try w.print("[mc] killed by signal {d} (SIG{t}); waiting for changes...\n", .{ @intFromEnum(sig), sig });
            },
            else => try w.writeAll("[mc] killed by a signal; waiting for changes...\n"),
        },
        else => try w.writeAll("[mc] program ended; waiting for changes...\n"),
    }
    try w.flush();
}

/// Runs `child.wait` on its own thread, so the supervisor can poll files
/// and notice the exit without blocking.
const Waiter = struct {
    io: Io,
    child: *std.process.Child,
    /// The process id/handle, kept here because `wait` clears `child.id`.
    id: std.process.Child.Id,
    /// Windows: the child is in the job, so killing the job kills its tree.
    in_job: bool,
    done: std.atomic.Value(bool) = .init(false),
    term: ?std.process.Child.Term = null,

    fn run(w: *Waiter) void {
        w.term = w.child.wait(w.io) catch null;
        w.done.store(true, .release);
    }

    /// Kill the child if it is still running; the waiter thread reaps it.
    fn kill(w: *Waiter, job: *Job) void {
        if (w.done.load(.acquire)) return;
        if (builtin.os.tag == .windows) {
            if (w.in_job and job.terminate()) return;
            _ = windows.ntdll.NtTerminateProcess(w.id, @enumFromInt(1));
        } else {
            std.posix.kill(w.id, .KILL) catch {};
        }
    }
};

/// Run `argv` once with the terminal's stdio and return its exit code.
fn runOnce(io: Io, argv: []const []const u8) !u8 {
    var child = try std.process.spawn(io, .{ .argv = argv });
    return switch (try child.wait(io)) {
        .exited => |code| code,
        else => 1,
    };
}

// ---------------------------------------------------------------- what to watch

fn watchSpec(arena: std.mem.Allocator, io: Io, target: Target) !watch.Spec {
    return switch (target) {
        .file => |file| .{ .files = try includeClosure(arena, io, file) },
        .project => |root| .{ .project_root = root, .dirs = try outsideIncludeDirs(arena, io, root) },
    };
}

/// The source file named on the `mc run` command line.
fn sourceArg(args: []const [:0]const u8, io: Io) ?[]const u8 {
    for (args) |a| {
        if (std.mem.eql(u8, a, "--")) break;
        if (cli.isRunSourceArg(a, io)) return a;
    }
    return null;
}

/// `file` plus every file it reaches through `#include "..."`, resolved
/// next to the including file (system `<...>` headers are not watched).
/// Headers that do not exist yet are listed too, so creating one counts.
fn includeClosure(arena: std.mem.Allocator, io: Io, file: []const u8) ![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    try files.append(arena, file);
    var i: usize = 0;
    while (i < files.items.len and files.items.len < 1000) : (i += 1) {
        const path = files.items[i];
        const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 * 1024 * 1024)) catch continue;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const name = quotedInclude(line) orelse continue;
            const dir = std.fs.path.dirname(path) orelse ".";
            const resolved = try std.fs.path.resolve(arena, &.{ dir, name });
            for (files.items) |f| {
                if (std.mem.eql(u8, f, resolved)) break;
            } else try files.append(arena, resolved);
        }
    }
    return files.items;
}

/// The header name in a `#include "name"` line, or null.
pub fn quotedInclude(line: []const u8) ?[]const u8 {
    var rest = std.mem.trimStart(u8, line, " \t");
    if (rest.len == 0 or rest[0] != '#') return null;
    rest = std.mem.trimStart(u8, rest[1..], " \t");
    if (!std.mem.startsWith(u8, rest, "include")) return null;
    rest = std.mem.trimStart(u8, rest["include".len..], " \t");
    if (rest.len < 2 or rest[0] != '"') return null;
    const end = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return null;
    if (end == 1) return null;
    return rest[1..end];
}

/// `include_dirs` of `[build]` and every `[build.<output>]` that lie
/// outside the project root (the root itself is already walked).
fn outsideIncludeDirs(arena: std.mem.Allocator, io: Io, root: []const u8) ![]const []const u8 {
    const toml_path = try std.fs.path.join(arena, &.{ root, "mc.toml" });
    const src = Io.Dir.cwd().readFileAlloc(io, toml_path, arena, .unlimited) catch return &.{};
    var doc = toml_pkg.parse(src, arena) catch return &.{};
    defer doc.deinit();
    const build = doc.section("build") orelse return &.{};

    var sections: std.ArrayList(*const toml_pkg.Table) = .empty;
    try sections.append(arena, build);
    if (build.getArray("outputs")) |names| for (names) |name| {
        const child = doc.section(try std.fmt.allocPrint(arena, "build.{s}", .{name})) orelse continue;
        try sections.append(arena, child);
    };
    var dirs: std.ArrayList([]const u8) = .empty;
    for (sections.items) |sec| {
        const list = sec.getArray("include_dirs") orelse continue;
        for (list) |d| {
            const full = try std.fs.path.resolve(arena, &.{try cli.joinRelative(arena, root, d)});
            if (isUnder(full, root)) continue;
            for (dirs.items) |x| {
                if (std.mem.eql(u8, x, full)) break;
            } else try dirs.append(arena, full);
        }
    }
    return dirs.items;
}

/// Whether `path` is `root` or inside it (both resolved).
fn isUnder(path: []const u8, root: []const u8) bool {
    if (!std.mem.startsWith(u8, path, root)) return false;
    return path.len == root.len or std.fs.path.isSep(path[root.len]) or
        (root.len > 0 and std.fs.path.isSep(root[root.len - 1]));
}

// ---------------------------------------------------------------- stopping

var interrupted: std.atomic.Value(bool) = .init(false);

fn installInterruptHandler() void {
    if (builtin.os.tag == .windows) {
        _ = SetConsoleCtrlHandler(onConsoleCtrl, 1);
    } else {
        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = onSignal },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.INT, &act, null);
        std.posix.sigaction(.TERM, &act, null);
        std.posix.sigaction(.HUP, &act, null);
    }
}

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    interrupted.store(true, .release);
}

fn onConsoleCtrl(ctrl_type: windows.DWORD) callconv(.winapi) c_int {
    // CTRL_C_EVENT, CTRL_BREAK_EVENT: stop the watch. Closing the console,
    // logoff and shutdown end this process anyway; the job kills the child.
    if (ctrl_type == 0 or ctrl_type == 1) {
        interrupted.store(true, .release);
        return 1;
    }
    return 0;
}

/// Windows: a job object with JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE holding
/// the child (and anything it starts), so the whole tree dies with this
/// process and a restart kills it all at once. A no-op elsewhere.
const Job = struct {
    handle: ?windows.HANDLE,

    fn init() Job {
        if (builtin.os.tag != .windows) return .{ .handle = null };
        const h = CreateJobObjectW(null, null) orelse return .{ .handle = null };
        var info = std.mem.zeroes(JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (SetInformationJobObject(h, JobObjectExtendedLimitInformation, &info, @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION)) == 0) {
            windows.CloseHandle(h);
            return .{ .handle = null };
        }
        return .{ .handle = h };
    }

    fn deinit(job: *Job) void {
        if (builtin.os.tag != .windows) return;
        if (job.handle) |h| windows.CloseHandle(h);
    }

    /// Put a child in the job. False when that failed (no job, or the
    /// child already exited); the caller then kills just the one process.
    fn assign(job: *Job, id: std.process.Child.Id) bool {
        if (builtin.os.tag != .windows) return false;
        const h = job.handle orelse return false;
        return AssignProcessToJobObject(h, id) != 0;
    }

    /// Kill every process in the job; false when there is no job.
    fn terminate(job: *Job) bool {
        if (builtin.os.tag != .windows) return false;
        const h = job.handle orelse return false;
        return TerminateJobObject(h, 1) != 0;
    }
};

const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: u32 = 0x2000;
const JobObjectExtendedLimitInformation: c_int = 9;

const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
    PerProcessUserTimeLimit: i64,
    PerJobUserTimeLimit: i64,
    LimitFlags: u32,
    MinimumWorkingSetSize: usize,
    MaximumWorkingSetSize: usize,
    ActiveProcessLimit: u32,
    Affinity: usize,
    PriorityClass: u32,
    SchedulingClass: u32,
};

const IO_COUNTERS = extern struct {
    ReadOperationCount: u64,
    WriteOperationCount: u64,
    OtherOperationCount: u64,
    ReadTransferCount: u64,
    WriteTransferCount: u64,
    OtherTransferCount: u64,
};

const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
    BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION,
    IoInfo: IO_COUNTERS,
    ProcessMemoryLimit: usize,
    JobMemoryLimit: usize,
    PeakProcessMemoryUsed: usize,
    PeakJobMemoryUsed: usize,
};

extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn SetInformationJobObject(job: windows.HANDLE, class: c_int, info: *const anyopaque, len: u32) callconv(.winapi) c_int;
extern "kernel32" fn AssignProcessToJobObject(job: windows.HANDLE, process: windows.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn TerminateJobObject(job: windows.HANDLE, exit_code: u32) callconv(.winapi) c_int;
extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (windows.DWORD) callconv(.winapi) c_int, add: c_int) callconv(.winapi) c_int;

// ---------------------------------------------------------------- tests

test "stripWatchFlag removes --watch only before the program's arguments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try std.testing.expectEqual(@as(?[]const [:0]const u8, null), try stripWatchFlag(a, &.{ "app", "--", "--watch" }, null));
    try std.testing.expectEqual(@as(?[]const [:0]const u8, null), try stripWatchFlag(a, &.{ "main.c", "--watch" }, null));

    const project = (try stripWatchFlag(a, &.{ "--watch", "server", "--", "--watch", "x" }, null)).?;
    try std.testing.expectEqual(@as(usize, 4), project.len);
    try std.testing.expectEqualStrings("server", project[0]);
    try std.testing.expectEqualStrings("--watch", project[2]);

    const file = (try stripWatchFlag(a, &.{ "--watch", "main.c", "--watch" }, null)).?;
    try std.testing.expectEqual(@as(usize, 2), file.len);
    try std.testing.expectEqualStrings("main.c", file[0]);
    try std.testing.expectEqualStrings("--watch", file[1]);

    try std.testing.expectEqual(@as(usize, 0), (try stripWatchFlag(a, &.{"--watch"}, null)).?.len);
}

test "quotedInclude reads #include \"...\" lines only" {
    try std.testing.expectEqualStrings("util.h", quotedInclude("#include \"util.h\"").?);
    try std.testing.expectEqualStrings("../inc/a b.h", quotedInclude("  #  include\t\"../inc/a b.h\" // x").?);
    try std.testing.expectEqual(@as(?[]const u8, null), quotedInclude("#include <stdio.h>"));
    try std.testing.expectEqual(@as(?[]const u8, null), quotedInclude("// #include \"x.h\""));
    try std.testing.expectEqual(@as(?[]const u8, null), quotedInclude("#include \"\""));
    try std.testing.expectEqual(@as(?[]const u8, null), quotedInclude("#define X \"y.h\""));
}

test "isUnder compares whole path components" {
    const sep = std.fs.path.sep_str;
    try std.testing.expect(isUnder("p" ++ sep ++ "inc", "p"));
    try std.testing.expect(isUnder("p", "p"));
    try std.testing.expect(!isUnder("p2" ++ sep ++ "inc", "p"));
    try std.testing.expect(!isUnder("q", "p"));
}

test "includeClosure follows quoted includes transitively" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "inc");
    try tmp.dir.writeFile(io, .{ .sub_path = "main.c", .data = "#include <stdio.h>\n#include \"inc/a.h\"\n#include \"missing.h\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "inc/a.h", .data = "#include \"b.h\"\n#include \"../inc/a.h\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "inc/b.h", .data = "" });

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    const main_c = try std.fs.path.join(a, &.{ root, "main.c" });
    const files = try includeClosure(a, io, main_c);
    try std.testing.expectEqual(@as(usize, 4), files.len);
    try std.testing.expectEqualStrings(main_c, files[0]);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ root, "inc", "a.h" }), files[1]);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ root, "missing.h" }), files[2]);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ root, "inc", "b.h" }), files[3]);
}
