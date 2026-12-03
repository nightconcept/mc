//! The formatting style: the subset of clang-format's options the native
//! formatter understands, the `BasedOnStyle` presets, and how options are
//! read from a `.clang-format` (YAML), a `--style`-like flow map, or the
//! `[fmt]` table of `mc.toml`.
//!
//! Option names are matched without regard to case or underscores, so the
//! clang-format spelling (`IndentWidth`) and mc's snake_case spelling
//! (`indent_width`) are the same key. Enum values are matched the same way
//! (`ControlStatements` = `control_statements`).

const std = @import("std");
const yaml = @import("yaml.zig");
const Node = yaml.Node;

pub const Preset = enum { llvm, google, chromium, mozilla, webkit, gnu, microsoft };

pub const UseTab = enum { never, for_indentation, for_continuation_and_indentation, align_with_spaces, always };
pub const BraceStyle = enum { attach, linux, mozilla, stroustrup, allman, whitesmiths, gnu, webkit, custom };
pub const ControlWrap = enum { never, multi_line, always };
pub const PointerAlign = enum { left, right, middle };
pub const SpaceBeforeParens = enum { never, control_statements, control_statements_except_control_macros, non_empty_parentheses, always, custom };
pub const ShortFunctions = enum { none, inline_only, empty, @"inline", all };
pub const ShortIf = enum { never, without_else, only_first_if, all_ifs_and_else };
pub const ShortBlocks = enum { never, empty, always };
pub const TrailingCommentKind = enum { leave, always, never };
pub const EscapedNewlines = enum { dont_align, left, left_with_last_line, right };
pub const IncludeBlocks = enum { preserve, merge, regroup };
pub const PPIndent = enum { none, after_hash, before_hash };
pub const LineEnding = enum { lf, crlf, derive_lf, derive_crlf };
pub const ReturnTypeBreak = enum { none, automatic, exceptshortype, all, top_level, all_definitions, top_level_definitions };
pub const BracketAlign = enum { dont_align, @"align", always_break, block_indent };
pub const BinPackParams = enum { bin_pack, one_per_line, always_one_per_line };
pub const BitFieldSpacing = enum { both, none, before, after };
pub const BinaryOperatorBreak = enum { none, non_assignment, all };
pub const OperandAlign = enum { dont_align, @"align", align_after_operator };

pub const BraceWrapping = struct {
    after_case_label: bool = false,
    after_control_statement: ControlWrap = .never,
    after_enum: bool = false,
    after_extern_block: bool = false,
    after_function: bool = false,
    after_struct: bool = false,
    after_union: bool = false,
    before_else: bool = false,
    before_while: bool = false,
    indent_braces: bool = false,
    split_empty_function: bool = true,
    split_empty_record: bool = true,
};

pub const AlignConsecutive = struct {
    enabled: bool = false,
    across_empty_lines: bool = false,
    across_comments: bool = false,
    pad_operators: bool = true,
};

pub const Style = struct {
    based_on: Preset = .llvm,
    disable_format: bool = false,
    column_limit: u32 = 80,
    indent_width: u32 = 2,
    tab_width: u32 = 8,
    use_tab: UseTab = .never,
    continuation_indent_width: u32 = 4,
    break_before_braces: BraceStyle = .attach,
    brace_wrapping: BraceWrapping = .{},
    pointer_alignment: PointerAlign = .right,
    derive_pointer_alignment: bool = false,
    space_before_parens: SpaceBeforeParens = .control_statements,
    /// SpaceBeforeParensOptions (used when `space_before_parens` is `custom`).
    sbp_after_control_statements: bool = true,
    sbp_after_function_declaration_name: bool = false,
    sbp_after_function_definition_name: bool = false,
    sbp_before_non_empty_parentheses: bool = false,
    spaces_in_parens: bool = false,
    spaces_in_cstyle_cast_parens: bool = false,
    spaces_in_conditional_statement: bool = false,
    spaces_in_empty_parens: bool = false,
    spaces_in_square_brackets: bool = false,
    space_after_cstyle_cast: bool = false,
    space_after_logical_not: bool = false,
    space_before_assignment_operators: bool = true,
    space_before_case_colon: bool = false,
    space_before_square_brackets: bool = false,
    space_before_cpp11_braced_list: bool = false,
    spaces_before_trailing_comments: u32 = 1,
    space_in_empty_braces: bool = false,
    bitfield_colon_spacing: BitFieldSpacing = .both,
    cpp11_braced_list_style: bool = true,
    indent_case_labels: bool = false,
    indent_case_blocks: bool = false,
    indent_goto_labels: bool = true,
    indent_pp_directives: PPIndent = .none,
    pp_indent_width: i32 = -1,
    /// null: AfterExternBlock (indent when BraceWrapping.AfterExternBlock is set).
    indent_extern_block: ?bool = null,
    allow_short_functions: ShortFunctions = .all,
    allow_short_if: ShortIf = .never,
    allow_short_loops: bool = false,
    allow_short_blocks: ShortBlocks = .never,
    allow_short_case_labels: bool = false,
    allow_short_enums: bool = true,
    align_consecutive_macros: AlignConsecutive = .{ .pad_operators = false },
    align_consecutive_assignments: AlignConsecutive = .{},
    align_consecutive_declarations: AlignConsecutive = .{ .pad_operators = false },
    align_consecutive_bit_fields: AlignConsecutive = .{ .pad_operators = false },
    align_trailing_comments: TrailingCommentKind = .always,
    align_trailing_comments_over_empty_lines: u32 = 0,
    align_escaped_newlines: EscapedNewlines = .right,
    align_after_open_bracket: BracketAlign = .@"align",
    bin_pack_arguments: bool = true,
    bin_pack_parameters: BinPackParams = .bin_pack,
    break_after_return_type: ReturnTypeBreak = .none,
    sort_includes: bool = true,
    sort_includes_ignore_case: bool = false,
    include_blocks: IncludeBlocks = .preserve,
    max_empty_lines_to_keep: u32 = 1,
    keep_empty_lines_at_start_of_block: bool = true,
    keep_empty_lines_at_start_of_file: bool = true,
    keep_empty_lines_at_eof: bool = false,
    insert_newline_at_eof: bool = false,
    line_ending: LineEnding = .derive_lf,
    reflow_comments: bool = true,
    /// ReflowComments: Always (false for IndentOnly: comments are
    /// re-indented but not broken).
    reflow_always: bool = true,
    spaces_in_line_comment_prefix_min: u32 = 1,
    spaces_in_line_comment_prefix_max: i32 = -1,
    break_adjacent_string_literals: bool = true,
    always_break_before_multiline_strings: bool = false,
    // Line breaking (see breaker.zig).
    allow_all_arguments_on_next_line: bool = true,
    allow_all_parameters_of_declaration_on_next_line: bool = true,
    break_before_binary_operators: BinaryOperatorBreak = .none,
    break_before_ternary_operators: bool = true,
    break_string_literals: bool = true,
    align_operands: OperandAlign = .@"align",
    braced_initializer_indent_width: i32 = -1,
    indent_wrapped_function_names: bool = false,
    penalty_break_assignment: u32 = 2,
    penalty_break_before_first_call_parameter: u32 = 19,
    penalty_break_before_member_access: u32 = 150,
    penalty_break_comment: u32 = 300,
    penalty_break_first_less_less: u32 = 120,
    penalty_break_open_parenthesis: u32 = 0,
    penalty_break_scope_resolution: u32 = 500,
    penalty_break_string: u32 = 1000,
    penalty_break_template_declaration: u32 = 10,
    penalty_excess_character: u32 = 1_000_000,
    penalty_indented_whitespace: u32 = 0,
    penalty_return_type_on_its_own_line: u32 = 60,

    /// The style `BasedOnStyle: <preset>` starts from (for C).
    pub fn preset(p: Preset) Style {
        var s: Style = .{ .based_on = p };
        switch (p) {
            .llvm => {},
            .google, .chromium => {
                s.allow_short_if = .without_else;
                s.allow_short_loops = true;
                s.always_break_before_multiline_strings = true;
                s.include_blocks = .regroup;
                s.indent_case_labels = true;
                s.keep_empty_lines_at_start_of_block = false;
                s.pointer_alignment = .left;
                s.spaces_before_trailing_comments = 2;
                s.align_escaped_newlines = .left;
                s.penalty_break_before_first_call_parameter = 1;
                s.penalty_return_type_on_its_own_line = 200;
                if (p == .chromium) {
                    s.allow_short_functions = .@"inline";
                    s.bin_pack_parameters = .one_per_line;
                    s.allow_all_parameters_of_declaration_on_next_line = false;
                }
            },
            .mozilla => {
                s.allow_short_functions = .@"inline";
                s.break_after_return_type = .top_level;
                s.allow_all_parameters_of_declaration_on_next_line = false;
                s.penalty_return_type_on_its_own_line = 200;
                s.bin_pack_arguments = false;
                s.bin_pack_parameters = .one_per_line;
                s.break_before_braces = .mozilla;
                s.continuation_indent_width = 2;
                s.cpp11_braced_list_style = false;
                s.indent_case_labels = true;
                s.pointer_alignment = .left;
            },
            .webkit => {
                s.align_after_open_bracket = .dont_align;
                s.align_operands = .dont_align;
                s.break_before_binary_operators = .all;
                s.align_trailing_comments = .never;
                s.allow_short_blocks = .empty;
                s.break_before_braces = .webkit;
                s.column_limit = 0;
                s.cpp11_braced_list_style = false;
                s.indent_width = 4;
                s.pointer_alignment = .left;
                s.space_before_cpp11_braced_list = true;
                s.space_in_empty_braces = true;
            },
            .gnu => {
                s.break_after_return_type = .all_definitions;
                s.break_before_binary_operators = .all;
                s.break_before_braces = .gnu;
                s.column_limit = 79;
                s.cpp11_braced_list_style = false;
                s.space_before_parens = .always;
            },
            .microsoft => {
                s.allow_short_enums = false;
                s.allow_short_functions = .none;
                s.break_before_braces = .custom;
                s.brace_wrapping = .{
                    .after_control_statement = .always,
                    .after_enum = true,
                    .after_extern_block = true,
                    .after_function = true,
                    .after_struct = true,
                    .before_else = true,
                };
                s.column_limit = 120;
                s.indent_width = 4;
                s.tab_width = 4;
                s.penalty_return_type_on_its_own_line = 1000;
            },
        }
        s.expandBraces();
        return s;
    }

    /// Set `brace_wrapping` from `break_before_braces` (unless it is `custom`).
    pub fn expandBraces(s: *Style) void {
        const all: BraceWrapping = .{
            .after_case_label = true,
            .after_control_statement = .always,
            .after_enum = true,
            .after_extern_block = true,
            .after_function = true,
            .after_struct = true,
            .after_union = true,
            .before_else = true,
        };
        s.brace_wrapping = switch (s.break_before_braces) {
            .custom => return,
            .attach => .{},
            .linux => .{ .after_function = true },
            .mozilla => .{ .after_enum = true, .after_extern_block = true, .after_function = true, .after_struct = true, .after_union = true, .split_empty_record = false },
            .stroustrup => .{ .after_function = true, .before_else = true },
            .allman => all,
            .whitesmiths => b: {
                var w = all;
                w.after_union = false;
                break :b w;
            },
            .gnu => b: {
                var g = all;
                g.before_while = true;
                g.indent_braces = true;
                break :b g;
            },
            .webkit => .{ .after_function = true },
        };
    }

    /// The indentation of one preprocessor nesting level.
    pub fn ppIndentWidth(s: Style) u32 {
        return if (s.pp_indent_width >= 0) @intCast(s.pp_indent_width) else s.indent_width;
    }
};

pub fn presetByName(name: []const u8) ?Preset {
    var buf: [32]u8 = undefined;
    const n = normalize(&buf, name) orelse return null;
    inline for (@typeInfo(Preset).@"enum".fields) |f| {
        if (std.mem.eql(u8, n, f.name)) return @enumFromInt(f.value);
    }
    return null;
}

/// Lowercase without underscores or dashes; null when longer than `buf`.
pub fn normalize(buf: []u8, s: []const u8) ?[]const u8 {
    var n: usize = 0;
    for (s) |c| {
        if (c == '_' or c == '-') continue;
        if (n == buf.len) return null;
        buf[n] = std.ascii.toLower(c);
        n += 1;
    }
    return buf[0..n];
}

fn eqlNorm(a: []const u8, b: []const u8) bool {
    var ba: [64]u8 = undefined;
    var bb: [64]u8 = undefined;
    const na = normalize(&ba, a) orelse return false;
    const nb = normalize(&bb, b) orelse return false;
    return std.mem.eql(u8, na, nb);
}

// ── applying options ────────────────────────────────────────────────────────

/// Where an option stands in the native formatter.
pub const Support = enum {
    /// Implemented.
    supported,
    /// Read and partly implemented (see docs/fmt.md).
    partial,
    /// Read, but has no effect on C, or only affects line breaking the
    /// native formatter does not do yet; ignored without a warning.
    no_effect,
};

/// Collects what an apply pass could not honor, for one warning per run.
pub const Report = struct {
    arena: std.mem.Allocator,
    /// Option names that are not supported (or not known).
    unsupported: std.ArrayList([]const u8) = .empty,
    /// "Key: value" pairs whose value was not understood.
    bad_values: std.ArrayList([]const u8) = .empty,

    fn addUnsupported(self: *Report, key: []const u8) !void {
        for (self.unsupported.items) |k| if (std.mem.eql(u8, k, key)) return;
        try self.unsupported.append(self.arena, key);
    }

    fn addBad(self: *Report, key: []const u8, value: Node) !void {
        const v = switch (value) {
            .scalar => |s| s,
            else => "(map)",
        };
        try self.bad_values.append(self.arena, try std.fmt.allocPrint(self.arena, "{s}: {s}", .{ key, v }));
    }
};

pub const ApplyError = error{OutOfMemory};

/// Apply every key of `map` (a `.clang-format` document or `[fmt]` table)
/// to `s`. `BasedOnStyle` is handled by the caller (it must come first).
pub fn applyMap(s: *Style, map: Node, report: *Report) ApplyError!void {
    if (map != .map) return;
    for (map.map) |p| {
        if (eqlNorm(p.key, "BasedOnStyle") or eqlNorm(p.key, "Language")) continue;
        try applyOne(s, p.key, p.value, report);
    }
    // BraceWrapping only counts with `BreakBeforeBraces: Custom`; any other
    // brace style decides the wrapping (as in clang-format).
    s.expandBraces();
}

fn scalarOf(v: Node) ?[]const u8 {
    return if (v == .scalar) v.scalar else null;
}

fn parseBool(v: Node) ?bool {
    const s = scalarOf(v) orelse return null;
    if (eqlNorm(s, "true") or eqlNorm(s, "yes") or eqlNorm(s, "on")) return true;
    if (eqlNorm(s, "false") or eqlNorm(s, "no") or eqlNorm(s, "off")) return false;
    return null;
}

fn parseInt(comptime T: type, v: Node) ?T {
    const s = scalarOf(v) orelse return null;
    return std.fmt.parseInt(T, s, 10) catch null;
}

fn parseEnum(comptime E: type, v: Node) ?E {
    const s = scalarOf(v) orelse return null;
    var buf: [64]u8 = undefined;
    const n = normalize(&buf, s) orelse return null;
    inline for (@typeInfo(E).@"enum".fields) |f| {
        var fb: [64]u8 = undefined;
        if (std.mem.eql(u8, n, normalize(&fb, f.name).?)) return @enumFromInt(f.value);
    }
    return null;
}

fn parseAlignConsecutive(cur: AlignConsecutive, v: Node) ?AlignConsecutive {
    var a = cur;
    switch (v) {
        .scalar => |s| {
            if (parseBool(v)) |b| {
                a = .{ .enabled = b, .pad_operators = cur.pad_operators };
            } else if (eqlNorm(s, "None")) {
                a = .{ .pad_operators = cur.pad_operators };
            } else if (eqlNorm(s, "Consecutive")) {
                a = .{ .enabled = true, .pad_operators = cur.pad_operators };
            } else if (eqlNorm(s, "AcrossEmptyLines")) {
                a = .{ .enabled = true, .across_empty_lines = true, .pad_operators = cur.pad_operators };
            } else if (eqlNorm(s, "AcrossComments")) {
                a = .{ .enabled = true, .across_comments = true, .pad_operators = cur.pad_operators };
            } else if (eqlNorm(s, "AcrossEmptyLinesAndComments")) {
                a = .{ .enabled = true, .across_empty_lines = true, .across_comments = true, .pad_operators = cur.pad_operators };
            } else return null;
        },
        .map => |m| for (m) |p| {
            const b = parseBool(p.value) orelse continue;
            if (eqlNorm(p.key, "Enabled")) a.enabled = b;
            if (eqlNorm(p.key, "AcrossEmptyLines")) a.across_empty_lines = b;
            if (eqlNorm(p.key, "AcrossComments")) a.across_comments = b;
            if (eqlNorm(p.key, "PadOperators")) a.pad_operators = b;
        },
        .list => return null,
    }
    return a;
}

/// Options that cannot change the output for C, or that only tune line
/// breaking (penalties): read and ignored without a warning.
const no_effect_keys = [_][]const u8{
    "AccessModifierOffset",                       "AlignConsecutiveShortCaseStatements",        "AlignConsecutiveTableGenBreakingDAGArgColons",
    "AlignConsecutiveTableGenCondOperatorColons", "AlignConsecutiveTableGenDefinitionColons",   "AllowBreakBeforeNoexceptSpecifier",
    "AllowBreakBeforeQtProperty",                 "AllowShortCompoundRequirementOnASingleLine", "AllowShortLambdasOnASingleLine",
    "AllowShortNamespacesOnASingleLine",          "AttributeMacros",                            "BreakAfterJavaFieldAnnotations",
    "BreakBeforeConceptDeclarations",             "BreakBeforeInlineASMColon",                  "BreakBeforeTemplateCloser",
    "BreakConstructorInitializers",               "BreakInheritanceList",                       "BreakTemplateDeclarations",
    "CommentPragmas",                             "CompactNamespaces",                          "ConstructorInitializerIndentWidth",
    "EmptyLineAfterAccessModifier",               "EmptyLineBeforeAccessModifier",              "ExperimentalAutoDetectBinPacking",
    "FixNamespaceComments",                       "ForEachMacros",                              "IfMacros",
    "IncludeCategories",                          "IncludeIsMainRegex",                         "IncludeIsMainSourceRegex",
    "IndentAccessModifiers",                      "IndentExportBlock",                          "IndentRequiresClause",
    "JavaImportGroups",                           "JavaScriptQuotes",                           "JavaScriptWrapImports",
    "KeepFormFeed",                               "LambdaBodyIndentation",                      "MacroBlockBegin",
    "MacroBlockEnd",                              "Macros",                                     "MainIncludeChar",
    "NamespaceIndentation",                       "NamespaceMacros",                            "ObjCBinPackProtocolList",
    "ObjCBlockIndentWidth",                       "ObjCBreakBeforeNestedBlockParam",            "ObjCPropertyAttributeOrder",
    "ObjCSpaceAfterProperty",                     "ObjCSpaceBeforeProtocolList",                "PackConstructorInitializers",
    "RawStringFormats",                           "ReferenceAlignment",                         "RequiresClausePosition",
    "RequiresExpressionIndentation",              "ShortNamespaceLines",                        "SortJavaStaticImport",
    "SortUsingDeclarations",                      "SpaceAfterOperatorKeyword",                  "SpaceAfterTemplateKeyword",
    "SpaceBeforeCtorInitializerColon",            "SpaceBeforeInheritanceColon",                "SpaceBeforeJsonColon",
    "SpaceBeforeRangeBasedForLoopColon",          "SpacesInAngles",                             "SpacesInContainerLiterals",
    "Standard",                                   "StatementAttributeLikeMacros",               "StatementMacros",
    "TableGenBreakInsideDAGArg",                  "TableGenBreakingDAGArgOperators",            "TypeNames",
    "TypenameMacros",                             "VerilogBreakBetweenInstancePorts",           "WhitespaceSensitiveMacros",
    "WrapNamespaceBodyWithEmptyLines",            "AllowAllConstructorInitializersOnNextLine",  "BreakBinaryOperations",
    "BreakAfterAttributes",                       "BreakArrays",                                "BinPackLongBracedList",
    "BreakAfterOpenBracketBracedList",            "BreakAfterOpenBracketFunction",              "BreakAfterOpenBracketIf",
    "BreakAfterOpenBracketLoop",                  "BreakAfterOpenBracketSwitch",                "BreakBeforeCloseBracketBracedList",
    "BreakBeforeCloseBracketFunction",            "BreakBeforeCloseBracketIf",                  "BreakBeforeCloseBracketLoop",
    "BreakBeforeCloseBracketSwitch",              "BreakFunctionDefinitionParameters",          "AllowShortCaseExpressionOnASingleLine",
    "SkipMacroDefinitionBody",                    "OneLineFormatOffRegex",                      "DeriveLineEnding",
    "UseCRLF",                                    "SpaceAroundPointerQualifiers",               "QualifierOrder",
    "IndentRequires",                             "AlwaysBreakTemplateDeclarations",            "SpacesInConditionalStatement",
    "AlignArrayOfStructures",
};

/// Options that change C output but that the native formatter does not
/// implement: warned about when set to anything but their LLVM value.
const unsupported_keys = [_]struct { []const u8, []const u8 }{
    .{ "InsertBraces", "false" },
    .{ "RemoveBracesLLVM", "false" },
    .{ "RemoveParentheses", "Leave" },
    .{ "RemoveSemicolon", "false" },
    .{ "RemoveEmptyLinesInUnwrappedLines", "false" },
    .{ "SeparateDefinitionBlocks", "Leave" },
    .{ "QualifierAlignment", "Leave" },
    .{ "InsertTrailingCommas", "None" },
    .{ "EnumTrailingComma", "Leave" },
    .{ "IntegerLiteralSeparator", "" },
    .{ "NumericLiteralCase", "" },
    .{ "IndentCaseBlocks", "false" },
};

/// The `Penalty*` option named `key`.
fn penaltyField(s: *Style, key: []const u8) ?*u32 {
    const fields = .{
        .{ "PenaltyBreakAssignment", "penalty_break_assignment" },
        .{ "PenaltyBreakBeforeFirstCallParameter", "penalty_break_before_first_call_parameter" },
        .{ "PenaltyBreakBeforeMemberAccess", "penalty_break_before_member_access" },
        .{ "PenaltyBreakComment", "penalty_break_comment" },
        .{ "PenaltyBreakFirstLessLess", "penalty_break_first_less_less" },
        .{ "PenaltyBreakOpenParenthesis", "penalty_break_open_parenthesis" },
        .{ "PenaltyBreakScopeResolution", "penalty_break_scope_resolution" },
        .{ "PenaltyBreakString", "penalty_break_string" },
        .{ "PenaltyBreakTemplateDeclaration", "penalty_break_template_declaration" },
        .{ "PenaltyExcessCharacter", "penalty_excess_character" },
        .{ "PenaltyIndentedWhitespace", "penalty_indented_whitespace" },
        .{ "PenaltyReturnTypeOnItsOwnLine", "penalty_return_type_on_its_own_line" },
    };
    inline for (fields) |f| if (eqlNorm(key, f[0])) return &@field(s, f[1]);
    return null;
}

fn applyOne(s: *Style, key: []const u8, v: Node, report: *Report) ApplyError!void {
    const K = struct {
        fn is(k: []const u8, name: []const u8) bool {
            return eqlNorm(k, name);
        }
    };
    const k = key;
    if (K.is(k, "DisableFormat")) {
        s.disable_format = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "ColumnLimit")) {
        s.column_limit = parseInt(u32, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "IndentWidth")) {
        s.indent_width = parseInt(u32, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "TabWidth")) {
        s.tab_width = parseInt(u32, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "ContinuationIndentWidth")) {
        s.continuation_indent_width = parseInt(u32, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "UseTab")) {
        if (parseBool(v)) |b| {
            s.use_tab = if (b) .always else .never;
        } else s.use_tab = parseEnum(UseTab, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "BreakBeforeBraces")) {
        s.break_before_braces = parseEnum(BraceStyle, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "BraceWrapping")) {
        if (v != .map) return report.addBad(k, v);
        for (v.map) |p| {
            const w = &s.brace_wrapping;
            if (K.is(p.key, "AfterControlStatement")) {
                if (parseBool(p.value)) |b| {
                    w.after_control_statement = if (b) .always else .never;
                } else w.after_control_statement = parseEnum(ControlWrap, p.value) orelse {
                    try report.addBad(p.key, p.value);
                    continue;
                };
                continue;
            }
            const b = parseBool(p.value) orelse {
                try report.addBad(p.key, p.value);
                continue;
            };
            if (K.is(p.key, "AfterCaseLabel")) w.after_case_label = b else if (K.is(p.key, "AfterEnum")) w.after_enum = b else if (K.is(p.key, "AfterExternBlock")) w.after_extern_block = b else if (K.is(p.key, "AfterFunction")) w.after_function = b else if (K.is(p.key, "AfterStruct")) w.after_struct = b else if (K.is(p.key, "AfterUnion")) w.after_union = b else if (K.is(p.key, "BeforeElse")) w.before_else = b else if (K.is(p.key, "BeforeWhile")) w.before_while = b else if (K.is(p.key, "IndentBraces")) {
                w.indent_braces = b;
                if (b) try report.addUnsupported("BraceWrapping.IndentBraces");
            } else if (K.is(p.key, "SplitEmptyFunction")) w.split_empty_function = b else if (K.is(p.key, "SplitEmptyRecord")) w.split_empty_record = b;
            // AfterClass, AfterNamespace, AfterObjCDeclaration, BeforeCatch,
            // BeforeLambdaBody, SplitEmptyNamespace: no C constructs.
        }
    } else if (K.is(k, "PointerAlignment")) {
        s.pointer_alignment = parseEnum(PointerAlign, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "DerivePointerAlignment")) {
        s.derive_pointer_alignment = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "SpaceBeforeParens")) {
        if (parseBool(v)) |b| {
            s.space_before_parens = if (b) .control_statements else .never;
        } else s.space_before_parens = parseEnum(SpaceBeforeParens, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "SpaceBeforeParensOptions")) {
        if (v != .map) return report.addBad(k, v);
        for (v.map) |p| {
            const b = parseBool(p.value) orelse continue;
            if (K.is(p.key, "AfterControlStatements")) s.sbp_after_control_statements = b else if (K.is(p.key, "AfterFunctionDeclarationName")) s.sbp_after_function_declaration_name = b else if (K.is(p.key, "AfterFunctionDefinitionName")) s.sbp_after_function_definition_name = b else if (K.is(p.key, "BeforeNonEmptyParentheses")) s.sbp_before_non_empty_parentheses = b;
        }
    } else if (K.is(k, "SpacesInParentheses")) {
        s.spaces_in_parens = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "SpacesInCStyleCastParentheses")) {
        s.spaces_in_cstyle_cast_parens = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "SpaceInEmptyParentheses")) {
        s.spaces_in_empty_parens = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "SpacesInParens")) {
        const e = scalarOf(v) orelse return report.addBad(k, v);
        if (K.is(e, "Never")) {
            s.spaces_in_parens = false;
            s.spaces_in_cstyle_cast_parens = false;
            s.spaces_in_empty_parens = false;
            s.spaces_in_conditional_statement = false;
        } else if (!K.is(e, "Custom")) return report.addBad(k, v);
    } else if (K.is(k, "SpacesInParensOptions")) {
        if (v != .map) return report.addBad(k, v);
        for (v.map) |p| {
            const b = parseBool(p.value) orelse continue;
            if (K.is(p.key, "Other")) s.spaces_in_parens = b else if (K.is(p.key, "InCStyleCasts")) s.spaces_in_cstyle_cast_parens = b else if (K.is(p.key, "InEmptyParentheses")) s.spaces_in_empty_parens = b else if (K.is(p.key, "InConditionalStatements")) s.spaces_in_conditional_statement = b;
        }
    } else if (K.is(k, "SpacesInSquareBrackets")) {
        s.spaces_in_square_brackets = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "SpaceAfterCStyleCast")) {
        s.space_after_cstyle_cast = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "SpaceAfterLogicalNot")) {
        s.space_after_logical_not = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "SpaceBeforeAssignmentOperators")) {
        s.space_before_assignment_operators = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "SpaceBeforeCaseColon")) {
        s.space_before_case_colon = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "SpaceBeforeSquareBrackets")) {
        s.space_before_square_brackets = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "SpaceBeforeCpp11BracedList")) {
        s.space_before_cpp11_braced_list = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "SpaceInEmptyBraces")) {
        if (parseBool(v)) |b| {
            s.space_in_empty_braces = b;
        } else {
            const e = scalarOf(v) orelse return report.addBad(k, v);
            s.space_in_empty_braces = K.is(e, "Always") or K.is(e, "Block");
        }
    } else if (K.is(k, "SpaceInEmptyBlock")) {
        s.space_in_empty_braces = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "SpacesBeforeTrailingComments")) {
        s.spaces_before_trailing_comments = parseInt(u32, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "BitFieldColonSpacing")) {
        s.bitfield_colon_spacing = parseEnum(BitFieldSpacing, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "Cpp11BracedListStyle")) {
        if (parseBool(v)) |b| {
            s.cpp11_braced_list_style = b;
        } else {
            const e = scalarOf(v) orelse return report.addBad(k, v);
            if (K.is(e, "Block")) s.cpp11_braced_list_style = false else if (K.is(e, "FunctionCall") or K.is(e, "AlignFirstComment")) s.cpp11_braced_list_style = true else return report.addBad(k, v);
        }
    } else if (K.is(k, "IndentCaseLabels")) {
        s.indent_case_labels = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "IndentCaseBlocks")) {
        s.indent_case_blocks = parseBool(v) orelse return report.addBad(k, v);
        if (s.indent_case_blocks) try report.addUnsupported(k);
    } else if (K.is(k, "IndentGotoLabels")) {
        s.indent_goto_labels = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "IndentPPDirectives")) {
        s.indent_pp_directives = parseEnum(PPIndent, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "PPIndentWidth")) {
        s.pp_indent_width = parseInt(i32, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "IndentExternBlock")) {
        const e = scalarOf(v) orelse return report.addBad(k, v);
        if (K.is(e, "Indent")) s.indent_extern_block = true else if (K.is(e, "NoIndent")) s.indent_extern_block = false else if (K.is(e, "AfterExternBlock")) s.indent_extern_block = null else return report.addBad(k, v);
    } else if (K.is(k, "AllowShortFunctionsOnASingleLine")) {
        if (parseBool(v)) |b| {
            s.allow_short_functions = if (b) .all else .none;
        } else if (v == .map) {
            // clang-format 22's structured form: {Empty, Inline, Other}.
            const other = if (v.get("Other")) |o| parseBool(o) orelse false else false;
            const empty = if (v.get("Empty")) |o| parseBool(o) orelse false else false;
            s.allow_short_functions = if (other) .all else if (empty) .empty else .none;
        } else s.allow_short_functions = parseEnum(ShortFunctions, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "AllowShortIfStatementsOnASingleLine")) {
        if (parseBool(v)) |b| {
            s.allow_short_if = if (b) .without_else else .never;
        } else s.allow_short_if = parseEnum(ShortIf, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "AllowShortLoopsOnASingleLine")) {
        s.allow_short_loops = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "AllowShortBlocksOnASingleLine")) {
        if (parseBool(v)) |b| {
            s.allow_short_blocks = if (b) .always else .never;
        } else s.allow_short_blocks = parseEnum(ShortBlocks, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "AllowShortCaseLabelsOnASingleLine")) {
        s.allow_short_case_labels = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "AllowShortEnumsOnASingleLine")) {
        s.allow_short_enums = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "AlignConsecutiveMacros")) {
        s.align_consecutive_macros = parseAlignConsecutive(s.align_consecutive_macros, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "AlignConsecutiveAssignments")) {
        s.align_consecutive_assignments = parseAlignConsecutive(s.align_consecutive_assignments, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "AlignConsecutiveDeclarations")) {
        s.align_consecutive_declarations = parseAlignConsecutive(s.align_consecutive_declarations, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "AlignConsecutiveBitFields")) {
        s.align_consecutive_bit_fields = parseAlignConsecutive(s.align_consecutive_bit_fields, v) orelse return report.addBad(k, v);
        if (s.align_consecutive_bit_fields.enabled) try report.addUnsupported(k);
    } else if (K.is(k, "AlignTrailingComments")) {
        switch (v) {
            .scalar => {
                const b = parseBool(v) orelse return report.addBad(k, v);
                s.align_trailing_comments = if (b) .always else .never;
            },
            .map => |m| for (m) |p| {
                if (K.is(p.key, "Kind")) {
                    s.align_trailing_comments = parseEnum(TrailingCommentKind, p.value) orelse return report.addBad(k, v);
                } else if (K.is(p.key, "OverEmptyLines")) {
                    s.align_trailing_comments_over_empty_lines = parseInt(u32, p.value) orelse return report.addBad(k, v);
                }
            },
            .list => return report.addBad(k, v),
        }
    } else if (K.is(k, "AlignEscapedNewlines")) {
        if (parseBool(v)) |b| {
            s.align_escaped_newlines = if (b) .right else .dont_align;
        } else s.align_escaped_newlines = parseEnum(EscapedNewlines, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "AlignEscapedNewlinesLeft")) {
        s.align_escaped_newlines = if (parseBool(v) orelse return report.addBad(k, v)) .left else .right;
    } else if (K.is(k, "AlignAfterOpenBracket")) {
        if (parseBool(v)) |b| {
            s.align_after_open_bracket = if (b) .@"align" else .dont_align;
        } else s.align_after_open_bracket = parseEnum(BracketAlign, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "AllowAllArgumentsOnNextLine")) {
        s.allow_all_arguments_on_next_line = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "AllowAllParametersOfDeclarationOnNextLine")) {
        s.allow_all_parameters_of_declaration_on_next_line = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "BreakBeforeBinaryOperators")) {
        if (parseBool(v)) |b| {
            s.break_before_binary_operators = if (b) .all else .none;
        } else s.break_before_binary_operators = parseEnum(BinaryOperatorBreak, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "BreakBeforeTernaryOperators")) {
        s.break_before_ternary_operators = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "BreakStringLiterals")) {
        s.break_string_literals = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "AlignOperands")) {
        if (parseBool(v)) |b| {
            s.align_operands = if (b) .@"align" else .dont_align;
        } else s.align_operands = parseEnum(OperandAlign, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "BracedInitializerIndentWidth")) {
        s.braced_initializer_indent_width = parseInt(i32, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "IndentWrappedFunctionNames")) {
        s.indent_wrapped_function_names = parseBool(v) orelse return report.addBad(k, v);
    } else if (penaltyField(s, k)) |f| {
        f.* = parseInt(u32, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "BinPackArguments")) {
        s.bin_pack_arguments = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "BinPackParameters")) {
        if (parseBool(v)) |b| {
            s.bin_pack_parameters = if (b) .bin_pack else .one_per_line;
        } else s.bin_pack_parameters = parseEnum(BinPackParams, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "BreakAfterReturnType") or K.is(k, "AlwaysBreakAfterReturnType") or K.is(k, "AlwaysBreakAfterDefinitionReturnType")) {
        const e = scalarOf(v) orelse return report.addBad(k, v);
        const r: ReturnTypeBreak = if (K.is(e, "None") or K.is(e, "Automatic") or K.is(e, "ExceptShortType"))
            .none
        else if (K.is(e, "All"))
            (if (K.is(k, "AlwaysBreakAfterDefinitionReturnType")) .all_definitions else .all)
        else if (K.is(e, "TopLevel"))
            (if (K.is(k, "AlwaysBreakAfterDefinitionReturnType")) .top_level_definitions else .top_level)
        else if (K.is(e, "AllDefinitions"))
            .all_definitions
        else if (K.is(e, "TopLevelDefinitions"))
            .top_level_definitions
        else
            return report.addBad(k, v);
        // The deprecated definition-only option never weakens the newer one.
        if (!(K.is(k, "AlwaysBreakAfterDefinitionReturnType") and r == .none)) s.break_after_return_type = r;
    } else if (K.is(k, "SortIncludes")) {
        switch (v) {
            .scalar => |e| {
                if (parseBool(v)) |b| {
                    s.sort_includes = b;
                } else if (K.is(e, "Never")) {
                    s.sort_includes = false;
                } else if (K.is(e, "CaseSensitive")) {
                    s.sort_includes = true;
                    s.sort_includes_ignore_case = false;
                } else if (K.is(e, "CaseInsensitive")) {
                    s.sort_includes = true;
                    s.sort_includes_ignore_case = true;
                } else return report.addBad(k, v);
            },
            .map => |m| for (m) |p| {
                const b = parseBool(p.value) orelse continue;
                if (K.is(p.key, "Enabled")) s.sort_includes = b else if (K.is(p.key, "IgnoreCase")) s.sort_includes_ignore_case = b;
            },
            .list => return report.addBad(k, v),
        }
    } else if (K.is(k, "IncludeBlocks")) {
        s.include_blocks = parseEnum(IncludeBlocks, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "MaxEmptyLinesToKeep")) {
        s.max_empty_lines_to_keep = parseInt(u32, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "KeepEmptyLinesAtTheStartOfBlocks")) {
        s.keep_empty_lines_at_start_of_block = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "KeepEmptyLinesAtEOF")) {
        s.keep_empty_lines_at_eof = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "KeepEmptyLines")) {
        if (v != .map) return report.addBad(k, v);
        for (v.map) |p| {
            const b = parseBool(p.value) orelse continue;
            if (K.is(p.key, "AtStartOfBlock")) s.keep_empty_lines_at_start_of_block = b else if (K.is(p.key, "AtStartOfFile")) s.keep_empty_lines_at_start_of_file = b else if (K.is(p.key, "AtEndOfFile")) s.keep_empty_lines_at_eof = b;
        }
    } else if (K.is(k, "InsertNewlineAtEOF")) {
        s.insert_newline_at_eof = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "LineEnding")) {
        s.line_ending = parseEnum(LineEnding, v) orelse return report.addBad(k, v);
    } else if (K.is(k, "ReflowComments")) {
        if (parseBool(v)) |b| {
            s.reflow_comments = b;
            s.reflow_always = b;
        } else {
            const e = scalarOf(v) orelse return report.addBad(k, v);
            s.reflow_comments = !K.is(e, "Never");
            s.reflow_always = K.is(e, "Always");
        }
    } else if (K.is(k, "SpacesInLineCommentPrefix")) {
        if (v != .map) return report.addBad(k, v);
        for (v.map) |p| {
            const n = parseInt(i32, p.value) orelse continue;
            if (K.is(p.key, "Minimum")) s.spaces_in_line_comment_prefix_min = @intCast(@max(n, 0)) else if (K.is(p.key, "Maximum")) s.spaces_in_line_comment_prefix_max = n;
        }
    } else if (K.is(k, "BreakAdjacentStringLiterals")) {
        s.break_adjacent_string_literals = parseBool(v) orelse return report.addBad(k, v);
    } else if (K.is(k, "AlwaysBreakBeforeMultilineStrings")) {
        s.always_break_before_multiline_strings = parseBool(v) orelse return report.addBad(k, v);
    } else {
        for (no_effect_keys) |name| if (K.is(k, name)) return;
        for (unsupported_keys) |u| if (K.is(k, u[0])) {
            if (v == .scalar and (u[1].len == 0 or eqlNorm(v.scalar, u[1]))) return;
            if (v == .map and u[1].len == 0) return;
            return report.addUnsupported(k);
        };
        try report.addUnsupported(k);
    }
}

// ── tests ───────────────────────────────────────────────────────────────────

test "presets differ where clang-format's do" {
    const llvm = Style.preset(.llvm);
    try std.testing.expectEqual(@as(u32, 2), llvm.indent_width);
    try std.testing.expectEqual(PointerAlign.right, llvm.pointer_alignment);
    const google = Style.preset(.google);
    try std.testing.expectEqual(PointerAlign.left, google.pointer_alignment);
    try std.testing.expect(google.indent_case_labels);
    try std.testing.expectEqual(@as(u32, 2), google.spaces_before_trailing_comments);
    const ms = Style.preset(.microsoft);
    try std.testing.expect(ms.brace_wrapping.after_function and ms.brace_wrapping.before_else);
    try std.testing.expectEqual(@as(u32, 120), ms.column_limit);
    const moz = Style.preset(.mozilla);
    try std.testing.expect(moz.brace_wrapping.after_struct and !moz.brace_wrapping.split_empty_record);
}

test "keys and values match across spellings" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: Report = .{ .arena = arena };
    var s = Style.preset(.llvm);
    const node = try yaml.parseFlow(arena, "{indent_width: 4, PointerAlignment: left, space_before_parens: control_statements, " ++
        "BreakBeforeBraces: Allman, AlignConsecutiveMacros: Consecutive, SortIncludes: Never, ObjCBlockIndentWidth: 4, " ++
        "InsertBraces: true, Frobnicate: 1, UseTab: Sometimes}");
    try applyMap(&s, node, &report);
    try std.testing.expectEqual(@as(u32, 4), s.indent_width);
    try std.testing.expectEqual(PointerAlign.left, s.pointer_alignment);
    try std.testing.expect(s.brace_wrapping.after_function and s.brace_wrapping.before_else);
    try std.testing.expect(s.align_consecutive_macros.enabled);
    try std.testing.expect(!s.sort_includes);
    try std.testing.expectEqual(@as(usize, 2), report.unsupported.items.len);
    try std.testing.expectEqualStrings("InsertBraces", report.unsupported.items[0]);
    try std.testing.expectEqualStrings("Frobnicate", report.unsupported.items[1]);
    try std.testing.expectEqualStrings("UseTab: Sometimes", report.bad_values.items[0]);
}

test "Custom braces keep BraceWrapping" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report: Report = .{ .arena = arena };
    var s = Style.preset(.llvm);
    try applyMap(&s, try yaml.parseFlow(arena, "{BraceWrapping: {AfterFunction: true}, BreakBeforeBraces: Custom}"), &report);
    try std.testing.expect(s.brace_wrapping.after_function and !s.brace_wrapping.before_else);
    s = Style.preset(.llvm);
    try applyMap(&s, try yaml.parseFlow(arena, "{BraceWrapping: {AfterFunction: true}}"), &report);
    try std.testing.expect(!s.brace_wrapping.after_function);
}
