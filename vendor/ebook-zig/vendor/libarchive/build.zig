// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Builds the part of libarchive that reads RAR, as a static library. This
//! replaces libarchive's own build; `config.h` here is written by hand.

const std = @import("std");

const sources = [_][]const u8{
    "acl",              "blake2s_ref",             "blake2sp_ref",
    "check_magic",      "crc32",                   "entry",
    "entry_sparse",     "entry_stat",              "entry_xattr",
    "options",          "pack_dev",                "ppmd7",
    "rb",               "read",                    "read_add_passphrase",
    "read_open_memory", "read_support_format_rar", "read_support_format_rar5",
    "string",           "string_sprintf",          "time",
    "util",             "virtual",
};

// Hidden, so that a shared library holding this does not export libarchive's
// names and collide with a system libarchive.
const flags = &.{ "-DHAVE_CONFIG_H", "-fvisibility=hidden" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .pic = true });
    mod.addIncludePath(b.path("."));
    mod.addIncludePath(b.path("src"));
    for (sources) |name| {
        mod.addCSourceFile(.{ .file = b.path(b.fmt("src/archive_{s}.c", .{name})), .flags = flags });
    }
    // See the file.
    mod.addCSourceFile(.{ .file = b.path("random.c"), .flags = flags });

    b.installArtifact(b.addLibrary(.{ .name = "ebook_archive", .linkage = .static, .root_module = mod }));
}
