//! textDocument/codeAction: quick fixes for the server's own diagnostics.
//! Each fix is recognized from the diagnostic message the client sends back
//! in `context.diagnostics` and computed from the buffer text and the
//! symbol index, so it never compiles and costs no more than a lookup.
//!
//! - `'X' undeclared` / `implicit declaration of function 'X'`, where a
//!   project header declares X and the document doesn't include it yet:
//!   "Add #include "hdr.h"", inserted after the document's last top-level
//!   `#include`.
//! - `';' expected`: "Insert missing ';'" after the token before the one tcc
//!   stopped at.

const std = @import("std");
const builtin = @import("builtin");
const ctoken = @import("cparse").ctoken;
const csyntax = @import("cparse").csyntax;
const index_mod = @import("index.zig");
const documents = @import("documents.zig");

/// A text insertion at a byte offset of the document.
pub const Insert = struct { offset: u32, text: []const u8 };

// ── matching diagnostic messages ────────────────────────────────────────────

/// The name a "not declared" diagnostic is about: `'X' undeclared` (tcc's
/// error for an unknown identifier or type name) or `implicit declaration
/// of function 'X'` (its warning for a call to an undeclared function).
pub fn undeclaredName(message: []const u8) ?[]const u8 {
    const implicit = "implicit declaration of function '";
    if (std.mem.startsWith(u8, message, implicit)) {
        const rest = message[implicit.len..];
        const close = std.mem.indexOfScalar(u8, rest, '\'') orelse return null;
        return identifier(rest[0..close]);
    }
    if (message.len > 0 and message[0] == '\'') {
        const close = std.mem.indexOfScalarPos(u8, message, 1, '\'') orelse return null;
        if (!std.mem.eql(u8, message[close + 1 ..], " undeclared")) return null;
        return identifier(message[1..close]);
    }
    return null;
}

fn identifier(s: []const u8) ?[]const u8 {
    if (s.len == 0 or !ctoken.isIdentStart(s[0])) return null;
    for (s) |c| if (!ctoken.isIdentChar(c)) return null;
    return s;
}

/// For `';' expected (got "X")`: the token tcc found instead (`X`), or an
/// empty string when the message doesn't say. Null for any other message.
pub fn missingSemicolon(message: []const u8) ?[]const u8 {
    const head = "';' expected";
    if (!std.mem.startsWith(u8, message, head)) return null;
    const rest = std.mem.trim(u8, message[head.len..], " ");
    if (!std.mem.startsWith(u8, rest, "(got ") or rest.len < "(got ..)".len) return "";
    const q = rest["(got ".len];
    if ((q != '"' and q != '\'') or rest[rest.len - 1] != ')' or rest[rest.len - 2] != q) return "";
    return rest["(got ".len + 1 .. rest.len - 2];
}

/// Where the `;` goes for a `';' expected` error whose range starts at
/// `at`: right after the token before the one tcc stopped at (which is
/// where tcc reports it, often on the next line). Null when the token at
/// `at` isn't `got` (the range could not be narrowed to it) or the token
/// before already ends a statement.
pub fn semicolonOffset(file: *const csyntax.File, at: u32, got: []const u8) ?u32 {
    const tok = file.tokenStartingAt(at) orelse return null;
    if (got.len > 0 and !std.mem.eql(u8, file.tokens[tok].text(file.text), got)) return null;
    const prev = file.previousToken(tok) orelse return null;
    for ([_]u8{ ';', '{', ',', '(', '[' }) |c| if (prev.isPunct(file.text, c)) return null;
    return prev.end;
}

// ── #include insertion ──────────────────────────────────────────────────────

/// Where a new `#include` line goes in `file`: after the last `#include`
/// that isn't inside an `#if` block (an include guard doesn't count as
/// one); without one, after the include guard or `#pragma once`, else
/// before the first line of code (after a leading comment). `line` is the
/// directive without its line break; the result has the break added in
/// the document's own style (CRLF if it uses CRLF).
pub fn includeInsertion(arena: std.mem.Allocator, file: *const csyntax.File, line: []const u8) !Insert {
    const text = file.text;
    const eol: []const u8 = if (std.mem.indexOf(u8, text, "\r\n") != null) "\r\n" else "\n";
    const toks = file.tokens;

    // An include guard: `#ifndef G` then `#define G` as the first tokens.
    var guard_depth: u32 = 0;
    var after_guard: ?u32 = null;
    if (toks.len >= 2 and toks[0].kind == .directive and toks[1].kind == .directive) {
        const a = toks[0].text(text);
        const b = toks[1].text(text);
        if (std.mem.eql(u8, csyntax.directiveName(a), "ifndef") and std.mem.eql(u8, csyntax.directiveName(b), "define")) {
            const g = directiveArg(a);
            if (g.len > 0 and std.mem.eql(u8, g, directiveArg(b))) {
                guard_depth = 1;
                after_guard = toks[1].end;
            }
        }
    }

    var depth: u32 = 0;
    var anchor: ?u32 = null; // end of the line to insert after
    for (toks, 0..) |t, i| {
        if (t.kind != .directive) continue;
        const d = t.text(text);
        const name = csyntax.directiveName(d);
        if (std.mem.eql(u8, name, "if") or std.mem.eql(u8, name, "ifdef") or std.mem.eql(u8, name, "ifndef")) {
            depth += 1;
        } else if (std.mem.eql(u8, name, "endif")) {
            depth -|= 1;
        } else if (std.mem.eql(u8, name, "include") and depth == guard_depth) {
            anchor = t.end;
        } else if (std.mem.eql(u8, name, "pragma") and i == 0 and std.mem.eql(u8, directiveArg(d), "once")) {
            after_guard = t.end;
        }
    }
    if (anchor orelse after_guard) |end| {
        // After that line's break; at the end of the text, add one first.
        if (std.mem.indexOfScalarPos(u8, text, end, '\n')) |nl| {
            return .{ .offset = @intCast(nl + 1), .text = try std.mem.concat(arena, u8, &.{ line, eol }) };
        }
        return .{ .offset = @intCast(text.len), .text = try std.mem.concat(arena, u8, &.{ eol, line, eol }) };
    }
    // No includes: at the start of the first line of code, or at the end
    // of a file that has none.
    if (toks.len == 0) {
        const needs_break = text.len > 0 and text[text.len - 1] != '\n';
        const ins = if (needs_break) try std.mem.concat(arena, u8, &.{ eol, line, eol }) else try std.mem.concat(arena, u8, &.{ line, eol });
        return .{ .offset = @intCast(text.len), .text = ins };
    }
    var start = toks[0].start;
    while (start > 0 and text[start - 1] != '\n') start -= 1;
    return .{ .offset = start, .text = try std.mem.concat(arena, u8, &.{ line, eol }) };
}

/// The first word after a directive's name (`G` in `#ifndef G`).
fn directiveArg(d: []const u8) []const u8 {
    const name = csyntax.directiveName(d);
    const after = @intFromPtr(name.ptr) - @intFromPtr(d.ptr) + name.len;
    const rest = std.mem.trimStart(u8, d[after..], " \t");
    var e: usize = 0;
    while (e < rest.len and ctoken.isIdentChar(rest[e])) e += 1;
    return rest[0..e];
}

/// How `header` is spelled in a quoted `#include` from the document at
/// `doc_path`: relative to the document's directory or to one of
/// `include_dirs` (the shortest), with `/` separators. Null when the header
/// is under none of them, so an include couldn't find it.
pub fn includeSpelling(arena: std.mem.Allocator, doc_path: ?[]const u8, header: []const u8, include_dirs: []const []const u8) !?[]const u8 {
    const h = try index_mod.normalize(arena, header);
    var best: ?[]const u8 = null;
    var dirs: std.ArrayList([]const u8) = .empty;
    if (doc_path) |p| if (std.fs.path.dirname(p)) |d| try dirs.append(arena, d);
    try dirs.appendSlice(arena, include_dirs);
    for (dirs.items) |dir| {
        const d = std.mem.trimEnd(u8, try index_mod.normalize(arena, dir), "/\\");
        if (h.len <= d.len + 1 or !std.mem.startsWith(u8, h, d) or (h[d.len] != '/' and h[d.len] != '\\')) continue;
        // The original spelling (case) of the relative part, when
        // normalizing only changed separators and case.
        const src = if (h.len == header.len) header else h;
        const rel = try arena.dupe(u8, src[d.len + 1 ..]);
        for (rel) |*c| if (c.* == '\\') {
            c.* = '/';
        };
        if (best == null or rel.len < best.?.len) best = rel;
    }
    return best;
}

/// A project header that declares a name the document uses undeclared.
pub const Header = struct { path: []const u8, spelling: []const u8 };

/// Project headers (`.h` files outside the system include directories)
/// that declare `name` in the ordinary name space (function, variable,
/// typedef, macro, enum constant), reachable by a quoted include from the
/// document and not already included by it (directly or through another
/// header). At most `limit`, in project order.
pub fn headersDeclaring(
    arena: std.mem.Allocator,
    index: *index_mod.Index,
    docs: *documents.Store,
    cur: index_mod.View,
    name: []const u8,
    limit: usize,
) ![]Header {
    const scope = try index.includeClosure(arena, docs, cur);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var out: std.ArrayList(Header) = .empty;
    for (try index.projectViews(arena, docs)) |v| {
        const path = v.path orelse continue;
        if (!std.ascii.endsWithIgnoreCase(path, ".h")) continue;
        const key = try index_mod.normalize(arena, path);
        if (scope.visited.contains(key) or seen.contains(key)) continue;
        if (try index.isSystemHeader(arena, path)) continue;
        const declares = for (v.file.symbols) |s| {
            if (s.tag or s.kind == .field or !std.mem.eql(u8, s.name, name)) continue;
            if (s.parent != null and s.kind != .enum_member) continue;
            break true;
        } else false;
        if (!declares) continue;
        try seen.put(arena, key, {});
        const spelling = try includeSpelling(arena, cur.path, path, index.cfg.include_dirs) orelse continue;
        try out.append(arena, .{ .path = path, .spelling = spelling });
        if (out.items.len >= limit) break;
    }
    return out.items;
}

// ── tests ───────────────────────────────────────────────────────────────────

test "undeclaredName reads tcc's undeclared messages" {
    try std.testing.expectEqualStrings("LIMIT", undeclaredName("'LIMIT' undeclared").?);
    try std.testing.expectEqualStrings("Point", undeclaredName("'Point' undeclared").?);
    try std.testing.expectEqualStrings("helper", undeclaredName("implicit declaration of function 'helper'").?);
    try std.testing.expectEqual(@as(?[]const u8, null), undeclaredName("';' expected (got \"}\")"));
    try std.testing.expectEqual(@as(?[]const u8, null), undeclaredName("'x' redeclared"));
    try std.testing.expectEqual(@as(?[]const u8, null), undeclaredName("'a b' undeclared"));
    try std.testing.expectEqual(@as(?[]const u8, null), undeclaredName("In included file x.h:3: 'y' undeclared"));
}

test "missingSemicolon reads the token tcc got" {
    try std.testing.expectEqualStrings("}", missingSemicolon("';' expected (got \"}\")").?);
    try std.testing.expectEqualStrings("int", missingSemicolon("';' expected (got 'int')").?);
    try std.testing.expectEqualStrings("", missingSemicolon("';' expected").?);
    try std.testing.expectEqual(@as(?[]const u8, null), missingSemicolon("')' expected (got \";\")"));
}

fn parseFile(src: []const u8) !*csyntax.File {
    return csyntax.File.parse(std.testing.allocator, src);
}

test "semicolonOffset: after the token before the reported one" {
    const f = try parseFile("int main(void) {\n    return 1 + 2\n}\n");
    defer f.destroy();
    const brace: u32 = @intCast(std.mem.lastIndexOfScalar(u8, f.text, '}').?);
    const at = semicolonOffset(f, brace, "}").?;
    try std.testing.expectEqualStrings("    return 1 + 2", f.text[at - 16 .. at]);
    // The range wasn't narrowed to the token tcc names: no fix.
    try std.testing.expectEqual(@as(?u32, null), semicolonOffset(f, brace, "x"));
    try std.testing.expectEqual(@as(?u32, null), semicolonOffset(f, brace - 1, "}"));

    // A struct definition missing its `;` before the next declaration.
    const g = try parseFile("struct s { int a; }\nint x;\n");
    defer g.destroy();
    const int_at: u32 = @intCast(std.mem.indexOf(u8, g.text, "\nint").? + 1);
    try std.testing.expectEqual(@as(?u32, int_at - 1), semicolonOffset(g, int_at, "int"));

    // Never after a `;` or an opening brace.
    const h = try parseFile("void f(void) {\n}\n");
    defer h.destroy();
    try std.testing.expectEqual(@as(?u32, null), semicolonOffset(h, 15, "}"));
}

fn expectInsertion(src: []const u8, expected: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const f = try parseFile(src);
    defer f.destroy();
    const ins = try includeInsertion(arena, f, "#include \"new.h\"");
    const result = try std.mem.concat(arena, u8, &.{ src[0..ins.offset], ins.text, src[ins.offset..] });
    try std.testing.expectEqualStrings(expected, result);
}

test "includeInsertion: after the last top-level #include" {
    try expectInsertion(
        "#include <stdio.h>\n#include \"a.h\"\n\nint main(void) { return 0; }\n",
        "#include <stdio.h>\n#include \"a.h\"\n#include \"new.h\"\n\nint main(void) { return 0; }\n",
    );
    // Includes inside `#if` blocks don't count.
    try expectInsertion(
        "#include \"a.h\"\n#ifdef _WIN32\n#include <windows.h>\n#endif\nint x;\n",
        "#include \"a.h\"\n#include \"new.h\"\n#ifdef _WIN32\n#include <windows.h>\n#endif\nint x;\n",
    );
    // CRLF documents get a CRLF line; a last line without a break gets one.
    try expectInsertion("#include \"a.h\"\r\nint x;\r\n", "#include \"a.h\"\r\n#include \"new.h\"\r\nint x;\r\n");
    try expectInsertion("#include \"a.h\"", "#include \"a.h\"\n#include \"new.h\"\n");
}

test "includeInsertion: guards, pragma once and files without includes" {
    try expectInsertion(
        "#ifndef X_H\n#define X_H\n#include \"a.h\"\nint f(void);\n#endif\n",
        "#ifndef X_H\n#define X_H\n#include \"a.h\"\n#include \"new.h\"\nint f(void);\n#endif\n",
    );
    try expectInsertion(
        "#ifndef X_H\n#define X_H\nint f(void);\n#endif\n",
        "#ifndef X_H\n#define X_H\n#include \"new.h\"\nint f(void);\n#endif\n",
    );
    try expectInsertion("#pragma once\nint f(void);\n", "#pragma once\n#include \"new.h\"\nint f(void);\n");
    try expectInsertion(
        "/* License. */\n\nint main(void) { return 0; }\n",
        "/* License. */\n\n#include \"new.h\"\nint main(void) { return 0; }\n",
    );
    try expectInsertion("", "#include \"new.h\"\n");
    try expectInsertion("// only a comment", "// only a comment\n#include \"new.h\"\n");
}

test "includeSpelling: relative to the document or an include dir" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = if (builtin.os.tag == .windows) "C:\\p" else "/p";
    const sep = std.fs.path.sep_str;
    const doc = root ++ sep ++ "src" ++ sep ++ "main.c";
    const inc = [_][]const u8{root ++ sep ++ "include"};
    try std.testing.expectEqualStrings("util.h", (try includeSpelling(arena, doc, root ++ sep ++ "src" ++ sep ++ "util.h", &inc)).?);
    try std.testing.expectEqualStrings("lib/x.h", (try includeSpelling(arena, doc, root ++ sep ++ "include" ++ sep ++ "lib" ++ sep ++ "x.h", &inc)).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try includeSpelling(arena, doc, root ++ sep ++ "other" ++ sep ++ "y.h", &inc));
    // A directory whose name is a prefix of another's doesn't match.
    try std.testing.expectEqual(@as(?[]const u8, null), try includeSpelling(arena, doc, root ++ sep ++ "include2" ++ sep ++ "z.h", &inc));
}
