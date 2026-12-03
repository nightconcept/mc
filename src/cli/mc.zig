const std = @import("std");
const stdio = @import("stdio");
const builtin = @import("builtin");
const Io = std.Io;

const fmt_pkg = @import("fmt");
const lint_pkg = @import("lint");
const lsp_pkg = @import("lsp");
const runtime_pkg = @import("runtime");
const toml_pkg = @import("toml");
const packages_pkg = @import("packages");
const test_cmd = @import("test_cmd.zig");
const run_watch = @import("run_watch.zig");
const watch = @import("watch.zig");
const help = @import("help.zig");

extern fn tcc_main(argc: c_int, argv: [*c][*c]u8) c_int;

const runtime_archive = runtime_pkg.archive;
const tcc_version = std.mem.trim(u8, runtime_pkg.version, " \r\n");
/// mc's own version: build.zig.zon's `.version`, stamped by scripts/build.py.
const mc_version = std.mem.trim(u8, runtime_pkg.mc_version, " \r\n");

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        std.debug.print("mc: {s}\n", .{@errorName(err)});
        return 1;
    };
}

fn run(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const io = init.io;

    // `mc`, `mc help [command]`, `mc -h|--help [command]`.
    if (args.len == 1) return help.printTop(io, mc_version);
    if (eql(args[1], "help") or help.isHelpFlag(args[1])) return helpCommand(arena, io, init.environ_map, args);

    if (args.len == 2 and (eql(args[1], "--version") or eql(args[1], "-V"))) {
        var buffer: [128]u8 = undefined;
        var stdout = stdio.stdout(io, &buffer);
        try stdout.interface.print("mc {s} (tcc {s})\n", .{ mc_version, tcc_version });
        try stdout.interface.flush();
        return 0;
    }

    const sub = args[1];
    const rest = args[2..];

    if (help.find(sub)) |cmd| {
        if (!cmd.passthrough and wantsCommandHelp(sub, rest, io)) return help.printCommand(io, cmd);
    } else if (!isRunTarget(sub, io)) {
        return help.unknownCommand(io, sub);
    }

    if (eql(sub, "fmt")) {
        if (unknownFlag(rest, &.{ "--check", "--stdout" })) |a| return help.usageError(io, "fmt", "unknown flag '{s}'", .{a});
        const project_root = try findProjectRoot(io, arena);
        return fmt_pkg.run(.{
            .args = rest,
            .project_root = project_root,
            .allocator = arena,
            .io = io,
            .environ_map = init.environ_map,
        });
    }

    if (eql(sub, "lsp")) {
        for (rest) |a| {
            if (eql(a, "--stdio")) continue; // stdio is the only transport
            if (isFlag(a)) return help.usageError(io, "lsp", "unknown flag '{s}'", .{a});
            return help.usageError(io, "lsp", "unexpected argument '{s}'", .{a});
        }
        const cache = try prepareRuntime(arena, io, init.environ_map);
        return lsp_pkg.run(io, init.environ_map, .{ .runtime_dir = cache });
    }

    if (eql(sub, "init")) {
        if (rest.len > 0) {
            if (!eql(rest[0], "--package")) {
                if (isFlag(rest[0])) return help.usageError(io, "init", "unknown flag '{s}'", .{rest[0]});
                return help.usageError(io, "init", "unexpected argument '{s}'", .{rest[0]});
            }
            if (rest.len < 2) return help.usageError(io, "init", "--package needs the package's Git URL", .{});
            if (rest.len > 2) return help.usageError(io, "init", "unexpected argument '{s}'", .{rest[2]});
            if (!isGitUrl(rest[1])) return badGitUrl(io, "init", rest[1]);
        }
        return runInit(io, arena, rest);
    }

    if (eql(sub, "add")) {
        if (unknownFlag(rest, &.{})) |a| return help.usageError(io, "add", "unknown flag '{s}'", .{a});
        if (rest.len == 0) return help.usageError(io, "add", "missing the Git URL of the package to add", .{});
        if (rest.len > 1) return help.usageError(io, "add", "expected one Git URL, got {d} arguments", .{rest.len});
        if (!isGitUrl(rest[0])) return badGitUrl(io, "add", rest[0]);
        const root = (try requireManifest(io, arena, "add")) orelse return 1;
        packages_pkg.add(io, arena, init.environ_map, root, rest[0]) catch |err| {
            return packageError(io, "mc add", err);
        };
        return 0;
    }

    if (eql(sub, "update")) {
        if (unknownFlag(rest, &.{})) |a| return help.usageError(io, "update", "unknown flag '{s}'", .{a});
        for (rest) |url| if (!isGitUrl(url)) return badGitUrl(io, "update", url);
        const root = (try requireManifest(io, arena, "update")) orelse return 1;
        packages_pkg.update(io, arena, init.environ_map, root, rest) catch |err| {
            // The URLs are well-formed (checked above), so one is not declared.
            if (err == error.InvalidDependencyUrl) {
                return commandError(io, "mc update: every URL must be one of mc.toml's dependencies\n");
            }
            return packageError(io, "mc update", err);
        };
        return 0;
    }

    if (eql(sub, "test")) {
        return test_cmd.run(arena, io, init.environ_map, rest);
    }

    if (eql(sub, "lint")) {
        if (unknownFlag(rest, &.{ "--syntax-only", "--list-checks", "--fix" })) |a| return help.usageError(io, "lint", "unknown flag '{s}'", .{a});
        var syntax_only = false;
        var list_checks = false;
        var fix = false;
        var files: std.ArrayList([]const u8) = .empty;
        for (rest) |arg| {
            if (eql(arg, "--syntax-only")) {
                syntax_only = true;
            } else if (eql(arg, "--list-checks")) {
                list_checks = true;
            } else if (eql(arg, "--fix")) {
                fix = true;
            } else {
                try files.append(arena, arg);
            }
        }
        const project_root = try findProjectRoot(io, arena);
        if (list_checks) {
            if (fix) return help.usageError(io, "lint", "--fix and --list-checks can't be combined", .{});
            if (files.items.len > 1) return help.usageError(io, "lint", "--list-checks takes at most one file", .{});
            return lint_pkg.listChecks(io, arena, project_root, if (files.items.len == 1) files.items[0] else null);
        }
        const project = try lintProject(arena, io, init.environ_map, project_root);
        if (files.items.len == 0) {
            // The project's own sources: build sources, tests and headers.
            if (project == null) {
                _ = try requireManifest(io, arena, "lint");
                return 1;
            }
            try lintProjectFiles(arena, io, project_root, &files);
            if (files.items.len == 0) return commandError(io, "mc lint: the project has no C sources\n");
        }

        const cache = try prepareRuntime(arena, io, init.environ_map);
        var compiler: LintCompiler = .{ .opts = .{
            .runtime_dir = cache,
            .include_dirs = if (project) |p| p.include_dirs else &.{},
            .defines = if (project) |p| p.defines else &.{},
            .io = io,
            .warn_all = true,
        } };
        return lint_pkg.run(.{
            .files = files.items,
            .project_root = project_root,
            .allocator = arena,
            .io = io,
            .environ_map = init.environ_map,
            .compiler = .{ .ctx = &compiler, .compile = LintCompiler.compile },
            .syntax_only = syntax_only,
            .fix = fix,
            .compile_db = if (lint_pkg.engineFromEnv(init.environ_map) == .clang_tidy)
                try lintCompileDb(arena, io, init.environ_map, project_root, files.items)
            else
                null,
        });
    }

    if (eql(sub, "build")) {
        const locked = for (rest) |a| {
            if (eql(a, "--locked")) break true;
        } else false;
        if (rest.len == 0 or (rest.len == 1 and locked)) {
            const cache = try prepareRuntime(arena, io, init.environ_map);
            return projectBuild(arena, io, cache, init.environ_map, locked);
        }
        // Raw tcc mode compiles the files given; there is no lock to check.
        if (locked) return help.usageError(io, "build", "--locked takes no other arguments", .{});
    }

    if (eql(sub, "run")) {
        if (try run_watch.stripWatchFlag(arena, rest, io)) |watch_args| {
            return run_watch.run(arena, io, watch_args);
        }
        const mode = parseRunArgs(rest, io) catch return runUsageError(io, rest);
        switch (mode) {
            .file => {},
            .project => |opts| {
                const cache = try prepareRuntime(arena, io, init.environ_map);
                return projectRun(arena, io, cache, init.environ_map, opts);
            },
        }
    }

    const cache = try prepareRuntime(arena, io, init.environ_map);
    const routed = try route(arena, cache, args[1..]);
    var argv = try arena.alloc([*c]u8, routed.len + 1);
    argv[0] = @constCast(args[0].ptr);
    for (routed, 1..) |arg, i| argv[i] = @constCast(arg.ptr);
    const rc = tcc_main(@intCast(argv.len), argv.ptr);
    // `mc file.c` / `mc run file.c` (not raw `mc tcc`): the file follows `-run`.
    const raw = eql(args[1], "tcc") or eql(args[1], "build");
    if (rc != 0 and !raw) for (routed[0..routed.len -| 1], 1..) |arg, next| if (eql(arg, "-run")) {
        const file = routed[next];
        try threadLocalHint(arena, io, "mc run", &.{file}, try std.fmt.allocPrint(arena, "mc build {s}", .{file}));
        break;
    };
    return exitCode(rc);
}

/// `mc help [command]` and `mc -h|--help [command]`.
fn helpCommand(arena: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, args: []const [:0]const u8) !u8 {
    const rest = args[2..];
    if (rest.len == 0) return help.printTop(io, mc_version);
    if (rest.len > 1) return help.usageError(io, "", "'{s}' takes one command name", .{args[1]});
    const cmd = help.find(rest[0]) orelse {
        var buffer: [512]u8 = undefined;
        var stderr = stdio.stderr(io, &buffer);
        try help.writeUnknownCommand(&stderr.interface, "help", rest[0]);
        try stderr.interface.flush();
        return help.usage_exit;
    };
    if (!cmd.passthrough) return help.printCommand(io, cmd);
    // `mc help tcc` is `mc tcc --help`: tcc's own option list.
    const cache = try prepareRuntime(arena, io, env);
    return exitCode(try callTcc(arena, try route(arena, cache, &.{ "tcc", "--help" })));
}

/// Whether `mc <sub> <rest>` asks for the command's help: `-h`/`--help`
/// before `--`, and for `mc run` before the source file too, since what
/// follows the file is the program's.
fn wantsCommandHelp(sub: []const u8, rest: []const [:0]const u8, io: Io) bool {
    for (rest) |a| {
        if (eql(a, "--")) return false;
        if (eql(sub, "run") and isRunSourceArg(a, io)) return false;
        if (help.isHelpFlag(a)) return true;
    }
    return false;
}

/// Whether `mc <arg>` (not a command) is the `mc file.c` shorthand: a flag
/// for tcc, a path, a name with an extension, or an existing file. Any other
/// bare word is a mistyped command.
pub fn isRunTarget(arg: []const u8, io: ?Io) bool {
    if (arg.len == 0) return false;
    if (arg[0] == '-') return true;
    if (std.mem.indexOfAny(u8, arg, "./\\") != null) return true;
    if (io) |i| return isFile(i, arg);
    return false;
}

fn isFlag(arg: []const u8) bool {
    return arg.len > 1 and arg[0] == '-';
}

/// The first flag in `args` that is not in `allowed`.
pub fn unknownFlag(args: []const [:0]const u8, allowed: []const []const u8) ?[]const u8 {
    for (args) |a| {
        if (!isFlag(a)) continue;
        for (allowed) |ok| {
            if (eql(a, ok)) break;
        } else return a;
    }
    return null;
}

fn isGitUrl(url: []const u8) bool {
    packages_pkg.validateUrl(url) catch return false;
    return true;
}

fn badGitUrl(io: Io, cmd: []const u8, url: []const u8) !u8 {
    return help.usageError(io, cmd, "'{s}' is not a Git URL (expected https://, ssh://, file://, or git@...)", .{url});
}

/// The root of the mc.toml project around cwd, or null after saying there
/// is none.
fn requireManifest(io: Io, arena: std.mem.Allocator, cmd: []const u8) !?[]const u8 {
    const root = try findProjectRoot(io, arena);
    const toml_path = try std.fs.path.join(arena, &.{ root, "mc.toml" });
    if (fmt_pkg.fileExists(io, toml_path)) return root;
    var buffer: [256]u8 = undefined;
    var stderr = stdio.stderr(io, &buffer);
    try stderr.interface.print("mc {s}: no mc.toml found in this directory or its parents\nRun `mc init` to create one.\n", .{cmd});
    try stderr.interface.flush();
    return null;
}

/// The usage error for `mc run` arguments that `parseRunArgs` rejected.
pub fn runUsageError(io: Io, args: []const [:0]const u8) !u8 {
    var output = false;
    for (args) |a| {
        if (eql(a, "--")) break;
        if (eql(a, "--locked")) continue;
        if (a.len == 0 or a[0] == '-') return help.usageError(io, "run", "unknown flag '{s}'", .{a});
        if (output) return help.usageError(io, "run", "unexpected argument '{s}' (program arguments go after --)", .{a});
        output = true;
    }
    return help.usageError(io, "run", "invalid arguments", .{});
}

/// A process exit status from tcc's return value: the JIT-run program's own
/// exit code, or tcc's (1 on compile errors, -1 on a link failure).
fn exitCode(rc: c_int) u8 {
    return @truncate(@as(c_uint, @bitCast(rc)));
}

/// How `mc run` was invoked.
pub const RunMode = union(enum) {
    /// `mc run file.c ...`: the single-file path through `route()`.
    file,
    /// `mc run [--locked] [output] [-- args...]`: build the mc.toml project in
    /// memory and run it.
    project: ProjectRunOptions,
};

pub const ProjectRunOptions = struct {
    /// One of `build.outputs`; needed only when there are several.
    output: ?[]const u8 = null,
    locked: bool = false,
    /// Everything after `--`, passed to the program.
    program_args: []const [:0]const u8 = &.{},
};

/// Split `mc run` arguments into single-file and project mode. Any argument
/// before `--` that ends in `.c` or names an existing file selects
/// single-file mode, exactly as before project mode existed; otherwise the
/// project's output name (optional), `--locked`, and `-- args...` are read.
/// `io` is null in unit tests, which then skip the existence check.
pub fn parseRunArgs(args: []const [:0]const u8, io: ?Io) error{Usage}!RunMode {
    for (args) |a| {
        if (eql(a, "--")) break;
        if (isRunSourceArg(a, io)) return .file;
    }
    var opts: ProjectRunOptions = .{};
    for (args, 0..) |a, i| {
        if (eql(a, "--")) {
            opts.program_args = args[i + 1 ..];
            break;
        } else if (eql(a, "--locked")) {
            opts.locked = true;
        } else if (a.len == 0 or a[0] == '-' or opts.output != null) {
            return error.Usage;
        } else {
            opts.output = a;
        }
    }
    return .{ .project = opts };
}

/// Whether an `mc run` argument names the source file of single-file mode:
/// it ends in `.c` or names an existing file. `io` null skips the check.
pub fn isRunSourceArg(a: []const u8, io: ?Io) bool {
    if (std.mem.endsWith(u8, a, ".c")) return true;
    if (io) |i| if (a.len > 0 and a[0] != '-' and isFile(i, a)) return true;
    return false;
}

fn isFile(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

fn route(arena: std.mem.Allocator, cache: []const u8, args: []const [:0]const u8) ![]const [:0]const u8 {
    var out: std.ArrayList([:0]const u8) = .empty;
    try out.append(arena, try std.fmt.allocPrintSentinel(arena, "-B{s}", .{cache}, 0));

    if (eql(args[0], "tcc") or eql(args[0], "build")) {
        try out.appendSlice(arena, args[1..]);
    } else {
        const start: usize = if (eql(args[0], "run")) 1 else 0;
        var delimiter = true;
        if (args[start..].len == 0) return error.MissingSourceFile;
        try out.append(arena, "-run");
        try out.append(arena, args[start]);
        for (args[start + 1 ..]) |arg| {
            if (delimiter and eql(arg, "--")) {
                delimiter = false;
                continue;
            }
            try out.append(arena, arg);
        }
    }
    return out.toOwnedSlice(arena);
}

/// Join `base` with a `mc.toml`-supplied relative path, which always uses
/// `/` regardless of host OS (TOML convention) — split on `/` first so each
/// segment joins with the native separator instead of becoming one literal
/// component (which would silently mismatch a native-path built elsewhere,
/// e.g. by a directory walker, on Windows).
pub fn joinRelative(arena: std.mem.Allocator, base: []const u8, rel: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.append(arena, base);
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |part| {
        if (part.len == 0) continue;
        try parts.append(arena, part);
    }
    return std.fs.path.join(arena, parts.items);
}

/// A `[build]` view that checks a named child section (`[build.<name>]`)
/// before falling back to the top-level `[build]` table, so a multi-output
/// project can share `defines`/`include_dirs` across outputs
/// while overriding `sources`/`main`/`target` per output.
pub const BuildView = struct {
    child: ?*const toml_pkg.Table,
    parent: ?*const toml_pkg.Table,

    pub fn getString(self: BuildView, key: []const u8) ?[]const u8 {
        if (self.child) |c| if (c.getString(key)) |v| return v;
        if (self.parent) |p| if (p.getString(key)) |v| return v;
        return null;
    }

    pub fn getArray(self: BuildView, key: []const u8) ?[]const []const u8 {
        if (self.child) |c| if (c.getArray(key)) |v| return v;
        if (self.parent) |p| if (p.getArray(key)) |v| return v;
        return null;
    }
};

/// A loaded application manifest (`mc.toml` plus its locked dependency
/// graph), shared by project-mode `mc build` and `mc run`.
const Project = struct {
    root: []const u8,
    doc: toml_pkg.Document,
    name: []const u8,
    graph: packages_pkg.ResolvedGraph,

    fn buildSection(self: *const Project) ?*const toml_pkg.Table {
        return self.doc.section("build");
    }

    /// `build.outputs`, if the project declares several binaries.
    fn outputs(self: *const Project) ?[]const []const u8 {
        const b = self.buildSection() orelse return null;
        return b.getArray("outputs");
    }

    /// The `[build]` view for one output (`[build.<name>]` over `[build]`),
    /// or `[build]` itself when `output` is null.
    fn view(self: *const Project, arena: std.mem.Allocator, output: ?[]const u8) !BuildView {
        const name = output orelse return .{ .child = self.buildSection(), .parent = null };
        const child_name = try std.fmt.allocPrint(arena, "build.{s}", .{name});
        return .{ .child = self.doc.section(child_name), .parent = self.buildSection() };
    }

    fn deinit(self: *Project, arena: std.mem.Allocator) void {
        self.graph.deinit(arena);
        self.doc.deinit();
    }
};

/// Read `mc.toml` (found by walking up from cwd) as an application and
/// resolve its locked dependencies. Prints why and returns null when it
/// cannot be built: no manifest, a parse error, a package, or a lock problem.
fn loadApplication(
    arena: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    stderr: *Io.Writer,
    cmd: []const u8,
    no_manifest_hint: []const u8,
    locked: bool,
) !?Project {
    const project_root = try findProjectRoot(io, arena);
    const toml_path = try std.fs.path.join(arena, &.{ project_root, "mc.toml" });
    if (!fmt_pkg.fileExists(io, toml_path)) {
        try stderr.print("{s}: no mc.toml found in this directory or its parents\n{s}", .{ cmd, no_manifest_hint });
        try stderr.flush();
        return null;
    }

    const toml_src = try Io.Dir.cwd().readFileAlloc(io, toml_path, arena, .unlimited);
    var doc = toml_pkg.parse(toml_src, arena) catch {
        try stderr.print("{s}: failed to parse mc.toml\n", .{cmd});
        try stderr.flush();
        return null;
    };

    const project_sec = doc.section("project");
    const name = if (project_sec) |p| p.getString("name") orelse "a" else "a";
    const kind = packages_pkg.projectKind(&doc) catch {
        doc.deinit();
        try stderr.print("{s}: invalid project.kind (expected application or package)\n", .{cmd});
        try stderr.flush();
        return null;
    };
    if (kind == .package) {
        doc.deinit();
        try stderr.print("{s}: packages are built by a consuming application\n", .{cmd});
        try stderr.flush();
        return null;
    }
    const graph = packages_pkg.resolveLockedGraph(io, arena, env, project_root, locked) catch |err| {
        doc.deinit();
        _ = try packageError(io, cmd, err);
        return null;
    };
    return .{ .root = project_root, .doc = doc, .name = name, .graph = graph };
}

/// `mc build` with no args: read mc.toml's [project]/[build] sections,
/// resolve `sources` (default `src/**/*.c`), and compile to `target`
/// (default `bin/<name>[.exe]`) via the embedded tcc.
fn projectBuild(arena: std.mem.Allocator, io: Io, cache: []const u8, env: *const std.process.Environ.Map, locked: bool) !u8 {
    var stderr_buf: [1024]u8 = undefined;
    var stderr = stdio.stderr(io, &stderr_buf);
    const err_w = &stderr.interface;

    var project = (try loadApplication(
        arena,
        io,
        env,
        err_w,
        "mc build",
        "Run `mc init` to scaffold one, or pass file(s) directly: mc build file.c -o out\n",
        locked,
    )) orelse return 1;
    defer project.deinit(arena);

    // build.outputs turns one mc.toml into N child builds ([build.<name>]
    // per entry), each inheriting shared keys (defines, include_dirs, ...)
    // from [build] but resolving sources/main/target from its own section
    // first. Without build.outputs, [build] itself is the single build.
    if (project.outputs()) |names| {
        if (names.len == 0) {
            try err_w.writeAll("mc build: build.outputs is empty in mc.toml\n");
            try err_w.flush();
            return 1;
        }
        for (names) |out_name| {
            const rc = try buildOne(arena, io, cache, err_w, &project, try project.view(arena, out_name), out_name);
            if (rc != 0) return rc;
        }
        return 0;
    }

    return try buildOne(arena, io, cache, err_w, &project, try project.view(arena, null), project.name);
}

/// Runs one resolve-sources/find-main/link-target build (either the sole
/// `[build]` in a project, or one `[build.<name>]` of a multi-output one).
/// `default_name` names the binary when `target` isn't set: the project
/// name for a single build, the output name for a multi-output one.
fn buildOne(
    arena: std.mem.Allocator,
    io: Io,
    cache: []const u8,
    stderr: *Io.Writer,
    project: *const Project,
    view: BuildView,
    default_name: []const u8,
) !u8 {
    var tcc_argv = (try compileArgs(arena, io, cache, stderr, "mc build", project, view)) orelse return 1;

    const target_rel = try targetRel(arena, view, default_name);
    const target_path = try joinRelative(arena, project.root, target_rel);
    if (std.fs.path.dirname(target_path)) |target_dir| {
        try Io.Dir.createDirPath(.cwd(), io, target_dir);
    }
    try tcc_argv.append(arena, "-o");
    try tcc_argv.append(arena, try arena.dupeZ(u8, target_path));

    const rc = try callTcc(arena, tcc_argv.items);
    if (rc == 0) {
        var stdout_buf: [512]u8 = undefined;
        var stdout = stdio.stdout(io, &stdout_buf);
        try stdout.interface.print("Built {s}\n", .{target_rel});
        try stdout.interface.flush();
    }
    return exitCode(rc);
}

/// `build.target`, or `bin/<default_name>[.exe]`, relative to the root.
fn targetRel(arena: std.mem.Allocator, view: BuildView, default_name: []const u8) ![]const u8 {
    if (view.getString("target")) |t| return t;
    const exe_suffix = if (builtin.os.tag == .windows) ".exe" else "";
    return std.fmt.allocPrint(arena, "bin/{s}{s}", .{ default_name, exe_suffix });
}

/// Run the embedded tcc driver in-process with `args` (argv[0] is added).
fn callTcc(arena: std.mem.Allocator, args: []const [:0]const u8) !c_int {
    var argv_buf = try arena.alloc([*c]u8, args.len + 1);
    argv_buf[0] = @constCast("mc");
    for (args, 1..) |arg, i| argv_buf[i] = @constCast(arg.ptr);
    return tcc_main(@intCast(argv_buf.len), argv_buf.ptr);
}

/// The tcc arguments every project-mode compile of one output shares:
/// `-B<cache>`, `-I`/`-D`/`-L` flags, dependency then application sources,
/// and `-l` libs, in that order. Checks that exactly one file defines
/// `main()` (unless `build.main` names it). Prints why and returns null when
/// the output cannot be compiled. `mc build` appends `-o <target>`; `mc run`
/// appends `-run`.
fn compileArgs(
    arena: std.mem.Allocator,
    io: Io,
    cache: []const u8,
    stderr: *Io.Writer,
    cmd: []const u8,
    project: *const Project,
    view: BuildView,
) !?std.ArrayList([:0]const u8) {
    const project_root = project.root;
    var sources: std.ArrayList([]const u8) = .empty;
    try collectSources(arena, io, project_root, view, &sources);
    // Link source packages before application files. Package manifests are
    // checked by the resolver, so the application still owns the one main().
    try sources.insertSlice(arena, 0, project.graph.sources);

    if (sources.items.len == 0) {
        try stderr.print(
            "{s}: no source files found (checked build.sources in mc.toml, default src/**/*.c)\n",
            .{cmd},
        );
        try stderr.flush();
        return null;
    }

    // build.main is an explicit override for which file owns main() — skips
    // the auto-detection guard below entirely (convention over
    // configuration: the common case needs no [build] section at all, but
    // an ambiguous source tree can name the file that decides it).
    const explicit_main = view.getString("main");
    if (explicit_main) |m| {
        const full = try joinRelative(arena, project_root, m);
        var already = false;
        for (sources.items) |s| {
            if (std.mem.eql(u8, s, full)) {
                already = true;
                break;
            }
        }
        if (!already) try sources.append(arena, full);
    } else {
        // Multiple main()s across the resolved source set can't link into
        // one binary; point the user at build.sources/build.main rather
        // than letting tcc's linker error speak for itself.
        var main_files: std.ArrayList([]const u8) = .empty;
        for (sources.items) |s| {
            if (try countMainDefs(io, s, arena) > 0) try main_files.append(arena, s);
        }
        if (main_files.items.len > 1) {
            try stderr.print(
                "{s}: multiple files define main() - narrow build.sources or set build.main in mc.toml:\n",
                .{cmd},
            );
            for (main_files.items) |f| try stderr.print("  {s}\n", .{f});
            try stderr.flush();
            return null;
        }
        if (main_files.items.len == 0) {
            try stderr.print("{s}: no file defines main() among resolved sources\n", .{cmd});
            try stderr.flush();
            return null;
        }
    }

    var tcc_argv: std.ArrayList([:0]const u8) = .empty;
    try tcc_argv.append(arena, try std.fmt.allocPrintSentinel(arena, "-B{s}", .{cache}, 0));
    try appendCompileFlags(arena, io, project_root, view, project.graph.include_dirs, &tcc_argv);
    for (sources.items) |s| try tcc_argv.append(arena, try arena.dupeZ(u8, s));
    try appendLibs(arena, view, &tcc_argv);
    return tcc_argv;
}

/// Which `[build]` view `mc run` runs: null for a single-binary project
/// (`[build]` itself), else one of `build.outputs`. `requested` is the
/// output named on the command line, if any.
pub fn pickRunOutput(
    outputs: ?[]const []const u8,
    requested: ?[]const u8,
) error{ AmbiguousOutput, UnknownOutput, NoOutputs }!?[]const u8 {
    const names = outputs orelse {
        if (requested != null) return error.UnknownOutput;
        return null;
    };
    if (names.len == 0) return error.NoOutputs;
    if (requested) |r| {
        for (names) |n| if (eql(n, r)) return n;
        return error.UnknownOutput;
    }
    if (names.len == 1) return names[0];
    return error.AmbiguousOutput;
}

/// `mc run` in a project: compile one output exactly as project-mode
/// `mc build` would, but JIT-run it in memory (tcc `-run`) instead of
/// writing a binary. tcc runs the program inside this process, so it shares
/// the terminal's stdin/stdout/stderr, and its exit code is returned.
fn projectRun(
    arena: std.mem.Allocator,
    io: Io,
    cache: []const u8,
    env: *const std.process.Environ.Map,
    opts: ProjectRunOptions,
) !u8 {
    var stderr_buf: [1024]u8 = undefined;
    var stderr = stdio.stderr(io, &stderr_buf);
    const err_w = &stderr.interface;

    var project = (try loadApplication(
        arena,
        io,
        env,
        err_w,
        "mc run",
        "Run `mc init` to scaffold one, or pass a file directly: mc run file.c\n",
        opts.locked,
    )) orelse return 1;
    defer project.deinit(arena);

    const outputs = project.outputs();
    const output = pickRunOutput(outputs, opts.output) catch |err| {
        switch (err) {
            error.NoOutputs => try err_w.writeAll("mc run: build.outputs is empty in mc.toml\n"),
            error.UnknownOutput => if (outputs == null)
                try err_w.print("mc run: unknown output '{s}' (mc.toml has no build.outputs)\n", .{opts.output.?})
            else
                try err_w.print("mc run: unknown output '{s}'; build.outputs has:\n", .{opts.output.?}),
            error.AmbiguousOutput => try err_w.writeAll("mc run: this project has several outputs; pick one with `mc run <output>`:\n"),
        }
        if (outputs) |names| for (names) |n| try err_w.print("  {s}\n", .{n});
        try err_w.flush();
        return 1;
    };
    const view = try project.view(arena, output);

    var tcc_argv = (try compileArgs(arena, io, cache, err_w, "mc run", &project, view)) orelse return 1;

    // tcc's `-run <file>` ends its own options and hands the rest of argv to
    // the program, with <file> as argv[0]. Every project source and `-l` lib
    // must come before it (a static library only resolves symbols referenced
    // by the files ahead of it), so the file after `-run` is an empty stub
    // named like the binary `mc build` would write: argv[0] ends in `app.exe`.
    const binary = std.fs.path.basename(try targetRel(arena, view, output orelse project.name));
    try tcc_argv.appendSlice(arena, &.{ "-xc", "-run", try runStub(arena, io, cache, binary) });
    try tcc_argv.appendSlice(arena, opts.program_args);

    if (try resolveLibDirs(arena, io, project.root, view)) |dirs| try addDllSearchDirs(arena, env, dirs);

    const rc = try callTcc(arena, tcc_argv.items);
    if (rc != 0) {
        var sources: std.ArrayList([]const u8) = .empty;
        for (tcc_argv.items) |a| if (std.mem.endsWith(u8, a, ".c")) try sources.append(arena, a);
        try threadLocalHint(arena, io, "mc run", sources.items, "mc build");
    }
    return exitCode(rc);
}

/// After a failed `mc run`: tcc's `-run` refuses to load a program with
/// thread-local storage ("thread-local storage not supported with -run"),
/// which doesn't say what to do instead. tcc prints straight to the
/// terminal, so mc can't see that message; when one of `sources` defines a
/// thread-local variable, it adds a note pointing at `build_cmd`.
fn threadLocalHint(arena: std.mem.Allocator, io: Io, cmd: []const u8, sources: []const []const u8, build_cmd: []const u8) !void {
    // On macOS tcc refuses thread-local variables at compile time (no Mach-O
    // TLV support yet), and `mc build` fails the same way: no note to give.
    if (builtin.os.tag == .macos) return;
    for (sources) |path| {
        const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20)) catch continue;
        if (!try definesThreadLocal(arena, text)) continue;
        var buf: [256]u8 = undefined;
        var stderr = stdio.stderr(io, &buf);
        try stderr.interface.print("{s}: note: thread-local variables can't run in memory (tcc -run); build with `{s}` and run the binary\n", .{ cmd, build_cmd });
        try stderr.interface.flush();
        return;
    }
}

/// Whether C source `text` defines a thread-local variable:
/// `_Thread_local`, `thread_local` or `__thread` in a declaration without
/// `extern` (comments, strings and preprocessor lines don't count).
pub fn definesThreadLocal(arena: std.mem.Allocator, text: []const u8) !bool {
    const ctoken = lsp_pkg.ctoken;
    const toks = (try ctoken.tokenize(arena, text)).tokens;
    var stmt: usize = 0; // first token of the current statement
    for (toks, 0..) |t, k| {
        if (t.isPunct(text, ';') or t.isPunct(text, '{') or t.isPunct(text, '}')) {
            stmt = k + 1;
            continue;
        }
        if (t.kind != .identifier) continue;
        const w = t.text(text);
        if (!eql(w, "_Thread_local") and !eql(w, "thread_local") and !eql(w, "__thread")) continue;
        const is_extern = for (toks[stmt..]) |u| {
            if (u.isPunct(text, ';') or u.isPunct(text, '{')) break false;
            if (u.is(text, .identifier, "extern")) break true;
        } else false;
        if (!is_extern) return true;
    }
    return false;
}

/// An empty C file in the runtime cache, `<cache>/run/<name>`, that `mc run`
/// passes to tcc's `-run` so the program's argv[0] is its binary's name.
fn runStub(arena: std.mem.Allocator, io: Io, cache: []const u8, name: []const u8) ![:0]const u8 {
    const dir = try std.fs.path.join(arena, &.{ cache, "run" });
    try Io.Dir.createDirPath(.cwd(), io, dir);
    const path = try std.fs.path.joinZ(arena, &.{ dir, name });
    if (!fmt_pkg.fileExists(io, path)) {
        Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "", .flags = .{ .exclusive = true } }) catch |err| switch (err) {
            error.PathAlreadyExists => {}, // a concurrent `mc run` made it
            else => |e| return e,
        };
    }
    return path;
}

/// Make a project's vendored shared libraries loadable by a program that
/// tcc runs in this process. On Windows, tcc's `-run` loads each DLL with
/// `LoadLibrary("<name>.dll")`, which searches PATH, so the lib dirs go in
/// front of it (the program and anything it spawns inherit that). On
/// Linux/macOS, tcc `dlopen`s each `-l` library by the full path it found
/// in a `-L` dir, so nothing is needed; see docs/run.md for the limits.
fn addDllSearchDirs(arena: std.mem.Allocator, env: *const std.process.Environ.Map, dirs: []const []const u8) !void {
    if (builtin.os.tag != .windows or dirs.len == 0) return;
    const path = try dllSearchPath(arena, env, dirs);
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(arena, path);
    _ = SetEnvironmentVariableW(std.unicode.wtf8ToWtf16LeStringLiteral("PATH"), wide.ptr);
}

/// `dirs` in front of the current PATH, `;`-separated (Windows).
pub fn dllSearchPath(arena: std.mem.Allocator, env: *const std.process.Environ.Map, dirs: []const []const u8) ![]const u8 {
    var path: std.ArrayList(u8) = .empty;
    for (dirs) |d| {
        try path.appendSlice(arena, d);
        try path.append(arena, ';');
    }
    try path.appendSlice(arena, env.get("PATH") orelse "");
    return path.items;
}

extern "kernel32" fn SetEnvironmentVariableW(name: [*:0]const u16, value: ?[*:0]const u16) callconv(.winapi) c_int;

/// `mc lint`'s compile pass: the file through libtcc with `-Wall` and the
/// project's flags (the language server's diagnostics code), as
/// `clang-diagnostic-*` findings. Warnings from included headers are left
/// out: each file reports its own.
const LintCompiler = struct {
    opts: lsp_pkg.diagnostics.CompileOptions,

    fn compile(ctx: *anyopaque, arena: std.mem.Allocator, path: []const u8, text: []const u8) anyerror!lint_pkg.Compiled {
        const self: *LintCompiler = @ptrCast(@alignCast(ctx));
        // `check` also probes which preprocessor branches are taken, so the
        // native checks skip inactive code as clang-tidy does.
        const result = try lsp_pkg.diagnostics.check(arena, self.opts, path, text, null);
        const inactive = try arena.alloc(lint_pkg.LineRange, result.inactive.len);
        for (result.inactive, inactive) |r, *o| o.* = .{ .first = r.start_line, .last = r.end_line };
        var out: std.ArrayList(lint_pkg.CompileDiag) = .empty;
        for (result.diagnostics) |d| {
            if (d.severity == .warning and std.mem.startsWith(u8, d.message, "In included file ")) continue;
            const span = try lsp_pkg.diagnostics.narrow(arena, text, d.line, d.message);
            try out.append(arena, .{
                .line = d.line,
                .column = if (span) |s| s.start + 1 else null,
                .severity = if (d.severity == .@"error") .@"error" else .warning,
                .message = d.message,
            });
        }
        return .{ .diags = out.items, .inactive = inactive };
    }
};

const LintProject = struct {
    /// Absolute, for tcc.
    include_dirs: []const []const u8,
    defines: []const []const u8,
};

/// The flags `mc lint` compiles with: `[build]` include dirs and defines
/// plus locked package include roots. Null outside a project.
fn lintProject(arena: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, project_root: []const u8) !?LintProject {
    const toml_path = try std.fs.path.join(arena, &.{ project_root, "mc.toml" });
    const toml_src = Io.Dir.cwd().readFileAlloc(io, toml_path, arena, .unlimited) catch return null;
    const doc = toml_pkg.parse(toml_src, arena) catch return null;
    const view: BuildView = .{ .child = doc.section("build"), .parent = null };
    // Lint is advisory: an unresolvable lock just drops the package flags.
    const graph: ?packages_pkg.ResolvedGraph = packages_pkg.resolveLockedGraph(io, arena, env, project_root, false) catch null;
    var include_dirs: std.ArrayList([]const u8) = .empty;
    if (view.getArray("include_dirs")) |dirs| for (dirs) |d| {
        try include_dirs.append(arena, try std.fs.path.resolve(arena, &.{ project_root, d }));
    };
    if (graph) |g| for (g.include_dirs) |d| {
        try include_dirs.append(arena, try std.fs.path.resolve(arena, &.{ project_root, d }));
    };
    return .{ .include_dirs = include_dirs.items, .defines = view.getArray("defines") orelse &.{} };
}

/// What `mc lint` with no files lints: the project's build sources, its
/// tests (`[test] sources`, else every `*.test.c`) and every `*.h` in it,
/// skipping hidden directories, `node_modules` and the root `bin/`.
/// Paths are relative to the current directory, sorted.
fn lintProjectFiles(arena: std.mem.Allocator, io: Io, project_root: []const u8, out: *std.ArrayList([]const u8)) !void {
    const toml_path = try std.fs.path.join(arena, &.{ project_root, "mc.toml" });
    const toml_src = try Io.Dir.cwd().readFileAlloc(io, toml_path, arena, .unlimited);
    const doc = toml_pkg.parse(toml_src, arena) catch return;
    const view: BuildView = .{ .child = doc.section("build"), .parent = null };
    var found: std.ArrayList([]const u8) = .empty;
    try collectSources(arena, io, project_root, view, &found);
    const test_sec = doc.section("test");
    if (if (test_sec) |t| t.getArray("sources") else null) |patterns| {
        for (patterns) |pat| try resolveSourcePattern(arena, io, project_root, pat, .include_tests, &found);
    } else {
        try walkSources(arena, io, project_root, true, ".test.c", .include_tests, &found);
    }
    try walkSources(arena, io, project_root, true, ".h", .include_tests, &found);

    const cwd = try std.process.currentPathAlloc(io, arena);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (found.items) |f| {
        const abs = try std.fs.path.resolve(arena, &.{ cwd, f });
        if ((try seen.getOrPut(arena, abs)).found_existing) continue;
        // Globs can name files that don't exist; skip those quietly.
        Io.Dir.cwd().access(io, abs, .{}) catch continue;
        const rel = try std.fs.path.relative(arena, cwd, null, cwd, abs);
        try out.append(arena, if (rel.len == 0 or std.fs.path.isAbsolute(rel)) abs else rel);
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
}

/// The compile database `mc lint` writes for clang-tidy: the linted files
/// plus the project's `[build]` sources and locked package sources, with
/// `[build]` include dirs and defines and package include roots. Null outside
/// a project (no readable `mc.toml`): clang-tidy then runs without flags.
fn lintCompileDb(
    arena: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    project_root: []const u8,
    files: []const []const u8,
) !?lint_pkg.compdb.CompileDb {
    const toml_path = try std.fs.path.join(arena, &.{ project_root, "mc.toml" });
    const toml_src = Io.Dir.cwd().readFileAlloc(io, toml_path, arena, .unlimited) catch return null;
    // Arena-owned and returned to the caller, so never deinit'ed here.
    const doc = toml_pkg.parse(toml_src, arena) catch return null;
    const view: BuildView = .{ .child = doc.section("build"), .parent = null };
    // Lint is advisory: an unresolvable lock just drops the package flags.
    const graph: ?packages_pkg.ResolvedGraph = packages_pkg.resolveLockedGraph(io, arena, env, project_root, false) catch null;

    const cwd = try std.process.currentPathAlloc(io, arena);
    var sources: std.ArrayList([]const u8) = .empty;
    for (files) |f| try sources.append(arena, try std.fs.path.resolve(arena, &.{ cwd, f }));
    var project_sources: std.ArrayList([]const u8) = .empty;
    try collectSources(arena, io, project_root, view, &project_sources);
    if (graph) |g| try project_sources.appendSlice(arena, g.sources);
    next: for (project_sources.items) |src| {
        const abs = try std.fs.path.resolve(arena, &.{src});
        for (sources.items) |have| if (std.mem.eql(u8, have, abs)) continue :next;
        try sources.append(arena, abs);
    }

    var include_dirs: std.ArrayList([]const u8) = .empty;
    if (view.getArray("include_dirs")) |dirs| try include_dirs.appendSlice(arena, dirs);
    if (graph) |g| try include_dirs.appendSlice(arena, g.include_dirs);
    return .{
        .sources = sources.items,
        .include_dirs = include_dirs.items,
        .defines = view.getArray("defines") orelse &.{},
    };
}

/// Resolve `sources` patterns from `view` (default: `src/**/*.c`). Test
/// sources (`*.test.c`) are never part of a build, even when a pattern or
/// explicit path names one.
pub fn collectSources(
    arena: std.mem.Allocator,
    io: Io,
    project_root: []const u8,
    view: BuildView,
    out: *std.ArrayList([]const u8),
) !void {
    if (view.getArray("sources")) |patterns| {
        for (patterns) |pat| try resolveSourcePattern(arena, io, project_root, pat, .exclude_tests, out);
    }
    if (out.items.len == 0) {
        try defaultSources(arena, io, project_root, out);
    }
}

/// `-I`/`-D`/`-L` (plus rpath) flags from a build view and dependency
/// include roots, shared by `mc build` and `mc test`.
pub fn appendCompileFlags(
    arena: std.mem.Allocator,
    io: Io,
    project_root: []const u8,
    view: BuildView,
    extra_include_dirs: []const []const u8,
    tcc_argv: *std.ArrayList([:0]const u8),
) !void {
    if (view.getArray("include_dirs")) |dirs| {
        for (dirs) |d| {
            const full = try joinRelative(arena, project_root, d);
            try tcc_argv.append(arena, "-I");
            try tcc_argv.append(arena, try arena.dupeZ(u8, full));
        }
    }
    for (extra_include_dirs) |dir| {
        try tcc_argv.append(arena, "-I");
        try tcc_argv.append(arena, try arena.dupeZ(u8, dir));
    }
    if (view.getArray("defines")) |defs| {
        for (defs) |d| try tcc_argv.append(arena, try std.fmt.allocPrintSentinel(arena, "-D{s}", .{d}, 0));
    }

    // lib_dirs (-L) is order-independent in tcc, so it's fine alongside -I/-D.
    // libs (-l) is emitted after sources below: tcc resolves undefined symbols
    // against -l archives in argv order, so it must come after the files that
    // reference them (GNU-ld convention).
    if (try resolveLibDirs(arena, io, project_root, view)) |dirs| {
        for (dirs) |d| {
            try tcc_argv.append(arena, "-L");
            try tcc_argv.append(arena, try arena.dupeZ(u8, d));
        }
        // Executables do not search their own directory for shared libraries
        // they link, so a vendored shared lib shipped next to the binary
        // (e.g. in `bin/`) would fail to load at runtime. Add an rpath so
        // the loader looks beside the executable ($ORIGIN for ELF/Linux,
        // @executable_path for Mach-O/macOS; PE/Windows loads from exe dir).
        if (builtin.os.tag == .linux) {
            try tcc_argv.append(arena, "-Wl,-rpath,$ORIGIN");
        } else if (builtin.os.tag == .macos) {
            try tcc_argv.append(arena, "-Wl,-rpath,@executable_path");
        }
    }
}

/// `lib_dirs` as clean absolute paths, or null when there are none. It
/// defaults to `<root>/lib` when that exists, so a project that vendors a
/// library there needs only `libs`.
pub fn resolveLibDirs(arena: std.mem.Allocator, io: Io, project_root: []const u8, view: BuildView) !?[]const []const u8 {
    const dirs = view.getArray("lib_dirs") orelse blk: {
        const default_dir = try std.fs.path.join(arena, &.{ project_root, "lib" });
        if (!fmt_pkg.fileExists(io, default_dir)) return null;
        break :blk &[_][]const u8{"lib"};
    };
    const out = try arena.alloc([]const u8, dirs.len);
    for (dirs, out) |d, *o| {
        // tcc does not normalize `..` in -L paths, so a consumer whose
        // lib_dir climbs out of its own tree (e.g. "../lib") would produce
        // an unresolved path and a "library not found" error. Resolve it to
        // a clean absolute path first.
        o.* = try std.fs.path.resolve(arena, &.{try joinRelative(arena, project_root, d)});
    }
    return out;
}

/// `-l` flags; must follow the sources that reference them.
pub fn appendLibs(arena: std.mem.Allocator, view: BuildView, tcc_argv: *std.ArrayList([:0]const u8)) !void {
    if (view.getArray("libs")) |libs| {
        for (libs) |l| try tcc_argv.append(arena, try std.fmt.allocPrintSentinel(arena, "-l{s}", .{l}, 0));
    }
}

/// `*.test.c`: a test source. `mc test` runs it; `mc build`, main()
/// detection, and package source sets always leave it out.
pub const isTestSource = packages_pkg.isTestSource;

/// Whether a source walk keeps or drops `*.test.c` files.
pub const TestSources = enum { exclude_tests, include_tests };

/// Directories a source walk never enters: hidden ones (`.git`, `.mccache`,
/// `tests/.cache`), `node_modules`, and the default build output `bin/`
/// when it sits directly under the walk's starting directory at the
/// project root.
pub fn skipSourceDir(basename: []const u8, is_root_bin_candidate: bool) bool {
    if (basename.len > 0 and basename[0] == '.') return true;
    if (std.mem.eql(u8, basename, "node_modules")) return true;
    return is_root_bin_candidate and std.mem.eql(u8, basename, "bin");
}

/// Recursively collect files under `full_dir` whose name ends in `suffix`
/// (all files if empty), skipping `skipSourceDir` directories. `at_root`
/// says `full_dir` is the project root (so its `bin/` is build output).
pub fn walkSources(
    arena: std.mem.Allocator,
    io: Io,
    full_dir: []const u8,
    at_root: bool,
    suffix: []const u8,
    tests: TestSources,
    out: *std.ArrayList([]const u8),
) !void {
    var dir = Io.Dir.cwd().openDir(io, full_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var walker = try dir.walkSelectively(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => {
                if (!skipSourceDir(entry.basename, at_root and entry.depth() == 1)) try walker.enter(io, entry);
            },
            .file => {
                if (!std.mem.endsWith(u8, entry.basename, suffix)) continue;
                if (tests == .exclude_tests and isTestSource(entry.basename)) continue;
                try out.append(arena, try std.fs.path.join(arena, &.{ full_dir, entry.path }));
            },
            else => {},
        }
    }
}

/// Recursively collect `*.c` files under `<project_root>/src` (fallback when
/// `mc.toml` sets no `build.sources`), minus `*.test.c`.
pub fn defaultSources(arena: std.mem.Allocator, io: Io, project_root: []const u8, out: *std.ArrayList([]const u8)) !void {
    const src_dir = try std.fs.path.join(arena, &.{ project_root, "src" });
    try walkSources(arena, io, src_dir, false, ".c", .exclude_tests, out);
}

/// Resolve one `sources` entry. Plain paths are used as-is; any pattern
/// containing `*` (`src/*.c`, `src/**/*.c`, `**/*.test.c`) walks the
/// directory portion before the first `*` recursively, keeping files that
/// end with the text after the last `*` (usually `.c`). This is not full
/// glob syntax -- it's enough to let a project pick one platform-variant
/// file over another by listing it explicitly instead of a wildcard.
pub fn resolveSourcePattern(
    arena: std.mem.Allocator,
    io: Io,
    project_root: []const u8,
    pattern: []const u8,
    tests: TestSources,
    out: *std.ArrayList([]const u8),
) !void {
    const star = std.mem.indexOfScalar(u8, pattern, '*') orelse {
        if (tests == .exclude_tests and isTestSource(pattern)) return;
        try out.append(arena, try joinRelative(arena, project_root, pattern));
        return;
    };
    const dir_part = if (std.mem.lastIndexOfScalar(u8, pattern[0..star], '/')) |slash| pattern[0..slash] else ".";
    const full_dir = try joinRelative(arena, project_root, dir_part);
    try walkSources(arena, io, full_dir, std.mem.eql(u8, dir_part, "."), patternSuffix(pattern), tests, out);
}

/// The file-name suffix a `*` pattern keeps: the text after its last `*`
/// (`.test.c` for `**/*.test.c`), or `.c`/nothing when that text spans a
/// directory (`src/*/main.c`).
pub fn patternSuffix(pattern: []const u8) []const u8 {
    const last = std.mem.lastIndexOfScalar(u8, pattern, '*') orelse return "";
    const tail = pattern[last + 1 ..];
    if (std.mem.indexOfScalar(u8, tail, '/') == null) return tail;
    return if (std.mem.endsWith(u8, pattern, ".c")) ".c" else "";
}

/// Cheap top-level `int main(`/`int main (` line scan — good enough to catch
/// the common "multiple mains in one source set" mistake without a real
/// C parser.
pub fn countMainDefs(io: Io, path: []const u8, arena: std.mem.Allocator) !usize {
    const content = Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch return 0;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "int main(") or std.mem.startsWith(u8, trimmed, "int main (")) {
            count += 1;
        }
    }
    return count;
}

fn cachePathFor(
    arena: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    os_tag: std.Target.Os.Tag,
    arch_name: []const u8,
) ![]const u8 {
    if (env.get("MC_RUNTIME_CACHE_DIR")) |path| return path;

    const base = switch (os_tag) {
        .windows => env.get("LOCALAPPDATA") orelse return error.MissingCacheDirectory,
        .macos => try std.fs.path.join(arena, &.{ env.get("HOME") orelse return error.MissingCacheDirectory, "Library", "Caches" }),
        else => env.get("XDG_CACHE_HOME") orelse try std.fs.path.join(arena, &.{ env.get("HOME") orelse return error.MissingCacheDirectory, ".cache" }),
    };
    const target = try std.fmt.allocPrint(arena, "{s}-{s}-{s}", .{ tcc_version, arch_name, @tagName(os_tag) });
    return try std.fs.path.join(arena, &.{ base, "mc", target });
}

pub fn prepareRuntime(arena: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map) ![]const u8 {
    const cache = try cachePathFor(arena, env, builtin.os.tag, @tagName(builtin.cpu.arch));

    // The cache path is keyed by tcc version only, but the runtime also
    // carries mc's own headers (<mc/test.h>), so stamp the marker with a hash
    // of the embedded archive and re-extract whenever it differs.
    const stamp = try std.fmt.allocPrint(arena, "{s}-{x}", .{ tcc_version, std.hash.Wyhash.hash(0, runtime_archive) });
    const marker = try std.fs.path.join(arena, &.{ cache, ".complete" });
    const current = Io.Dir.cwd().readFileAlloc(io, marker, arena, .limited(256)) catch null;
    if (current == null or !eql(current.?, stamp)) {
        // A marker proves the directory is an mc runtime cache, so a stale
        // one is safe to wipe (tar extraction refuses to overwrite files).
        if (current != null) try Io.Dir.cwd().deleteTree(io, cache);
        try Io.Dir.createDirPath(.cwd(), io, cache);
        var dir = try Io.Dir.openDir(.cwd(), io, cache, .{});
        defer dir.close(io);
        var reader: Io.Reader = .fixed(runtime_archive);
        // ponytail: concurrent first runs may race; add a cache lock if this is observed in practice.
        try std.tar.extract(io, dir, &reader, .{});
        try dir.writeFile(io, .{ .sub_path = ".complete", .data = stamp });
    }
    return cache;
}

pub fn findProjectRoot(io: std.Io, allocator: std.mem.Allocator) ![]const u8 {
    const cur = try std.process.currentPathAlloc(io, allocator);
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

fn runInit(io: std.Io, allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    var buffer: [512]u8 = undefined;
    var stderr = stdio.stderr(io, &buffer);

    if (fmt_pkg.fileExists(io, "mc.toml")) {
        try stderr.interface.writeAll("mc init: mc.toml already exists\n");
        try stderr.interface.flush();
        return 1;
    }
    if (args.len == 0) {
        try initScaffold(io, allocator);
        return 0;
    }
    // `mc init --package <git-url>`, as checked by the caller.
    packages_pkg.initPackage(io, allocator, args[1]) catch |err| return packageError(io, "mc init", err);
    return 0;
}

fn initScaffold(
    io: std.Io,
    allocator: std.mem.Allocator,
) !void {
    _ = allocator;
    var buffer: [512]u8 = undefined;
    var stderr = stdio.stderr(io, &buffer);

    try Io.Dir.createDirPath(.cwd(), io, "src");

    if (!fmt_pkg.fileExists(io, "src/main.c")) {
        const main_file = try std.Io.Dir.cwd().createFile(io, "src/main.c", .{ .exclusive = true });
        defer main_file.close(io);
        var main_buf: [512]u8 = undefined;
        var mw = main_file.writer(io, &main_buf);
        // An inline test so `mc test` works out of the box: `mc test` runs
        // it, `mc build` compiles it away (see docs/test.md).
        try mw.interface.writeAll(
            \\#include <mc/test.h>
            \\#include <stdio.h>
            \\
            \\static const char *greeting(void) { return "Hello World"; }
            \\
            \\int main(void) {
            \\    printf("%s\n", greeting());
            \\    return 0;
            \\}
            \\
            \\TEST(greeting) {
            \\    EXPECT_EQ(greeting(), "Hello World");
            \\}
            \\
        );
        try mw.interface.flush();
        try stderr.interface.writeAll("Created src/main.c\n");
        try stderr.interface.flush();
    }

    const content =
        \\# mc.toml — generated by mc init
        \\
        \\[project]
        \\name    = "myproject"
        \\version = "0.1.0"
        \\
    ;

    const file = try std.Io.Dir.cwd().createFile(io, "mc.toml", .{ .exclusive = true });
    defer file.close(io);
    var file_buf: [512]u8 = undefined;
    var w = file.writer(io, &file_buf);
    try w.interface.writeAll(content);
    try w.interface.flush();

    try stderr.interface.writeAll("Created mc.toml\n");
    try stderr.interface.flush();
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Print a (non-usage) error `message` and return exit code 1.
fn commandError(io: Io, message: []const u8) !u8 {
    var buffer: [512]u8 = undefined;
    var stderr = stdio.stderr(io, &buffer);
    try stderr.interface.writeAll(message);
    try stderr.interface.flush();
    return 1;
}

pub fn packageError(io: Io, prefix: []const u8, err: anyerror) !u8 {
    const message = switch (err) {
        error.InvalidDependencyUrl => "invalid Git URL",
        error.MissingLockfile => "dependencies require mc.lock; run `mc add <git-url>` or `mc update`",
        error.MissingLockEntry => "mc.lock does not match mc.toml; run `mc update`",
        error.LockIntegrityMismatch => "mc.lock content hash does not match its checkout",
        error.DependencyCycle => "dependency cycle detected",
        error.PackageDefinesMain => "a package source defines main()",
        error.InvalidPackageManifest => "invalid package manifest",
        error.InvalidProjectKind => "invalid project.kind (expected application or package)",
        error.UnsafePath => "package path must be relative and stay inside the package",
        error.GitFailed => "Git could not resolve or fetch the dependency",
        else => @errorName(err),
    };
    var buffer: [512]u8 = undefined;
    var stderr = stdio.stderr(io, &buffer);
    try stderr.interface.print("{s}: {s}\n", .{ prefix, message });
    if (err == error.GitFailed) if (packages_pkg.lastGitFailure()) |failure| {
        try writeGitFailure(&stderr.interface, failure);
    };
    try stderr.interface.flush();
    return 1;
}

/// The failed Git command and its own error output, indented under mc's
/// message, plus a hint when it ran into Windows path-length limits.
fn writeGitFailure(w: *Io.Writer, failure: packages_pkg.GitFailure) !void {
    try w.print("  $ {s}\n", .{failure.command});
    var lines = std.mem.splitScalar(u8, failure.stderr, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (trimmed.len > 0) try w.print("  {s}\n", .{trimmed});
    }
    // "Filename too long", "'$GIT_DIR' too big", and (past ~240 characters,
    // where Git for Windows cannot enter the directory) "cannot chdir".
    const path_limit = for ([_][]const u8{ "too long", "too big", "cannot chdir" }) |needle| {
        if (std.mem.indexOf(u8, failure.stderr, needle) != null) break true;
    } else false;
    if (path_limit) {
        try w.writeAll("  hint: the package cache path is too long for Git; set MC_PACKAGE_CACHE_DIR to a shorter directory\n");
    }
}

test "definesThreadLocal: thread-local definitions, not declarations" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expect(try definesThreadLocal(a, "_Thread_local int x = 5;"));
    try std.testing.expect(try definesThreadLocal(a, "int f(void) { static __thread int n; return n; }"));
    try std.testing.expect(try definesThreadLocal(a, "#include <threads.h>\nthread_local int z;"));
    try std.testing.expect(!try definesThreadLocal(a, "extern _Thread_local int x;\n_Thread_local extern int y;"));
    try std.testing.expect(!try definesThreadLocal(a, "// __thread int x;\nconst char *s = \"_Thread_local\";\n#define TLS __thread\n"));
}

test "routes commands" {
    _ = help;
    _ = fmt_pkg;
    _ = lint_pkg;
    _ = lsp_pkg;
    _ = test_cmd;
    _ = run_watch;
    _ = watch;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const shorthand = try route(arena, "/cache", &.{"hello.c"});
    try std.testing.expectEqualStrings("-B/cache", shorthand[0]);
    try std.testing.expectEqualStrings("-run", shorthand[1]);
    try std.testing.expectEqualStrings("hello.c", shorthand[2]);

    const build = try route(arena, "/cache", &.{ "build", "hello.c", "-o", "hello" });
    try std.testing.expectEqualStrings("-B/cache", build[0]);
    try std.testing.expectEqualStrings("hello.c", build[1]);
    try std.testing.expectEqualStrings("-o", build[2]);

    const run_args = try route(arena, "/cache", &.{ "run", "hello.c", "--", "one" });
    try std.testing.expectEqualStrings("-B/cache", run_args[0]);
    try std.testing.expectEqualStrings("-run", run_args[1]);
    try std.testing.expectEqualStrings("hello.c", run_args[2]);
    try std.testing.expectEqualStrings("one", run_args[3]);
}

test "parseRunArgs tells single-file from project mode" {
    const file_mode = [_][]const [:0]const u8{
        &.{"hello.c"},
        &.{ "hello.c", "--", "one" },
        &.{ "-bt", "src/main.c" },
        &.{ "hello.c", "a", "b" },
    };
    for (file_mode) |args| try std.testing.expectEqual(RunMode.file, try parseRunArgs(args, null));

    const bare = (try parseRunArgs(&.{}, null)).project;
    try std.testing.expectEqual(@as(?[]const u8, null), bare.output);
    try std.testing.expect(!bare.locked);
    try std.testing.expectEqual(@as(usize, 0), bare.program_args.len);

    const full = (try parseRunArgs(&.{ "--locked", "server", "--", "-v", "x.c", "--" }, null)).project;
    try std.testing.expectEqualStrings("server", full.output.?);
    try std.testing.expect(full.locked);
    try std.testing.expectEqual(@as(usize, 3), full.program_args.len);
    try std.testing.expectEqualStrings("-v", full.program_args[0]);
    try std.testing.expectEqualStrings("x.c", full.program_args[1]);
    try std.testing.expectEqualStrings("--", full.program_args[2]);

    const args_only = (try parseRunArgs(&.{ "--", "a" }, null)).project;
    try std.testing.expectEqual(@as(?[]const u8, null), args_only.output);
    try std.testing.expectEqualStrings("a", args_only.program_args[0]);

    // Program args need `--`; unknown flags are errors.
    try std.testing.expectError(error.Usage, parseRunArgs(&.{ "server", "extra" }, null));
    try std.testing.expectError(error.Usage, parseRunArgs(&.{"--release"}, null));
}

test "pickRunOutput selects one of build.outputs" {
    const two: []const []const u8 = &.{ "client", "server" };
    const one: []const []const u8 = &.{"tool"};
    try std.testing.expectEqual(@as(?[]const u8, null), try pickRunOutput(null, null));
    try std.testing.expectError(error.UnknownOutput, pickRunOutput(null, "app"));
    try std.testing.expectEqualStrings("tool", (try pickRunOutput(one, null)).?);
    try std.testing.expectEqualStrings("server", (try pickRunOutput(two, "server")).?);
    try std.testing.expectError(error.AmbiguousOutput, pickRunOutput(two, null));
    try std.testing.expectError(error.UnknownOutput, pickRunOutput(two, "tool"));
    try std.testing.expectError(error.NoOutputs, pickRunOutput(&.{}, null));
}

test "dllSearchPath puts lib dirs ahead of PATH" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PATH", "C:\\Windows");
    try std.testing.expectEqualStrings("C:\\p\\lib;D:\\v;C:\\Windows", try dllSearchPath(arena, &env, &.{ "C:\\p\\lib", "D:\\v" }));
}

test "route rejects run with no source file" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectError(error.MissingSourceFile, route(arena, "/cache", &.{"run"}));
}

test "cachePathFor honors MC_RUNTIME_CACHE_DIR override" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("MC_RUNTIME_CACHE_DIR", "/custom/cache");

    const path = try cachePathFor(arena, &env, .linux, "x86_64");
    try std.testing.expectEqualStrings("/custom/cache", path);
}

test "cachePathFor derives windows cache from LOCALAPPDATA" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("LOCALAPPDATA", "C:\\Users\\me\\AppData\\Local");

    const path = try cachePathFor(arena, &env, .windows, "x86_64");
    const target = try std.fmt.allocPrint(arena, "{s}-x86_64-windows", .{tcc_version});
    const expected = try std.fs.path.join(arena, &.{ "C:\\Users\\me\\AppData\\Local", "mc", target });
    try std.testing.expectEqualStrings(expected, path);
}

test "cachePathFor derives macos cache from HOME" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/Users/me");

    const path = try cachePathFor(arena, &env, .macos, "aarch64");
    const target = try std.fmt.allocPrint(arena, "{s}-aarch64-macos", .{tcc_version});
    const expected = try std.fs.path.join(arena, &.{ "/Users/me", "Library", "Caches", "mc", target });
    try std.testing.expectEqualStrings(expected, path);
}

test "cachePathFor uses XDG_CACHE_HOME over HOME on linux" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/home/me");
    try env.put("XDG_CACHE_HOME", "/home/me/.xdgcache");

    const path = try cachePathFor(arena, &env, .linux, "x86_64");
    const target = try std.fmt.allocPrint(arena, "{s}-x86_64-linux", .{tcc_version});
    const expected = try std.fs.path.join(arena, &.{ "/home/me/.xdgcache", "mc", target });
    try std.testing.expectEqualStrings(expected, path);
}

test "cachePathFor falls back to HOME/.cache on linux" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/home/me");

    const path = try cachePathFor(arena, &env, .linux, "x86_64");
    const target = try std.fmt.allocPrint(arena, "{s}-x86_64-linux", .{tcc_version});
    const expected = try std.fs.path.join(arena, &.{ "/home/me", ".cache", "mc", target });
    try std.testing.expectEqualStrings(expected, path);
}

test "cachePathFor errors without required env vars" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();

    try std.testing.expectError(error.MissingCacheDirectory, cachePathFor(arena, &env, .windows, "x86_64"));
    try std.testing.expectError(error.MissingCacheDirectory, cachePathFor(arena, &env, .macos, "x86_64"));
    try std.testing.expectError(error.MissingCacheDirectory, cachePathFor(arena, &env, .linux, "x86_64"));
}

test "source walks skip hidden dirs, node_modules, and the root bin/" {
    try std.testing.expect(skipSourceDir(".git", false));
    try std.testing.expect(skipSourceDir(".mccache", false));
    try std.testing.expect(skipSourceDir("node_modules", false));
    try std.testing.expect(skipSourceDir("bin", true));
    try std.testing.expect(!skipSourceDir("bin", false));
    try std.testing.expect(!skipSourceDir("src", true));
    try std.testing.expect(!skipSourceDir("tests", true));
}

test "patternSuffix keeps the text after the last star" {
    try std.testing.expectEqualStrings(".c", patternSuffix("src/**/*.c"));
    try std.testing.expectEqualStrings(".test.c", patternSuffix("**/*.test.c"));
    try std.testing.expectEqualStrings("", patternSuffix("tests/*"));
    try std.testing.expectEqualStrings(".c", patternSuffix("src/*/main.c"));
    try std.testing.expectEqualStrings("", patternSuffix("src/main.c"));
}

test "writeGitFailure shows the command, Git's output, and a long-path hint" {
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeGitFailure(&out.writer, .{
        .command = "git -C x checkout -q --detach abc",
        .stderr = "error: unable to create file a/b.h: Filename too long\r\nfatal: cannot checkout",
    });
    try std.testing.expectEqualStrings(
        \\  $ git -C x checkout -q --detach abc
        \\  error: unable to create file a/b.h: Filename too long
        \\  fatal: cannot checkout
        \\  hint: the package cache path is too long for Git; set MC_PACKAGE_CACHE_DIR to a shorter directory
        \\
    , out.written());
}

test "isRunTarget tells a file to run from a mistyped command" {
    for ([_][]const u8{ "hello.c", "src/main.c", "dir\\x", "-bt", "./prog" }) |a| try std.testing.expect(isRunTarget(a, null));
    for ([_][]const u8{ "biuld", "hello", "" }) |a| try std.testing.expect(!isRunTarget(a, null));
}

test "unknownFlag finds the first flag a command does not take" {
    try std.testing.expectEqual(@as(?[]const u8, null), unknownFlag(&.{ "--check", "a.c", "-" }, &.{"--check"}));
    try std.testing.expectEqualStrings("--chek", unknownFlag(&.{ "a.c", "--chek", "-x" }, &.{"--check"}).?);
}
