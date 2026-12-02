//! Zig build system for mc toolchain packages.
//! Handles: zig build check (type-check all packages)

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // ── Package modules ──────────────────────────────────────────────────────
    const external_toml_dep = b.dependency("toml", .{
        .target = target,
        .optimize = optimize,
    });
    const external_toml_mod = external_toml_dep.module("toml");

    const toml_mod = b.createModule(.{
        .root_source_file = b.path("src/toml/toml.zig"),
        .target = target,
        .optimize = optimize,
    });
    toml_mod.addImport("toml", external_toml_mod);

    const stdio_mod = b.createModule(.{
        .root_source_file = b.path("src/stdio/stdio.zig"),
        .target = target,
        .optimize = optimize,
    });

    const fmt_mod = b.createModule(.{
        .root_source_file = b.path("src/fmt/format.zig"),
        .target = target,
        .optimize = optimize,
    });
    fmt_mod.addImport("toml", toml_mod);
    fmt_mod.addImport("stdio", stdio_mod);

    const cparse_mod = b.createModule(.{
        .root_source_file = b.path("src/cparse/cparse.zig"),
        .target = target,
        .optimize = optimize,
    });

    const lint_mod = b.createModule(.{
        .root_source_file = b.path("src/lint/lint.zig"),
        .target = target,
        .optimize = optimize,
    });
    lint_mod.addImport("fmt", fmt_mod);
    lint_mod.addImport("toml", toml_mod);
    lint_mod.addImport("stdio", stdio_mod);
    lint_mod.addImport("cparse", cparse_mod);

    const packages_mod = b.createModule(.{
        .root_source_file = b.path("src/packages/packages.zig"),
        .target = target,
        .optimize = optimize,
    });
    packages_mod.addImport("toml", toml_mod);

    const lsp_mod = b.createModule(.{
        .root_source_file = b.path("src/lsp/lsp.zig"),
        .target = target,
        .optimize = optimize,
    });
    lsp_mod.addImport("fmt", fmt_mod);
    lsp_mod.addImport("toml", toml_mod);
    lsp_mod.addImport("packages", packages_mod);
    lsp_mod.addImport("stdio", stdio_mod);
    lsp_mod.addImport("cparse", cparse_mod);
    lsp_mod.addImport("lint", lint_mod);

    // ── zig build check ──────────────────────────────────────────────────────
    // Type-check all packages without emitting binaries.
    const check = b.step("check", "Type-check src/fmt, lint, lsp");

    const modules = [_]struct {
        name: []const u8,
        mod: *std.Build.Module,
    }{
        .{ .name = "fmt", .mod = fmt_mod },
        .{ .name = "lint", .mod = lint_mod },
        .{ .name = "lsp", .mod = lsp_mod },
    };

    for (modules) |m| {
        const obj = b.addObject(.{
            .name = m.name,
            .root_module = m.mod,
        });
        check.dependOn(&obj.step);
    }
}
