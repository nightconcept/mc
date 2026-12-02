//! mc lsp — the language server (server.zig) over stdio, with diagnostics
//! from the libtcc linked into mc. See docs/lsp.md.

const std = @import("std");
const lint_pkg = @import("lint");
const stdio = @import("stdio");
const builtin = @import("builtin");
const project = @import("project.zig");
const server_mod = @import("server.zig");
/// libtcc diagnostics, also used by `mc lint` for its compile pass.
pub const diagnostics = @import("diagnostics.zig");
const fmt_pkg = @import("fmt");

/// The C tokenizer, also used by the CLI (`mc run`'s thread-local hint).
pub const ctoken = @import("cparse").ctoken;

pub const Options = struct {
    /// Extracted mc runtime directory (tcc's `-B`), from mc.zig.
    runtime_dir: []const u8,
};

/// Entry point called by mc.zig for `mc lsp`, which has checked the
/// arguments and handled `--help` (src/cli/help.zig).
pub fn run(io: std.Io, env: *const std.process.Environ.Map, opts: Options) !u8 {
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
    var stdin = stdio.stdin(io, &in_buf);
    var stdout = stdio.stdout(io, &out_buf);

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
    // Formatting runs mc's native formatter, like `mc fmt`. With
    // MC_FMT_ENGINE=clang-format it runs clang-format instead, found the way
    // `mc fmt` finds it, once: the capability is advertised only when it is
    // there.
    var clang_format: ?[]const u8 = null;
    defer if (clang_format) |p| gpa.free(p);
    switch (fmt_pkg.engineFromEnv(env)) {
        .native => server.formatter = .native,
        .clang_format => {
            clang_format = fmt_pkg.findTool(io, "clang-format", gpa, env) catch null;
            if (clang_format) |p| server.formatter = .{ .clang_format = p };
        },
    }
    // Native lint findings ride along with the diagnostics, except with
    // MC_LINT_ENGINE=clang-tidy (whose findings the server can't produce).
    server.lint = lint_pkg.engineFromEnv(env) == .native;
    return server.run(&stdin.interface);
}

test {
    _ = @import("jsonrpc.zig");
    _ = @import("uri.zig");
    _ = @import("documents.zig");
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
