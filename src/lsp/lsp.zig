//! mc lsp — LSP bridge: reads mc.toml, generates .mccache/compile_commands.json,
//! spawns clangd and proxies JSON-RPC stdio bidirectionally.

const std = @import("std");
const project = @import("project.zig");
const clangd = @import("clangd.zig");

/// Entry point called by mc.zig for `mc lsp`.
pub fn run(io: std.Io, allocator: std.mem.Allocator, env: *const std.process.Environ.Map) !u8 {
    return clangd.run(io, allocator, env);
}

test {
    _ = project;
    _ = @import("jsonrpc.zig");
    _ = @import("uri.zig");
    _ = @import("documents.zig");
}
