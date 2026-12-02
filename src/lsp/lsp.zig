//! mc lsp — the language server. By default runs the native server
//! (server.zig) over stdio, with diagnostics from the libtcc linked into mc;
//! `mc lsp --clangd` runs the legacy clangd bridge (clangd.zig) instead.
//! See docs/lsp.md.

const std = @import("std");
const builtin = @import("builtin");
const project = @import("project.zig");
const clangd = @import("clangd.zig");
const server_mod = @import("server.zig");
const diagnostics = @import("diagnostics.zig");
const fmt_pkg = @import("fmt");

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

    // System headers for navigation through `#include <...>`: the mc
    // runtime's, as tcc searches them.
    var system_dirs: std.ArrayList([]const u8) = .empty;
    defer {
        for (system_dirs.items) |d| gpa.free(d);
        system_dirs.deinit(gpa);
    }
    try system_dirs.append(gpa, try std.fs.path.join(gpa, &.{ runtime_dir, "include" }));
    if (builtin.os.tag == .windows) {
        try system_dirs.append(gpa, try std.fs.path.join(gpa, &.{ runtime_dir, "include", "winapi" }));
    } else {
        try system_dirs.append(gpa, try gpa.dupe(u8, "/usr/local/include"));
        try system_dirs.append(gpa, try gpa.dupe(u8, "/usr/include"));
    }

    var server = server_mod.Server.init(gpa, io, &stdout.interface, .{
        .runtime_dir = runtime_dir,
        .include_dirs = include_dirs,
        .defines = cfg.defines,
    }, .{
        .project_root = project_root,
        .include_dirs = include_dirs,
        .system_include_dirs = system_dirs.items,
        .source_patterns = cfg.sources,
        .package_sources = cfg.package_sources,
    });
    defer server.deinit();
    // Formatting runs clang-format, found the way `mc fmt` finds it. Looked
    // up once: the capability is advertised only when it is there.
    const clang_format = fmt_pkg.findTool(io, "clang-format", gpa, env) catch null;
    defer if (clang_format) |p| gpa.free(p);
    if (clang_format) |p| server.formatter = .{ .clang_format = p };
    return server.run(&stdin.interface);
}

test {
    _ = @import("jsonrpc.zig");
    _ = @import("uri.zig");
    _ = @import("documents.zig");
    _ = @import("ctoken.zig");
    _ = @import("csyntax.zig");
    _ = @import("index.zig");
    _ = @import("complete.zig");
    _ = @import("refs.zig");
    _ = @import("signature.zig");
    _ = @import("semantic.zig");
    _ = @import("inlay.zig");
    _ = @import("folding.zig");
    _ = @import("inactive.zig");
    _ = @import("formatting.zig");
    _ = @import("codeaction.zig");
    _ = diagnostics;
    _ = server_mod;
    _ = project;
}
