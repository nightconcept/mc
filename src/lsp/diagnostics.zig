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
const ctoken = @import("cparse").ctoken;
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
    /// Compile with tcc's `-Wall` (`mc lint`; the editor keeps tcc's
    /// default warnings).
    warn_all: bool = false,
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
    if (opts.warn_all) _ = tcc_set_options(state, "-Wall");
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
    if (quotesTypes(message)) return null;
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

/// Messages whose quotes hold C types (`cannot convert 'char [4]' to
/// 'double'`), not tokens of the line: a one-word type such as `'int'`
/// would otherwise match a declaration's `int`.
fn quotesTypes(message: []const u8) bool {
    const prefixes = [_][]const u8{
        "cannot convert '",
        "type '", // type 'T' does not match any association
        "pointer type mismatch in ",
        "type mismatch in conditional expression",
    };
    for (prefixes) |p| if (std.mem.startsWith(u8, message, p)) return true;
    return false;
}

/// Narrow a diagnostic on 0-based `line` of `text`: to the token its
/// message names (see `namedToken`) when that token occurs exactly once on
/// the line, or for the messages about an assignment to the expression
/// involved (see `narrowExpr`); null keeps the whole-line range. Comments
/// and string literals on the line don't count as occurrences. In a
/// preprocessor line, identifiers are matched as whole words.
pub fn narrow(arena: std.mem.Allocator, text: []const u8, line: u32, message: []const u8) !?Span {
    const name = namedToken(message) orelse {
        const part: ExprPart = if (std.mem.eql(u8, message, "assignment of read-only location"))
            .target
        else if (std.mem.startsWith(u8, message, "cannot convert '"))
            .value
        else
            return null;
        return narrowExpr(arena, lineText(text, line) orelse return null, part);
    };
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

/// Which side of a modification `narrowExpr` underlines.
const ExprPart = enum {
    /// The object written: `*a` in `*a = *b;`, `c` in `c++;` or `c += 2;`,
    /// `b` in `struct S b = a;` ("assignment of read-only location").
    target,
    /// The value assigned: `buf` in `double d = buf;`, or the operand of
    /// `return p;` when the line assigns nothing ("cannot convert").
    value,
};

/// tcc names no token in these messages, so find the expression from the
/// line's tokens. Only when the line holds exactly one modification
/// (`=`, a compound assignment, `++`/`--`; for `.value`, one assignment or
/// else one `return`); otherwise, or when the tokens don't fit, null.
fn narrowExpr(arena: std.mem.Allocator, content: []const u8, part: ExprPart) !?Span {
    const toks = (try ctoken.tokenize(arena, content)).tokens;
    if (toks.len == 0 or toks[0].kind == .directive) return null;
    const x: Expr = .{ .src = content, .toks = toks };
    const range = (switch (part) {
        .target => x.modifiedOperand(),
        .value => x.assignedValue(),
    }) orelse return null;
    const s = toks[range[0]].start;
    const e = toks[range[1]].end;
    const start = utf16Len(content[0..s]);
    return .{ .start = start, .end = start + utf16Len(content[s..e]) };
}

/// The tokens of one line, read as just enough of an expression to find an
/// assignment's operands. Ranges are inclusive token indices.
const Expr = struct {
    src: []const u8,
    toks: []const ctoken.Token,

    const Op = struct { first: usize, last: usize, assign: bool };

    fn isP(x: Expr, k: usize, c: u8) bool {
        return x.toks[k].isPunct(x.src, c);
    }

    fn touching(x: Expr, a: usize, b: usize) bool {
        return x.toks[a].end == x.toks[b].start;
    }

    /// An identifier, literal, `)` or `]`: what ends an operand.
    fn endsOperand(x: Expr, k: usize) bool {
        const t = x.toks[k];
        return switch (t.kind) {
            .identifier, .number, .string, .char => true,
            else => x.isP(k, ')') or x.isP(k, ']'),
        };
    }

    /// The assignments (`=`, `+=`, `<<=`, ...) and increments (`++`,
    /// `--`) on the line, up to 2 (more is as ambiguous as 2). tcc splits
    /// none of them (ctoken only joins `->` and `...`), so they are runs of
    /// touching one-character tokens.
    fn ops(x: Expr, out: *[2]Op) usize {
        var n: usize = 0;
        var k: usize = 0;
        while (k < x.toks.len and n < out.len) : (k += 1) {
            const next_touches = k + 1 < x.toks.len and x.touching(k, k + 1);
            if ((x.isP(k, '+') or x.isP(k, '-')) and next_touches and x.isP(k + 1, x.src[x.toks[k].start])) {
                out[n] = .{ .first = k, .last = k + 1, .assign = false };
                n += 1;
                k += 1;
                continue;
            }
            if (!x.isP(k, '=')) continue;
            if (next_touches and x.isP(k + 1, '=')) { // `==`
                k += 1;
                continue;
            }
            var first = k;
            if (k > 0 and x.touching(k - 1, k)) {
                const c = x.src[x.toks[k - 1].start];
                if (x.toks[k - 1].kind == .punct and x.toks[k - 1].end - x.toks[k - 1].start == 1) switch (c) {
                    '+', '-', '*', '/', '%', '&', '|', '^' => first = k - 1,
                    // `<<=`/`>>=`, but `<=`/`>=` compare.
                    '<', '>' => if (k > 1 and x.touching(k - 2, k - 1) and x.isP(k - 2, c)) {
                        first = k - 2;
                    } else continue,
                    '!' => continue,
                    else => {},
                };
            }
            out[n] = .{ .first = first, .last = k, .assign = true };
            n += 1;
        }
        return n;
    }

    /// The operand the line's only modification writes.
    fn modifiedOperand(x: Expr) ?[2]usize {
        var buf: [2]Op = undefined;
        if (x.ops(&buf) != 1) return null;
        const op = buf[0];
        if (op.assign or (op.first > 0 and x.endsOperand(op.first - 1))) return x.operandBefore(op.first);
        return x.operandAfter(op.last + 1);
    }

    /// What the line's only assignment stores, else what its `return`
    /// returns: up to a `;` or `,` outside brackets, a bracket that closes
    /// one opened before, or the end of the line.
    fn assignedValue(x: Expr) ?[2]usize {
        var buf: [2]Op = undefined;
        const n = x.ops(&buf);
        var assigns: usize = 0;
        var from: ?usize = null;
        for (buf[0..n]) |op| if (op.assign) {
            assigns += 1;
            from = op.last + 1;
        };
        if (assigns > 1) return null;
        if (assigns == 0) {
            for (x.toks, 0..) |t, k| if (t.is(x.src, .identifier, "return")) {
                if (from != null) return null;
                from = k + 1;
            };
        }
        const v0 = from orelse return null;
        var depth: usize = 0;
        var k = v0;
        while (k < x.toks.len) : (k += 1) {
            if (x.isP(k, '(') or x.isP(k, '[') or x.isP(k, '{')) depth += 1;
            if (x.isP(k, ')') or x.isP(k, ']') or x.isP(k, '}')) {
                if (depth == 0) break;
                depth -= 1;
            }
            if (depth == 0 and (x.isP(k, ';') or x.isP(k, ','))) break;
        }
        if (k == v0) return null;
        return .{ v0, k - 1 };
    }

    /// The operand ending right before token `end`: a name with `.x`,
    /// `->x`, `[i]` and `(...)` parts, behind unary `*`s. Stops at a second
    /// name, so `struct S b` gives `b` and `int *p` gives `p`.
    fn operandBefore(x: Expr, end: usize) ?[2]usize {
        if (end == 0) return null;
        var first: ?usize = null;
        var k = end;
        var after_name = false;
        while (k > 0) {
            const i = k - 1;
            if (x.isP(i, ')') or x.isP(i, ']')) {
                // `[i]` and `(args)` follow a name; `if (c) e` is no call.
                if (after_name) break;
                const open = x.matchBack(i) orelse return null;
                first = open;
                k = open;
                after_name = false;
            } else if (x.toks[i].kind == .identifier) {
                if (after_name) break;
                first = i;
                k = i;
                after_name = true;
            } else if (first != null and (x.isP(i, '.') or x.toks[i].is(x.src, .punct, "->"))) {
                k = i;
                after_name = false;
            } else break;
        }
        var f = first orelse return null;
        while (f > 0 and x.isP(f - 1, '*') and (f < 2 or !x.endsOperand(f - 2))) f -= 1;
        return .{ f, end - 1 };
    }

    /// The operand starting at token `start` (after a prefix `++`/`--`).
    fn operandAfter(x: Expr, start: usize) ?[2]usize {
        var k = start;
        while (k < x.toks.len and x.isP(k, '*')) k += 1;
        if (k >= x.toks.len) return null;
        if (x.toks[k].kind == .identifier) {
            k += 1;
        } else if (x.isP(k, '(')) {
            k = (x.matchForward(k) orelse return null) + 1;
        } else return null;
        while (k < x.toks.len) {
            const member = x.isP(k, '.') or x.toks[k].is(x.src, .punct, "->");
            if (member and k + 1 < x.toks.len and x.toks[k + 1].kind == .identifier) {
                k += 2;
            } else if (x.isP(k, '[')) {
                k = (x.matchForward(k) orelse return null) + 1;
            } else break;
        }
        return .{ start, k - 1 };
    }

    fn matchBack(x: Expr, close: usize) ?usize {
        var depth: usize = 0;
        var k = close + 1;
        while (k > 0) {
            k -= 1;
            if (x.isP(k, ')') or x.isP(k, ']')) depth += 1;
            if (x.isP(k, '(') or x.isP(k, '[')) {
                depth -= 1;
                if (depth == 0) return k;
            }
        }
        return null;
    }

    fn matchForward(x: Expr, open: usize) ?usize {
        var depth: usize = 0;
        for (open..x.toks.len) |k| {
            if (x.isP(k, '(') or x.isP(k, '[')) depth += 1;
            if (x.isP(k, ')') or x.isP(k, ']')) {
                depth -= 1;
                if (depth == 0) return k;
            }
        }
        return null;
    }
};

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

/// The text `narrow` underlines for `message` on the only line of `line`,
/// or null for the whole line.
fn narrowed(arena: std.mem.Allocator, line: []const u8, message: []const u8) !?[]const u8 {
    const span = try narrow(arena, line, 0, message) orelse return null;
    return line[span.start..span.end]; // ASCII in these tests
}

test "parseMessage reads the messages of the upstream tcc merge" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { []const u8, u32, Severity, []const u8 };
    const cases = [_]Case{
        .{ "/p/a.c:5: warning: assignment of read-only location", 4, .warning, "assignment of read-only location" },
        .{ "/p/a.c:20: error: cannot convert 'char [4]' to 'double'", 19, .@"error", "cannot convert 'char [4]' to 'double'" },
        .{ "/p/a.c:3: error: cannot convert 'extern int ()' to 'double'", 2, .@"error", "cannot convert 'extern int ()' to 'double'" },
        // With `#pragma comment(option, "-Werror")` the warning is an error.
        .{ "/p/a.c:7: error: assignment of read-only location", 6, .@"error", "assignment of read-only location" },
        // Raised while relocating for `-run`, so never in the LSP's OBJ
        // compiles; with no location it would land on line 0.
        .{ "tcc: error: thread-local storage not supported with -run", 0, .@"error", "thread-local storage not supported with -run" },
        .{ "tcc: warning: linker symbol 'end' already defined", 0, .warning, "linker symbol 'end' already defined" },
    };
    for (cases) |c| {
        const d = try parseMessage(arena, "/p/a.c", c[0]);
        try std.testing.expectEqual(c[1], d.line);
        try std.testing.expectEqual(c[2], d.severity);
        try std.testing.expectEqualStrings(c[3], d.message);
    }
}

test "narrow: read-only assignments underline the object written" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const msg = "assignment of read-only location";
    const Case = struct { []const u8, ?[]const u8 };
    const cases = [_]Case{
        .{ "    *a = *b; /* warn */", "*a" },
        .{ "    struct S b = a;", "b" },
        .{ "    const int *p = q;", "p" },
        .{ "    s.inner.values[1] = 2;", "s.inner.values[1]" },
        .{ "    p->v = x == y;", "p->v" },
        .{ "    (*p).v = 1;", "(*p).v" },
        .{ "    c += 2;", "c" },
        .{ "    flags <<= 1;", "flags" },
        .{ "    if (a <= b && c != d) e = 1;", "e" },
        .{ "    c++;", "c" },
        .{ "    --p->count;", "p->count" },
        .{ "    arr[i]--;", "arr[i]" },
        .{ "    pointer = 0;", "pointer" },
        // More than one modification: tcc says which only by line.
        .{ "    c++; --c; c += 2;", null },
        .{ "    a = b = 1;", null },
        .{ "    f(x);", null },
        .{ "#define SET(x) x = 1", null },
    };
    for (cases) |c| {
        errdefer std.debug.print("line `{s}`\n", .{c[0]});
        const got = try narrowed(a, c[0], msg);
        if (c[1]) |want| try std.testing.expectEqualStrings(want, got.?) else try std.testing.expectEqual(@as(?[]const u8, null), got);
    }
}

test "narrow: conversions underline the value, never the quoted types" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const Case = struct { []const u8, []const u8, ?[]const u8 };
    const cases = [_]Case{
        .{ "    double dd = buf;", "cannot convert 'char [4]' to 'double'", "buf" },
        .{ "    d = (double)buf; // char", "cannot convert 'extern char [4]' to 'double'", "(double)buf" },
        .{ "    double x = 1, y = p;", "cannot convert 'char *' to 'double'", null },
        .{ "    x = scale(p, 2);", "cannot convert 'char *' to 'double'", "scale(p, 2)" },
        .{ "    return p;", "cannot convert 'char *' to 'double'", "p" },
        .{ "    return g;", "cannot convert 'extern int ()' to 'double'", "g" },
        .{ "    h(p);", "cannot convert 'char *' to 'double'", null },
        // 'int' is a type here, not the `int` of the declaration.
        .{ "    int n = 1; s = n;", "cannot convert 'int' to 'struct S'", null },
        .{ "    s = n; int x;", "cannot convert 'int' to 'struct S'", "n" },
        .{ "    return p == q; // int", "pointer type mismatch in comparison('int *' and 'double *')", null },
        .{ "    int r = *(c ? p : q);", "pointer type mismatch in conditional expression ('int *' and 'double *')", null },
        .{ "    int r = c ? s : 1; int", "type mismatch in conditional expression (have 'struct S' and 'int')", null },
        .{ "    _Generic(x, int: 1);", "type 'int' does not match any association", null },
    };
    for (cases) |c| {
        errdefer std.debug.print("line `{s}` message `{s}`\n", .{ c[0], c[1] });
        const got = try narrowed(a, c[0], c[1]);
        if (c[2]) |want| try std.testing.expectEqualStrings(want, got.?) else try std.testing.expectEqual(@as(?[]const u8, null), got);
    }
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
