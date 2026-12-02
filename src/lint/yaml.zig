//! The YAML subset `.clang-tidy` files use: block maps and lists by
//! indentation, flow maps and lists (`{A: 1, B: [x, y]}`), plain, single- and
//! double-quoted scalars, `#` comments, and `---` / `...` document markers,
//! plus the multi-line scalars `Checks` is often written with: block scalars
//! (`|`, `>`, with `-`/`+` chomping), plain scalars continued on more-indented
//! lines, and quoted scalars that span lines. Anchors, tags and the rest of
//! YAML are not supported: anything the parser does not understand is an
//! error, reported with its line.
//!
//! A copy of `src/fmt/yaml.zig` (the `.clang-format` reader) with the
//! multi-line scalars added in `foldScalars`; the two should become one
//! shared module once the native formatter's work there settles.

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
pub fn parse(arena: std.mem.Allocator, src_in: []const u8, diag: *Diagnostic) Error![]const Node {
    const src = try foldScalars(arena, src_in);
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

/// Rewrite multi-line scalars onto one line each, as double-quoted scalars,
/// so the line-based parser below sees one `key: value` per line. The lines
/// a scalar used become blank lines, so error line numbers stay right.
fn foldScalars(arena: std.mem.Allocator, src: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |raw| try lines.append(arena, std.mem.trimEnd(u8, raw, "\r"));
    const ls = lines.items;
    var i: usize = 0;
    while (i < ls.len) : (i += 1) {
        const line = ls[i];
        const body = std.mem.trimStart(u8, line, " ");
        const indent = line.len - body.len;
        const item_off: usize = if (std.mem.startsWith(u8, body, "- ")) 2 else 0;
        const kv = keyOf(body[item_off..]) orelse {
            try out.appendSlice(arena, line);
            try out.append(arena, '\n');
            continue;
        };
        const value = std.mem.trimEnd(u8, stripComment(kv.rest), " \t");
        const head = line[0 .. line.len - kv.rest.len];
        // Block scalar: `|`, `>`, `|-`, `>+`, ...
        if (value.len >= 1 and value.len <= 3 and (value[0] == '|' or value[0] == '>')) {
            const folded = value[0] == '>';
            var parts: std.ArrayList([]const u8) = .empty;
            var j = i + 1;
            var block_indent: ?usize = null;
            while (j < ls.len) : (j += 1) {
                const b = std.mem.trimStart(u8, ls[j], " ");
                if (b.len == 0) {
                    try parts.append(arena, "");
                    continue;
                }
                const bi = ls[j].len - b.len;
                if (bi <= indent) break;
                if (block_indent == null) block_indent = bi;
                try parts.append(arena, ls[j][@min(bi, block_indent.?)..]);
            }
            while (parts.items.len > 0 and parts.items[parts.items.len - 1].len == 0) parts.items.len -= 1;
            try out.appendSlice(arena, head);
            try appendQuoted(arena, &out, parts.items, if (folded) ' ' else '\n');
            try out.append(arena, '\n');
            for (i + 1..j) |_| try out.append(arena, '\n');
            i = j - 1;
            continue;
        }
        // Quoted scalar left open at the end of the line.
        if (value.len > 0 and (value[0] == '\'' or value[0] == '"') and !quoteCloses(value)) {
            var joined: std.ArrayList(u8) = .empty;
            try joined.appendSlice(arena, value);
            var j = i + 1;
            while (j < ls.len) : (j += 1) {
                try joined.append(arena, ' ');
                try joined.appendSlice(arena, std.mem.trim(u8, ls[j], " \t"));
                if (quoteCloses(joined.items)) break;
            }
            if (j == ls.len) {
                try out.appendSlice(arena, line);
                try out.append(arena, '\n');
                continue;
            }
            try out.appendSlice(arena, head);
            try out.appendSlice(arena, joined.items);
            try out.append(arena, '\n');
            for (i + 1..j + 1) |_| try out.append(arena, '\n');
            i = j;
            continue;
        }
        // Plain scalar continued on more-indented lines.
        if (value.len > 0 and value[0] != '{' and value[0] != '[' and value[0] != '\'' and value[0] != '"') {
            var parts: std.ArrayList([]const u8) = .empty;
            try parts.append(arena, value);
            var j = i + 1;
            while (j < ls.len) : (j += 1) {
                const b = std.mem.trimStart(u8, ls[j], " ");
                if (b.len == 0 or b[0] == '#') break;
                if (ls[j].len - b.len <= indent + item_off) break;
                if (keyOf(b) != null or std.mem.startsWith(u8, b, "- ")) break;
                try parts.append(arena, std.mem.trimEnd(u8, stripComment(b), " \t"));
            }
            if (j > i + 1) {
                try out.appendSlice(arena, head);
                try appendQuoted(arena, &out, parts.items, ' ');
                try out.append(arena, '\n');
                for (i + 1..j) |_| try out.append(arena, '\n');
                i = j - 1;
                continue;
            }
        }
        try out.appendSlice(arena, line);
        try out.append(arena, '\n');
    }
    return out.items;
}

fn quoteCloses(text: []const u8) bool {
    const q = text[0];
    var k: usize = 1;
    while (k < text.len) : (k += 1) {
        if (q == '"' and text[k] == '\\') {
            k += 1;
            continue;
        }
        if (text[k] == q) {
            if (q == '\'' and k + 1 < text.len and text[k + 1] == '\'') {
                k += 1;
                continue;
            }
            return true;
        }
    }
    return false;
}

fn appendQuoted(arena: std.mem.Allocator, out: *std.ArrayList(u8), parts: []const []const u8, sep: u8) Error!void {
    try out.append(arena, '"');
    for (parts, 0..) |p, n| {
        if (n > 0) try out.appendSlice(arena, if (sep == '\n') "\\n" else " ");
        for (p) |c| {
            if (c == '"' or c == '\\') try out.append(arena, '\\');
            try out.append(arena, c);
        }
    }
    try out.append(arena, '"');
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

test "multi-line scalars as .clang-tidy writes Checks" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostic = .{};
    const docs = try parse(arena,
        \\Checks: >
        \\  -*,
        \\  bugprone-*,
        \\
        \\  readability-braces-around-statements
        \\WarningsAsErrors: '*,
        \\   -bugprone-macro-parentheses'
        \\HeaderFilterRegex: src/.*
        \\Lit: |-
        \\  a
        \\  b
        \\Plain: -*,
        \\  cert-*
        \\CheckOptions:
        \\  - key: readability-braces-around-statements.ShortStatementLines
        \\    value: 2
        \\
    , &diag);
    const d = docs[0];
    try std.testing.expectEqualStrings("-*, bugprone-*,  readability-braces-around-statements", d.get("Checks").?.scalar);
    try std.testing.expectEqualStrings("*, -bugprone-macro-parentheses", d.get("WarningsAsErrors").?.scalar);
    try std.testing.expectEqualStrings("src/.*", d.get("HeaderFilterRegex").?.scalar);
    try std.testing.expectEqualStrings("a\nb", d.get("Lit").?.scalar);
    try std.testing.expectEqualStrings("-*, cert-*", d.get("Plain").?.scalar);
    try std.testing.expectEqualStrings("2", d.get("CheckOptions").?.list[0].get("value").?.scalar);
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
