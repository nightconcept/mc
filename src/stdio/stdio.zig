//! mc's own stdout, stderr and stdin streams.
//!
//! Every writer to stdout or stderr in mc's Zig code comes from here. They
//! are streaming: each write goes to the stream's current offset. A
//! positional writer (`File.writer`) starts at offset 0 instead, so when the
//! stream is redirected to a file that tcc, a child process or an earlier
//! writer has already written to (`mc run bad.c 2> err.txt`, or `2>>`), it
//! overwrites that output. Streaming is also what a pipe or a console needs,
//! so it is right for the language server's JSON-RPC stdout too.

const std = @import("std");
const Io = std.Io;

/// A buffered writer to stdout; flush it before returning.
pub fn stdout(io: Io, buffer: []u8) Io.File.Writer {
    return Io.File.stdout().writerStreaming(io, buffer);
}

/// A buffered writer to stderr; flush it before returning.
pub fn stderr(io: Io, buffer: []u8) Io.File.Writer {
    return Io.File.stderr().writerStreaming(io, buffer);
}

/// A buffered reader of stdin.
pub fn stdin(io: Io, buffer: []u8) Io.File.Reader {
    return Io.File.stdin().readerStreaming(io, buffer);
}

test "writers stream from the current offset" {
    var buffer: [16]u8 = undefined;
    const io = std.testing.io;
    const w = stderr(io, &buffer);
    try std.testing.expectEqual(Io.File.Writer.Mode.streaming, w.mode);
    try std.testing.expectEqual(Io.File.Writer.Mode.streaming, stdout(io, &buffer).mode);
    try std.testing.expectEqual(Io.File.Reader.Mode.streaming, stdin(io, &buffer).mode);
}
