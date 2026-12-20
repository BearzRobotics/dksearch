// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! xml-zig build script. `zig build test` runs all tests.

const std = @import("std");

pub fn build(b: *std.Build) void {
    // Manual pages (Markdown, read by dkman and dkde-help): share/man/manN/NAME.N.md.
    // The section N is the number in the file name.
    if (b.option(bool, "man", "Install the manual pages (default: on)") orelse true) {
        const pages = [_][]const u8{ "xml-parse.1.md", "xml-zig.3.md" };
        for (pages) |page| {
            const stem = page[0 .. page.len - ".md".len];
            const section = stem[std.mem.lastIndexOfScalar(u8, stem, '.').? + 1 ..];
            b.getInstallStep().dependOn(&b.addInstallFileWithDir(
                b.path(b.fmt("docs/manpages/{s}", .{page})),
                .{ .custom = b.fmt("share/man/man{s}", .{section}) },
                page,
            ).step);
        }
    }

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The library module, importable by consumers as @import("xml"). It sets no target and no
    // optimize mode on purpose: a module that carries its own is built that way whatever the
    // importing program uses, so a consumer building ReleaseFast would get a Debug parser (BUG-080).
    // Without them it takes the mode of the program that imports it.
    const mod = b.addModule("xml", .{
        .root_source_file = b.path("src/root.zig"),
    });

    // The tests build the same sources with this package's own options.
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Which input encodings are built in (decision 0003): -Dencodings=all|single-byte|japanese|core.
    const encodings = b.option(Encodings, "encodings", "Input encodings besides UTF-8, US-ASCII, UTF-16, ISO-8859-1 and windows-1252 (default: core, which is what 0.4.0 read)") orelse .core;
    const encoding_options = b.addOptions();
    encoding_options.addOption(bool, "single_byte", encodings == .all or encodings == .@"single-byte");
    encoding_options.addOption(bool, "japanese", encodings == .all or encodings == .japanese);
    mod.addOptions("xml_options", encoding_options);
    test_mod.addOptions("xml_options", encoding_options);

    const test_step = b.step("test", "Run the tests, and check that the programs compile");
    const unit = b.addTest(.{ .root_module = test_mod });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    // A command line over the library: check, list events, extract text.
    const cli_mod = b.createModule(.{
        .root_source_file = b.path("bench/xml_parse.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "xml", .module = mod }},
    });
    const cli_exe = b.addExecutable(.{ .name = "xml-parse", .root_module = cli_mod });
    const cli_step = b.step("cli", "Build zig-out/bin/xml-parse");
    cli_step.dependOn(&b.addInstallArtifact(cli_exe, .{}).step);
    // The command line itself, where there is a POSIX shell to drive it.
    if (b.graph.host.result.os.tag != .windows and target.query.isNative()) {
        const cli_test = b.addSystemCommand(&.{ "sh", "tests/cli.sh" });
        cli_test.addArtifactArg(cli_exe);
        cli_test.addFileInput(b.path("tests/cli.sh"));
        cli_test.expectExitCode(0);
        test_step.dependOn(&cli_test.step);
        // What a consumer of the package sees: the exported module's options, and the files shipped.
        const consumer_test = b.addSystemCommand(&.{ "sh", "tests/consumer.sh", b.graph.zig_exe });
        consumer_test.addFileInput(b.path("tests/consumer.sh"));
        consumer_test.addFileInput(b.path("build.zig.zon"));
        consumer_test.expectExitCode(0);
        test_step.dependOn(&consumer_test.step);
    } else test_step.dependOn(&cli_exe.step);

    // The W3C conformance suite (fetched separately; see scripts/fetch-conformance.sh).
    const conf_mod = b.createModule(.{
        .root_source_file = b.path("bench/conformance.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "xml", .module = mod }},
    });
    const conf_exe = b.addExecutable(.{ .name = "xml-conformance", .root_module = conf_mod });
    // Running the suite needs a download, so `test` only makes sure the runner still builds.
    test_step.dependOn(&conf_exe.step);
    const conf_run = b.addRunArtifact(conf_exe);
    if (b.option([]const u8, "suite", "Path of the unpacked suite xmlconf directory")) |dir| conf_run.addArg(dir);
    const conf_step = b.step("conformance", "Run the W3C XML conformance suite (zig build conformance -Dsuite=DIR/xmlconf)");
    conf_step.dependOn(&conf_run.step);
}

/// `-Dencodings=`: `core` has UTF-8, US-ASCII, UTF-16, ISO-8859-1 and windows-1252; `single-byte`
/// adds the WHATWG single-byte encodings; `japanese` adds Shift_JIS and EUC-JP; `all` both.
const Encodings = enum { all, @"single-byte", japanese, core };
