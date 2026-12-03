//! The native checks: one function per check, each named after the
//! clang-tidy check (or clang warning, `clang-diagnostic-<flag>`) it
//! implements, so `.clang-tidy` globs select them. A check only reports
//! what the real one would; where it can't tell without types, it stays
//! silent (precision over recall). See docs/lint.md for the list and
//! docs/exec-plans/active/003-native-lint.md for how each was measured
//! against clang-tidy.

const std = @import("std");
const source = @import("source.zig");
const config = @import("config.zig");
const bugprone = @import("bugprone.zig");
const readability = @import("readability.zig");
const misc = @import("misc.zig");
const diag = @import("diagnostics.zig");
const fix = @import("fix.zig");

pub const Source = source.Source;
pub const Config = config.Config;

pub const Severity = enum { warning, @"error" };
pub const Edit = fix.Edit;
pub const Fix = fix.Fix;

pub const Finding = struct {
    check: []const u8,
    /// Byte offset in the file.
    offset: u32,
    message: []const u8,
    severity: Severity = .warning,
    /// Fix-its (see fix.zig): at most one with `auto` set, which `mc lint
    /// --fix` applies; the others are alternatives for the editor.
    fixes: []const Fix = &.{},
};

/// What a check function gets.
pub const Ctx = struct {
    src: *const Source,
    cfg: *const Config,
    arena: std.mem.Allocator,
    findings: *std.ArrayList(Finding),
    /// The check being run (its options are read with `cfg.option`).
    check: []const u8 = "",

    pub fn report(self: *Ctx, offset: u32, comptime f: []const u8, args: anytype) !void {
        try self.findings.append(self.arena, .{
            .check = self.check,
            .offset = offset,
            .message = try std.fmt.allocPrint(self.arena, f, args),
        });
    }

    /// `report` with fix-its attached (`fx` lives in the arena).
    pub fn reportFix(self: *Ctx, offset: u32, fx: []const Fix, comptime f: []const u8, args: anytype) !void {
        try self.findings.append(self.arena, .{
            .check = self.check,
            .offset = offset,
            .message = try std.fmt.allocPrint(self.arena, f, args),
            .fixes = fx,
        });
    }

    /// One fix, as a slice for `reportFix` (empty when `f` is null).
    pub fn oneFix(self: *Ctx, f: ?Fix) ![]const Fix {
        const one = f orelse return &.{};
        return self.arena.dupe(Fix, &.{one});
    }

    /// Report at the start of token `tok`.
    pub fn reportTok(self: *Ctx, tok: u32, comptime f: []const u8, args: anytype) !void {
        return self.report(self.src.toks[tok].start, f, args);
    }

    /// Report a second check name from the same pass (only if enabled).
    pub fn reportAs(self: *Ctx, check: []const u8, offset: u32, comptime f: []const u8, args: anytype) !void {
        if (!self.cfg.enabled(check)) return;
        try self.findings.append(self.arena, .{
            .check = check,
            .offset = offset,
            .message = try std.fmt.allocPrint(self.arena, f, args),
        });
    }

    pub fn optionInt(self: *const Ctx, name: []const u8, default: i64) i64 {
        return self.cfg.optionInt(self.check, name, default);
    }

    pub fn optionBool(self: *const Ctx, name: []const u8, default: bool) bool {
        return self.cfg.optionBool(self.check, name, default);
    }
};

pub const Check = struct {
    name: []const u8,
    run: *const fn (*Ctx) anyerror!void,
    /// One line for `mc lint --list-checks` and the docs.
    summary: []const u8,
};

/// Every native check, by name. `clang-diagnostic-*` names other than
/// these come from tcc's own warnings (see diagnostics.zig).
pub const checks = [_]Check{
    .{ .name = "bugprone-assignment-in-if-condition", .run = bugprone.assignmentInIfCondition, .summary = "any assignment inside an `if` condition" },
    .{ .name = "bugprone-macro-parentheses", .run = bugprone.macroParentheses, .summary = "macro bodies and arguments that need parentheses" },
    .{ .name = "bugprone-sizeof-expression", .run = bugprone.sizeofExpression, .summary = "`sizeof(sizeof(...))` and `sizeof(<integer literal>)`" },
    .{ .name = "bugprone-suspicious-semicolon", .run = bugprone.suspiciousSemicolon, .summary = "`if (x);` and loops whose `;` ends the body by mistake" },
    .{ .name = "bugprone-suspicious-string-compare", .run = bugprone.suspiciousStringCompare, .summary = "`strcmp`-family results used as booleans or compared to odd constants" },
    .{ .name = "bugprone-switch-missing-default-case", .run = bugprone.switchMissingDefaultCase, .summary = "a `switch` over integer cases without `default`" },
    .{ .name = "bugprone-unsafe-functions", .run = bugprone.unsafeFunctions, .summary = "`gets`, `bzero`, `setbuf`, `rewind`, ... and their replacements" },
    .{ .name = "cert-err33-c", .run = misc.certErr33c, .summary = "ignored return values of standard functions that report errors" },
    .{ .name = "clang-diagnostic-empty-body", .run = diag.emptyBody, .summary = "`if (x);` and loops with an empty body on the same line" },
    .{ .name = "clang-diagnostic-parentheses", .run = diag.parentheses, .summary = "an assignment used as a condition without extra parentheses" },
    .{ .name = "clang-diagnostic-unused-function", .run = diag.unusedFunction, .summary = "a `static` function that is never used" },
    .{ .name = "clang-diagnostic-unused-variable", .run = diag.unusedVariable, .summary = "a local or `static` variable that is never used" },
    .{ .name = "clang-diagnostic-unused-const-variable", .run = diag.unusedConstVariable, .summary = "a `static const` variable that is never used" },
    .{ .name = "misc-unused-parameters", .run = misc.unusedParameters, .summary = "a named parameter the function body never uses" },
    .{ .name = "readability-braces-around-statements", .run = readability.bracesAroundStatements, .summary = "`if`/`else`/loop bodies without braces" },
    .{ .name = "readability-duplicate-include", .run = readability.duplicateInclude, .summary = "the same header included twice" },
    .{ .name = "readability-else-after-return", .run = readability.elseAfterReturn, .summary = "`else` after a branch that returns, breaks or continues" },
};

/// What runs with no configuration: the checks with no false positives
/// against clang-tidy on the corpus and few findings on well-kept code
/// (see the plan's measurements). Configuration is appended to this.
pub const default_checks = "clang-diagnostic-*," ++
    "bugprone-macro-parentheses," ++
    "bugprone-sizeof-expression," ++
    "bugprone-suspicious-semicolon," ++
    "bugprone-suspicious-string-compare," ++
    "bugprone-unsafe-functions," ++
    "readability-duplicate-include";

pub fn find(name: []const u8) ?*const Check {
    for (&checks) |*c| if (std.mem.eql(u8, c.name, name)) return c;
    return null;
}

/// Run every enabled native check over `src`, appending to `out`.
pub fn runAll(arena: std.mem.Allocator, src: *const Source, cfg: *const Config, out: *std.ArrayList(Finding)) !void {
    var ctx: Ctx = .{ .src = src, .cfg = cfg, .arena = arena, .findings = out };
    for (checks) |c| {
        if (!cfg.enabled(c.name)) continue;
        ctx.check = c.name;
        try c.run(&ctx);
    }
}

test {
    _ = fix;
    _ = bugprone;
    _ = readability;
    _ = misc;
    _ = diag;
}
