//! Help text and usage errors for every `mc` command, in one place so the
//! formats cannot drift: `mc --help` lists the commands by group, and
//! `mc <command> --help` (or `mc help <command>`) prints one command's
//! `Usage:` lines, description, `Options:`, and `Examples:`.
//!
//! A usage error is always `mc <command>: <message>` and a pointer to the
//! command's help, on stderr, with exit code 2.

const std = @import("std");
const stdio = @import("stdio");
const Io = std.Io;

/// Exit code for a usage error (bad flag, missing or extra argument).
pub const usage_exit: u8 = 2;

pub const Group = enum {
    run_build,
    project,
    quality,
    editor,
    advanced,

    fn title(g: Group) []const u8 {
        return switch (g) {
            .run_build => "Run & build",
            .project => "Project",
            .quality => "Code quality",
            .editor => "Editor",
            .advanced => "Advanced",
        };
    }
};

pub const Option = struct {
    flags: []const u8,
    text: []const u8,
};

pub const Command = struct {
    name: []const u8,
    group: Group,
    /// One line in `mc --help`.
    summary: []const u8,
    /// Lines after `Usage:`, each starting with `mc `.
    usage: []const []const u8 = &.{},
    description: []const u8 = "",
    /// `-h, --help` is added to every table.
    options: []const Option = &.{},
    examples: []const []const u8 = &.{},
    /// The command's help is not mc's own (`mc tcc --help` is tcc's).
    passthrough: bool = false,
};

const help_option: Option = .{ .flags = "-h, --help", .text = "Show this help" };

pub const commands = [_]Command{
    .{
        .name = "run",
        .group = .run_build,
        .summary = "Build and run the project, or run one C file",
        .usage = &.{
            "mc run [--locked] [--watch] [output] [-- args...]",
            "mc run [--watch] [tcc flags] file.c [args...]",
            "mc file.c [args...]",
        },
        .description = "Build the mc.toml project in memory and run it, or compile and run one C file. " ++
            "Arguments after file.c or -- go to the program.",
        .options = &.{
            .{ .flags = "--locked", .text = "Fail if mc.lock is missing or stale (project mode)" },
            .{ .flags = "--watch", .text = "Rebuild and rerun on every change" },
        },
        .examples = &.{
            "mc run",
            "mc run server -- --port 8080",
            "mc run hello.c one two",
            "mc run --watch",
        },
    },
    .{
        .name = "build",
        .group = .run_build,
        .summary = "Build the project into bin/",
        .usage = &.{
            "mc build [--locked]",
            "mc build <tcc args...>",
        },
        .description = "Build the mc.toml project into bin/ (or build.target), or compile files with raw tcc " ++
            "flags (-c, -S, -o, -I, -D, -l, ...). Run 'mc tcc --help' for every tcc flag.",
        .options = &.{
            .{ .flags = "--locked", .text = "Fail if mc.lock is missing or stale" },
        },
        .examples = &.{
            "mc build",
            "mc build --locked",
            "mc build hello.c -o hello",
            "mc build -c util.c -o util.o",
        },
    },
    .{
        .name = "test",
        .group = .run_build,
        .summary = "Run *.test.c files and inline TEST()s",
        .usage = &.{"mc test [options] [filter...]"},
        .description = "Run the project's *.test.c files and inline TEST() blocks. A filter is a test-name " ++
            "substring, or a path if it has a / or ends in .c/.h.",
        .options = &.{
            .{ .flags = "-w, --watch", .text = "Rerun when sources, headers, or tests change" },
            .{ .flags = "-j, --jobs N", .text = "Runners to run at once (default: CPU count)" },
            .{ .flags = "--timeout SECONDS", .text = "Per-test time limit (default: 10; 0: none)" },
            .{ .flags = "--reporter junit", .text = "Also write a JUnit XML report (needs --output)" },
            .{ .flags = "-o, --output FILE", .text = "Where --reporter junit writes its report" },
        },
        .examples = &.{
            "mc test",
            "mc test parse",
            "mc test src/calc.test.c -j 4",
            "mc test --reporter junit --output out/junit.xml",
        },
    },
    .{
        .name = "init",
        .group = .project,
        .summary = "Create mc.toml and src/main.c here",
        .usage = &.{
            "mc init",
            "mc init --package <git-url>",
        },
        .description = "Create mc.toml and src/main.c in the current directory, or scaffold a reusable package.",
        .options = &.{
            .{ .flags = "--package <git-url>", .text = "Scaffold a package published at <git-url>" },
        },
        .examples = &.{
            "mc init",
            "mc init --package https://github.com/acme/mc-json",
        },
    },
    .{
        .name = "add",
        .group = .project,
        .summary = "Add a Git package dependency and lock it",
        .usage = &.{"mc add <git-url>"},
        .description = "Add a Git package to mc.toml's dependencies and pin it in mc.lock. The URL starts with " ++
            "https://, ssh://, file://, or git@; append #tag or #commit to pin a ref.",
        .examples = &.{
            "mc add https://github.com/acme/mc-json",
            "mc add https://github.com/acme/mc-json#v1.2.0",
            "mc add git@github.com:acme/mc-json.git",
        },
    },
    .{
        .name = "update",
        .group = .project,
        .summary = "Refresh dependency revisions in mc.lock",
        .usage = &.{"mc update [git-url...]"},
        .description = "Resolve every dependency again and rewrite mc.lock, or only the dependencies named.",
        .examples = &.{
            "mc update",
            "mc update https://github.com/acme/mc-json",
        },
    },
    .{
        .name = "fmt",
        .group = .quality,
        .summary = "Format C files (reads .clang-format)",
        .usage = &.{"mc fmt [--check | --stdout] [file... | .]"},
        .description = "Format .c/.h files with mc's built-in formatter, styled by mc.toml [fmt] laid over the " ++
            "nearest .clang-format (or mc's default). With no files (or .), formats every .c/.h file in the " ++
            "project. MC_FMT_ENGINE=clang-format runs clang-format instead.",
        .options = &.{
            .{ .flags = "--check", .text = "Change nothing; exit 1 if any file would change" },
            .{ .flags = "--stdout", .text = "Print the formatted text instead of writing files" },
        },
        .examples = &.{
            "mc fmt",
            "mc fmt src/main.c",
            "mc fmt --check",
        },
    },
    .{
        .name = "lint",
        .group = .quality,
        .summary = "Check C files (reads .clang-tidy)",
        .usage = &.{ "mc lint [--fix] [--syntax-only] [file...]", "mc lint --list-checks [file]" },
        .description = "Compile each file with tcc (-Wall, the project's flags) and run mc's built-in checks, " ++
            "configured by mc.toml [lint] laid over the nearest .clang-tidy. Findings print as " ++
            "file:line:col: warning: message [check]; exits 1 when one is an error (WarningsAsErrors) " ++
            "or a file does not compile. With no files, lints the project's sources, tests and headers. " ++
            "// NOLINT, NOLINTNEXTLINE and NOLINTBEGIN/END silence findings. " ++
            "--fix applies the fix-its of the reported findings in place (not when the file has compile errors, " ++
            "nor when the result would not compile). " ++
            "MC_LINT_ENGINE=clang-tidy runs clang-tidy instead.",
        .options = &.{
            .{ .flags = "--fix", .text = "Apply the reported findings' fixes in place" },
            .{ .flags = "--syntax-only", .text = "Only compile: report tcc's errors and warnings" },
            .{ .flags = "--list-checks", .text = "Print the checks enabled for a file, and the configuration" },
        },
        .examples = &.{
            "mc lint",
            "mc lint src/main.c src/util.c",
            "mc lint --fix src/main.c",
            "mc lint --list-checks",
        },
    },
    .{
        .name = "lsp",
        .group = .editor,
        .summary = "Start the language server on stdio",
        .usage = &.{"mc lsp [--stdio]"},
        .description = "Run the language server over stdio, for editors: diagnostics, navigation, completion, " ++
            "and formatting.",
        .options = &.{
            .{ .flags = "--stdio", .text = "Accepted and ignored; stdio is the only transport" },
        },
        .examples = &.{
            "mc lsp",
            "mc lsp --stdio",
        },
    },
    .{
        .name = "tcc",
        .group = .advanced,
        .summary = "Run the embedded tcc driver ('mc tcc --help')",
        .passthrough = true,
    },
};

/// `mc --help` rows that are not commands of their own.
const extra_rows = [_]struct { label: []const u8, summary: []const u8, group: Group }{
    .{ .label = "build <tcc args>", .summary = "Compile with raw tcc flags (-c, -S, -o, ...)", .group = .advanced },
};

pub fn find(name: []const u8) ?*const Command {
    for (&commands) |*c| if (std.mem.eql(u8, c.name, name)) return c;
    return null;
}

pub fn isHelpFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help");
}

/// Whether `-h`/`--help` comes before a `--` in `args`.
pub fn wantsHelp(args: []const []const u8) bool {
    for (args) |a| {
        if (std.mem.eql(u8, a, "--")) return false;
        if (isHelpFlag(a)) return true;
    }
    return false;
}

/// `mc --help`.
pub fn writeTop(w: *Io.Writer, version: []const u8) !void {
    var width: usize = 0;
    for (commands) |c| width = @max(width, c.name.len);
    for (extra_rows) |r| width = @max(width, r.label.len);

    try w.print("mc {s} - the all-in-one C toolchain\n\n", .{version});
    try w.writeAll("Usage:\n  mc <command> [arguments]\n  mc file.c [args...]\n");
    for (std.enums.values(Group)) |g| {
        try w.print("\n{s}:\n", .{g.title()});
        for (extra_rows) |r| if (r.group == g) try writeRow(w, width, r.label, r.summary);
        for (commands) |c| if (c.group == g) try writeRow(w, width, c.name, c.summary);
    }
    try w.writeAll("\nFlags:\n");
    try writeRow(w, width, "-h, --help", "Show help ('mc help <command>' for one command)");
    try writeRow(w, width, "-V, --version", "Print mc and tcc versions");
    try w.writeAll(
        \\
        \\Run 'mc <command> --help' for details.
        \\Docs: https://github.com/nightconcept/mc/tree/main/docs
        \\
    );
}

/// `mc <command> --help`.
pub fn writeCommand(w: *Io.Writer, c: *const Command) !void {
    try w.writeAll("Usage:\n");
    for (c.usage) |u| try w.print("  {s}\n", .{u});
    try w.writeAll("\n");
    try writeWrapped(w, c.description, 78);
    try w.writeAll("\nOptions:\n");
    var width: usize = help_option.flags.len;
    for (c.options) |o| width = @max(width, o.flags.len);
    for (c.options) |o| try writeRow(w, width, o.flags, o.text);
    try writeRow(w, width, help_option.flags, help_option.text);
    if (c.examples.len > 0) {
        try w.writeAll("\nExamples:\n");
        for (c.examples) |e| try w.print("  {s}\n", .{e});
    }
}

fn writeRow(w: *Io.Writer, width: usize, label: []const u8, text: []const u8) !void {
    try w.print("  {s}", .{label});
    try w.splatByteAll(' ', width - label.len + 3);
    try w.print("{s}\n", .{text});
}

/// `text`, word-wrapped at `columns`.
fn writeWrapped(w: *Io.Writer, text: []const u8, columns: usize) !void {
    var col: usize = 0;
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    while (words.next()) |word| {
        if (col > 0 and col + 1 + word.len > columns) {
            try w.writeAll("\n");
            col = 0;
        }
        if (col > 0) {
            try w.writeAll(" ");
            col += 1;
        }
        try w.writeAll(word);
        col += word.len;
    }
    try w.writeAll("\n");
}

/// Print `mc --help` to stdout.
pub fn printTop(io: Io, version: []const u8) !u8 {
    var buffer: [4096]u8 = undefined;
    var stdout = stdio.stdout(io, &buffer);
    try writeTop(&stdout.interface, version);
    try stdout.interface.flush();
    return 0;
}

/// Print `mc <command> --help` to stdout.
pub fn printCommand(io: Io, c: *const Command) !u8 {
    var buffer: [4096]u8 = undefined;
    var stdout = stdio.stdout(io, &buffer);
    try writeCommand(&stdout.interface, c);
    try stdout.interface.flush();
    return 0;
}

/// `mc <cmd>: <message>` and a pointer to the command's help, on stderr.
/// An empty `cmd` is mc itself. Returns the usage exit code.
pub fn usageError(io: Io, cmd: []const u8, comptime fmt: []const u8, args: anytype) !u8 {
    var buffer: [1024]u8 = undefined;
    var stderr = stdio.stderr(io, &buffer);
    try writeUsageError(&stderr.interface, cmd, fmt, args);
    try stderr.interface.flush();
    return usage_exit;
}

pub fn writeUsageError(w: *Io.Writer, cmd: []const u8, comptime fmt: []const u8, args: anytype) !void {
    const sep: []const u8 = if (cmd.len > 0) " " else "";
    try w.print("mc{s}{s}: " ++ fmt ++ "\n", .{ sep, cmd } ++ args);
    try w.print("Run 'mc{s}{s} --help' for usage.\n", .{ sep, cmd });
}

/// `mc <word>` for a word that is neither a command nor a file to run.
pub fn unknownCommand(io: Io, name: []const u8) !u8 {
    var buffer: [1024]u8 = undefined;
    var stderr = stdio.stderr(io, &buffer);
    try writeUnknownCommand(&stderr.interface, "", name);
    try stderr.interface.flush();
    return usage_exit;
}

/// `cmd` is "" for `mc <word>` and "help" for `mc help <word>`.
pub fn writeUnknownCommand(w: *Io.Writer, cmd: []const u8, name: []const u8) !void {
    const sep: []const u8 = if (cmd.len > 0) " " else "";
    try w.print("mc{s}{s}: unknown command '{s}'\n", .{ sep, cmd, name });
    if (suggest(name)) |s| try w.print("Did you mean 'mc {s}'?\n", .{s});
    try w.writeAll("Run 'mc --help' for usage.\n");
}

/// The command closest to a mistyped `name`, if it is close enough to be
/// what was meant: one edit (a swap of two neighbours is one), or two when
/// both words are longer than four letters.
pub fn suggest(name: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_d: usize = 3;
    const candidates = blk: {
        var names: [commands.len + 1][]const u8 = undefined;
        for (commands, 0..) |c, i| names[i] = c.name;
        names[commands.len] = "help";
        break :blk names;
    };
    for (candidates) |c| {
        const d = distance(name, c);
        const limit: usize = if (@min(c.len, name.len) > 4) 2 else 1;
        if (d <= limit and d < best_d and d < c.len and d < name.len) {
            best = c;
            best_d = d;
        }
    }
    return best;
}

/// Optimal-string-alignment edit distance: insertions, deletions,
/// substitutions, and swaps of adjacent letters each cost 1. Words longer
/// than 32 bytes are never close.
pub fn distance(a: []const u8, b: []const u8) usize {
    const max = 32;
    if (a.len > max or b.len > max) return std.math.maxInt(usize);
    var d: [max + 1][max + 1]usize = undefined;
    for (0..a.len + 1) |i| d[i][0] = i;
    for (0..b.len + 1) |j| d[0][j] = j;
    for (1..a.len + 1) |i| {
        for (1..b.len + 1) |j| {
            const cost: usize = if (a[i - 1] == b[j - 1]) 0 else 1;
            var v = @min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost);
            if (i > 1 and j > 1 and a[i - 1] == b[j - 2] and a[i - 2] == b[j - 1]) v = @min(v, d[i - 2][j - 2] + 1);
            d[i][j] = v;
        }
    }
    return d[a.len][b.len];
}

test "distance counts edits, with adjacent swaps as one" {
    try std.testing.expectEqual(@as(usize, 0), distance("build", "build"));
    try std.testing.expectEqual(@as(usize, 1), distance("biuld", "build"));
    try std.testing.expectEqual(@as(usize, 1), distance("tst", "test"));
    try std.testing.expectEqual(@as(usize, 1), distance("lintt", "lint"));
    try std.testing.expectEqual(@as(usize, 3), distance("", "fmt"));
    try std.testing.expectEqual(@as(usize, 5), distance("build", "x"));
}

test "suggest names a close command and nothing for a far word" {
    try std.testing.expectEqualStrings("build", suggest("biuld").?);
    try std.testing.expectEqualStrings("test", suggest("tset").?);
    try std.testing.expectEqualStrings("update", suggest("updte").?);
    try std.testing.expectEqualStrings("help", suggest("hepl").?);
    try std.testing.expectEqualStrings("lint", suggest("lnt").?);
    try std.testing.expectEqual(@as(?[]const u8, null), suggest("x"));
    try std.testing.expectEqual(@as(?[]const u8, null), suggest("hello"));
    try std.testing.expectEqual(@as(?[]const u8, null), suggest("compile"));
}

test "wantsHelp stops at --" {
    try std.testing.expect(wantsHelp(&.{ "src", "--help" }));
    try std.testing.expect(wantsHelp(&.{"-h"}));
    try std.testing.expect(!wantsHelp(&.{ "--", "--help" }));
    try std.testing.expect(!wantsHelp(&.{ "-hh", "--helpme" }));
}

test "every command's help has the shared sections" {
    for (&commands) |*c| {
        if (c.passthrough) continue;
        var buf: [4096]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        try writeCommand(&w, c);
        const out = w.buffered();
        try std.testing.expect(std.mem.startsWith(u8, out, "Usage:\n  mc "));
        try std.testing.expect(std.mem.indexOf(u8, out, "\nOptions:\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "  -h, --help ") != null);
        try std.testing.expect(c.examples.len >= 2 and c.examples.len <= 4);
        try std.testing.expect(std.mem.indexOf(u8, out, "\nExamples:\n") != null);
        for (c.usage) |u| try std.testing.expect(std.mem.startsWith(u8, u, "mc "));
        for (c.examples) |e| try std.testing.expect(std.mem.startsWith(u8, e, "mc "));
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| try std.testing.expect(line.len <= 80);
    }
}

test "mc --help lists every command once, aligned" {
    var buf: [4096]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeTop(&w, "1.2.3");
    const out = w.buffered();
    try std.testing.expect(std.mem.startsWith(u8, out, "mc 1.2.3 - the all-in-one C toolchain\n"));
    for (commands) |c| {
        var needle_buf: [32]u8 = undefined;
        const needle = try std.fmt.bufPrint(&needle_buf, "\n  {s}  ", .{c.name});
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, needle));
    }
    try std.testing.expect(std.mem.indexOf(u8, out, "\nRun 'mc <command> --help' for details.\n") != null);
    // Every summary starts in the same column.
    var col: ?usize = null;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "  ") or std.mem.startsWith(u8, line, "  mc ")) continue;
        const gap = std.mem.indexOf(u8, line[2..], "   ") orelse continue;
        var start = 2 + gap;
        while (line[start] == ' ') start += 1;
        if (col) |c0| try std.testing.expectEqual(c0, start) else col = start;
    }
}

test "usage errors name the command and point at its help" {
    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeUsageError(&w, "run", "unknown flag '{s}'", .{"--bogus"});
    try std.testing.expectEqualStrings("mc run: unknown flag '--bogus'\nRun 'mc run --help' for usage.\n", w.buffered());

    w = .fixed(&buf);
    try writeUnknownCommand(&w, "", "biuld");
    try std.testing.expectEqualStrings(
        "mc: unknown command 'biuld'\nDid you mean 'mc build'?\nRun 'mc --help' for usage.\n",
        w.buffered(),
    );
}
