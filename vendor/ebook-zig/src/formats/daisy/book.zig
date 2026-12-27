// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! A DAISY 2.02 book held in a ZIP archive.
//!
//! `Book` owns the archive and the parsed NCC. SMIL files and resources are
//! read on demand, so opening a book with hundreds of SMIL files stays cheap.
//! Books are usually zipped inside one wrapping folder; `root` is that folder
//! ("" when `ncc.html` is at the top).
//!
//! Directory books (unzipped DAISY) need a directory source and are not
//! supported yet.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("../../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("../../limits.zig").Limits;
const zip = @import("../../zip.zig");
const package = @import("../epub/package.zig");
const ncc_mod = @import("ncc.zig");
const smil = @import("../../smil.zig");

pub const Book = struct {
    gpa: mem.Allocator,
    archive: zip.Archive,
    /// Archive path of the NCC.
    ncc_path: []const u8,
    ncc: ncc_mod.Ncc,

    pub fn open(gpa: mem.Allocator, bytes: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Book {
        return openArchive(gpa, try zip.Archive.open(gpa, bytes, limits, diag), diag);
    }

    /// Opens from an archive or directory; takes ownership of it, also on
    /// failure.
    pub fn openArchive(gpa: mem.Allocator, opened: zip.Archive, diag: ?*Diagnostic) Error!Book {
        var archive = opened;
        errdefer archive.deinit();
        const limits = archive.limits;

        var found: ?*const zip.Entry = null;
        for (archive.entries) |*e| {
            if (e.isDirectory() or mem.count(u8, e.name, "/") > 1) continue;
            const base = e.name[if (mem.lastIndexOfScalar(u8, e.name, '/')) |i| i + 1 else 0..];
            if (std.ascii.eqlIgnoreCase(base, "ncc.html")) {
                found = e;
                break;
            }
        }
        const entry = found orelse {
            Diagnostic.report(diag, .daisy_missing_ncc, "ncc.html", null);
            return error.EntryNotFound;
        };
        const bytes_ncc = try archive.read(gpa, entry, diag);
        defer gpa.free(bytes_ncc);
        var ncc = try ncc_mod.parse(gpa, bytes_ncc, entry.name, limits, diag);
        errdefer ncc.deinit();
        try archive.seal();
        return .{ .gpa = gpa, .archive = archive, .ncc_path = entry.name, .ncc = ncc };
    }

    pub fn deinit(b: *Book) void {
        b.ncc.deinit();
        b.archive.deinit();
        b.* = undefined;
    }

    /// Finds an archive entry by path, falling back to a name that differs
    /// only in case (books made on Windows refer to files that way).
    pub fn find(b: *Book, path: []const u8) mem.Allocator.Error!?*const zip.Entry {
        return b.archive.findIgnoreCase(path);
    }

    /// Reads and parses the SMIL file at archive path `path`.
    pub fn readSmil(b: *Book, gpa: mem.Allocator, path: []const u8, diag: ?*Diagnostic) Error!smil.Smil {
        const bytes = try b.readResource(gpa, path, diag);
        defer gpa.free(bytes);
        return smil.parse(gpa, bytes, path, b.archive.limits, diag);
    }

    /// Resolves a `src` found in the SMIL file at `smil_path` (an audio file
    /// or the NCC) to an archive path.
    pub fn resolveFrom(b: *const Book, a: mem.Allocator, smil_path: []const u8, src: []const u8) mem.Allocator.Error!?[]const u8 {
        _ = b;
        const base = if (mem.lastIndexOfScalar(u8, smil_path, '/')) |i| smil_path[0..i] else "";
        return switch (try package.resolveHref(a, base, src)) {
            .archive => |p| p,
            .remote, .invalid => null,
        };
    }

    /// Reads a resource (audio, image, text document) by archive path.
    pub fn readResource(b: *Book, gpa: mem.Allocator, path: []const u8, diag: ?*Diagnostic) Error![]u8 {
        const entry = (try b.archive.findIgnoreCase(path)) orelse {
            Diagnostic.report(diag, .zip_entry_not_found, path, null);
            return error.EntryNotFound;
        };
        return b.archive.read(gpa, entry, diag);
    }
};

const testing = std.testing;

test "open, navigate, play" {
    const ncc_html =
        \\<html xmlns="http://www.w3.org/1999/xhtml"><head><title>T</title><meta name="ncc:multimediaType" content="audioNcc"/></head>
        \\<body><h1 id="h"><a href="s1.smil#h">One</a></h1></body></html>
    ;
    const s1 =
        \\<smil><body><seq><par id="p"><text src="ncc.html#h"/><audio src="a.mp3" clip-begin="npt=0s" clip-end="npt=2s"/></par></seq></body></smil>
    ;
    const file = try zip.testArchive(&.{
        .{ .name = "book/", .data = "" },
        .{ .name = "book/ncc.html", .data = ncc_html },
        .{ .name = "book/s1.smil", .data = s1 },
        .{ .name = "book/a.mp3", .data = "ID3" },
    });
    defer testing.allocator.free(file);
    var book = try Book.open(testing.allocator, file, .{}, null);
    defer book.deinit();
    try testing.expectEqualStrings("book/ncc.html", book.ncc_path);
    try testing.expectEqualStrings("audioNcc", book.ncc.metaValue("ncc:multimediaType").?);
    const item = book.ncc.items[0];
    var s = try book.readSmil(testing.allocator, item.path.?, null);
    defer s.deinit();
    try testing.expectEqual(@as(u64, 2_000_000), s.audioDurationUs());
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const audio = (try book.resolveFrom(arena.allocator(), item.path.?, s.pars[0].clips[0].src)).?;
    try testing.expectEqualStrings("book/a.mp3", audio);
    const data = try book.readResource(testing.allocator, audio, null);
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("ID3", data);
}

test "resources are found despite a difference in case" {
    const file = try zip.testArchive(&.{
        .{ .name = "ncc.html", .data = "<html xmlns='http://www.w3.org/1999/xhtml'/>" },
        .{ .name = "Text.html", .data = "t" },
    });
    defer testing.allocator.free(file);
    var book = try Book.open(testing.allocator, file, .{}, null);
    defer book.deinit();
    const data = try book.readResource(testing.allocator, "TEXT.HTML", null);
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("t", data);
    try testing.expectError(error.EntryNotFound, book.readResource(testing.allocator, "other.html", null));
}

test "missing ncc and not a zip" {
    var d: Diagnostic = .{};
    const file = try zip.testArchive(&.{.{ .name = "x.txt", .data = "x" }});
    defer testing.allocator.free(file);
    try testing.expectError(error.EntryNotFound, Book.open(testing.allocator, file, .{}, &d));
    try testing.expectEqual(diagnostics.Code.daisy_missing_ncc, d.code.?);
    try testing.expectError(error.InvalidArchive, Book.open(testing.allocator, "nope", .{}, &d));
}
