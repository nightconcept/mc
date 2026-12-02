//! Diagnostics for `mc lsp`: compiles an in-memory buffer with the libtcc that
//! is linked into `mc` (no subprocess, nothing written to disk) and turns the
//! messages tcc reports through its error callback into line-based
//! diagnostics.
//!
//! tcc reports `file:line: error|warning: text` (1-based line, no column),
//! prefixed by `In file included from file:line:` lines when the problem is
//! inside a header. Problems in headers are attributed to the `#include` line
//! of the open document that pulled them in (see docs/lsp.md).

const std = @import("std");
const builtin = @import("builtin");

// ── libtcc (compiled into mc via tcc.c's ONE_SOURCE unity build) ────────────
const TCCState = opaque {};
const TCCErrorFunc = fn (?*anyopaque, [*:0]const u8) callconv(.c) void;
const TCC_OUTPUT_OBJ: c_int = 3;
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
    c_standard: []const u8,
    /// Absolute include directories, in search order.
    include_dirs: []const []const u8,
    /// `NAME` or `NAME=VALUE`, as in mc.toml `build.defines`.
    defines: []const []const u8,
};

/// Compile `text` (the contents of `path`, or of an unsaved buffer when
/// `path` is null) and return its diagnostics. Everything returned is
/// allocated with `arena`; free it by resetting the arena.
///
/// libtcc serializes compilations internally (a global semaphore around its
/// parser state), so concurrent calls are safe but do not run in parallel.
pub fn check(arena: std.mem.Allocator, opts: CompileOptions, path: ?[]const u8, text: []const u8) ![]Diagnostic {
    const state = tcc_new() orelse return error.TccInitFailed;
    defer tcc_delete(state);

    var collector: Collector = .{ .arena = arena };
    tcc_set_error_func(state, &collector, Collector.callback);
    tcc_set_lib_path(state, try arena.dupeZ(u8, opts.runtime_dir));
    _ = tcc_set_options(state, try std.fmt.allocPrintSentinel(arena, "-std={s}", .{opts.c_standard}, 0));

    // tcc resolves `#include "x.h"` against the directory of the *real* file
    // being compiled; for a string that is "<string>", so add the document's
    // own directory explicitly to keep quoted includes working.
    if (path) |p| {
        if (std.fs.path.dirname(p)) |dir| _ = tcc_add_include_path(state, try arena.dupeZ(u8, dir));
    }
    for (opts.include_dirs) |dir| _ = tcc_add_include_path(state, try arena.dupeZ(u8, dir));
    for (opts.defines) |def| tcc_define_symbol(state, try arena.dupeZ(u8, def), null);
    if (tcc_set_output_type(state, TCC_OUTPUT_OBJ) != 0) return error.TccInitFailed;

    // `#line` makes tcc report the document's own name instead of "<string>".
    const name = try lineDirectiveName(arena, path orelse "untitled.c");
    const source = try std.fmt.allocPrintSentinel(arena, "#line 1 \"{s}\"\n{s}", .{ name, text }, 0);
    _ = tcc_compile_string(state, source);
    if (collector.failed) return error.OutOfMemory;

    const out = try arena.alloc(Diagnostic, collector.messages.items.len);
    for (collector.messages.items, out) |msg, *d| d.* = try parseMessage(arena, name, msg);
    return out;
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
pub fn lineSpan(text: []const u8, line: u32) struct { start: u32, end: u32 } {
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
