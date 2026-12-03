//! mc lint — C checks built into mc, configured like clang-tidy.
//!
//! Each file is compiled with tcc (`-Wall`; errors and warnings become
//! `clang-diagnostic-*` findings) and run through the native checks
//! (rules.zig), with the configuration of config.zig (`.clang-tidy`, then
//! `[lint]` in mc.toml). Findings print in clang-tidy's format,
//! `file:line:col: warning: message [check-name]`, to stdout.
//!
//! `MC_LINT_ENGINE=clang-tidy` runs the external clang-tidy instead, with
//! the same resolved configuration, during the transition.

const std = @import("std");
const stdio = @import("stdio");
const fmt_pkg = @import("fmt"); // for findTool
pub const compdb = @import("compdb.zig");
pub const config = @import("config.zig");
pub const rules = @import("rules.zig");
pub const engine = @import("engine.zig");
pub const nolint = @import("nolint.zig");
pub const source = @import("source.zig");
pub const fix = @import("fix.zig");

pub const Finding = engine.Finding;
pub const CompileDiag = engine.CompileDiag;
pub const Compiled = engine.Compiled;
pub const LineRange = engine.LineRange;
pub const Fix = fix.Fix;
pub const Edit = fix.Edit;

/// Compiles one file for its diagnostics (tcc, provided by the CLI: the
/// lint package does not link libtcc itself).
pub const Compiler = struct {
    ctx: *anyopaque,
    compile: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, path: []const u8, text: []const u8) anyerror!Compiled,
};

pub const Engine = enum { native, clang_tidy };

/// `MC_LINT_ENGINE=clang-tidy` selects the external clang-tidy; anything
/// else (or nothing) the native checks.
pub fn engineFromEnv(env: ?*const std.process.Environ.Map) Engine {
    const e = env orelse return .native;
    const v = e.get("MC_LINT_ENGINE") orelse return .native;
    if (std.mem.eql(u8, v, "clang-tidy")) return .clang_tidy;
    return .native;
}

pub const RunArgs = struct {
    /// Files to lint, as given (or as found for a whole-project run).
    files: []const []const u8,
    project_root: []const u8,
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: ?*const std.process.Environ.Map = null,
    compiler: ?Compiler = null,
    /// Only compile (report `clang-diagnostic-*`), no native checks.
    syntax_only: bool = false,
    /// The project's compile flags, for clang-tidy (`MC_LINT_ENGINE`).
    compile_db: ?compdb.CompileDb = null,
    /// Apply the fixes of the reported findings in place (`--fix`).
    fix: bool = false,
};

/// Entry point called by mc.zig for `mc lint`. Returns the exit code: 0
/// when no finding is an error, 1 otherwise (or when a file can't be read
/// or clang-tidy is missing).
pub fn run(ra: RunArgs) !u8 {
    if (engineFromEnv(ra.environ_map) == .clang_tidy and !ra.syntax_only) return runClangTidy(ra);
    const arena = ra.allocator;
    var out_buf: [8192]u8 = undefined;
    var stdout = stdio.stdout(ra.io, &out_buf);
    const out = &stdout.interface;
    var err_buf: [1024]u8 = undefined;
    var stderr = stdio.stderr(ra.io, &err_buf);
    const err = &stderr.interface;

    var msgs: config.Messages = .{ .arena = arena };
    var warnings: u32 = 0;
    var errors: u32 = 0;
    var suppressed: u32 = 0;
    var failed = false;
    var fixes_suggested: u32 = 0;
    var fixes_applied: u32 = 0;
    for (ra.files) |path| {
        var file_arena: std.heap.ArenaAllocator = .init(arena);
        defer file_arena.deinit();
        const fa = file_arena.allocator();
        const text = std.Io.Dir.cwd().readFileAlloc(ra.io, path, fa, .limited(64 << 20)) catch |e| {
            try err.print("mc lint: cannot read {s}: {s}\n", .{ path, @errorName(e) });
            failed = true;
            continue;
        };
        var cfg = try config.resolve(ra.io, fa, rules.default_checks, ra.project_root, path, &msgs);
        if (ra.syntax_only) cfg.checks = try config.GlobList.parse(fa, "-*,clang-diagnostic-*");
        try noteUnknownChecks(&cfg, &msgs);
        const compiled: Compiled = if (ra.compiler) |c| try c.compile(c.ctx, fa, path, text) else .{};
        const r = try engine.lintTextWith(fa, path, text, &cfg, compiled, !ra.syntax_only);
        const compile_error = for (r.findings) |f| {
            if (std.mem.eql(u8, f.check, "clang-diagnostic-error")) break true;
        } else false;
        const plan: ?FixPlan = if (ra.fix and !compile_error) try planFixes(fa, r) else null;
        for (r.findings, 0..) |f, k| {
            try printFinding(out, path, r, f);
            if (plan) |p| if (p.state[k] != .none) {
                const lc = engine.lineCol(r, f.offset);
                try out.print("{s}:{d}:{d}: note: {s}\n", .{ path, lc[0], lc[1], switch (p.state[k]) {
                    .applied => "FIX-IT applied suggested code changes",
                    else => "this fix will not be applied because it overlaps with another fix",
                } });
            };
            if (f.severity == .@"error") errors += 1 else warnings += 1;
        }
        suppressed += r.suppressed;
        try out.flush();
        if (ra.fix and compile_error) {
            try err.print("mc lint: {s}: found compile errors; fixes were not applied\n", .{path});
        }
        const p = plan orelse continue;
        fixes_suggested += p.suggested;
        if (p.applied == 0) continue;
        // The fixed file must still compile before it replaces the original.
        const broken: ?CompileDiag = if (ra.compiler) |c| blk: {
            const again = try c.compile(c.ctx, fa, path, p.text);
            for (again.diags) |d| if (d.severity == .@"error") break :blk d;
            break :blk null;
        } else null;
        if (broken) |d| {
            try err.print("mc lint: {s}: fixes not applied: the fixed file does not compile (line {d}: {s})\n", .{ path, d.line + 1, d.message });
            failed = true;
            continue;
        }
        std.Io.Dir.cwd().writeFile(ra.io, .{ .sub_path = path, .data = p.text }) catch |e| {
            try err.print("mc lint: cannot write {s}: {s}\n", .{ path, @errorName(e) });
            failed = true;
            continue;
        };
        fixes_applied += p.applied;
    }
    try out.flush();
    for (msgs.notes.items) |n| try err.print("mc lint: note: {s}\n", .{n});
    if (warnings + errors > 0) {
        try err.print("{d} {s}", .{ warnings, if (warnings == 1) "warning" else "warnings" });
        if (errors > 0) try err.print(" and {d} {s}", .{ errors, if (errors == 1) "error" else "errors" });
        try err.writeAll(" generated.\n");
    }
    // clang-tidy says "warnings" even for one.
    if (suppressed > 0) try err.print("Suppressed {d} warnings ({d} NOLINT).\n", .{ suppressed, suppressed });
    if (ra.fix and fixes_suggested > 0) try err.print("mc lint: applied {d} of {d} suggested fixes.\n", .{ fixes_applied, fixes_suggested });
    try err.flush();
    return if (errors > 0 or failed) 1 else 0;
}

/// What `--fix` does with one file's findings.
pub const FixPlan = struct {
    /// Per finding: no automatic fix, applied, or left out because it
    /// overlaps the fix of an earlier finding.
    state: []const State,
    /// The file with the applied fixes.
    text: []const u8,
    suggested: u32,
    applied: u32,

    pub const State = enum { none, applied, overlaps };
};

/// The automatic fix (`Fix.auto`) of each finding, applied in source
/// order unless it overlaps one before it, as clang-tidy's `--fix` does.
pub fn planFixes(arena: std.mem.Allocator, r: engine.Result) !FixPlan {
    const state = try arena.alloc(FixPlan.State, r.findings.len);
    var edits: std.ArrayList([]const Edit) = .empty;
    var owner: std.ArrayList(usize) = .empty;
    for (r.findings, state, 0..) |f, *st, k| {
        st.* = .none;
        const auto = autoFix(f) orelse continue;
        try edits.append(arena, auto.edits);
        try owner.append(arena, k);
    }
    const applied = try fix.apply(arena, r.text, edits.items);
    for (owner.items, applied.taken) |k, t| state[k] = if (t) .applied else .overlaps;
    return .{ .state = state, .text = applied.text, .suggested = @intCast(edits.items.len), .applied = applied.count };
}

/// The fix `mc lint --fix` applies for `f`, if any.
pub fn autoFix(f: Finding) ?Fix {
    for (f.fixes) |x| if (x.auto) return x;
    return null;
}

/// Checks named outright (no `*`) in the configuration that mc does not
/// implement: one note each, so a `.clang-tidy` written for clang-tidy
/// says what it is missing.
fn noteUnknownChecks(cfg: *const config.Config, msgs: *config.Messages) !void {
    for (cfg.checks.items) |g| {
        if (!g.positive or std.mem.indexOfScalar(u8, g.pattern, '*') != null) continue;
        if (rules.find(g.pattern) != null or std.mem.startsWith(u8, g.pattern, "clang-diagnostic-")) continue;
        try msgs.add("check '{s}' is not implemented natively (MC_LINT_ENGINE=clang-tidy runs clang-tidy)", .{g.pattern});
    }
}

/// `path:line:col: warning: message [check]`, then the source line and a
/// caret under the column, as clang-tidy prints them.
pub fn printFinding(w: *std.Io.Writer, path: []const u8, r: engine.Result, f: Finding) !void {
    const lc = engine.lineCol(r, f.offset);
    const check = if (f.severity == .@"error" and !std.mem.eql(u8, f.check, "clang-diagnostic-error") and !std.mem.eql(u8, f.check, "clang-tidy-nolint"))
        try std.fmt.allocPrint(std.heap.page_allocator, "{s},-warnings-as-errors", .{f.check})
    else
        f.check;
    defer if (check.ptr != f.check.ptr) std.heap.page_allocator.free(check);
    try w.print("{s}:{d}:{d}: {s}: {s} [{s}]\n", .{ path, lc[0], lc[1], @tagName(f.severity), f.message, check });
    const start = r.line_starts[lc[0] - 1];
    var end = start;
    while (end < r.text.len and r.text[end] != '\n') end += 1;
    var line = r.text[start..end];
    if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
    try w.print("{d:>5} | {s}\n      | ", .{ lc[0], line });
    const col = @min(lc[1] - 1, line.len);
    for (line[0..col]) |c| try w.writeByte(if (c == '\t') '\t' else ' ');
    try w.writeAll("^\n");
}

/// `mc lint --list-checks [file]`: the native checks the configuration for
/// `file` (default: a file in the current directory) enables, like
/// clang-tidy's `--list-checks`.
pub fn listChecks(io: std.Io, arena: std.mem.Allocator, project_root: []const u8, file: ?[]const u8) !u8 {
    var msgs: config.Messages = .{ .arena = arena };
    const p = file orelse try std.fs.path.join(arena, &.{ try std.process.currentPathAlloc(io, arena), "untitled.c" });
    const cfg = try config.resolve(io, arena, rules.default_checks, project_root, p, &msgs);
    try noteUnknownChecks(&cfg, &msgs);
    var out_buf: [2048]u8 = undefined;
    var stdout = stdio.stdout(io, &out_buf);
    const out = &stdout.interface;
    try out.writeAll("Enabled checks:\n");
    for (rules.checks) |c| if (cfg.enabled(c.name)) try out.print("    {s}{s}\n", .{ c.name, if (cfg.isError(c.name)) " (error)" else "" });
    if (cfg.enabled("clang-diagnostic-warning")) try out.writeAll("    clang-diagnostic-* (tcc's -Wall warnings)\n");
    try out.writeAll("\nConfiguration:\n");
    try out.print("    .clang-tidy: {s}\n", .{cfg.clang_tidy orelse "(none)"});
    try out.print("    [lint] in mc.toml: {s}\n", .{if (cfg.has_lint_table) "yes" else "no"});
    try out.print("    Checks: {s}\n", .{cfg.checks_text});
    try out.print("    WarningsAsErrors: {s}\n", .{cfg.warnings_as_errors_text});
    try out.flush();
    if (msgs.notes.items.len > 0) {
        var err_buf: [1024]u8 = undefined;
        var stderr = stdio.stderr(io, &err_buf);
        for (msgs.notes.items) |n| try stderr.interface.print("mc lint: note: {s}\n", .{n});
        try stderr.interface.flush();
    }
    return 0;
}

/// Lint an editor buffer with the native checks only (the language server
/// publishes tcc's diagnostics itself). `path` may be null for an unsaved
/// buffer; the project's configuration applies then.
pub fn lintBuffer(io: std.Io, arena: std.mem.Allocator, project_root: []const u8, path: ?[]const u8, text: []const u8, inactive: []const LineRange) !engine.Result {
    var msgs: config.Messages = .{ .arena = arena };
    const p = path orelse try std.fs.path.join(arena, &.{ project_root, "untitled.c" });
    const cfg = try config.resolve(io, arena, rules.default_checks, project_root, p, &msgs);
    return engine.lintText(arena, p, text, &cfg, .{ .inactive = inactive });
}

/// End offset of the token a finding points at (for editor ranges).
pub fn findingEnd(text: []const u8, offset: u32) u32 {
    var e = offset;
    const isIdent = struct {
        fn f(c: u8) bool {
            return std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c >= 0x80;
        }
    }.f;
    if (e < text.len and isIdent(text[e])) {
        while (e < text.len and isIdent(text[e])) e += 1;
        return e;
    }
    if (e < text.len and text[e] != '\n' and text[e] != '\r') e += 1;
    return e;
}

// ── MC_LINT_ENGINE=clang-tidy ───────────────────────────────────────────────

fn runClangTidy(ra: RunArgs) !u8 {
    const alloc = ra.allocator;
    var err_buf: [512]u8 = undefined;
    var stderr = stdio.stderr(ra.io, &err_buf);
    const clang_tidy = fmt_pkg.findTool(ra.io, "clang-tidy", alloc, ra.environ_map) catch {
        try stderr.interface.writeAll("mc lint: clang-tidy not found on PATH or .tools/ (MC_LINT_ENGINE=clang-tidy)\nRun: just fetch-tools\n");
        try stderr.interface.flush();
        return 1;
    };
    // clang-tidy reads the project's flags from `-p <dir>`; without a
    // project it gets `--` (no flags).
    const db_dir: ?[]const u8 = if (ra.compile_db) |db| try compdb.write(ra.io, alloc, ra.project_root, db) else null;

    var msgs: config.Messages = .{ .arena = alloc };
    var exit_code: u8 = 0;
    for (ra.files) |file| {
        const cfg = try config.resolve(ra.io, alloc, rules.default_checks, ra.project_root, file, &msgs);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(alloc, clang_tidy);
        try argv.append(alloc, file);
        try argv.append(alloc, try std.fmt.allocPrint(alloc, "--config={s}", .{try clangTidyConfig(alloc, &cfg)}));
        try argv.append(alloc, try std.fmt.allocPrint(alloc, "--header-filter={s}", .{cfg.header_filter_regex orelse ""}));
        if (cfg.exclude_header_filter_regex) |x| try argv.append(alloc, try std.fmt.allocPrint(alloc, "--exclude-header-filter={s}", .{x}));
        if (cfg.system_headers) try argv.append(alloc, "--system-headers");
        if (ra.fix) try argv.append(alloc, "--fix");
        if (db_dir) |d| try argv.append(alloc, try std.fmt.allocPrint(alloc, "-p={s}", .{d})) else try argv.append(alloc, "--");
        var child = try std.process.spawn(ra.io, .{ .argv = argv.items, .stdout = .inherit, .stderr = .inherit });
        const term = try child.wait(ra.io);
        switch (term) {
            .exited => |c| if (c != 0) {
                exit_code = 1;
            },
            else => exit_code = 1,
        }
    }
    for (msgs.notes.items) |n| try stderr.interface.print("mc lint: note: {s}\n", .{n});
    try stderr.interface.flush();
    return exit_code;
}

/// The resolved configuration as clang-tidy's `--config` YAML.
pub fn clangTidyConfig(arena: std.mem.Allocator, cfg: *const config.Config) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{Checks: ");
    try yamlQuote(arena, &out, cfg.checks_text);
    try out.appendSlice(arena, ", WarningsAsErrors: ");
    try yamlQuote(arena, &out, cfg.warnings_as_errors_text);
    if (cfg.options.len > 0) {
        try out.appendSlice(arena, ", CheckOptions: {");
        for (cfg.options, 0..) |o, k| {
            if (k > 0) try out.appendSlice(arena, ", ");
            try out.appendSlice(arena, o.key);
            try out.appendSlice(arena, ": ");
            try yamlQuote(arena, &out, o.value);
        }
        try out.append(arena, '}');
    }
    try out.append(arena, '}');
    return out.items;
}

fn yamlQuote(arena: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(arena, '\'');
    for (s) |c| {
        if (c == '\'') try out.append(arena, '\'');
        try out.append(arena, if (c == '\n') ' ' else c);
    }
    try out.append(arena, '\'');
}

test "clang-tidy config text and finding output" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cfg = try config.merge(arena, "-*", &.{}, .{
        .checks = "bugprone-unsafe-functions,clang-diagnostic-parentheses",
        .warnings_as_errors = "bugprone-*",
        .options = &.{.{ .key = "bugprone-x.Y", .value = "it's" }},
    });
    try std.testing.expectEqualStrings(
        "{Checks: '-*,bugprone-unsafe-functions,clang-diagnostic-parentheses', WarningsAsErrors: 'bugprone-*', CheckOptions: {bugprone-x.Y: 'it''s'}}",
        try clangTidyConfig(arena, &cfg),
    );

    const r = try engine.lintText(arena, "a.c", "int f(int a) {\n\tif (a = 1) return 1;\n    if (a = 2) return 2; // x\n    return 0;\n}\n", &cfg, .{});
    var buf: std.Io.Writer.Allocating = .init(arena);
    for (r.findings) |f| try printFinding(&buf.writer, "src/a.c", r, f);
    try std.testing.expectEqualStrings("src/a.c:2:8: warning: using the result of an assignment as a condition without parentheses [clang-diagnostic-parentheses]\n" ++
        "    2 | \tif (a = 1) return 1;\n" ++
        "      | \t      ^\n" ++
        "src/a.c:3:11: warning: using the result of an assignment as a condition without parentheses [clang-diagnostic-parentheses]\n" ++
        "    3 |     if (a = 2) return 2; // x\n" ++
        "      |           ^\n", buf.written());
    try std.testing.expectEqual(@as(u32, 9), findingEnd("int alpha;", 4));
    try std.testing.expectEqual(@as(u32, 5), findingEnd("a == b", 4));
}

test {
    _ = compdb;
    _ = config;
    _ = rules;
    _ = engine;
    _ = nolint;
    _ = source;
    _ = fix;
}
