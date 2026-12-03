//! textDocument/formatting and rangeFormatting: run the formatter on the
//! open buffer's text (not the file on disk) and turn its output into
//! line-based TextEdits.
//!
//! The formatter sits behind `Tool`, a tagged union: mc's native formatter
//! (the one `mc fmt` runs, in-process) or, with MC_FMT_ENGINE=clang-format,
//! an external clang-format. The server code only sees `format` and
//! `lineEdits`.

const std = @import("std");
const ctoken = @import("cparse").ctoken;
const fmt_pkg = @import("fmt");

/// How long one formatter run may take before it is killed.
pub const timeout_ms: i64 = 5000;

/// Middles (after the common first and last lines are dropped) bigger than
/// this many line pairs get one edit instead of a line diff: the diff table
/// is `old * new` cells.
pub const max_diff_cells: usize = 4 * 1024 * 1024;

pub const Tool = union(enum) {
    /// mc's own formatter (src/fmt), run in-process.
    native,
    /// The clang-format executable at this path (found like `mc fmt` finds it).
    clang_format: []const u8,

    pub fn name(self: Tool) []const u8 {
        return switch (self) {
            .native => "mc fmt",
            .clang_format => "clang-format",
        };
    }
};

pub const Request = struct {
    text: []const u8,
    /// The document's path: picks the language and, for a `file` style, the
    /// `.clang-format` to use. Need not exist (untitled buffers).
    path: []const u8,
    /// A clang-format `--style` value, as `mc fmt` resolves it (clang-format
    /// only; the native formatter resolves the style itself).
    style: []const u8 = "",
    /// The project root, for the native formatter's style lookup.
    project_root: []const u8 = ".",
    /// Only reformat these 1-based lines (inclusive); null = everything.
    lines: ?[2]u32 = null,
    /// Working directory for the tool (the project root).
    cwd: ?[]const u8 = null,
};

pub const Outcome = union(enum) {
    /// The formatted text of the whole document.
    formatted: []const u8,
    /// Why it failed, for the error response.
    failed: []const u8,
};

/// Format `req.text`. Never returns a tool failure as an error: a missing
/// tool, a crash, a non-zero exit or a timeout comes back as `.failed`.
pub fn format(tool: Tool, arena: std.mem.Allocator, io: std.Io, req: Request) error{OutOfMemory}!Outcome {
    return switch (tool) {
        .native => native(arena, io, req),
        .clang_format => |exe| clangFormat(exe, arena, io, req),
    };
}

fn native(arena: std.mem.Allocator, io: std.Io, req: Request) error{OutOfMemory}!Outcome {
    return switch (try fmt_pkg.formatSource(io, arena, req.project_root, req.path, req.text, req.lines)) {
        .formatted => |f| .{ .formatted = f.text },
        .unsafe => .{ .failed = "mc fmt: internal error: formatting would change the code; nothing was changed" },
    };
}

fn clangFormat(exe: []const u8, arena: std.mem.Allocator, io: std.Io, req: Request) error{OutOfMemory}!Outcome {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, exe);
    try argv.append(arena, try std.fmt.allocPrint(arena, "--style={s}", .{req.style}));
    try argv.append(arena, try std.fmt.allocPrint(arena, "--assume-filename={s}", .{req.path}));
    if (req.lines) |l| try argv.append(arena, try std.fmt.allocPrint(arena, "--lines={d}:{d}", .{ l[0], l[1] }));

    const failed = struct {
        fn f(a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!Outcome {
            return .{ .failed = try std.fmt.allocPrint(a, "clang-format " ++ fmt, args) };
        }
    }.f;

    var child = std.process.spawn(io, .{
        .argv = argv.items,
        .cwd = if (req.cwd) |c| .{ .path = c } else .inherit,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    }) catch |err| return failed(arena, "could not be started: {s}", .{@errorName(err)});
    // Does nothing once `wait` has returned; kills a child that timed out.
    defer child.kill(io);

    // clang-format reads all of its input before it writes anything, so
    // writing the whole buffer first cannot deadlock on a full stdout pipe.
    child.stdin.?.writeStreamingAll(io, req.text) catch |err| {
        child.stdin.?.close(io);
        child.stdin = null;
        return failed(arena, "stopped reading its input: {s}", .{@errorName(err)});
    };
    child.stdin.?.close(io);
    child.stdin = null;

    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi: std.Io.File.MultiReader = undefined;
    multi.init(arena, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    var multi_live = true;
    defer if (multi_live) multi.deinit();

    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } };
    const deadline = timeout.toDeadline(io);
    const read_error: ?anyerror = while (multi.fill(4096, deadline)) |_| {} else |err| switch (err) {
        error.EndOfStream => if (multi.checkAnyError()) |_| null else |e| e,
        else => err,
    };
    if (read_error) |err| {
        // Stop the child before `multi.deinit` cancels the pending reads:
        // that waits for them, and they only end when the child's side of
        // the pipes closes. Our ends are closed after the reads are gone.
        const pipes = [_]std.Io.File{ child.stdout.?, child.stderr.? };
        child.stdout = null;
        child.stderr = null;
        child.kill(io);
        multi.deinit();
        multi_live = false;
        for (pipes) |f| f.close(io);
        if (err == error.Timeout) return failed(arena, "took longer than {d} s and was stopped", .{@divTrunc(timeout_ms, 1000)});
        return failed(arena, "output could not be read: {s}", .{@errorName(err)});
    }

    const term = child.wait(io) catch |err| return failed(arena, "could not be waited for: {s}", .{@errorName(err)});
    const stdout = multi.reader(0).buffered();
    const stderr = std.mem.trim(u8, multi.reader(1).buffered(), " \t\r\n");
    switch (term) {
        .exited => |code| if (code != 0) {
            const first = if (std.mem.indexOfScalar(u8, stderr, '\n')) |nl| std.mem.trimEnd(u8, stderr[0..nl], "\r") else stderr;
            return failed(arena, "failed (exit code {d}){s}{s}", .{ code, if (first.len > 0) ": " else "", first });
        },
        else => return failed(arena, "crashed", .{}),
    }
    return .{ .formatted = try arena.dupe(u8, stdout) };
}

// ── text diff → edits ───────────────────────────────────────────────────────

/// A replacement in the old text: bytes `[start, end)` become `text`.
pub const Edit = struct { start: u32, end: u32, text: []const u8 };

/// An LSP TextEdit (positions in UTF-16 code units).
pub const TextEdit = struct {
    range: struct { start: ctoken.Position, end: ctoken.Position },
    newText: []const u8,
};

/// Start offset of every line of `text` (a line includes its `\n` or
/// `\r\n`; a trailing line without one counts, an empty one after the last
/// `\n` doesn't), plus `text.len` at the end.
fn lineStarts(arena: std.mem.Allocator, text: []const u8) ![]u32 {
    var starts: std.ArrayList(u32) = .empty;
    try starts.append(arena, 0);
    for (text, 0..) |c, i| {
        if (c == '\n' and i + 1 < text.len) try starts.append(arena, @intCast(i + 1));
    }
    if (text.len > 0) try starts.append(arena, @intCast(text.len));
    return starts.items;
}

fn lineAt(text: []const u8, starts: []const u32, i: usize) []const u8 {
    return text[starts[i]..starts[i + 1]];
}

/// The edits that turn `old` into `new`, by whole lines (line breaks
/// included, so a CRLF ⇄ LF change is an edit). Unchanged lines at the
/// start and end are skipped; the rest is diffed line by line (longest
/// common subsequence) and every run of changed lines becomes one edit.
/// When that middle part is too big to diff (`max_diff_cells`), it is one
/// edit. Edits are in order and don't overlap; empty when equal.
pub fn lineEdits(arena: std.mem.Allocator, old: []const u8, new: []const u8) ![]Edit {
    if (std.mem.eql(u8, old, new)) return &.{};
    const os = try lineStarts(arena, old);
    const ns = try lineStarts(arena, new);
    const n = os.len - 1;
    const m = ns.len - 1;

    var prefix: usize = 0;
    while (prefix < n and prefix < m and std.mem.eql(u8, lineAt(old, os, prefix), lineAt(new, ns, prefix))) prefix += 1;
    var suffix: usize = 0;
    while (suffix < n - prefix and suffix < m - prefix and
        std.mem.eql(u8, lineAt(old, os, n - 1 - suffix), lineAt(new, ns, m - 1 - suffix))) suffix += 1;

    const a = n - prefix - suffix;
    const b = m - prefix - suffix;
    var out: std.ArrayList(Edit) = .empty;
    const whole: Edit = .{ .start = os[prefix], .end = os[n - suffix], .text = new[ns[prefix]..ns[m - suffix]] };
    if (a == 0 or b == 0 or (a + 1) * (b + 1) > max_diff_cells) {
        try out.append(arena, whole);
        return out.items;
    }

    // lcs[i][j]: LCS length of old middle lines i.. and new middle lines j..
    const w = b + 1;
    const lcs = try arena.alloc(u32, (a + 1) * w);
    defer arena.free(lcs);
    @memset(lcs, 0);
    var i: usize = a;
    while (i > 0) {
        i -= 1;
        var j: usize = b;
        while (j > 0) {
            j -= 1;
            lcs[i * w + j] = if (std.mem.eql(u8, lineAt(old, os, prefix + i), lineAt(new, ns, prefix + j)))
                lcs[(i + 1) * w + j + 1] + 1
            else
                @max(lcs[(i + 1) * w + j], lcs[i * w + j + 1]);
        }
    }

    // Walk the table; a run of deletions/insertions between two kept lines
    // is one hunk.
    i = 0;
    var j: usize = 0;
    var hunk: ?[2]usize = null; // where the current hunk started (old, new)
    while (i < a or j < b) {
        const same = i < a and j < b and std.mem.eql(u8, lineAt(old, os, prefix + i), lineAt(new, ns, prefix + j));
        if (same) {
            if (hunk) |h| try out.append(arena, .{
                .start = os[prefix + h[0]],
                .end = os[prefix + i],
                .text = new[ns[prefix + h[1]]..ns[prefix + j]],
            });
            hunk = null;
            i += 1;
            j += 1;
            continue;
        }
        if (hunk == null) hunk = .{ i, j };
        if (j < b and (i == a or lcs[i * w + j + 1] >= lcs[(i + 1) * w + j])) j += 1 else i += 1;
    }
    if (hunk) |h| try out.append(arena, .{
        .start = os[prefix + h[0]],
        .end = os[prefix + a],
        .text = new[ns[prefix + h[1]]..ns[prefix + b]],
    });
    return out.items;
}

/// `edits` (against `old`) as LSP TextEdits with UTF-16 positions.
pub fn toTextEdits(arena: std.mem.Allocator, old: []const u8, edits: []const Edit) ![]TextEdit {
    const map: ctoken.LineMap = try .init(arena, old);
    const out = try arena.alloc(TextEdit, edits.len);
    for (edits, out) |e, *o| o.* = .{
        .range = .{ .start = map.position(old, e.start), .end = map.position(old, e.end) },
        .newText = e.text,
    };
    return out;
}

/// The 1-based inclusive line span for clang-format's `--lines` from an LSP
/// range (0-based lines). A range ending at column 0 of a later line stops
/// at the line before (a selection of whole lines).
pub fn rangeLines(start: ctoken.Position, end: ctoken.Position) [2]u32 {
    var last = @max(start.line, end.line);
    if (end.character == 0 and end.line > start.line) last -= 1;
    return .{ start.line + 1, last + 1 };
}

// ── tests ───────────────────────────────────────────────────────────────────

fn applyEdits(arena: std.mem.Allocator, old: []const u8, edits: []const Edit) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: u32 = 0;
    for (edits) |e| {
        try std.testing.expect(e.start >= at and e.end >= e.start);
        try out.appendSlice(arena, old[at..e.start]);
        try out.appendSlice(arena, e.text);
        at = e.end;
    }
    try out.appendSlice(arena, old[at..]);
    return out.items;
}

fn expectRoundTrip(arena: std.mem.Allocator, old: []const u8, new: []const u8) ![]Edit {
    const edits = try lineEdits(arena, old, new);
    try std.testing.expectEqualStrings(new, try applyEdits(arena, old, edits));
    return edits;
}

test "lineEdits: equal texts give no edits" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const e = try expectRoundTrip(arena_state.allocator(), "int x;\n", "int x;\n");
    try std.testing.expectEqual(@as(usize, 0), e.len);
}

test "lineEdits: separate changed lines become separate edits" {
    const old = "int main(void) {\nint x=1;\n    int y;\nreturn x;\n}\n";
    const new = "int main(void) {\n    int x = 1;\n    int y;\n    return x;\n}\n";
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const e = try expectRoundTrip(arena_state.allocator(), old, new);
    try std.testing.expectEqual(@as(usize, 2), e.len);
    try std.testing.expectEqualStrings("    int x = 1;\n", e[0].text);
    try std.testing.expectEqualStrings("int x=1;\n", old[e[0].start..e[0].end]);
    try std.testing.expectEqualStrings("    return x;\n", e[1].text);
}

test "lineEdits: joined and split lines, insertions and deletions" {
    const cases = [_][2][]const u8{
        .{ "int main(void){int x=1;return x;}\n", "int main(void) {\n    int x = 1;\n    return x;\n}\n" },
        .{ "a\nb\nc\n", "a\nc\n" },
        .{ "a\nc\n", "a\nb\nc\n" },
        .{ "a\nb", "a\nb\n" },
        .{ "", "x\n" },
        .{ "x\n", "" },
        .{ "a\nb\nc\nd\ne\n", "a\nB\nc\nD\ne\nf\n" },
    };
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    for (cases) |c| _ = try expectRoundTrip(arena_state.allocator(), c[0], c[1]);
}

test "lineEdits: CRLF lines compare with their line breaks" {
    const old = "int a;\r\nint  b;\r\nint c;\r\n";
    const new = "int a;\r\nint b;\r\nint c;\r\n";
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const e = try expectRoundTrip(arena_state.allocator(), old, new);
    try std.testing.expectEqual(@as(usize, 1), e.len);
    try std.testing.expectEqualStrings("int  b;\r\n", old[e[0].start..e[0].end]);

    // A line-break-only change is still an edit.
    const lf = try expectRoundTrip(arena_state.allocator(), "a\r\nb\r\n", "a\nb\n");
    try std.testing.expect(lf.len > 0);
}

test "toTextEdits: positions are lines and UTF-16 columns" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Edits start at line starts; the last line has no line break and
    // holds a 4-byte character (two UTF-16 units) and a 2-byte one.
    const old = "// \xc3\xa9\r\nint  x;\r\nchar *s = \"\xf0\x9f\x98\x80\xc3\xa9\";";
    const new = "// \xc3\xa9\r\nint x;\r\nchar *s = \"\xf0\x9f\x98\x80\xc3\xa9\";\r\n";
    const edits = try lineEdits(arena, old, new);
    const te = try toTextEdits(arena, old, edits);
    try std.testing.expectEqual(@as(usize, 1), te.len);
    try std.testing.expectEqual(ctoken.Position{ .line = 1, .character = 0 }, te[0].range.start);
    // The end of the text: line 2, after `char *s = "` (11) + 2 + 1 + `";` (2).
    try std.testing.expectEqual(ctoken.Position{ .line = 2, .character = 16 }, te[0].range.end);
    try std.testing.expectEqualStrings("int x;\r\nchar *s = \"\xf0\x9f\x98\x80\xc3\xa9\";\r\n", te[0].newText);
}

test "lineEdits: an oversized middle is one edit" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var old: std.ArrayList(u8) = .empty;
    var new: std.ArrayList(u8) = .empty;
    try old.appendSlice(arena, "head\n");
    try new.appendSlice(arena, "head\n");
    for (0..2100) |k| {
        try old.print(arena, "o{d}\n", .{k});
        try new.print(arena, "n{d}\n", .{k});
    }
    try old.appendSlice(arena, "tail\n");
    try new.appendSlice(arena, "tail\n");
    const edits = try lineEdits(arena, old.items, new.items);
    try std.testing.expectEqual(@as(usize, 1), edits.len);
    try std.testing.expectEqual(@as(u32, 5), edits[0].start);
    try std.testing.expectEqualStrings(new.items[5 .. new.items.len - 5], edits[0].text);
}

test "rangeLines: whole-line selections stop before the end line" {
    try std.testing.expectEqual([2]u32{ 2, 3 }, rangeLines(.{ .line = 1, .character = 4 }, .{ .line = 2, .character = 1 }));
    try std.testing.expectEqual([2]u32{ 2, 2 }, rangeLines(.{ .line = 1, .character = 0 }, .{ .line = 2, .character = 0 }));
    try std.testing.expectEqual([2]u32{ 4, 4 }, rangeLines(.{ .line = 3, .character = 0 }, .{ .line = 3, .character = 0 }));
}

test "format: the native formatter formats a buffer and a line range" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "int f(void){\nint x=1;\nint  y=2;\nreturn x+y;\n}\n";
    const whole = try format(.native, arena, std.testing.io, .{ .text = text, .path = "mc-no-such-dir/x.c", .project_root = "mc-no-such-dir" });
    try std.testing.expectEqualStrings("int f(void) {\n    int x = 1;\n    int y = 2;\n    return x + y;\n}\n", whole.formatted);
    const ranged = try format(.native, arena, std.testing.io, .{ .text = text, .path = "mc-no-such-dir/x.c", .project_root = "mc-no-such-dir", .lines = .{ 3, 3 } });
    try std.testing.expectEqualStrings("int f(void){\nint x=1;\n    int y = 2;\nreturn x+y;\n}\n", ranged.formatted);
}

test "format: a line range breaks its long lines and leaves the others" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call = "compute_the_first_value(first_argument_value, second_argument_value, third_argument_value, fourth_argument_value);\n";
    const text = try std.mem.concat(arena, u8, &.{ "int f(void){\nint x=", call, "int y=", call, "return x+y;\n}\n" });
    const ranged = try format(.native, arena, std.testing.io, .{ .text = text, .path = "mc-no-such-dir/x.c", .project_root = "mc-no-such-dir", .lines = .{ 3, 3 } });
    const want = try std.mem.concat(arena, u8, &.{
        "int f(void){\nint x=",                                                                                     call,
        "    int y = compute_the_first_value(first_argument_value, second_argument_value, third_argument_value,\n", "                                    fourth_argument_value);\n",
        "return x+y;\n}\n",
    });
    try std.testing.expectEqualStrings(want, ranged.formatted);
}

test "format: a tool that can't be started is a failure, not an error" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const missing = if (@import("builtin").os.tag == .windows) "Z:/mc-no-such-dir/clang-format.exe" else "/mc-no-such-dir/clang-format";
    const outcome = try format(.{ .clang_format = missing }, arena_state.allocator(), std.testing.io, .{
        .text = "int x;\n",
        .path = "x.c",
        .style = "LLVM",
    });
    try std.testing.expect(outcome == .failed);
    try std.testing.expect(std.mem.startsWith(u8, outcome.failed, "clang-format could not be started"));
}
