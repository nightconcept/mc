//! JSON-RPC 2.0 over the LSP base protocol: `Content-Length`-framed messages
//! on a byte stream (stdio). Framing only — message semantics live in
//! server.zig.

const std = @import("std");

/// Upper bound on one message body. Generous (whole-file didChange of a large
/// generated C file) but stops a corrupt header from allocating gigabytes.
pub const max_content_length: usize = 64 * 1024 * 1024;

/// Standard JSON-RPC / LSP error codes.
pub const ErrorCode = enum(i32) {
    parse_error = -32700,
    invalid_request = -32600,
    method_not_found = -32601,
    invalid_params = -32602,
    internal_error = -32603,
    server_not_initialized = -32002,
    /// LSP: a valid request that failed (e.g. a refused rename).
    request_failed = -32803,
};

pub const ReadError = error{
    ReadFailed,
    OutOfMemory,
    /// Header section ended without a usable `Content-Length`.
    MissingContentLength,
    InvalidContentLength,
    MessageTooLarge,
    /// The stream ended in the middle of a message.
    UnexpectedEndOfStream,
    HeaderTooLong,
};

/// Read one framed message body. Returns null on a clean end of stream
/// (EOF before any header byte). The caller owns the returned slice.
pub fn readMessage(reader: *std.Io.Reader, allocator: std.mem.Allocator) ReadError!?[]u8 {
    var content_length: ?usize = null;
    var saw_header = false;
    while (true) {
        const raw = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => {
                if (!saw_header and reader.bufferedLen() == 0) return null;
                return error.UnexpectedEndOfStream;
            },
            error.StreamTooLong => return error.HeaderTooLong,
            error.ReadFailed => return error.ReadFailed,
        };
        const line = std.mem.trimEnd(u8, raw, "\r\n");
        if (line.len == 0) {
            // Tolerate stray blank lines between messages.
            if (!saw_header) continue;
            break;
        }
        saw_header = true;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (!std.ascii.eqlIgnoreCase(name, "Content-Length")) continue; // e.g. Content-Type
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        content_length = std.fmt.parseInt(usize, value, 10) catch return error.InvalidContentLength;
    }
    const len = content_length orelse return error.MissingContentLength;
    if (len > max_content_length) return error.MessageTooLarge;
    const body = try allocator.alloc(u8, len);
    errdefer allocator.free(body);
    reader.readSliceAll(body) catch |err| switch (err) {
        error.EndOfStream => return error.UnexpectedEndOfStream,
        error.ReadFailed => return error.ReadFailed,
    };
    return body;
}

/// Write one framed message and flush it.
pub fn writeMessage(writer: *std.Io.Writer, body: []const u8) std.Io.Writer.Error!void {
    try writer.print("Content-Length: {d}\r\n\r\n", .{body.len});
    try writer.writeAll(body);
    try writer.flush();
}

/// Serialize a successful response. `result` is anything std.json.Stringify
/// accepts (a struct, `null`, a `std.json.Value`, ...).
pub fn writeResult(
    writer: *std.Io.Writer,
    allocator: std.mem.Allocator,
    id: std.json.Value,
    result: anytype,
) !void {
    const body = try std.json.Stringify.valueAlloc(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .result = result,
    }, .{});
    defer allocator.free(body);
    try writeMessage(writer, body);
}

/// `writeResult` with explicit stringify options (e.g. to omit null
/// optional fields, which LSP spells as absent rather than `null`).
pub fn writeResultWith(
    writer: *std.Io.Writer,
    allocator: std.mem.Allocator,
    id: std.json.Value,
    result: anytype,
    options: std.json.Stringify.Options,
) !void {
    const body = try std.json.Stringify.valueAlloc(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .result = result,
    }, options);
    defer allocator.free(body);
    try writeMessage(writer, body);
}

/// Serialize an error response.
pub fn writeError(
    writer: *std.Io.Writer,
    allocator: std.mem.Allocator,
    id: std.json.Value,
    code: ErrorCode,
    message: []const u8,
) !void {
    const body = try std.json.Stringify.valueAlloc(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .@"error" = .{ .code = @intFromEnum(code), .message = message },
    }, .{});
    defer allocator.free(body);
    try writeMessage(writer, body);
}

/// Serialize a parameterless server-to-client request.
pub fn writeRequest(
    writer: *std.Io.Writer,
    allocator: std.mem.Allocator,
    id: []const u8,
    method: []const u8,
) !void {
    const body = try std.json.Stringify.valueAlloc(allocator, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = method,
    }, .{});
    defer allocator.free(body);
    try writeMessage(writer, body);
}

/// Serialize a server-to-client notification.
pub fn writeNotification(
    writer: *std.Io.Writer,
    allocator: std.mem.Allocator,
    method: []const u8,
    params: anytype,
) !void {
    const body = try std.json.Stringify.valueAlloc(allocator, .{
        .jsonrpc = "2.0",
        .method = method,
        .params = params,
    }, .{});
    defer allocator.free(body);
    try writeMessage(writer, body);
}

test "readMessage parses Content-Length framing" {
    const allocator = std.testing.allocator;
    var reader: std.Io.Reader = .fixed("Content-Length: 7\r\n\r\n{\"a\":1}" ++
        "content-length:2\r\nContent-Type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n[]");

    const first = (try readMessage(&reader, allocator)).?;
    defer allocator.free(first);
    try std.testing.expectEqualStrings("{\"a\":1}", first);

    const second = (try readMessage(&reader, allocator)).?;
    defer allocator.free(second);
    try std.testing.expectEqualStrings("[]", second);

    try std.testing.expectEqual(@as(?[]u8, null), try readMessage(&reader, allocator));
}

test "readMessage rejects bad framing" {
    const allocator = std.testing.allocator;

    var missing: std.Io.Reader = .fixed("Content-Type: x\r\n\r\n{}");
    try std.testing.expectError(error.MissingContentLength, readMessage(&missing, allocator));

    var invalid: std.Io.Reader = .fixed("Content-Length: abc\r\n\r\n");
    try std.testing.expectError(error.InvalidContentLength, readMessage(&invalid, allocator));

    var truncated: std.Io.Reader = .fixed("Content-Length: 10\r\n\r\n{}");
    try std.testing.expectError(error.UnexpectedEndOfStream, readMessage(&truncated, allocator));

    var huge: std.Io.Reader = .fixed("Content-Length: 999999999999\r\n\r\n");
    try std.testing.expectError(error.MessageTooLarge, readMessage(&huge, allocator));
}

test "writeMessage and writeResult frame JSON bodies" {
    const allocator = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    try writeResult(&out.writer, allocator, .{ .integer = 3 }, null);
    try std.testing.expectEqualStrings(
        "Content-Length: 38\r\n\r\n{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":null}",
        out.written(),
    );

    out.clearRetainingCapacity();
    try writeError(&out.writer, allocator, .null, .method_not_found, "nope");
    const body = out.written()[std.mem.indexOf(u8, out.written(), "\r\n\r\n").? + 4 ..];
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32601,\"message\":\"nope\"}}",
        body,
    );
}
