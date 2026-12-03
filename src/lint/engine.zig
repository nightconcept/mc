//! Lint one file's text: run the enabled native checks, add the compiler's
//! diagnostics, apply NOLINT comments and `WarningsAsErrors`, and return
//! the findings in source order.

const std = @import("std");
const source = @import("source.zig");
const config = @import("config.zig");
const rules = @import("rules.zig");
const nolint = @import("nolint.zig");
const diagnostics = @import("diagnostics.zig");
const fix = @import("fix.zig");

pub const Finding = rules.Finding;
pub const Severity = rules.Severity;

/// A diagnostic from compiling the file with tcc (see `Compiler`).
pub const CompileDiag = struct {
    /// 0-based line.
    line: u32,
    /// 1-based byte column, when known.
    column: ?u32 = null,
    severity: Severity,
    message: []const u8,
};

pub const LineRange = source.LineRange;

/// What compiling the file gave: its diagnostics and inactive lines.
pub const Compiled = struct {
    diags: []const CompileDiag = &.{},
    inactive: []const LineRange = &.{},
};

pub const Result = struct {
    findings: []const Finding,
    /// Findings dropped by NOLINT comments.
    suppressed: u32,
    /// The analysed source, for printing snippets.
    text: []const u8,
    line_starts: []const u32,
};

pub fn lintText(arena: std.mem.Allocator, path: []const u8, text: []const u8, cfg: *const config.Config, compiled: Compiled) !Result {
    return lintTextWith(arena, path, text, cfg, compiled, true);
}

/// `lintText`, with the native checks skipped when `native` is false
/// (`mc lint --syntax-only`: the compiler's diagnostics only). Native
/// findings on lines the compiler found inactive are dropped: like
/// clang-tidy, mc lints the code that is compiled.
pub fn lintTextWith(arena: std.mem.Allocator, path: []const u8, text: []const u8, cfg: *const config.Config, compiled: Compiled, native: bool) !Result {
    var src = try source.Source.init(arena, path, text);
    try src.markInactive(compiled.inactive);
    var found: std.ArrayList(Finding) = .empty;
    if (native) try rules.runAll(arena, &src, cfg, &found);
    if (compiled.inactive.len > 0) {
        var kept_native: usize = 0;
        for (found.items) |f| {
            const line = src.file.lines.lineOf(f.offset);
            const skipped = for (compiled.inactive) |r| {
                if (line >= r.first and line <= r.last) break true;
            } else false;
            if (skipped) continue;
            found.items[kept_native] = f;
            kept_native += 1;
        }
        found.shrinkRetainingCapacity(kept_native);
    }

    const starts = src.file.lines.starts;
    for (compiled.diags) |d| {
        const check = if (d.severity == .@"error") "clang-diagnostic-error" else diagnostics.tccCheckName(d.message);
        if (d.severity == .warning and !cfg.enabled(check)) continue;
        const line_start = if (d.line < starts.len) starts[d.line] else @as(u32, @intCast(src.text.len));
        const col = (d.column orelse firstNonBlank(src.text, line_start)) -| 1;
        try found.append(arena, .{
            .check = check,
            .offset = @min(line_start + col, @as(u32, @intCast(src.text.len))),
            .message = d.message,
            .severity = d.severity,
        });
    }

    const sup = try nolint.scan(arena, src.text);
    var kept: std.ArrayList(Finding) = .empty;
    var suppressed: u32 = 0;
    for (found.items) |f| {
        const fatal = f.severity == .@"error" and std.mem.eql(u8, f.check, "clang-diagnostic-error");
        if (!fatal and sup.suppressed(src.file.lines.lineOf(f.offset), f.check)) {
            suppressed += 1;
            continue;
        }
        var g = f;
        if (cfg.isError(f.check)) g.severity = .@"error";
        try kept.append(arena, g);
    }
    for (sup.unmatched) |u| try kept.append(arena, .{
        .check = "clang-tidy-nolint",
        .offset = u.offset,
        .message = u.message,
        .severity = .@"error",
    });

    std.mem.sort(Finding, kept.items, {}, lessThan);
    // The same finding twice (a rule reaching one token two ways).
    var out: std.ArrayList(Finding) = .empty;
    for (kept.items) |f| {
        if (out.items.len > 0) {
            const p = out.items[out.items.len - 1];
            if (p.offset == f.offset and std.mem.eql(u8, p.check, f.check) and std.mem.eql(u8, p.message, f.message)) continue;
        }
        try out.append(arena, f);
    }
    return .{ .findings = out.items, .suppressed = suppressed, .text = src.text, .line_starts = starts };
}

fn lessThan(_: void, a: Finding, b: Finding) bool {
    if (a.offset != b.offset) return a.offset < b.offset;
    return std.mem.lessThan(u8, a.check, b.check);
}

/// 1-based column of the first non-blank byte of the line at `start`.
fn firstNonBlank(text: []const u8, start: u32) u32 {
    var i = start;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
    return i - start + 1;
}

// ── test helper ─────────────────────────────────────────────────────────────

pub const Expect = struct { line: u32, col: u32, check: []const u8 };

/// Lint `text` (as `path`) with `checks` laid over nothing (`-*` first is
/// implied) and expect exactly the findings `want` (1-based line/col).
pub fn expectFindings(path: []const u8, checks: []const u8, text: []const u8, want: []const Expect) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cfg = try config.merge(arena, "-*", &.{}, .{ .checks = checks });
    const r = try lintText(arena, path, text, &cfg, .{});
    var ok = r.findings.len == want.len;
    if (ok) for (r.findings, want) |f, w| {
        const lc = lineCol(r, f.offset);
        if (lc[0] != w.line or lc[1] != w.col or !std.mem.eql(u8, f.check, w.check)) ok = false;
    };
    if (!ok) {
        std.debug.print("\nexpected:\n", .{});
        for (want) |w| std.debug.print("  {d}:{d} [{s}]\n", .{ w.line, w.col, w.check });
        std.debug.print("got:\n", .{});
        for (r.findings) |f| {
            const lc = lineCol(r, f.offset);
            std.debug.print("  {d}:{d} [{s}] {s}\n", .{ lc[0], lc[1], f.check, f.message });
        }
        return error.TestUnexpectedResult;
    }
}

/// Lint as `expectFindings` does, apply each finding's automatic fix in
/// order (skipping overlapping ones, as `mc lint --fix`), and expect `want`.
pub fn expectFixed(path: []const u8, checks: []const u8, text: []const u8, want: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cfg = try config.merge(arena, "-*", &.{}, .{ .checks = checks });
    const r = try lintText(arena, path, text, &cfg, .{});
    var edits: std.ArrayList([]const fix.Edit) = .empty;
    for (r.findings) |f| for (f.fixes) |x| if (x.auto) try edits.append(arena, x.edits);
    const applied = try fix.apply(arena, text, edits.items);
    try std.testing.expectEqualStrings(want, applied.text);
}

/// Lint as `expectFindings` does and apply each fix of each finding on its
/// own (alternatives included); expect the texts `want`, in order, and
/// `auto` to say which fixes `mc lint --fix` would apply.
pub fn expectFixes(path: []const u8, checks: []const u8, text: []const u8, want: []const []const u8, auto: []const bool) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cfg = try config.merge(arena, "-*", &.{}, .{ .checks = checks });
    const r = try lintText(arena, path, text, &cfg, .{});
    var got: std.ArrayList([]const u8) = .empty;
    var got_auto: std.ArrayList(bool) = .empty;
    for (r.findings) |f| for (f.fixes) |x| {
        try got.append(arena, try fix.applyEdits(arena, text, x.edits));
        try got_auto.append(arena, x.auto);
    };
    try std.testing.expectEqual(want.len, got.items.len);
    for (want, got.items) |w, g| try std.testing.expectEqualStrings(w, g);
    try std.testing.expectEqualSlices(bool, auto, got_auto.items);
}

pub fn lineCol(r: Result, offset: u32) [2]u32 {
    var line: u32 = 0;
    while (line + 1 < r.line_starts.len and r.line_starts[line + 1] <= offset) line += 1;
    return .{ line + 1, offset - r.line_starts[line] + 1 };
}

test "NOLINT suppresses findings; WarningsAsErrors promotes; compiler errors stay" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\int f(int a) {
        \\    if (a = 1) a++; // NOLINT(clang-diagnostic-parentheses)
        \\    if (a = 2) a++;
        \\    if (a = 3) a++; // NOLINT
        \\    return a;
        \\}
        \\
    ;
    var cfg = try config.merge(arena, "-*", &.{}, .{ .checks = "clang-diagnostic-*,readability-braces-around-statements", .warnings_as_errors = "clang-diagnostic-*" });
    const r = try lintText(arena, "a.c", text, &cfg, .{ .diags = &.{
        .{ .line = 3, .severity = .@"error", .message = "boom" },
        .{ .line = 4, .severity = .warning, .message = "implicit declaration of function 'g'" },
    } });
    var got: std.ArrayList(u8) = .empty;
    for (r.findings) |f| {
        const lc = lineCol(r, f.offset);
        try got.print(arena, "{d}:{d}:{s}:{s}\n", .{ lc[0], lc[1], @tagName(f.severity), f.check });
    }
    try std.testing.expectEqualStrings(
        \\2:15:warning:readability-braces-around-statements
        \\3:11:error:clang-diagnostic-parentheses
        \\3:15:warning:readability-braces-around-statements
        \\4:5:error:clang-diagnostic-error
        \\5:5:error:clang-diagnostic-implicit-function-declaration
        \\
    , got.items);
    try std.testing.expectEqual(@as(u32, 3), r.suppressed);
}

test "inactive lines: no findings there, and uses there don't count" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\static int helper(void) { return 1; }
        \\#if ORIGCODE
        \\int f(int a) { if (a = 1) return helper(); return 0; }
        \\#endif
        \\
    ;
    const cfg = try config.merge(arena, "-*", &.{}, .{ .checks = "clang-diagnostic-*" });
    const r = try lintText(arena, "a.c", text, &cfg, .{ .inactive = &.{.{ .first = 2, .last = 2 }} });
    try std.testing.expectEqual(@as(usize, 1), r.findings.len);
    try std.testing.expectEqualStrings("clang-diagnostic-unused-function", r.findings[0].check);
}
