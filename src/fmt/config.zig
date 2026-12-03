//! Which style a file is formatted with.
//!
//! 1. The base: the nearest `.clang-format` (or `_clang-format`) walking up
//!    from the file's directory, as clang-format finds it, but not above the
//!    project root (the directory with `mc.toml`) when the file is inside a
//!    project. Without one, mc's default style.
//! 2. `[fmt]` in `mc.toml` is laid over the base key by key: mc's own
//!    settings win. `based_on_style` in `[fmt]` replaces the base.
//!
//! A `.clang-format` is read like clang-format reads it: `BasedOnStyle`
//! (a preset, or `InheritParentConfig` to continue from the next file up),
//! `---` documents with `Language:` (the document without one applies to
//! all languages, then the `C` one, or else the `Cpp` one, on top).

const std = @import("std");
const toml = @import("toml");
const yaml = @import("yaml.zig");
const style_mod = @import("style.zig");
const Style = style_mod.Style;

/// mc's default style (no `.clang-format`, no `[fmt]`), in clang-format's
/// `--style` syntax so the clang-format engine can use it too.
pub const default_style_text =
    "{BasedOnStyle: LLVM, ColumnLimit: 120, IndentWidth: 4, UseTab: Never, " ++
    "PointerAlignment: Right, BreakBeforeBraces: Attach, " ++
    "AllowShortFunctionsOnASingleLine: Inline, AlignConsecutiveMacros: Consecutive, " ++
    "SortIncludes: Never, IncludeBlocks: Preserve}";

pub fn defaultStyle() Style {
    var s = Style.preset(.llvm);
    s.column_limit = 120;
    s.indent_width = 4;
    s.allow_short_functions = .@"inline";
    s.align_consecutive_macros.enabled = true;
    s.sort_includes = false;
    s.include_blocks = .preserve;
    return s;
}

pub const Resolved = struct {
    style: Style,
    /// The `.clang-format` used as the base, if any.
    clang_format: ?[]const u8 = null,
    /// `[fmt]` in mc.toml was applied.
    has_fmt_table: bool = false,
};

pub const Messages = struct {
    arena: std.mem.Allocator,
    report: style_mod.Report,
    /// Files that could not be read or parsed ("path:line: message").
    errors: std.ArrayList([]const u8) = .empty,

    pub fn init(arena: std.mem.Allocator) Messages {
        return .{ .arena = arena, .report = .{ .arena = arena } };
    }
};

/// The style for the file at `file_path` in the project at `project_root`
/// (`project_root` need not hold an mc.toml).
pub fn resolve(io: std.Io, arena: std.mem.Allocator, project_root: []const u8, file_path: []const u8, msgs: *Messages) error{OutOfMemory}!Resolved {
    const dir = std.fs.path.dirname(file_path) orelse ".";
    const abs_dir = absolute(io, arena, dir) catch dir;
    const abs_root = absolute(io, arena, project_root) catch project_root;
    const toml_path = try std.fs.path.join(arena, &.{ abs_root, "mc.toml" });
    const in_project = exists(io, toml_path) and isWithin(abs_dir, abs_root);
    var r: Resolved = .{ .style = defaultStyle() };
    if (try findConfig(io, arena, abs_dir, if (in_project) abs_root else null)) |path| {
        if (try loadFile(io, arena, path, if (in_project) abs_root else null, msgs, 0)) |s| {
            r.style = s;
            r.clang_format = path;
        }
    }
    if (exists(io, toml_path)) {
        if (try fmtTable(io, arena, toml_path, msgs)) |node| {
            r.has_fmt_table = true;
            for (node.map) |p| {
                if (eqlNorm(p.key, "BasedOnStyle")) {
                    if (p.value == .scalar) {
                        if (style_mod.presetByName(p.value.scalar)) |preset| {
                            r.style = Style.preset(preset);
                            r.clang_format = null;
                        } else try msgs.errors.append(arena, try std.fmt.allocPrint(arena, "{s}: [fmt] unknown based_on_style '{s}'", .{ toml_path, p.value.scalar }));
                    }
                }
            }
            try style_mod.applyMap(&r.style, node, &msgs.report);
        }
    }
    return r;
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

/// The nearest `.clang-format`/`_clang-format` in `dir` or above, not
/// above `stop` when given.
fn findConfig(io: std.Io, arena: std.mem.Allocator, dir: []const u8, stop: ?[]const u8) error{OutOfMemory}!?[]const u8 {
    var d = dir;
    while (true) {
        for ([_][]const u8{ ".clang-format", "_clang-format" }) |name| {
            const p = try std.fs.path.join(arena, &.{ d, name });
            if (exists(io, p)) return p;
        }
        if (stop) |s| if (eqlPath(d, s)) return null;
        d = std.fs.path.dirname(d) orelse return null;
    }
}

fn loadFile(io: std.Io, arena: std.mem.Allocator, path: []const u8, stop: ?[]const u8, msgs: *Messages, depth: u32) error{OutOfMemory}!?Style {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)) catch |err| {
        try msgs.errors.append(arena, try std.fmt.allocPrint(arena, "{s}: cannot read: {s}", .{ path, @errorName(err) }));
        return null;
    };
    var diag: yaml.Diagnostic = .{};
    const docs = yaml.parse(arena, text, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Syntax => {
            try msgs.errors.append(arena, try std.fmt.allocPrint(arena, "{s}:{d}: {s}", .{ path, diag.line, diag.message }));
            return null;
        },
    };
    // The document without a Language, then the C (or else Cpp) one.
    var general: ?yaml.Node = null;
    var c_doc: ?yaml.Node = null;
    var cpp_doc: ?yaml.Node = null;
    var other = false;
    for (docs) |d| {
        const lang = d.get("Language") orelse {
            if (general == null) general = d;
            continue;
        };
        const l = if (lang == .scalar) lang.scalar else "";
        if (eqlNorm(l, "C")) c_doc = d else if (eqlNorm(l, "Cpp")) cpp_doc = d else other = true;
    }
    const specific = c_doc orelse cpp_doc;
    if (general == null and specific == null) {
        if (other) try msgs.errors.append(arena, try std.fmt.allocPrint(arena, "{s}: no configuration for C", .{path}));
        return if (docs.len == 0) Style.preset(.llvm) else null;
    }
    var style: Style = Style.preset(.llvm);
    var first = true;
    for ([_]?yaml.Node{ general, specific }) |maybe| {
        const doc = maybe orelse continue;
        if (doc.get("BasedOnStyle")) |b| if (b == .scalar) {
            if (eqlNorm(b.scalar, "InheritParentConfig")) {
                if (first) style = try parentStyle(io, arena, path, stop, msgs, depth);
            } else if (style_mod.presetByName(b.scalar)) |p| {
                style = Style.preset(p);
            } else try msgs.errors.append(arena, try std.fmt.allocPrint(arena, "{s}: unknown BasedOnStyle '{s}', using LLVM", .{ path, b.scalar }));
        };
        try style_mod.applyMap(&style, doc, &msgs.report);
        first = false;
    }
    return style;
}

fn parentStyle(io: std.Io, arena: std.mem.Allocator, path: []const u8, stop: ?[]const u8, msgs: *Messages, depth: u32) error{OutOfMemory}!Style {
    const dir = std.fs.path.dirname(path) orelse return defaultStyle();
    if (stop) |s| if (eqlPath(dir, s)) return defaultStyle();
    const parent = std.fs.path.dirname(dir) orelse return defaultStyle();
    if (depth > 16) return defaultStyle();
    if (try findConfig(io, arena, parent, stop)) |p| {
        if (try loadFile(io, arena, p, stop, msgs, depth + 1)) |s| return s;
    }
    return defaultStyle();
}

/// `[fmt]` (and `[fmt.<name>]` sub-tables) of mc.toml as a map node.
fn fmtTable(io: std.Io, arena: std.mem.Allocator, toml_path: []const u8, msgs: *Messages) error{OutOfMemory}!?yaml.Node {
    const src = std.Io.Dir.cwd().readFileAlloc(io, toml_path, arena, .limited(1 << 20)) catch return null;
    var doc = toml.parse(src, arena) catch {
        try msgs.errors.append(arena, try std.fmt.allocPrint(arena, "{s}: invalid TOML", .{toml_path}));
        return null;
    };
    _ = &doc;
    return try tableToNode(arena, &doc);
}

pub fn tableToNode(arena: std.mem.Allocator, doc: *const toml.Document) error{OutOfMemory}!?yaml.Node {
    const main = doc.section("fmt");
    var pairs: std.ArrayList(yaml.Pair) = .empty;
    if (main) |t| {
        var it = t.entries.iterator();
        while (it.next()) |e| try pairs.append(arena, .{ .key = e.key_ptr.*, .value = try valueNode(arena, e.value_ptr.*) });
    }
    for (doc.tables) |*t| {
        if (!std.mem.startsWith(u8, t.section, "fmt.")) continue;
        var sub: std.ArrayList(yaml.Pair) = .empty;
        var it = t.entries.iterator();
        while (it.next()) |e| try sub.append(arena, .{ .key = e.key_ptr.*, .value = try valueNode(arena, e.value_ptr.*) });
        try pairs.append(arena, .{ .key = t.section[4..], .value = .{ .map = sub.items } });
    }
    if (main == null and pairs.items.len == 0) return null;
    return .{ .map = pairs.items };
}

fn valueNode(arena: std.mem.Allocator, v: toml.Value) error{OutOfMemory}!yaml.Node {
    return switch (v) {
        .string => |s| .{ .scalar = s },
        .integer => |i| .{ .scalar = try std.fmt.allocPrint(arena, "{d}", .{i}) },
        .boolean => |b| .{ .scalar = if (b) "true" else "false" },
        .array => |a| blk: {
            const items = try arena.alloc(yaml.Node, a.len);
            for (a, items) |s, *n| n.* = .{ .scalar = s };
            break :blk .{ .list = items };
        },
    };
}

fn eqlNorm(a: []const u8, b: []const u8) bool {
    var ba: [64]u8 = undefined;
    var bb: [64]u8 = undefined;
    const na = style_mod.normalize(&ba, a) orelse return false;
    const nb = style_mod.normalize(&bb, b) orelse return false;
    return std.mem.eql(u8, na, nb);
}

// ── clang-format --style text ───────────────────────────────────────────────

/// `s` as a clang-format `--style={...}` value (the options the native
/// formatter knows), for the clang-format engine.
pub fn toClangFormat(arena: std.mem.Allocator, s: Style) error{OutOfMemory}![]const u8 {
    var w: std.ArrayList(u8) = .empty;
    const presets = [_][]const u8{ "LLVM", "Google", "Chromium", "Mozilla", "WebKit", "GNU", "Microsoft" };
    try w.print(arena, "{{BasedOnStyle: {s}", .{presets[@intFromEnum(s.based_on)]});
    const P = struct {
        fn b(x: bool) []const u8 {
            return if (x) "true" else "false";
        }
    };
    try w.print(arena, ", DisableFormat: {s}, ColumnLimit: {d}, IndentWidth: {d}, TabWidth: {d}, UseTab: {s}", .{ P.b(s.disable_format), s.column_limit, s.indent_width, s.tab_width, try pascal(arena, @tagName(s.use_tab)) });
    try w.print(arena, ", ContinuationIndentWidth: {d}, BreakBeforeBraces: {s}", .{ s.continuation_indent_width, try pascal(arena, @tagName(s.break_before_braces)) });
    if (s.break_before_braces == .custom) {
        const bw = s.brace_wrapping;
        try w.print(arena, ", BraceWrapping: {{AfterCaseLabel: {s}, AfterControlStatement: {s}, AfterEnum: {s}, AfterExternBlock: {s}, AfterFunction: {s}, AfterStruct: {s}, AfterUnion: {s}, BeforeElse: {s}, BeforeWhile: {s}, IndentBraces: {s}, SplitEmptyFunction: {s}, SplitEmptyRecord: {s}}}", .{
            P.b(bw.after_case_label), try pascal(arena, @tagName(bw.after_control_statement)), P.b(bw.after_enum),           P.b(bw.after_extern_block),
            P.b(bw.after_function),   P.b(bw.after_struct),                                    P.b(bw.after_union),          P.b(bw.before_else),
            P.b(bw.before_while),     P.b(bw.indent_braces),                                   P.b(bw.split_empty_function), P.b(bw.split_empty_record),
        });
    }
    try w.print(arena, ", PointerAlignment: {s}, DerivePointerAlignment: {s}, SpaceBeforeParens: {s}", .{ try pascal(arena, @tagName(s.pointer_alignment)), P.b(s.derive_pointer_alignment), try pascal(arena, @tagName(s.space_before_parens)) });
    try w.print(arena, ", SpacesInParens: Custom, SpacesInParensOptions: {{Other: {s}, InCStyleCasts: {s}, InEmptyParentheses: {s}, InConditionalStatements: {s}}}", .{ P.b(s.spaces_in_parens), P.b(s.spaces_in_cstyle_cast_parens), P.b(s.spaces_in_empty_parens), P.b(s.spaces_in_conditional_statement) });
    try w.print(arena, ", SpacesInSquareBrackets: {s}, SpaceAfterCStyleCast: {s}, SpaceAfterLogicalNot: {s}, SpaceBeforeAssignmentOperators: {s}, SpaceBeforeCaseColon: {s}, SpaceBeforeSquareBrackets: {s}, SpaceBeforeCpp11BracedList: {s}", .{ P.b(s.spaces_in_square_brackets), P.b(s.space_after_cstyle_cast), P.b(s.space_after_logical_not), P.b(s.space_before_assignment_operators), P.b(s.space_before_case_colon), P.b(s.space_before_square_brackets), P.b(s.space_before_cpp11_braced_list) });
    try w.print(arena, ", SpacesBeforeTrailingComments: {d}, SpaceInEmptyBraces: {s}, BitFieldColonSpacing: {s}, Cpp11BracedListStyle: {s}", .{ s.spaces_before_trailing_comments, if (s.space_in_empty_braces) "Always" else "Never", try pascal(arena, @tagName(s.bitfield_colon_spacing)), P.b(s.cpp11_braced_list_style) });
    try w.print(arena, ", IndentCaseLabels: {s}, IndentGotoLabels: {s}, IndentPPDirectives: {s}, PPIndentWidth: {d}", .{ P.b(s.indent_case_labels), P.b(s.indent_goto_labels), try pascal(arena, @tagName(s.indent_pp_directives)), s.pp_indent_width });
    try w.print(arena, ", AllowShortFunctionsOnASingleLine: {s}, AllowShortIfStatementsOnASingleLine: {s}, AllowShortLoopsOnASingleLine: {s}, AllowShortBlocksOnASingleLine: {s}, AllowShortCaseLabelsOnASingleLine: {s}, AllowShortEnumsOnASingleLine: {s}", .{ try pascal(arena, @tagName(s.allow_short_functions)), try pascal(arena, @tagName(s.allow_short_if)), P.b(s.allow_short_loops), try pascal(arena, @tagName(s.allow_short_blocks)), P.b(s.allow_short_case_labels), P.b(s.allow_short_enums) });
    inline for (.{ .{ "AlignConsecutiveMacros", s.align_consecutive_macros }, .{ "AlignConsecutiveAssignments", s.align_consecutive_assignments }, .{ "AlignConsecutiveDeclarations", s.align_consecutive_declarations } }) |a| {
        try w.print(arena, ", {s}: {{Enabled: {s}, AcrossEmptyLines: {s}, AcrossComments: {s}}}", .{ a[0], P.b(a[1].enabled), P.b(a[1].across_empty_lines), P.b(a[1].across_comments) });
    }
    try w.print(arena, ", AlignTrailingComments: {{Kind: {s}, OverEmptyLines: {d}}}, AlignEscapedNewlines: {s}, AlignAfterOpenBracket: {s}", .{ try pascal(arena, @tagName(s.align_trailing_comments)), s.align_trailing_comments_over_empty_lines, try pascal(arena, @tagName(s.align_escaped_newlines)), try pascal(arena, @tagName(s.align_after_open_bracket)) });
    try w.print(arena, ", BinPackArguments: {s}, BinPackParameters: {s}, BreakAfterReturnType: {s}", .{ P.b(s.bin_pack_arguments), try pascal(arena, @tagName(s.bin_pack_parameters)), try pascal(arena, @tagName(s.break_after_return_type)) });
    try w.print(arena, ", SortIncludes: {{Enabled: {s}, IgnoreCase: {s}}}, IncludeBlocks: {s}, MaxEmptyLinesToKeep: {d}", .{ P.b(s.sort_includes), P.b(s.sort_includes_ignore_case), try pascal(arena, @tagName(s.include_blocks)), s.max_empty_lines_to_keep });
    try w.print(arena, ", KeepEmptyLines: {{AtStartOfBlock: {s}, AtStartOfFile: {s}, AtEndOfFile: {s}}}, InsertNewlineAtEOF: {s}, LineEnding: {s}", .{ P.b(s.keep_empty_lines_at_start_of_block), P.b(s.keep_empty_lines_at_start_of_file), P.b(s.keep_empty_lines_at_eof), P.b(s.insert_newline_at_eof), try pascal(arena, @tagName(s.line_ending)) });
    try w.print(arena, ", AllowAllArgumentsOnNextLine: {s}, AllowAllParametersOfDeclarationOnNextLine: {s}, BreakBeforeBinaryOperators: {s}, BreakBeforeTernaryOperators: {s}, BreakStringLiterals: {s}", .{ P.b(s.allow_all_arguments_on_next_line), P.b(s.allow_all_parameters_of_declaration_on_next_line), try pascal(arena, @tagName(s.break_before_binary_operators)), P.b(s.break_before_ternary_operators), P.b(s.break_string_literals) });
    try w.print(arena, ", AlignOperands: {s}, BracedInitializerIndentWidth: {d}, IndentWrappedFunctionNames: {s}", .{ try pascal(arena, @tagName(s.align_operands)), s.braced_initializer_indent_width, P.b(s.indent_wrapped_function_names) });
    try w.print(arena, ", PenaltyBreakAssignment: {d}, PenaltyBreakBeforeFirstCallParameter: {d}, PenaltyBreakBeforeMemberAccess: {d}, PenaltyBreakComment: {d}, PenaltyBreakFirstLessLess: {d}, PenaltyBreakOpenParenthesis: {d}", .{ s.penalty_break_assignment, s.penalty_break_before_first_call_parameter, s.penalty_break_before_member_access, s.penalty_break_comment, s.penalty_break_first_less_less, s.penalty_break_open_parenthesis });
    try w.print(arena, ", PenaltyBreakScopeResolution: {d}, PenaltyBreakString: {d}, PenaltyBreakTemplateDeclaration: {d}, PenaltyExcessCharacter: {d}, PenaltyIndentedWhitespace: {d}, PenaltyReturnTypeOnItsOwnLine: {d}", .{ s.penalty_break_scope_resolution, s.penalty_break_string, s.penalty_break_template_declaration, s.penalty_excess_character, s.penalty_indented_whitespace, s.penalty_return_type_on_its_own_line });
    try w.print(arena, ", ReflowComments: {s}, SpacesInLineCommentPrefix: {{Minimum: {d}, Maximum: {d}}}, BreakAdjacentStringLiterals: {s}, AlwaysBreakBeforeMultilineStrings: {s}}}", .{ if (!s.reflow_comments) "Never" else if (s.reflow_always) "Always" else "IndentOnly", s.spaces_in_line_comment_prefix_min, s.spaces_in_line_comment_prefix_max, P.b(s.break_adjacent_string_literals), P.b(s.always_break_before_multiline_strings) });
    return w.items;
}

/// `control_statements` → `ControlStatements` (`lf` → `LF`).
fn pascal(arena: std.mem.Allocator, tag: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, tag, '_');
    while (it.next()) |part| {
        if (part.len == 0) continue;
        if (std.mem.eql(u8, part, "lf") or std.mem.eql(u8, part, "crlf")) {
            for (part) |c| try out.append(arena, std.ascii.toUpper(c));
            continue;
        }
        try out.append(arena, std.ascii.toUpper(part[0]));
        try out.appendSlice(arena, part[1..]);
    }
    return out.items;
}

test "the default style matches its clang-format text" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s = Style.preset(.llvm);
    var report: style_mod.Report = .{ .arena = arena };
    try style_mod.applyMap(&s, try yaml.parseFlow(arena, default_style_text), &report);
    try std.testing.expectEqual(defaultStyle(), s);
    try std.testing.expectEqual(@as(usize, 0), report.unsupported.items.len);
    // And the serialization reads back to the same style.
    var back = Style.preset(.llvm);
    try style_mod.applyMap(&back, try yaml.parseFlow(arena, try toClangFormat(arena, s)), &report);
    try std.testing.expectEqual(s, back);
    try std.testing.expectEqualStrings("DeriveLF", try pascal(arena, "derive_lf"));
}
