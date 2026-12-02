//! Diagnostics for `mc lsp`: compiles an in-memory buffer with the libtcc that
//! is linked into `mc` (no subprocess, nothing written to disk) and turns the
//! messages tcc reports through its error callback into line-based
//! diagnostics.
//!
//! tcc reports `file:line: error|warning: text` (1-based line, no column),
//! prefixed by `In file included from file:line:` lines when the problem is
//! inside a header. Problems in headers are attributed to the `#include` line
//! of the open document that pulled them in (see docs/lsp.md).
//!
//! tcc stops at its first error, so `compileAll` re-compiles with the
//! failing function body blanked to find more; `narrow` turns a line into
//! the token a message names; and a preprocess-only run of the probe from
//! inactive.zig finds the inactive `#if` regions.

const std = @import("std");
const builtin = @import("builtin");
const ctoken = @import("ctoken.zig");
const inactive = @import("inactive.zig");

// ── libtcc (compiled into mc via tcc.c's ONE_SOURCE unity build) ────────────
const TCCState = opaque {};
const TCCErrorFunc = fn (?*anyopaque, [*:0]const u8) callconv(.c) void;
const TCC_OUTPUT_OBJ: c_int = 3;
const TCC_OUTPUT_PREPROCESS: c_int = 5;
extern fn tcc_new() ?*TCCState;
extern fn tcc_delete(s: *TCCState) void;
extern fn tcc_set_lib_path(s: *TCCState, path: [*:0]const u8) void;
extern fn tcc_set_error_func(s: *TCCState, opaque_ptr: ?*anyopaque, func: *const TCCErrorFunc) void;
extern fn tcc_set_options(s: *TCCState, str: [*:0]const u8) c_int;
extern fn tcc_add_include_path(s: *TCCState, path: [*:0]const u8) c_int;
extern fn tcc_define_symbol(s: *TCCState, sym: [*:0]const u8, value: ?[*:0]const u8) void;
extern fn tcc_set_output_type(s: *TCCState, output_type: c_int) c_int;
extern fn tcc_compile_string(s: *TCCState, buf: [*:0]const u8) c_int;

pub const Severity = enum(u8) {
    @"error" = 1,
    warning = 2,
};

pub const Diagnostic = struct {
    /// 0-based line in the checked document.
    line: u32,
    severity: Severity,
    message: []const u8,
};

pub const CompileOptions = struct {
    /// Extracted mc runtime (tcc's `-B` dir: tccdefs.h, system headers).
    runtime_dir: []const u8,
    /// Absolute include directories, in search order.
    include_dirs: []const []const u8,
    /// `NAME` or `NAME=VALUE`, as in mc.toml `build.defines`.
    defines: []const []const u8,
    /// For the extra-pass time budget; without it only `max_errors` caps
    /// the passes.
    io: ?std.Io = null,
};

/// What one check of a document found.
pub const Result = struct {
    diagnostics: []Diagnostic,
    /// Lines excluded by preprocessor conditionals (see inactive.zig).
    inactive: []inactive.Region,
    /// The branch probe's outcome, to pass back as `previous` next time.
    probed: ?Probed,
};

/// Which branch probes a preprocess run reached and saw fire, for the
/// preprocessor lines hashed into `key` (see `inactive.Probe.key`).
pub const Probed = struct {
    key: u64,
    /// Index 0 unused; see `inactive.regions`.
    fired: []const bool,
    reached: u32,
};

/// Stop re-compiling once this many errors are collected.
pub const max_errors = 5;
/// Another extra pass (after the first compile) starts only while the
/// extra passes so far took less than this.
pub const extra_pass_budget_ns: u64 = 100 * std.time.ns_per_ms;

/// Check `text` (the contents of `path`, or of an unsaved buffer when
/// `path` is null): compile it for diagnostics, re-compiling with failing
/// function bodies blanked to get past tcc's one error per compile (see
/// `compileAll`), then preprocess it once more for the inactive regions,
/// unless `previous` (the last check's `probed`) still applies: its
/// preprocessor lines are unchanged. Everything returned is allocated with
/// `arena`; free it by resetting the arena.
///
/// libtcc serializes compilations internally (a global semaphore around its
/// parser state), so concurrent calls are safe but do not run in parallel.
pub fn check(arena: std.mem.Allocator, opts: CompileOptions, path: ?[]const u8, text: []const u8, previous: ?Probed) !Result {
    // `#line` makes tcc report the document's own name instead of "<string>".
    const name = try lineDirectiveName(arena, path orelse "untitled.c");
    const diags = try compileAll(arena, opts, path, name, text);
    const probe = try inactive.buildProbe(arena, name, text) orelse
        return .{ .diagnostics = diags, .inactive = &.{}, .probed = null };
    const probed = if (previous) |p| (if (p.key == probe.key and p.fired.len == probe.conds.len + 1) p else null) else null;
    const outcome = probed orelse try runProbe(arena, opts, path, name, probe);
    return .{
        .diagnostics = diags,
        .inactive = try inactive.regions(arena, probe, outcome.fired, outcome.reached),
        .probed = outcome,
    };
}

const Mode = enum { compile, preprocess };

/// Run libtcc once over `source` and return its raw messages.
fn runTcc(arena: std.mem.Allocator, opts: CompileOptions, path: ?[]const u8, source: [:0]const u8, mode: Mode) ![]const []const u8 {
    const state = tcc_new() orelse return error.TccInitFailed;
    defer tcc_delete(state);

    var collector: Collector = .{ .arena = arena };
    tcc_set_error_func(state, &collector, Collector.callback);
    tcc_set_lib_path(state, try arena.dupeZ(u8, opts.runtime_dir));

    // tcc resolves `#include "x.h"` against the directory of the *real* file
    // being compiled; for a string that is "<string>", so add the document's
    // own directory explicitly to keep quoted includes working.
    if (path) |p| {
        if (std.fs.path.dirname(p)) |dir| _ = tcc_add_include_path(state, try arena.dupeZ(u8, dir));
    }
    for (opts.include_dirs) |dir| _ = tcc_add_include_path(state, try arena.dupeZ(u8, dir));
    for (opts.defines) |def| tcc_define_symbol(state, try arena.dupeZ(u8, def), null);
    tcc_define_symbol(state, "MC_TEST", null); // compile TEST() bodies as `mc test` does, so they get diagnostics
    switch (mode) {
        .compile => if (tcc_set_output_type(state, TCC_OUTPUT_OBJ) != 0) return error.TccInitFailed,
        .preprocess => {
            // `-bench` makes tcc's `-E` loop run the preprocessor without
            // printing anything (it would otherwise write the output to
            // stdout, which is the LSP pipe).
            _ = tcc_set_options(state, "-bench");
            if (tcc_set_output_type(state, TCC_OUTPUT_PREPROCESS) != 0) return error.TccInitFailed;
        },
    }
    _ = tcc_compile_string(state, source);
    if (collector.failed) return error.OutOfMemory;
    return collector.messages.items;
}

fn now(io: ?std.Io) u64 {
    const i = io orelse return 0;
    return @intCast(@max(0, std.Io.Clock.awake.now(i).nanoseconds));
}

/// Compile `text`; while tcc stops at an error inside a function body,
/// compile again with that body blanked (its contents replaced by spaces,
/// newlines kept so line numbers don't move) to find the next error. Stops
/// at `max_errors`, once the extra passes have used `extra_pass_budget_ns`,
/// when an error isn't inside a function body (blanking a declaration could
/// make up errors where it is used), or when a pass finds nothing new.
/// Diagnostics are de-duplicated across passes (warnings before the first
/// error come back every pass), and later passes report nothing on the
/// lines of a blanked body (see `insideAny`).
fn compileAll(arena: std.mem.Allocator, opts: CompileOptions, path: ?[]const u8, name: []const u8, text: []const u8) ![]Diagnostic {
    const Tcc = struct {
        opts: CompileOptions,
        path: ?[]const u8,
        name: []const u8,

        fn compile(self: @This(), a: std.mem.Allocator, buf: []const u8) ![]Diagnostic {
            const source = try std.fmt.allocPrintSentinel(a, "#line 1 \"{s}\"\n{s}", .{ self.name, buf }, 0);
            const messages = try runTcc(a, self.opts, self.path, source, .compile);
            const out = try a.alloc(Diagnostic, messages.len);
            for (messages, out) |msg, *d| d.* = try parseMessage(a, self.name, msg);
            return out;
        }

        fn clock(self: @This()) u64 {
            return now(self.opts.io);
        }
    };
    return collect(arena, Tcc{ .opts = opts, .path = path, .name = name }, text);
}

/// The pass loop of `compileAll`, over any `compiler` with
/// `compile(arena, text) ![]Diagnostic` and `clock() u64` (nanoseconds).
fn collect(arena: std.mem.Allocator, compiler: anytype, text: []const u8) ![]Diagnostic {
    var all: std.ArrayList(Diagnostic) = .empty;
    var blanked: std.ArrayList(Body) = .empty;
    var bodies: ?[]const Body = null;
    var buf: ?[]u8 = null;
    var errors: usize = 0;
    var extra_start: u64 = 0;
    var pass: usize = 0;
    while (true) : (pass += 1) {
        if (pass == 1) extra_start = compiler.clock();
        var fatal: ?Diagnostic = null;
        var progressed = false;
        for (try compiler.compile(arena, buf orelse text)) |d| {
            if (d.severity == .@"error") fatal = d;
            if (insideAny(blanked.items, d.line) or seen(all.items, d)) continue;
            if (d.severity == .@"error") {
                errors += 1;
                progressed = true;
            }
            try all.append(arena, d);
        }
        const err = fatal orelse break;
        if (!progressed or errors >= max_errors) break;
        if (pass > 0 and compiler.clock() -| extra_start >= extra_pass_budget_ns) break;
        if (bodies == null) bodies = try functionBodies(arena, text);
        const body = bodyAt(bodies.?, err.line) orelse break;
        if (buf == null) buf = try arena.dupe(u8, text);
        blank(buf.?, body);
        try blanked.append(arena, body);
    }
    return all.toOwnedSlice(arena);
}

fn seen(list: []const Diagnostic, d: Diagnostic) bool {
    for (list) |x| {
        if (x.line == d.line and x.severity == d.severity and std.mem.eql(u8, x.message, d.message)) return true;
    }
    return false;
}

/// A top-level function body: byte offsets of its `{` and `}` and their
/// 0-based lines.
pub const Body = struct { open: u32, close: u32, open_line: u32, close_line: u32 };

/// The function bodies at file scope, in order. A body is a `{` at depth 0
/// that follows a `)`, with no `=` earlier in the statement (so a compound
/// literal in an initializer doesn't count): function definitions and
/// macro wrappers such as `TEST(name) {`. `extern "C" {` is transparent.
/// When the braces don't balance (`#if` branches that each open one),
/// nothing after the imbalance is found.
pub fn functionBodies(arena: std.mem.Allocator, text: []const u8) ![]Body {
    const lexed = try ctoken.tokenize(arena, text);
    const lines = try ctoken.LineMap.init(arena, text);
    var out: std.ArrayList(Body) = .empty;
    var depth: u32 = 0;
    var open: ?u32 = null; // the `{` of the body being scanned
    var assigned = false; // `=` seen at depth 0 in this statement
    var prev: ?ctoken.Token = null;
    var prev2: ?ctoken.Token = null;
    for (lexed.tokens) |t| {
        if (t.kind == .directive) continue;
        defer {
            prev2 = prev;
            prev = t;
        }
        if (t.kind != .punct or t.end - t.start != 1) continue;
        const c = text[t.start];
        if (depth == 0) switch (c) {
            ';' => assigned = false,
            '=' => assigned = true,
            '{' => {
                const p = prev orelse {
                    depth = 1;
                    continue;
                };
                const extern_c = p.kind == .string and if (prev2) |q| q.is(text, .identifier, "extern") else false;
                if (extern_c) continue;
                open = if (p.isPunct(text, ')') and !assigned) t.start else null;
                depth = 1;
            },
            else => {},
        } else switch (c) {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) {
                    if (open) |o| try out.append(arena, .{
                        .open = o,
                        .close = t.start,
                        .open_line = lines.lineOf(o),
                        .close_line = lines.lineOf(t.start),
                    });
                    open = null;
                    assigned = false;
                }
            },
            else => {},
        }
    }
    return out.toOwnedSlice(arena);
}

/// The body whose lines, from the `{` line through the `}` line, hold
/// 0-based `line`.
pub fn bodyAt(bodies: []const Body, line: u32) ?Body {
    for (bodies) |b| {
        if (line >= b.open_line and line <= b.close_line) return b;
    }
    return null;
}

/// Lines of a blanked body, braces included. A later pass reports nothing
/// true there: the lines in between are blank, and on the brace lines it
/// can only add what blanking caused ("function might return no value"),
/// or repeat an error that blanking didn't remove (one in the signature).
fn insideAny(bodies: []const Body, line: u32) bool {
    for (bodies) |b| {
        if (line >= b.open_line and line <= b.close_line) return true;
    }
    return false;
}

/// Replace a body's contents (between the braces) with spaces, keeping
/// newlines so line numbers stay put.
pub fn blank(buf: []u8, body: Body) void {
    for (buf[body.open + 1 .. body.close]) |*c| {
        if (c.* != '\n') c.* = ' ';
    }
}

/// Preprocess the probe (see inactive.zig) without output and see which
/// branch probes tcc reports.
fn runProbe(arena: std.mem.Allocator, opts: CompileOptions, path: ?[]const u8, name: []const u8, probe: inactive.Probe) !Probed {
    const messages = try runTcc(arena, opts, path, probe.text, .preprocess);
    const fired = try arena.alloc(bool, probe.conds.len + 1);
    @memset(fired, false);
    var abort_line: ?u32 = null;
    for (messages) |msg| {
        if (inactive.firedSegment(msg)) |k| {
            if (k < fired.len) fired[k] = true;
            continue;
        }
        const d = try parseMessage(arena, name, msg);
        if (d.severity == .@"error") abort_line = @min(abort_line orelse d.line, d.line);
    }
    return .{ .key = probe.key, .fired = fired, .reached = inactive.reachedCount(probe, abort_line) };
}

const Collector = struct {
    arena: std.mem.Allocator,
    messages: std.ArrayList([]const u8) = .empty,
    failed: bool = false,

    fn callback(ctx: ?*anyopaque, msg: [*:0]const u8) callconv(.c) void {
        const self: *Collector = @ptrCast(@alignCast(ctx.?));
        const copy = self.arena.dupe(u8, std.mem.span(msg)) catch {
            self.failed = true;
            return;
        };
        self.messages.append(self.arena, copy) catch {
            self.failed = true;
        };
    }
};

/// The file name to put in `#line`: forward slashes (tcc normalizes them on
/// Windows anyway, and a backslash would start an escape in the string
/// literal) and no embedded quotes.
fn lineDirectiveName(arena: std.mem.Allocator, path: []const u8) ![]u8 {
    const out = try arena.dupe(u8, path);
    for (out) |*c| switch (c.*) {
        '\\' => c.* = '/',
        '"' => c.* = '_',
        else => {},
    };
    return out;
}

/// Compare a tcc-reported file name with the document name we gave it.
fn samePath(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        const nx = if (x == '\\') '/' else x;
        const ny = if (y == '\\') '/' else y;
        if (builtin.os.tag == .windows) {
            if (std.ascii.toLower(nx) != std.ascii.toLower(ny)) return false;
        } else if (nx != ny) return false;
    }
    return true;
}

const Location = struct { file: []const u8, line: u32 };

/// Split `file:line` (the file may itself contain `:`, e.g. `D:/x.c:3`).
fn splitLocation(s: []const u8) ?Location {
    const colon = std.mem.lastIndexOfScalar(u8, s, ':') orelse return null;
    const line = std.fmt.parseInt(u32, s[colon + 1 ..], 10) catch return null;
    return .{ .file = s[0..colon], .line = line };
}

/// Parse one tcc error-callback message. `main_file` is the name the
/// document was compiled under. Never fails on odd input: a message with no
/// usable location is attributed to the first line.
pub fn parseMessage(arena: std.mem.Allocator, main_file: []const u8, msg: []const u8) !Diagnostic {
    const include_prefix = "In file included from ";
    var include_line: ?u32 = null;
    var last: []const u8 = "";
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, msg, "\r\n"), '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, include_prefix)) {
            const loc_text = std.mem.trimEnd(u8, line[include_prefix.len..], ":");
            if (include_line == null) {
                if (splitLocation(loc_text)) |loc| {
                    if (samePath(loc.file, main_file)) include_line = loc.line;
                }
            }
        } else {
            last = line;
        }
    }

    var severity: Severity = .@"error";
    var prefix: []const u8 = "";
    var text: []const u8 = last;
    if (std.mem.indexOf(u8, last, ": error: ")) |i| {
        prefix = last[0..i];
        text = last[i + ": error: ".len ..];
    } else if (std.mem.indexOf(u8, last, ": warning: ")) |i| {
        severity = .warning;
        prefix = last[0..i];
        text = last[i + ": warning: ".len ..];
    }

    if (splitLocation(prefix)) |loc| {
        if (samePath(loc.file, main_file)) {
            return .{ .line = loc.line -| 1, .severity = severity, .message = text };
        }
        if (include_line) |inc| {
            return .{
                .line = inc -| 1,
                .severity = severity,
                .message = try std.fmt.allocPrint(arena, "In included file {s}:{d}: {s}", .{ loc.file, loc.line, text }),
            };
        }
    }
    return .{ .line = 0, .severity = severity, .message = text };
}

/// Character range (UTF-16 code units, the LSP default encoding) covering
/// the non-whitespace content of 0-based `line` in `text`; tcc gives no
/// column, so diagnostics underline the whole line. A blank or out-of-range
/// line yields an empty range at column 0.
pub fn lineSpan(text: []const u8, line: u32) Span {
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: u32 = 0;
    while (it.next()) |l| : (n += 1) {
        if (n != line) continue;
        const content = std.mem.trimEnd(u8, l, "\r");
        const trimmed_start = content.len - std.mem.trimStart(u8, content, " \t").len;
        const trimmed_end = std.mem.trimEnd(u8, content, " \t").len;
        if (trimmed_end <= trimmed_start) return .{ .start = 0, .end = 0 };
        const start = utf16Len(content[0..trimmed_start]);
        return .{ .start = start, .end = start + utf16Len(content[trimmed_start..trimmed_end]) };
    }
    return .{ .start = 0, .end = 0 };
}

/// The token a message names, to underline instead of the whole line: the
/// `X` of `... (got 'X')` (what tcc found where something else was
/// expected), else the first `'X'` in the message (`'foo' undeclared`,
/// `implicit declaration of function 'f'`), except in `'X' expected`, which
/// is about a token that is missing. Messages about an included header
/// name nothing on the `#include` line.
fn namedToken(message: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, message, "In included file ")) return null;
    if (std.mem.indexOf(u8, message, "(got ")) |i| {
        const rest = message[i + "(got ".len ..];
        if (rest.len < 3) return null;
        const q = rest[0];
        if (q != '\'' and q != '"') return null;
        const close = std.mem.lastIndexOf(u8, rest, &.{ q, ')' }) orelse return null;
        return if (close > 1) rest[1..close] else null;
    }
    const open = std.mem.indexOfScalar(u8, message, '\'') orelse return null;
    const close = std.mem.indexOfScalarPos(u8, message, open + 1, '\'') orelse return null;
    if (close == open + 1) return null;
    if (open == 0 and std.mem.startsWith(u8, message[close + 1 ..], " expected")) return null;
    return message[open + 1 .. close];
}

/// Narrow a diagnostic on 0-based `line` of `text` to the token its message
/// names (see `namedToken`) when that token occurs exactly once on the line;
/// null keeps the whole-line range. Comments and string literals on the
/// line don't count as occurrences. In a preprocessor line, identifiers
/// are matched as whole words.
pub fn narrow(arena: std.mem.Allocator, text: []const u8, line: u32, message: []const u8) !?Span {
    const name = namedToken(message) orelse return null;
    const content = lineText(text, line) orelse return null;
    const lexed = try ctoken.tokenize(arena, content);
    var found: ?[2]usize = null;
    if (lexed.tokens.len > 0 and lexed.tokens[0].kind == .directive) {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, content, from, name)) |i| : (from = i + 1) {
            const end = i + name.len;
            if (ctoken.isIdentChar(name[0]) and i > 0 and ctoken.isIdentChar(content[i - 1])) continue;
            if (ctoken.isIdentChar(name[name.len - 1]) and end < content.len and ctoken.isIdentChar(content[end])) continue;
            if (found != null) return null;
            found = .{ i, end };
        }
    } else {
        for (lexed.tokens) |t| {
            if (!std.mem.eql(u8, t.text(content), name)) continue;
            if (found != null) return null;
            found = .{ t.start, t.end };
        }
    }
    const at = found orelse return null;
    const start = utf16Len(content[0..at[0]]);
    return .{ .start = start, .end = start + utf16Len(content[at[0]..at[1]]) };
}

pub const Span = struct { start: u32, end: u32 };

/// 0-based `line` of `text` without its line break, or null past the end.
fn lineText(text: []const u8, line: u32) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: u32 = 0;
    while (it.next()) |l| : (n += 1) {
        if (n == line) return std.mem.trimEnd(u8, l, "\r");
    }
    return null;
}

/// Length of 0-based `line` of `text` in UTF-16 units (0 past the end).
pub fn lineLength(text: []const u8, line: u32) u32 {
    return utf16Len(lineText(text, line) orelse return 0);
}

fn utf16Len(s: []const u8) u32 {
    var n: u32 = 0;
    for (s) |c| {
        if (c & 0xC0 == 0x80) continue; // continuation byte
        n += if (c >= 0xF0) 2 else 1; // 4-byte sequences are surrogate pairs
    }
    return n;
}

test "parseMessage reads tcc errors and warnings in the document" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const e = try parseMessage(arena, "D:/proj/src/main.c", "D:/proj/src/main.c:3: error: ';' expected (got \"}\")");
    try std.testing.expectEqual(@as(u32, 2), e.line);
    try std.testing.expectEqual(Severity.@"error", e.severity);
    try std.testing.expectEqualStrings("';' expected (got \"}\")", e.message);

    const w = try parseMessage(arena, "/p/a.c", "/p/a.c:10: warning: implicit declaration of function 'f'");
    try std.testing.expectEqual(@as(u32, 9), w.line);
    try std.testing.expectEqual(Severity.warning, w.severity);
    try std.testing.expectEqualStrings("implicit declaration of function 'f'", w.message);
}

test "parseMessage attributes header problems to the #include line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const msg =
        "In file included from /p/src/main.c:2:\n" ++
        "In file included from /p/include/a.h:1:\n" ++
        "/p/include/b.h:4: error: declaration expected";
    const d = try parseMessage(arena, "/p/src/main.c", msg);
    try std.testing.expectEqual(@as(u32, 1), d.line);
    try std.testing.expectEqualStrings("In included file /p/include/b.h:4: declaration expected", d.message);
}

test "parseMessage falls back to the first line without a location" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const d = try parseMessage(arena, "/p/a.c", "tcc: error: file 'x.h' not found");
    try std.testing.expectEqual(@as(u32, 0), d.line);
    try std.testing.expectEqualStrings("file 'x.h' not found", d.message);

    const odd = try parseMessage(arena, "/p/a.c", "something unexpected");
    try std.testing.expectEqual(@as(u32, 0), odd.line);
    try std.testing.expectEqualStrings("something unexpected", odd.message);
}

test "lineSpan covers trimmed line content in UTF-16 units" {
    const text = "int a;\r\n    return 0 }  \n\n\xc3\xa9\xf0\x9f\x98\x80x";
    try std.testing.expectEqual(@as(u32, 0), lineSpan(text, 0).start);
    try std.testing.expectEqual(@as(u32, 6), lineSpan(text, 0).end);
    try std.testing.expectEqual(@as(u32, 4), lineSpan(text, 1).start);
    try std.testing.expectEqual(@as(u32, 14), lineSpan(text, 1).end);
    try std.testing.expectEqual(@as(u32, 0), lineSpan(text, 2).end);
    try std.testing.expectEqual(@as(u32, 4), lineSpan(text, 3).end); // é(1) + 😀(2) + x(1)
    try std.testing.expectEqual(@as(u32, 0), lineSpan(text, 99).end);
}

test "narrow underlines the token a message names when it occurs once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "int main(void) {\n    return foo + 1; // foo\n    x = x }\n    a = 'b' + \"foo\" + foo2;\n#if BAR(BAR_X)\n";

    const undeclared = (try narrow(arena, text, 1, "'foo' undeclared")).?;
    try std.testing.expectEqual(Span{ .start = 11, .end = 14 }, undeclared);
    // `got` names the token found where another was expected.
    try std.testing.expectEqual(Span{ .start = 10, .end = 11 }, (try narrow(arena, text, 2, "';' expected (got '}')")).?);
    try std.testing.expectEqual(Span{ .start = 10, .end = 11 }, (try narrow(arena, text, 2, "';' expected (got \"}\")")).?);
    // A missing token isn't on the line; no quote, nothing to narrow.
    try std.testing.expectEqual(@as(?Span, null), try narrow(arena, text, 2, "';' expected"));
    try std.testing.expectEqual(@as(?Span, null), try narrow(arena, text, 2, "identifier expected"));
    // Twice on the line (or not at all): keep the whole line.
    try std.testing.expectEqual(@as(?Span, null), try narrow(arena, text, 2, "'x' undeclared"));
    try std.testing.expectEqual(@as(?Span, null), try narrow(arena, text, 3, "'foo' undeclared"));
    try std.testing.expectEqual(@as(?Span, null), try narrow(arena, text, 0, "'bar' undeclared"));
    // Whole words in a preprocessor line.
    try std.testing.expectEqual(Span{ .start = 4, .end = 7 }, (try narrow(arena, text, 4, "macro 'BAR' used with too few args")).?);
    try std.testing.expectEqual(@as(?Span, null), try narrow(arena, text, 1, "In included file a.h:1: 'foo' undeclared"));
}

test "functionBodies finds file-scope bodies only" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        "struct S { int a; };\n" ++ // 0
        "int *p = (int[]){ 1, 2 };\n" ++ // 1
        "extern \"C\" {\n" ++ // 2
        "int f(void) {\n" ++ // 3
        "    if (1) { return 1; }\n" ++ // 4
        "}\n" ++ // 5
        "}\n" ++ // 6
        "TEST(t) { EXPECT(1); }\n"; // 7
    const bodies = try functionBodies(arena, text);
    try std.testing.expectEqual(@as(usize, 2), bodies.len);
    try std.testing.expectEqual(@as(u32, 3), bodies[0].open_line);
    try std.testing.expectEqual(@as(u32, 5), bodies[0].close_line);
    try std.testing.expectEqual(@as(u32, 7), bodies[1].open_line);
    try std.testing.expectEqual(@as(u32, 7), bodies[1].close_line);
    try std.testing.expectEqual(bodies[0], bodyAt(bodies, 4).?);
    try std.testing.expectEqual(@as(?Body, null), bodyAt(bodies, 1));
    try std.testing.expectEqual(@as(?Body, null), bodyAt(bodies, 6));
}

test "blank keeps braces and line breaks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "int f(void) {\n    return x;\n}\nint g(void) { return 1; }\n";
    const bodies = try functionBodies(arena, text);
    const buf = try arena.dupe(u8, text);
    blank(buf, bodies[0]);
    try std.testing.expectEqualStrings("int f(void) {\n             \n}\nint g(void) { return 1; }\n", buf);
    try std.testing.expect(insideAny(bodies[0..1], 0));
    try std.testing.expect(insideAny(bodies[0..1], 2));
    try std.testing.expect(!insideAny(bodies[0..1], 3));
}

/// A stand-in for tcc in `collect` tests: warns at each `WARN`, warns
/// "function might return no value" at the `}` of a body left empty, and
/// stops at the first `BAD` with an error, as tcc stops at its first error.
const FakeCompiler = struct {
    passes: *usize,
    /// Nanoseconds each `clock` call advances.
    tick: u64 = 0,
    time: *u64,

    fn compile(self: FakeCompiler, a: std.mem.Allocator, buf: []const u8) ![]Diagnostic {
        self.passes.* += 1;
        var out: std.ArrayList(Diagnostic) = .empty;
        const bodies = try functionBodies(a, buf);
        var it = std.mem.splitScalar(u8, buf, '\n');
        var line: u32 = 0;
        while (it.next()) |l| : (line += 1) {
            if (std.mem.indexOf(u8, l, "WARN") != null) try out.append(a, .{ .line = line, .severity = .warning, .message = "w" });
            for (bodies) |b| {
                if (b.close_line == line and std.mem.trim(u8, buf[b.open + 1 .. b.close], " \n").len == 0)
                    try out.append(a, .{ .line = line, .severity = .warning, .message = "function might return no value" });
            }
            if (std.mem.indexOf(u8, l, "BAD") != null) {
                try out.append(a, .{ .line = line, .severity = .@"error", .message = "'BAD' undeclared" });
                break;
            }
        }
        return out.items;
    }

    fn clock(self: FakeCompiler) u64 {
        self.time.* += self.tick;
        return self.time.*;
    }
};

test "collect blanks failing bodies, de-duplicates and stops outside a body" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        "int a(void) {\n" ++ // 0
        "    WARN;\n" ++ // 1
        "    BAD;\n" ++ // 2
        "}\n" ++ // 3
        "int b(void) { WARN; BAD; }\n" ++ // 4
        "struct S { BAD; };\n" ++ // 5
        "int c(void) { BAD; }\n"; // 6
    var passes: usize = 0;
    var time: u64 = 0;
    const got = try collect(arena, FakeCompiler{ .passes = &passes, .time = &time }, text);
    // The WARN on line 1 comes back each pass but is listed once; the
    // "might return no value" that blanking causes is dropped; the error in
    // the struct ends it, so `c` is never checked.
    const want = [_]struct { u32, Severity }{ .{ 1, .warning }, .{ 2, .@"error" }, .{ 4, .warning }, .{ 4, .@"error" }, .{ 5, .@"error" } };
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try std.testing.expectEqual(w[0], g.line);
        try std.testing.expectEqual(w[1], g.severity);
    }
    try std.testing.expectEqual(@as(usize, 3), passes);
}

test "collect stops at max_errors and at the time budget" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var text: std.ArrayList(u8) = .empty;
    for (0..8) |i| try text.print(arena, "int f{d}(void) {{ BAD; }}\n", .{i});

    var passes: usize = 0;
    var time: u64 = 0;
    const capped = try collect(arena, FakeCompiler{ .passes = &passes, .time = &time }, text.items);
    try std.testing.expectEqual(@as(usize, max_errors), capped.len);
    try std.testing.expectEqual(@as(usize, max_errors), passes);

    // Each pass "takes" 60 ms: the first extra pass starts, the second
    // starts too (60 ms used so far), the third doesn't (120 ms).
    passes = 0;
    const timed = try collect(arena, FakeCompiler{ .passes = &passes, .time = &time, .tick = 60 * std.time.ns_per_ms }, text.items);
    try std.testing.expectEqual(@as(usize, 3), timed.len);
    try std.testing.expectEqual(@as(usize, 3), passes);
}
