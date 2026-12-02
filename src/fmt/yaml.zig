//! The YAML subset `.clang-format` files use: block maps and lists by
//! indentation, flow maps and lists (`{A: 1, B: [x, y]}`), plain, single- and
//! double-quoted scalars, `#` comments, and `---` / `...` document markers.
//! Anchors, tags, multi-line scalars and the rest of YAML are not supported:
//! anything the parser does not understand is an error, reported with its line.

const std = @import("std");

pub const Node = union(enum) {
    scalar: []const u8,
    map: []const Pair,
    list: []const Node,

    pub fn get(self: Node, key: []const u8) ?Node {
        if (self != .map) return null;
        for (self.map) |p| if (std.mem.eql(u8, p.key, key)) return p.value;
        return null;
    }
};

pub const Pair = struct { key: []const u8, value: Node };

pub const Error = error{ OutOfMemory, Syntax };

pub const Diagnostic = struct { line: u32 = 0, message: []const u8 = "" };

const Line = struct {
    indent: u32,
    text: []const u8,
    number: u32,
};

/// Parse `src` into its documents; each document is a map (an empty document
/// is an empty map). Strings in the result point into `src` or `arena`.
pub fn parse(arena: std.mem.Allocator, src: []const u8, diag: *Diagnostic) Error![]const Node {
    var docs: std.ArrayList(Node) = .empty;
    var lines: std.ArrayList(Line) = .empty;
    var it = std.mem.splitScalar(u8, src, '\n');
    var number: u32 = 0;
    var any = false;
    while (it.next()) |raw| {
        number += 1;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "---") or std.mem.startsWith(u8, line, "...")) {
            if (lines.items.len > 0 or any) try docs.append(arena, try parseDoc(arena, lines.items, diag));
            lines.clearRetainingCapacity();
            any = std.mem.startsWith(u8, line, "---");
            continue;
        }
        const stripped = stripComment(line);
        const body = std.mem.trimStart(u8, stripped, " ");
        if (std.mem.trim(u8, body, " \t").len == 0) continue;
        if (std.mem.indexOfScalar(u8, line[0 .. line.len - body.len], '\t') != null) {
            diag.* = .{ .line = number, .message = "tab in indentation" };
            return error.Syntax;
        }
        try lines.append(arena, .{
            .indent = @intCast(stripped.len - body.len),
            .text = std.mem.trimEnd(u8, body, " \t"),
            .number = number,
        });
    }
    if (lines.items.len > 0) try docs.append(arena, try parseDoc(arena, lines.items, diag));
    return docs.items;
}

/// `line` without a trailing `# comment` (a `#` at the start or after
/// whitespace, outside quotes).
fn stripComment(line: []const u8) []const u8 {
    var quote: u8 = 0;
    for (line, 0..) |c, i| {
        if (quote != 0) {
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
        } else if (c == '#' and (i == 0 or line[i - 1] == ' ' or line[i - 1] == '\t')) {
            return line[0..i];
        }
    }
    return line;
}

fn parseDoc(arena: std.mem.Allocator, lines: []const Line, diag: *Diagnostic) Error!Node {
    if (lines.len == 0) return .{ .map = &.{} };
    var p: BlockParser = .{ .arena = arena, .lines = lines, .diag = diag };
    const node = try p.block(lines[0].indent);
    if (p.pos < lines.len) return p.fail(lines[p.pos].number, "unexpected indentation");
    if (node != .map) return p.fail(lines[0].number, "a document must be a map");
    return node;
}

const BlockParser = struct {
    arena: std.mem.Allocator,
    lines: []const Line,
    pos: usize = 0,
    diag: *Diagnostic,

    fn fail(self: *BlockParser, line: u32, message: []const u8) Error {
        self.diag.* = .{ .line = line, .message = message };
        return error.Syntax;
    }

    /// A block map or list whose entries start at column `indent`.
    fn block(self: *BlockParser, indent: u32) Error!Node {
        const first = self.lines[self.pos];
        if (std.mem.startsWith(u8, first.text, "- ") or std.mem.eql(u8, first.text, "-")) {
            var items: std.ArrayList(Node) = .empty;
            while (self.pos < self.lines.len) {
                const l = self.lines[self.pos];
                if (l.indent != indent) break;
                if (!(std.mem.startsWith(u8, l.text, "- ") or std.mem.eql(u8, l.text, "-"))) break;
                const rest = std.mem.trimStart(u8, l.text[1..], " ");
                const item_indent: u32 = l.indent + @as(u32, @intCast(l.text.len - rest.len));
                if (rest.len == 0) {
                    self.pos += 1;
                    if (self.pos < self.lines.len and self.lines[self.pos].indent > indent) {
                        try items.append(self.arena, try self.block(self.lines[self.pos].indent));
                    } else try items.append(self.arena, .{ .scalar = "" });
                    continue;
                }
                if (keyOf(rest) != null) {
                    // `- Key: value` starts a map whose other keys are
                    // indented to `Key`'s column.
                    const owned = try self.arena.dupe(Line, self.lines);
                    owned[self.pos] = .{ .indent = item_indent, .text = rest, .number = l.number };
                    const saved = self.lines;
                    self.lines = owned;
                    const node = try self.block(item_indent);
                    self.lines = saved;
                    try items.append(self.arena, node);
                    continue;
                }
                try items.append(self.arena, try flowValue(self, rest, l.number));
                self.pos += 1;
            }
            return .{ .list = items.items };
        }
        var pairs: std.ArrayList(Pair) = .empty;
        while (self.pos < self.lines.len) {
            const l = self.lines[self.pos];
            if (l.indent < indent) break;
            if (l.indent > indent) return self.fail(l.number, "unexpected indentation");
            const kv = keyOf(l.text) orelse return self.fail(l.number, "expected `key: value`");
            self.pos += 1;
            const value: Node = if (kv.rest.len > 0)
                try flowValue(self, kv.rest, l.number)
            else if (self.pos < self.lines.len and (self.lines[self.pos].indent > indent or
                (self.lines[self.pos].indent == indent and std.mem.startsWith(u8, self.lines[self.pos].text, "- "))))
                try self.block(self.lines[self.pos].indent)
            else
                .{ .scalar = "" };
            try pairs.append(self.arena, .{ .key = kv.key, .value = value });
        }
        return .{ .map = pairs.items };
    }
};

const KeyValue = struct { key: []const u8, rest: []const u8 };

/// `key: rest` (or `key:`), with the key unquoted.
fn keyOf(text: []const u8) ?KeyValue {
    var i: usize = 0;
    var key: []const u8 = undefined;
    if (text.len > 0 and (text[0] == '\'' or text[0] == '"')) {
        const close = std.mem.indexOfScalarPos(u8, text, 1, text[0]) orelse return null;
        key = text[1..close];
        i = close + 1;
        if (i >= text.len or text[i] != ':') return null;
    } else {
        while (i < text.len) : (i += 1) {
            if (text[i] == ':' and (i + 1 == text.len or text[i + 1] == ' ')) break;
            if (text[i] == '{' or text[i] == '[' or text[i] == ',') return null;
        } else return null;
        key = std.mem.trimEnd(u8, text[0..i], " ");
        if (key.len == 0) return null;
    }
    return .{ .key = key, .rest = std.mem.trim(u8, text[i + 1 ..], " \t") };
}

fn flowValue(self: *BlockParser, text: []const u8, number: u32) Error!Node {
    var f: FlowParser = .{ .arena = self.arena, .text = text };
    const node = f.value() catch |err| switch (err) {
        error.Syntax => return self.fail(number, "malformed value"),
        else => |e| return e,
    };
    f.skipSpace();
    if (f.pos != text.len) return self.fail(number, "trailing characters after value");
    return node;
}

/// Parses one flow value: `{...}`, `[...]` or a scalar.
pub const FlowParser = struct {
    arena: std.mem.Allocator,
    text: []const u8,
    pos: usize = 0,

    fn skipSpace(self: *FlowParser) void {
        while (self.pos < self.text.len and (self.text[self.pos] == ' ' or self.text[self.pos] == '\t' or
            self.text[self.pos] == '\n' or self.text[self.pos] == '\r')) self.pos += 1;
    }

    pub fn value(self: *FlowParser) Error!Node {
        self.skipSpace();
        if (self.pos >= self.text.len) return .{ .scalar = "" };
        switch (self.text[self.pos]) {
            '{' => {
                self.pos += 1;
                var pairs: std.ArrayList(Pair) = .empty;
                while (true) {
                    self.skipSpace();
                    if (self.pos >= self.text.len) return error.Syntax;
                    if (self.text[self.pos] == '}') {
                        self.pos += 1;
                        break;
                    }
                    const key = try self.scalar(true);
                    self.skipSpace();
                    if (self.pos >= self.text.len or self.text[self.pos] != ':') return error.Syntax;
                    self.pos += 1;
                    const v = try self.value();
                    try pairs.append(self.arena, .{ .key = key, .value = v });
                    self.skipSpace();
                    if (self.pos < self.text.len and self.text[self.pos] == ',') self.pos += 1;
                }
                return .{ .map = pairs.items };
            },
            '[' => {
                self.pos += 1;
                var items: std.ArrayList(Node) = .empty;
                while (true) {
                    self.skipSpace();
                    if (self.pos >= self.text.len) return error.Syntax;
                    if (self.text[self.pos] == ']') {
                        self.pos += 1;
                        break;
                    }
                    try items.append(self.arena, try self.value());
                    self.skipSpace();
                    if (self.pos < self.text.len and self.text[self.pos] == ',') self.pos += 1;
                }
                return .{ .list = items.items };
            },
            else => return .{ .scalar = try self.scalar(false) },
        }
    }

    fn scalar(self: *FlowParser, is_key: bool) Error![]const u8 {
        self.skipSpace();
        if (self.pos >= self.text.len) return error.Syntax;
        const q = self.text[self.pos];
        if (q == '\'' or q == '"') {
            var out: std.ArrayList(u8) = .empty;
            var i = self.pos + 1;
            while (i < self.text.len) : (i += 1) {
                const c = self.text[i];
                if (c == q) {
                    if (q == '\'' and i + 1 < self.text.len and self.text[i + 1] == '\'') {
                        try out.append(self.arena, '\'');
                        i += 1;
                        continue;
                    }
                    self.pos = i + 1;
                    return out.items;
                }
                if (q == '"' and c == '\\' and i + 1 < self.text.len) {
                    i += 1;
                    try out.append(self.arena, switch (self.text[i]) {
                        'n' => '\n',
                        't' => '\t',
                        else => |e| e,
                    });
                    continue;
                }
                try out.append(self.arena, c);
            }
            return error.Syntax;
        }
        const start = self.pos;
        while (self.pos < self.text.len) : (self.pos += 1) {
            const c = self.text[self.pos];
            if (c == ',' or c == '}' or c == ']') break;
            if (is_key and c == ':') break;
            if (!is_key and c == ':' and self.pos + 1 < self.text.len and self.text[self.pos + 1] == ' ') return error.Syntax;
        }
        return std.mem.trim(u8, self.text[start..self.pos], " \t");
    }
};

/// Parse a single flow value such as clang-format's `--style={...}` text.
pub fn parseFlow(arena: std.mem.Allocator, text: []const u8) Error!Node {
    var f: FlowParser = .{ .arena = arena, .text = text };
    const node = try f.value();
    f.skipSpace();
    if (f.pos != text.len) return error.Syntax;
    return node;
}

// ── tests ───────────────────────────────────────────────────────────────────

test "block maps, nested maps, lists and documents" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostic = .{};
    const docs = parse(arena,
        \\# comment
        \\---
        \\BasedOnStyle: LLVM   # trailing
        \\IndentWidth: 4
        \\BraceWrapping:
        \\  AfterFunction: true
        \\  AfterEnum:     false
        \\ForEachMacros:
        \\  - foreach
        \\  - 'Q_FOREACH'
        \\IncludeCategories:
        \\  - Regex: '^<.*\.h>'
        \\    Priority: 1
        \\  - Regex: '.*'
        \\    Priority: 2
        \\---
        \\Language: Cpp
        \\AlignTrailingComments: {Kind: Always, OverEmptyLines: 1}
        \\...
    , &diag) catch |e| {
        std.debug.print("diag {d} {s}\n", .{ diag.line, diag.message });
        return e;
    };
    try std.testing.expectEqual(@as(usize, 2), docs.len);
    const d = docs[0];
    try std.testing.expectEqualStrings("LLVM", d.get("BasedOnStyle").?.scalar);
    try std.testing.expectEqualStrings("4", d.get("IndentWidth").?.scalar);
    try std.testing.expectEqualStrings("true", d.get("BraceWrapping").?.get("AfterFunction").?.scalar);
    try std.testing.expectEqualStrings("Q_FOREACH", d.get("ForEachMacros").?.list[1].scalar);
    const cats = d.get("IncludeCategories").?.list;
    try std.testing.expectEqual(@as(usize, 2), cats.len);
    try std.testing.expectEqualStrings("^<.*\\.h>", cats[0].get("Regex").?.scalar);
    try std.testing.expectEqualStrings("2", cats[1].get("Priority").?.scalar);
    try std.testing.expectEqualStrings("1", docs[1].get("AlignTrailingComments").?.get("OverEmptyLines").?.scalar);
}

test "flow style and syntax errors" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const n = try parseFlow(arena, "{BasedOnStyle: LLVM, ColumnLimit: 120, BraceWrapping: {AfterFunction: true}}");
    try std.testing.expectEqualStrings("120", n.get("ColumnLimit").?.scalar);
    try std.testing.expectEqualStrings("true", n.get("BraceWrapping").?.get("AfterFunction").?.scalar);
    var diag: Diagnostic = .{};
    try std.testing.expectError(error.Syntax, parse(arena, "A: 1\n   B: 2\n", &diag));
    try std.testing.expectEqual(@as(u32, 2), diag.line);
    try std.testing.expectError(error.Syntax, parse(arena, "just text\n", &diag));
}
