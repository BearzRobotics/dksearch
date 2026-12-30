// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! svg-zig build script. `zig build test` runs all tests.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const xml = b.dependency("xml", .{}).module("xml");

    // The library module, importable by consumers as @import("svg"). It sets no target and no
    // optimize mode, so it takes those of the program that imports it.
    const mod = b.addModule("svg", .{
        .root_source_file = b.path("src/root.zig"),
        .imports = &.{.{ .name = "xml", .module = xml }},
    });

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "xml", .module = xml }},
    });
    const test_step = b.step("test", "Run the tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_mod })).step);

    const cli_mod = b.createModule(.{
        .root_source_file = b.path("src/cli.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "svg", .module = mod }},
    });
    const cli = b.addExecutable(.{ .name = "svgtool", .root_module = cli_mod });
    b.installArtifact(cli);
    test_step.dependOn(&cli.step);
}
