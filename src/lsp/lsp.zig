//! mc lsp — the language server. By default runs the native server
//! (server.zig) over stdio, with diagnostics from the libtcc linked into mc;
//! `mc lsp --clangd` runs the legacy clangd bridge (clangd.zig) instead.
//! See docs/lsp.md.

const std = @import("std");
const project = @import("project.zig");
const clangd = @import("clangd.zig");
const server_mod = @import("server.zig");
const diagnostics = @import("diagnostics.zig");

pub const Options = struct {
    /// Arguments after `mc lsp`.
    args: []const [:0]const u8,
    /// Extracted mc runtime directory (tcc's `-B`), from mc.zig.
    runtime_dir: []const u8,
};

pub const usage =
    \\Usage: mc lsp [--clangd]
    \\  (default)  native language server on stdio (diagnostics via libtcc)
    \\  --clangd   legacy bridge: generate .mccache/compile_commands.json and proxy clangd
    \\
;

/// Entry point called by mc.zig for `mc lsp`.
pub fn run(io: std.Io, allocator: std.mem.Allocator, env: *const std.process.Environ.Map, opts: Options) !u8 {
    var use_clangd = false;
    for (opts.args) |arg| {
        if (std.mem.eql(u8, arg, "--clangd")) {
            use_clangd = true;
        } else if (std.mem.eql(u8, arg, "--stdio")) {
            // Accepted for clients that always pass it; stdio is the only transport.
        } else {
            var buffer: [512]u8 = undefined;
            var stderr = std.Io.File.stderr().writer(io, &buffer);
            try stderr.interface.print("mc lsp: unknown argument '{s}'\n{s}", .{ arg, usage });
            try stderr.interface.flush();
            return 2;
        }
    }
    if (use_clangd) return clangd.run(io, allocator, env);
    return runNative(io, env, opts.runtime_dir);
}

fn runNative(io: std.Io, env: *const std.process.Environ.Map, runtime_dir: []const u8) !u8 {
    // Long-running: use a general-purpose allocator, not the caller's arena.
    const gpa = std.heap.smp_allocator;

    const project_root = try project.findProjectRoot(io, gpa);
    defer gpa.free(project_root);
    const cfg = try project.loadBuildConfig(io, project_root, gpa, env);
    defer cfg.deinit(gpa);

    const include_dirs = try gpa.alloc([]const u8, cfg.include_dirs.len);
    var resolved: usize = 0;
    defer {
        for (include_dirs[0..resolved]) |d| gpa.free(d);
        gpa.free(include_dirs);
    }
    for (cfg.include_dirs, include_dirs) |dir, *out| {
        out.* = try project.resolveIncludeDir(gpa, project_root, dir);
        resolved += 1;
    }

    var in_buf: [64 * 1024]u8 = undefined;
    var out_buf: [64 * 1024]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &in_buf);
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buf);

    var server = server_mod.Server.init(gpa, &stdout.interface, .{
        .runtime_dir = runtime_dir,
        .include_dirs = include_dirs,
        .defines = cfg.defines,
    });
    defer server.deinit();
    return server.run(&stdin.interface);
}

test {
    _ = @import("jsonrpc.zig");
    _ = @import("uri.zig");
    _ = @import("documents.zig");
    _ = @import("ctoken.zig");
    _ = @import("csyntax.zig");
    _ = @import("index.zig");
    _ = diagnostics;
    _ = server_mod;
    _ = project;
}
