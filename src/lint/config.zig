//! Which checks run on a file, and how their findings are reported.
//!
//! The model is clang-tidy's, so a project's `.clang-tidy` keeps working:
//!
//! 1. mc's default check list (`rules.default_checks`) comes first, the way
//!    clang-tidy starts from `clang-diagnostic-*,clang-analyzer-*`.
//! 2. The nearest `.clang-tidy` walking up from the file's directory (not
//!    above the project root when the file is inside an mc project, else up
//!    to the filesystem root). With `InheritParentConfig: true` the next one
//!    up is read first and this one is laid over it: its `Checks` and
//!    `WarningsAsErrors` are appended, its other keys replace.
//! 3. `[lint]` in `mc.toml` wins over `.clang-tidy`, key by key (snake_case:
//!    `checks`, `warnings_as_errors`, `header_filter_regex`,
//!    `exclude_header_filter_regex`, `system_headers`, and
//!    `[lint.check_options]`).
//!
//! The effective `Checks` is the default list followed by the configured
//! one, so a configured list that starts with `-*` defines the set exactly
//! and one without adds to (or subtracts from) mc's defaults. Check globs
//! are clang-tidy's: comma- or newline-separated, `*` wildcards, a leading
//! `-` removes, the last glob that matches a name decides.

const std = @import("std");
const toml = @import("toml");
const yaml = @import("fmt").yaml;

pub const Option = struct { key: []const u8, value: []const u8 };

/// An ordered list of check-name globs (`-*,bugprone-*,-bugprone-foo`).
pub const GlobList = struct {
    items: []const Item = &.{},

    pub const Item = struct { positive: bool, pattern: []const u8 };

    pub fn parse(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!GlobList {
        var items: std.ArrayList(Item) = .empty;
        var it = std.mem.tokenizeAny(u8, text, ",\n");
        while (it.next()) |raw| {
            var g = std.mem.trim(u8, raw, " \t\r");
            if (g.len == 0) continue;
            var positive = true;
            if (g[0] == '-') {
                positive = false;
                g = std.mem.trim(u8, g[1..], " \t");
            }
            if (g.len == 0) continue;
            try items.append(arena, .{ .positive = positive, .pattern = g });
        }
        return .{ .items = items.items };
    }

    /// The last glob matching `name` decides; none matching means no.
    pub fn contains(self: GlobList, name: []const u8) bool {
        var i = self.items.len;
        while (i > 0) {
            i -= 1;
            if (globMatch(self.items[i].pattern, name)) return self.items[i].positive;
        }
        return false;
    }
};

/// `*` matches any run of characters; everything else literally.
pub fn globMatch(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var star_n: usize = 0;
    while (n < name.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            star_n = n;
            p += 1;
        } else if (p < pattern.len and pattern[p] == name[n]) {
            p += 1;
            n += 1;
        } else if (star) |s| {
            p = s + 1;
            star_n += 1;
            n = star_n;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// One configuration layer: a `.clang-tidy` file or `[lint]`. Unset keys
/// are null.
pub const Layer = struct {
    checks: ?[]const u8 = null,
    warnings_as_errors: ?[]const u8 = null,
    header_filter_regex: ?[]const u8 = null,
    exclude_header_filter_regex: ?[]const u8 = null,
    system_headers: ?bool = null,
    inherit_parent: bool = false,
    options: []const Option = &.{},
};

pub const Config = struct {
    /// The effective check list (mc's defaults, then the configuration).
    checks_text: []const u8,
    checks: GlobList,
    warnings_as_errors_text: []const u8 = "",
    warnings_as_errors: GlobList = .{},
    header_filter_regex: ?[]const u8 = null,
    exclude_header_filter_regex: ?[]const u8 = null,
    system_headers: bool = false,
    /// Check options; a later entry wins over an earlier one.
    options: []const Option = &.{},
    /// The nearest `.clang-tidy` that was read, if any.
    clang_tidy: ?[]const u8 = null,
    /// `[lint]` in mc.toml was applied.
    has_lint_table: bool = false,

    pub fn enabled(self: *const Config, check: []const u8) bool {
        return self.checks.contains(check);
    }

    pub fn isError(self: *const Config, check: []const u8) bool {
        return self.warnings_as_errors.contains(check);
    }

    /// `<check>.<name>`, else the global `<name>` (clang-tidy's
    /// `getLocalOrGlobal`).
    pub fn option(self: *const Config, check: []const u8, name: []const u8) ?[]const u8 {
        var global: ?[]const u8 = null;
        var i = self.options.len;
        while (i > 0) {
            i -= 1;
            const o = self.options[i];
            if (o.key.len == check.len + 1 + name.len and std.mem.startsWith(u8, o.key, check) and
                o.key[check.len] == '.' and std.mem.endsWith(u8, o.key, name)) return o.value;
            if (global == null and std.mem.eql(u8, o.key, name)) global = o.value;
        }
        return global;
    }

    pub fn optionInt(self: *const Config, check: []const u8, name: []const u8, default: i64) i64 {
        const v = self.option(check, name) orelse return default;
        return std.fmt.parseInt(i64, std.mem.trim(u8, v, " "), 10) catch default;
    }

    pub fn optionBool(self: *const Config, check: []const u8, name: []const u8, default: bool) bool {
        const v = std.mem.trim(u8, self.option(check, name) orelse return default, " ");
        if (std.ascii.eqlIgnoreCase(v, "true") or std.mem.eql(u8, v, "1")) return true;
        if (std.ascii.eqlIgnoreCase(v, "false") or std.mem.eql(u8, v, "0")) return false;
        return default;
    }
};

/// Notes about the configuration (unreadable files, unknown keys), printed
/// once per run.
pub const Messages = struct {
    arena: std.mem.Allocator,
    notes: std.ArrayList([]const u8) = .empty,

    pub fn add(self: *Messages, comptime f: []const u8, args: anytype) error{OutOfMemory}!void {
        const text = try std.fmt.allocPrint(self.arena, f, args);
        for (self.notes.items) |n| if (std.mem.eql(u8, n, text)) return;
        try self.notes.append(self.arena, text);
    }
};

/// Lay `layers` (outermost `.clang-tidy` first, `[lint]` last) over
/// `default_checks`. `lint` marks the index of the `[lint]` layer, whose
/// keys replace instead of append.
pub fn merge(arena: std.mem.Allocator, default_checks: []const u8, tidy_layers: []const Layer, lint: ?Layer) error{OutOfMemory}!Config {
    var checks: ?[]const u8 = null;
    var wae: ?[]const u8 = null;
    var merged: Layer = .{};
    var options: std.ArrayList(Option) = .empty;
    for (tidy_layers) |l| {
        if (l.checks) |c| checks = if (checks) |prev| try std.fmt.allocPrint(arena, "{s},{s}", .{ prev, c }) else c;
        if (l.warnings_as_errors) |w| wae = if (wae) |prev| try std.fmt.allocPrint(arena, "{s},{s}", .{ prev, w }) else w;
        overlay(&merged, l);
        try options.appendSlice(arena, l.options);
    }
    if (lint) |l| {
        if (l.checks) |c| checks = c;
        if (l.warnings_as_errors) |w| wae = w;
        overlay(&merged, l);
        try options.appendSlice(arena, l.options);
    }
    const checks_text = if (checks) |c| try std.fmt.allocPrint(arena, "{s},{s}", .{ default_checks, c }) else default_checks;
    const wae_text = wae orelse "";
    return .{
        .checks_text = checks_text,
        .checks = try GlobList.parse(arena, checks_text),
        .warnings_as_errors_text = wae_text,
        .warnings_as_errors = try GlobList.parse(arena, wae_text),
        .header_filter_regex = merged.header_filter_regex,
        .exclude_header_filter_regex = merged.exclude_header_filter_regex,
        .system_headers = merged.system_headers orelse false,
        .options = options.items,
        .has_lint_table = lint != null,
    };
}

fn overlay(into: *Layer, l: Layer) void {
    if (l.header_filter_regex) |v| into.header_filter_regex = v;
    if (l.exclude_header_filter_regex) |v| into.exclude_header_filter_regex = v;
    if (l.system_headers) |v| into.system_headers = v;
}

/// The configuration for the file at `file_path` in the project at
/// `project_root` (which need not hold an mc.toml).
pub fn resolve(io: std.Io, arena: std.mem.Allocator, default_checks: []const u8, project_root: []const u8, file_path: []const u8, msgs: *Messages) error{OutOfMemory}!Config {
    const dir = std.fs.path.dirname(file_path) orelse ".";
    const abs_dir = absolute(io, arena, dir) catch dir;
    const abs_root = absolute(io, arena, project_root) catch project_root;
    const toml_path = try std.fs.path.join(arena, &.{ abs_root, "mc.toml" });
    const has_toml = exists(io, toml_path);
    const stop: ?[]const u8 = if (has_toml and isWithin(abs_dir, abs_root)) abs_root else null;

    // Nearest first; reversed below so the outermost is applied first.
    var chain: std.ArrayList(Layer) = .empty;
    var nearest: ?[]const u8 = null;
    var search: ?[]const u8 = abs_dir;
    while (search) |d| {
        const path = try findConfig(io, arena, d, stop) orelse break;
        if (nearest == null) nearest = path;
        const layer = try loadClangTidy(io, arena, path, msgs) orelse break;
        try chain.append(arena, layer);
        if (!layer.inherit_parent or chain.items.len > 16) break;
        const here = std.fs.path.dirname(path) orelse break;
        if (stop) |s| if (eqlPath(here, s)) break;
        search = std.fs.path.dirname(here);
    }
    std.mem.reverse(Layer, chain.items);

    const lint: ?Layer = if (has_toml) try loadLintTable(io, arena, toml_path, msgs) else null;
    var cfg = try merge(arena, default_checks, chain.items, lint);
    cfg.clang_tidy = nearest;
    return cfg;
}

fn findConfig(io: std.Io, arena: std.mem.Allocator, dir: []const u8, stop: ?[]const u8) error{OutOfMemory}!?[]const u8 {
    var d = dir;
    while (true) {
        const p = try std.fs.path.join(arena, &.{ d, ".clang-tidy" });
        if (exists(io, p)) return p;
        if (stop) |s| if (eqlPath(d, s)) return null;
        d = std.fs.path.dirname(d) orelse return null;
    }
}

/// Read one `.clang-tidy`; null (with a note) when it can't be read or
/// parsed, which clang-tidy also treats as an error.
pub fn loadClangTidy(io: std.Io, arena: std.mem.Allocator, path: []const u8, msgs: *Messages) error{OutOfMemory}!?Layer {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)) catch |err| {
        try msgs.add("{s}: cannot read: {s}", .{ path, @errorName(err) });
        return null;
    };
    return parseClangTidy(arena, text, path, msgs);
}

pub fn parseClangTidy(arena: std.mem.Allocator, text: []const u8, path: []const u8, msgs: *Messages) error{OutOfMemory}!?Layer {
    var diag: yaml.Diagnostic = .{};
    const docs = yaml.parse(arena, text, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Syntax => {
            try msgs.add("{s}:{d}: {s}", .{ path, diag.line, diag.message });
            return null;
        },
    };
    if (docs.len == 0) return .{};
    const d = docs[0];
    var layer: Layer = .{};
    if (d.get("Checks")) |v| layer.checks = try globText(arena, v);
    if (d.get("WarningsAsErrors")) |v| layer.warnings_as_errors = try globText(arena, v);
    if (d.get("HeaderFilterRegex")) |v| if (v == .scalar) {
        layer.header_filter_regex = v.scalar;
    };
    if (d.get("ExcludeHeaderFilterRegex")) |v| if (v == .scalar) {
        layer.exclude_header_filter_regex = v.scalar;
    };
    if (d.get("SystemHeaders")) |v| if (v == .scalar) {
        layer.system_headers = std.ascii.eqlIgnoreCase(v.scalar, "true");
    };
    if (d.get("InheritParentConfig")) |v| if (v == .scalar) {
        layer.inherit_parent = std.ascii.eqlIgnoreCase(v.scalar, "true");
    };
    if (d.get("CheckOptions")) |v| {
        var opts: std.ArrayList(Option) = .empty;
        switch (v) {
            // `CheckOptions: {a.B: x}` or a block map.
            .map => |pairs| for (pairs) |p| {
                if (p.value == .scalar) try opts.append(arena, .{ .key = p.key, .value = p.value.scalar });
            },
            // The older list form: `- key: a.B` / `value: x`.
            .list => |items| for (items) |item| {
                const k = item.get("key") orelse continue;
                const val = item.get("value") orelse continue;
                if (k == .scalar and val == .scalar) try opts.append(arena, .{ .key = k.scalar, .value = val.scalar });
            },
            .scalar => {},
        }
        layer.options = opts.items;
    }
    return layer;
}

/// `Checks` as a string, or (clang-tidy 17+) a list of globs.
fn globText(arena: std.mem.Allocator, v: yaml.Node) error{OutOfMemory}![]const u8 {
    return switch (v) {
        .scalar => |s| s,
        .list => |items| blk: {
            var out: std.ArrayList(u8) = .empty;
            for (items) |it| if (it == .scalar) {
                if (out.items.len > 0) try out.append(arena, ',');
                try out.appendSlice(arena, it.scalar);
            };
            break :blk out.items;
        },
        .map => "",
    };
}

const lint_keys = [_][]const u8{ "checks", "warnings_as_errors", "header_filter_regex", "exclude_header_filter_regex", "system_headers" };

/// `[lint]` (and `[lint.check_options]`) of the mc.toml at `toml_path`;
/// null without a `[lint]` section.
pub fn loadLintTable(io: std.Io, arena: std.mem.Allocator, toml_path: []const u8, msgs: *Messages) error{OutOfMemory}!?Layer {
    const src = std.Io.Dir.cwd().readFileAlloc(io, toml_path, arena, .limited(1 << 20)) catch return null;
    var doc = toml.parse(src, arena) catch {
        try msgs.add("{s}: invalid TOML", .{toml_path});
        return null;
    };
    _ = &doc;
    return lintLayer(arena, &doc, toml_path, msgs);
}

pub fn lintLayer(arena: std.mem.Allocator, doc: *const toml.Document, toml_path: []const u8, msgs: *Messages) error{OutOfMemory}!?Layer {
    const main = doc.section("lint");
    const opts_table = doc.section("lint.check_options");
    if (main == null and opts_table == null) return null;
    var layer: Layer = .{};
    if (main) |t| {
        var it = t.entries.iterator();
        while (it.next()) |e| {
            const key = e.key_ptr.*;
            const v = e.value_ptr.*;
            const known = for (lint_keys) |k| {
                if (std.mem.eql(u8, k, key)) break true;
            } else false;
            if (!known) {
                if (std.mem.eql(u8, key, "header_filter")) {
                    // The clang-tidy-era name.
                    try msgs.add("{s}: [lint] header_filter is now header_filter_regex", .{toml_path});
                    if (v.asString()) |hs| layer.header_filter_regex = hs;
                    continue;
                }
                try msgs.add("{s}: unknown [lint] key '{s}' (ignored)", .{ toml_path, key });
                continue;
            }
            if (std.mem.eql(u8, key, "checks")) {
                layer.checks = try tomlGlobs(arena, v) orelse {
                    try msgs.add("{s}: [lint] checks must be a string or an array of strings", .{toml_path});
                    continue;
                };
            } else if (std.mem.eql(u8, key, "warnings_as_errors")) {
                // The strings "true"/"false" are what the clang-tidy-era
                // schema asked for.
                const as_bool: ?bool = switch (v) {
                    .boolean => |b| b,
                    .string => |ws| if (std.mem.eql(u8, ws, "true")) true else if (std.mem.eql(u8, ws, "false")) false else null,
                    else => null,
                };
                if (as_bool) |b| {
                    layer.warnings_as_errors = if (b) "*" else "-*";
                    continue;
                }
                layer.warnings_as_errors = switch (v) {
                    else => try tomlGlobs(arena, v) orelse {
                        try msgs.add("{s}: [lint] warnings_as_errors must be a boolean, a string or an array of strings", .{toml_path});
                        continue;
                    },
                };
            } else if (std.mem.eql(u8, key, "system_headers")) {
                layer.system_headers = switch (v) {
                    .boolean => |b| b,
                    else => {
                        try msgs.add("{s}: [lint] system_headers must be a boolean", .{toml_path});
                        continue;
                    },
                };
            } else {
                const s = v.asString() orelse {
                    try msgs.add("{s}: [lint] {s} must be a string", .{ toml_path, key });
                    continue;
                };
                if (std.mem.eql(u8, key, "header_filter_regex")) layer.header_filter_regex = s else layer.exclude_header_filter_regex = s;
            }
        }
    }
    if (opts_table) |t| {
        var opts: std.ArrayList(Option) = .empty;
        var it = t.entries.iterator();
        while (it.next()) |e| {
            const value: []const u8 = switch (e.value_ptr.*) {
                .string => |s| s,
                .integer => |i| try std.fmt.allocPrint(arena, "{d}", .{i}),
                .boolean => |b| if (b) "true" else "false",
                .array => |a| try std.mem.join(arena, ";", a),
            };
            try opts.append(arena, .{ .key = e.key_ptr.*, .value = value });
        }
        // Hash-map order is arbitrary; keys are unique, so sort for a
        // stable configuration dump.
        std.mem.sort(Option, opts.items, {}, struct {
            fn lt(_: void, a: Option, b: Option) bool {
                return std.mem.lessThan(u8, a.key, b.key);
            }
        }.lt);
        layer.options = opts.items;
    }
    return layer;
}

fn tomlGlobs(arena: std.mem.Allocator, v: toml.Value) error{OutOfMemory}!?[]const u8 {
    return switch (v) {
        .string => |s| s,
        .array => |a| try std.mem.join(arena, ",", a),
        else => null,
    };
}

fn absolute(io: std.Io, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return path;
    const cwd = try std.process.currentPathAlloc(io, arena);
    return std.fs.path.resolve(arena, &.{ cwd, path });
}

fn isWithin(path: []const u8, root: []const u8) bool {
    if (path.len < root.len) return false;
    if (!eqlPath(path[0..root.len], root)) return false;
    return path.len == root.len or path[root.len] == '/' or path[root.len] == '\\' or
        (root.len > 0 and (root[root.len - 1] == '/' or root[root.len - 1] == '\\'));
}

fn eqlPath(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        const nx = if (x == '\\') '/' else std.ascii.toLower(x);
        const ny = if (y == '\\') '/' else std.ascii.toLower(y);
        if (nx != ny) return false;
    }
    return true;
}

fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

// ── tests ───────────────────────────────────────────────────────────────────

test "globs: last match wins, wildcards, whitespace and newlines" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const g = try GlobList.parse(arena_state.allocator(), " -*,\n bugprone-* , -bugprone-macro-*,readability-braces-around-statements");
    try std.testing.expect(g.contains("bugprone-suspicious-semicolon"));
    try std.testing.expect(!g.contains("bugprone-macro-parentheses"));
    try std.testing.expect(g.contains("readability-braces-around-statements"));
    try std.testing.expect(!g.contains("readability-else-after-return"));
    try std.testing.expect(globMatch("*-unused-*", "clang-diagnostic-unused-variable"));
    try std.testing.expect(!globMatch("bugprone", "bugprone-x"));
    try std.testing.expect(!(try GlobList.parse(arena_state.allocator(), "")).contains("x"));
}

test "precedence: defaults, inherited .clang-tidy, then [lint] per key" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var msgs: Messages = .{ .arena = arena };
    const parent = (try parseClangTidy(arena,
        \\Checks: '-*,bugprone-*'
        \\WarningsAsErrors: 'bugprone-*'
        \\HeaderFilterRegex: 'include/.*'
        \\CheckOptions:
        \\  - key: readability-braces-around-statements.ShortStatementLines
        \\    value: 2
    , "parent", &msgs)).?;
    const child = (try parseClangTidy(arena,
        \\InheritParentConfig: true
        \\Checks: >
        \\  readability-braces-around-statements,
        \\  -bugprone-macro-parentheses
        \\CheckOptions:
        \\  readability-braces-around-statements.ShortStatementLines: 3
    , "child", &msgs)).?;
    try std.testing.expect(child.inherit_parent);
    try std.testing.expectEqual(@as(usize, 0), msgs.notes.items.len);

    // .clang-tidy only: the child's Checks are appended to the parent's.
    const tidy = try merge(arena, "clang-diagnostic-*", &.{ parent, child }, null);
    try std.testing.expect(tidy.enabled("bugprone-suspicious-semicolon"));
    try std.testing.expect(tidy.enabled("readability-braces-around-statements"));
    try std.testing.expect(!tidy.enabled("bugprone-macro-parentheses"));
    try std.testing.expect(!tidy.enabled("clang-diagnostic-parentheses")); // `-*` cleared the default
    try std.testing.expect(tidy.isError("bugprone-suspicious-semicolon"));
    try std.testing.expectEqualStrings("include/.*", tidy.header_filter_regex.?);
    try std.testing.expectEqual(@as(i64, 3), tidy.optionInt("readability-braces-around-statements", "ShortStatementLines", 0));

    // [lint] replaces checks and warnings_as_errors, keeps the rest.
    var doc = try toml.parse(
        \\[lint]
        \\checks = ["cert-err33-c"]
        \\warnings_as_errors = false
        \\[lint.check_options]
        \\"readability-braces-around-statements.ShortStatementLines" = 1
        \\
    , arena);
    defer doc.deinit();
    const lint = (try lintLayer(arena, &doc, "mc.toml", &msgs)).?;
    const both = try merge(arena, "clang-diagnostic-*", &.{ parent, child }, lint);
    try std.testing.expect(both.enabled("cert-err33-c"));
    try std.testing.expect(both.enabled("clang-diagnostic-parentheses")); // no `-*` in [lint] checks
    try std.testing.expect(!both.enabled("bugprone-suspicious-semicolon"));
    try std.testing.expect(!both.isError("cert-err33-c"));
    try std.testing.expectEqualStrings("include/.*", both.header_filter_regex.?);
    try std.testing.expectEqual(@as(i64, 1), both.optionInt("readability-braces-around-statements", "ShortStatementLines", 0));

    // Defaults only.
    const none = try merge(arena, "clang-diagnostic-*,-clang-diagnostic-x", &.{}, null);
    try std.testing.expect(none.enabled("clang-diagnostic-parentheses"));
    try std.testing.expect(!none.enabled("clang-diagnostic-x"));
    try std.testing.expect(!none.isError("clang-diagnostic-parentheses"));
}

test "[lint] values: booleans, arrays, unknown keys and wrong types" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var msgs: Messages = .{ .arena = arena };
    var doc = try toml.parse(
        \\[lint]
        \\checks = "-*,bugprone-*"
        \\warnings_as_errors = true
        \\header_filter = "src/.*"
        \\system_headers = "yes"
        \\color = true
        \\
    , arena);
    defer doc.deinit();
    const l = (try lintLayer(arena, &doc, "mc.toml", &msgs)).?;
    try std.testing.expectEqualStrings("-*,bugprone-*", l.checks.?);
    try std.testing.expectEqualStrings("*", l.warnings_as_errors.?);
    try std.testing.expectEqualStrings("src/.*", l.header_filter_regex.?);
    try std.testing.expect(l.system_headers == null);
    try std.testing.expectEqual(@as(usize, 3), msgs.notes.items.len);

    // The clang-tidy-era schema spelled the boolean as a string.
    var old = try toml.parse("[lint]\nwarnings_as_errors = \"false\"\n", arena);
    defer old.deinit();
    try std.testing.expectEqualStrings("-*", (try lintLayer(arena, &old, "mc.toml", &msgs)).?.warnings_as_errors.?);
}

test "resolve: discovery stops at the project root; [lint] wins" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/src/sub");
    // Above the project root: never read for files inside the project.
    try tmp.dir.writeFile(io, .{ .sub_path = ".clang-tidy", .data = "Checks: 'cert-*'\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/mc.toml", .data = "[project]\nname = \"p\"\n[lint]\nwarnings_as_errors = \"bugprone-*\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/.clang-tidy", .data = "Checks: '-*,bugprone-*'\nWarningsAsErrors: '*'\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/sub/.clang-tidy", .data = "InheritParentConfig: true\nChecks: 'readability-*'\n" });
    const root = try tmp.dir.realPathFileAlloc(io, "proj", arena);
    const file = try std.fs.path.join(arena, &.{ root, "src", "sub", "a.c" });
    var msgs: Messages = .{ .arena = arena };
    const cfg = try resolve(io, arena, "clang-diagnostic-*", root, file, &msgs);
    try std.testing.expect(cfg.enabled("bugprone-suspicious-semicolon"));
    try std.testing.expect(cfg.enabled("readability-else-after-return"));
    try std.testing.expect(!cfg.enabled("cert-err33-c"));
    try std.testing.expect(cfg.isError("bugprone-suspicious-semicolon"));
    try std.testing.expect(!cfg.isError("readability-else-after-return"));
    try std.testing.expect(std.mem.endsWith(u8, cfg.clang_tidy.?, ".clang-tidy"));
    try std.testing.expect(cfg.has_lint_table);
}
