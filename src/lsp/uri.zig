//! `file://` URI <-> filesystem path conversion (RFC 8089 as used by LSP
//! clients). Handles percent-encoding and Windows drive letters, which VS Code
//! sends as `file:///d%3A/dir/file.c`.

const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{ NotFileUri, InvalidPercentEncoding, OutOfMemory };

const native_windows = builtin.os.tag == .windows;

/// `path` in its real on-disk spelling: symlinks resolved and, on Windows,
/// 8.3 short names (`RUNNER~1`) expanded to long names. The same file reached
/// through different spellings then has one key in the index. Falls back to a
/// copy of `path` when it can't be resolved (e.g. it doesn't exist). The
/// caller owns the result.
pub fn canonicalPath(io: std.Io, allocator: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real = if (std.Io.Dir.cwd().realPathFile(io, path, &buf)) |n| buf[0..n] else |_| path;
    if (native_windows) {
        if (longPathName(allocator, real)) |long| return long else |_| {}
    }
    return allocator.dupe(u8, real);
}

extern "kernel32" fn GetLongPathNameW(short: [*:0]const u16, long: [*]u16, len: u32) callconv(.winapi) u32;

fn longPathName(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, path);
    defer allocator.free(wide);
    var out: [std.os.windows.PATH_MAX_WIDE + 1]u16 = undefined;
    const n = GetLongPathNameW(wide.ptr, &out, out.len);
    if (n == 0 or n >= out.len) return error.Unresolved;
    return std.unicode.wtf16LeToWtf8Alloc(allocator, out[0..n]);
}

/// Convert a `file://` URI to a native path. The caller owns the result.
pub fn toPath(allocator: std.mem.Allocator, uri: []const u8) Error![]u8 {
    return toPathFor(allocator, uri, native_windows);
}

/// `toPath` with the path flavor made explicit (for tests).
pub fn toPathFor(allocator: std.mem.Allocator, uri: []const u8, windows: bool) Error![]u8 {
    const scheme = "file://";
    if (uri.len < scheme.len or !std.ascii.eqlIgnoreCase(uri[0..scheme.len], scheme)) return error.NotFileUri;
    var rest = uri[scheme.len..];
    // Drop any query/fragment; they never name part of a file path.
    if (std.mem.indexOfAny(u8, rest, "?#")) |end| rest = rest[0..end];

    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..slash];
    const encoded_path = rest[slash..];

    const decoded = try percentDecode(allocator, encoded_path);
    defer allocator.free(decoded);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const has_host = authority.len > 0 and !std.ascii.eqlIgnoreCase(authority, "localhost");
    if (windows) {
        var path: []const u8 = decoded;
        if (has_host) {
            // UNC: file://server/share/x -> \\server\share\x
            try out.appendSlice(allocator, "\\\\");
            const host = try percentDecode(allocator, authority);
            defer allocator.free(host);
            try out.appendSlice(allocator, host);
        } else if (path.len >= 3 and path[0] == '/' and std.ascii.isAlphabetic(path[1]) and path[2] == ':') {
            // /d:/dir -> D:/dir (drive letter upper-cased, as Windows APIs report it)
            path = path[1..];
            try out.append(allocator, std.ascii.toUpper(path[0]));
            path = path[1..];
        }
        for (path) |c| try out.append(allocator, if (c == '/') '\\' else c);
    } else {
        if (has_host) {
            try out.appendSlice(allocator, "//");
            try out.appendSlice(allocator, authority);
        }
        try out.appendSlice(allocator, decoded);
    }
    return out.toOwnedSlice(allocator);
}

/// Convert a native absolute path to a `file://` URI. The caller owns it.
pub fn fromPath(allocator: std.mem.Allocator, path: []const u8) Error![]u8 {
    return fromPathFor(allocator, path, native_windows);
}

/// `fromPath` with the path flavor made explicit (for tests). Mirrors VS
/// Code's encoding: lower-case drive letter, `:` percent-encoded.
pub fn fromPathFor(allocator: std.mem.Allocator, path: []const u8, windows: bool) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "file://");
    var rest = path;
    if (windows) {
        if (rest.len >= 2 and (rest[0] == '\\' or rest[0] == '/') and (rest[1] == '\\' or rest[1] == '/')) {
            // UNC \\server\share\x -> file://server/share/x
            rest = rest[2..];
            const end = std.mem.indexOfAny(u8, rest, "\\/") orelse rest.len;
            try out.appendSlice(allocator, rest[0..end]);
            rest = rest[end..];
        } else if (rest.len >= 2 and std.ascii.isAlphabetic(rest[0]) and rest[1] == ':') {
            try out.append(allocator, '/');
            try out.append(allocator, std.ascii.toLower(rest[0]));
            try out.appendSlice(allocator, "%3A");
            rest = rest[2..];
        }
    }
    for (rest) |c| {
        if (windows and c == '\\') {
            try out.append(allocator, '/');
        } else if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "/-._~!$&'()*+,;=@", c) != null) {
            try out.append(allocator, c);
        } else {
            try out.print(allocator, "%{X:0>2}", .{c});
        }
    }
    return out.toOwnedSlice(allocator);
}

fn percentDecode(allocator: std.mem.Allocator, s: []const u8) Error![]u8 {
    const out = try allocator.alloc(u8, s.len);
    errdefer allocator.free(out);
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) : (n += 1) {
        if (s[i] == '%') {
            if (i + 2 >= s.len) return error.InvalidPercentEncoding;
            out[n] = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch return error.InvalidPercentEncoding;
            i += 3;
        } else {
            out[n] = s[i];
            i += 1;
        }
    }
    return allocator.realloc(out, n);
}

test "toPath decodes Windows drive URIs" {
    const a = std.testing.allocator;
    const p1 = try toPathFor(a, "file:///d%3A/git/my%20proj/main.c", true);
    defer a.free(p1);
    try std.testing.expectEqualStrings("D:\\git\\my proj\\main.c", p1);

    const p2 = try toPathFor(a, "file:///C:/x/y.c", true);
    defer a.free(p2);
    try std.testing.expectEqualStrings("C:\\x\\y.c", p2);

    const unc = try toPathFor(a, "file://server/share/a.c", true);
    defer a.free(unc);
    try std.testing.expectEqualStrings("\\\\server\\share\\a.c", unc);
}

test "toPath decodes POSIX URIs" {
    const a = std.testing.allocator;
    const p = try toPathFor(a, "file:///home/u/a%23b.c", false);
    defer a.free(p);
    try std.testing.expectEqualStrings("/home/u/a#b.c", p);

    const local = try toPathFor(a, "file://localhost/tmp/x.c", false);
    defer a.free(local);
    try std.testing.expectEqualStrings("/tmp/x.c", local);
}

test "toPath rejects non-file and malformed URIs" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.NotFileUri, toPathFor(a, "untitled:Untitled-1", true));
    try std.testing.expectError(error.InvalidPercentEncoding, toPathFor(a, "file:///a%2", false));
    try std.testing.expectError(error.InvalidPercentEncoding, toPathFor(a, "file:///a%zz", false));
}

test "fromPath round-trips" {
    const a = std.testing.allocator;
    const u = try fromPathFor(a, "D:\\git\\my proj\\main.c", true);
    defer a.free(u);
    try std.testing.expectEqualStrings("file:///d%3A/git/my%20proj/main.c", u);
    const back = try toPathFor(a, u, true);
    defer a.free(back);
    try std.testing.expectEqualStrings("D:\\git\\my proj\\main.c", back);

    const posix = try fromPathFor(a, "/tmp/a b.c", false);
    defer a.free(posix);
    try std.testing.expectEqualStrings("file:///tmp/a%20b.c", posix);
}
