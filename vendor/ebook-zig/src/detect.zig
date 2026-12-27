// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Format detection from a publication's bytes.
//!
//! Detection answers "what does this claim to be", not "is it valid": a file
//! that is detected as EPUB can still fail every EPUB rule. It never trusts the
//! file name.
//!
//! Sources and confidence (also in docs/standards.md):
//! - EPUB: a ZIP whose `mimetype` entry holds `application/epub+zip`
//!   (EPUB OCF 3.3 §4.2; the same file is required by OCF 2.0.1). Whether it
//!   is first and stored, as OCF requires, is a validation concern, not a
//!   detection one. Normative.
//! - DAISY 2.02: a ZIP with `ncc.html` (the navigation control centre of
//!   DAISY 2.02, ANSI/NISO Z39.86-2002) at its top level or inside a single
//!   wrapping directory, which is how books are usually zipped. Heuristic.
//! - DAISY 3: a ZIP with a package file (`.opf`) at the same depth whose
//!   `dc:Format` names `Z39.86-2005` (or the 2002 edition). Heuristic: DAISY 3 packages use the OEB
//!   1.2 package format, not the EPUB one.
//! - MOBI / AZW3: a Palm database whose type and creator are `BOOK` `MOBI`,
//!   told apart by the version field of the MOBI header (8 for KF8). Mobipocket
//!   has no published specification; this follows the community
//!   documentation at wiki.mobileread.com/wiki/MOBI and is a third-party,
//!   heuristic source. Combined MOBI+KF8 files carry a version 6 header and
//!   are reported as `.mobi`. `TEXtREAd` databases (PalmDOC) are `.mobi` too.
//! - FictionBook: XML whose root element is `FictionBook`, or a ZIP with one
//!   `.fb2` file.
//! - CBR: anything with a RAR signature, since comics are the only use read
//!   here. Whether it holds pictures is found when it is opened.
//! - CB7: anything with a 7z signature, as for CBR.
//! - CBT: a first block that is a tar header with a right checksum, and
//!   nothing above.
//! - CBZ: a ZIP none of the above, holding pictures and beside them only
//!   notes and metadata. Heuristic: there is no specification.

const std = @import("std");
const mem = std.mem;

const Limits = @import("limits.zig").Limits;
const zip = @import("zip.zig");
const comic = @import("formats/comic/comic.zig");
const rar = @import("rar.zig");
const sevenz = @import("sevenz.zig");
const tar = @import("tar.zig");
const compressed = @import("compressed.zig");

pub const Format = enum {
    epub,
    daisy_2_02,
    daisy_3,
    mobi,
    azw3,
    /// FictionBook 2, bare or zipped.
    fb2,
    /// A comic: page pictures in a ZIP.
    cbz,
    /// A comic: page pictures in a RAR.
    cbr,
    /// A comic: page pictures in a 7z archive.
    cb7,
    /// A comic: page pictures in a tar archive.
    cbt,
    /// A ZIP archive that none of the rules above recognizes.
    zip,
    unknown,
};

const epub_mimetype = "application/epub+zip";

pub fn detect(gpa: mem.Allocator, bytes: []const u8, limits: Limits) error{OutOfMemory}!Format {
    if (mem.startsWith(u8, bytes, "PK")) {
        const found = try detectZip(gpa, bytes, limits);
        // A tar archive whose first file is named `PK...` is no ZIP, but its
        // first block is a header with a right checksum.
        return if (found == .unknown and tar.isTar(bytes)) .cbt else found;
    }
    if (rar.isRar(bytes)) return .cbr;
    if (sevenz.is7z(bytes)) return .cb7;
    if (detectPalm(bytes)) |found| return found;
    if (tar.isTar(bytes) or try tar.isCompressedTar(gpa, bytes, limits)) return .cbt;
    return if (isFictionBook(bytes)) .fb2 else .unknown;
}

fn detectZip(gpa: mem.Allocator, bytes: []const u8, limits: Limits) error{OutOfMemory}!Format {
    var ar = zip.Archive.open(gpa, bytes, limits, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .unknown,
    };
    defer ar.deinit();
    return detectArchive(gpa, &ar);
}

/// Detection for an already opened archive or directory.
pub fn detectArchive(gpa: mem.Allocator, ar: *zip.Archive) error{OutOfMemory}!Format {
    if (ar.find("mimetype")) |e| {
        if (e.uncompressed_size == epub_mimetype.len) {
            const data = ar.read(gpa, e, null) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .zip,
            };
            defer gpa.free(data);
            if (mem.eql(u8, data, epub_mimetype)) return .epub;
        }
    }
    const daisy = try detectDaisy(gpa, ar);
    if (daisy != .zip) return daisy;
    if (fictionBookEntry(ar) != null) return .fb2;
    return if (comic.looksLike(ar)) .cbz else .zip;
}

/// The one `.fb2` file of a zipped FictionBook.
pub fn fictionBookEntry(ar: *const zip.Archive) ?*const zip.Entry {
    var found: ?*const zip.Entry = null;
    for (ar.entries) |*e| {
        if (e.isDirectory() or !std.ascii.endsWithIgnoreCase(e.name, ".fb2")) continue;
        if (found != null) return null;
        found = e;
    }
    return found;
}

/// Whether the root element, near the start, is `FictionBook`.
fn isFictionBook(bytes: []const u8) bool {
    // Without the zero bytes UTF-16 reads like the rest.
    var head: [4096]u8 = undefined;
    var n: usize = 0;
    for (bytes[0..@min(bytes.len, 2 * head.len)]) |c| {
        if (c == 0 or n == head.len) continue;
        head[n] = c;
        n += 1;
    }
    var at: usize = 0;
    while (mem.indexOfScalarPos(u8, head[0..n], at, '<')) |open| {
        at = open + 1;
        if (at >= n) break;
        if (head[at] == '?' or head[at] == '!') {
            // A declaration or comment; a comment may hold anything.
            const end = if (mem.startsWith(u8, head[at..n], "!--")) "-->" else ">";
            at = (mem.indexOfPos(u8, head[0..n], at, end) orelse return false) + end.len;
            continue;
        }
        var name = head[at..n];
        name = name[0 .. mem.indexOfAny(u8, name, " \t\r\n/>") orelse name.len];
        if (mem.lastIndexOfScalar(u8, name, ':')) |colon| name = name[colon + 1 ..];
        return mem.eql(u8, name, "FictionBook");
    }
    return false;
}

/// Looks for the DAISY marker files at depth 0 or 1 (see the header).
fn detectDaisy(gpa: mem.Allocator, ar: *zip.Archive) error{OutOfMemory}!Format {
    var opf: ?*const zip.Entry = null;
    for (ar.entries) |*e| {
        if (e.isDirectory() or mem.count(u8, e.name, "/") > 1) continue;
        const base = e.name[if (mem.lastIndexOfScalar(u8, e.name, '/')) |i| i + 1 else 0..];
        if (std.ascii.eqlIgnoreCase(base, "ncc.html")) return .daisy_2_02;
        if (opf == null and std.ascii.endsWithIgnoreCase(base, ".opf")) opf = e;
    }
    const entry = opf orelse return .zip;
    // The package file is small; a huge one is not a DAISY package.
    if (entry.uncompressed_size > 1024 * 1024) return .zip;
    const data = ar.read(gpa, entry, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .zip,
    };
    defer gpa.free(data);
    const daisy3 = mem.indexOf(u8, data, "Z39.86-2005") != null or mem.indexOf(u8, data, "Z39.86-2002") != null;
    return if (daisy3) .daisy_3 else .zip;
}

fn detectPalm(bytes: []const u8) ?Format {
    const header_len = 78; // Palm database header up to the record list
    if (bytes.len < header_len + 8) return null;
    const palmdoc = mem.eql(u8, bytes[60..68], "TEXtREAd");
    if (!palmdoc and !mem.eql(u8, bytes[60..68], "BOOKMOBI")) return null;
    if (mem.readInt(u16, bytes[76..78], .big) == 0) return null;
    // The older Mobipocket books, and plain PalmDOC text.
    if (palmdoc) return .mobi;
    const rec0: u64 = mem.readInt(u32, bytes[78..82], .big);
    // PalmDOC header (16 bytes), then "MOBI", header length, type, encoding,
    // unique id, file version.
    if (rec0 + 16 + 24 > bytes.len) return .mobi;
    const r = bytes[@intCast(rec0)..];
    if (!mem.eql(u8, r[16..20], "MOBI")) return .mobi;
    return if (mem.readInt(u32, r[36..40], .big) == 8) .azw3 else .mobi;
}

const testing = std.testing;

fn palm(version: u32, creator: []const u8) [200]u8 {
    var b: [200]u8 = @splat(0);
    @memcpy(b[60..68], creator);
    mem.writeInt(u16, b[76..78], 1, .big);
    mem.writeInt(u32, b[78..82], 100, .big);
    @memcpy(b[116..120], "MOBI");
    mem.writeInt(u32, b[136..140], version, .big);
    return b;
}

test "palm database: MOBI, KF8, other" {
    const gpa = testing.allocator;
    const m = palm(6, "BOOKMOBI");
    try testing.expectEqual(Format.mobi, try detect(gpa, &m, .{}));
    const k = palm(8, "BOOKMOBI");
    try testing.expectEqual(Format.azw3, try detect(gpa, &k, .{}));
    const old = palm(6, "TEXtREAd");
    try testing.expectEqual(Format.mobi, try detect(gpa, &old, .{}));
    const t = palm(6, "DATAxxxx");
    try testing.expectEqual(Format.unknown, try detect(gpa, &t, .{}));
    // A header cut short stays a MOBI by type and creator, not a crash.
    try testing.expectEqual(Format.mobi, try detect(gpa, k[0..130], .{}));
    // Record 0 offset beyond the file.
    var far = palm(8, "BOOKMOBI");
    mem.writeInt(u32, far[78..82], 0xFFFF_FFFF, .big);
    try testing.expectEqual(Format.mobi, try detect(gpa, &far, .{}));
}

test "nothing and noise are unknown" {
    const gpa = testing.allocator;
    try testing.expectEqual(Format.unknown, try detect(gpa, "", .{}));
    try testing.expectEqual(Format.unknown, try detect(gpa, "PK", .{}));
    try testing.expectEqual(Format.unknown, try detect(gpa, "PK\x03\x04 not really", .{}));
    try testing.expectEqual(Format.unknown, try detect(gpa, "<html></html>", .{}));
}

test "zip containers" {
    const gpa = testing.allocator;
    const epub = try zip.testArchive(&.{.{ .name = "mimetype", .data = epub_mimetype }});
    defer gpa.free(epub);
    try testing.expectEqual(Format.epub, try detect(gpa, epub, .{}));

    const wrong = try zip.testArchive(&.{.{ .name = "mimetype", .data = "application/zip" ++ "xxxxx" }});
    defer gpa.free(wrong);
    try testing.expectEqual(Format.zip, try detect(gpa, wrong, .{}));

    const daisy = try zip.testArchive(&.{.{ .name = "ncc.html", .data = "<html/>" }});
    defer gpa.free(daisy);
    try testing.expectEqual(Format.daisy_2_02, try detect(gpa, daisy, .{}));

    // Zipped inside one wrapping directory, as real books are; but not deeper.
    const wrapped = try zip.testArchive(&.{ .{ .name = "book/", .data = "" }, .{ .name = "book/NCC.HTML", .data = "<html/>" } });
    defer gpa.free(wrapped);
    try testing.expectEqual(Format.daisy_2_02, try detect(gpa, wrapped, .{}));
    const deep = try zip.testArchive(&.{.{ .name = "a/b/ncc.html", .data = "<html/>" }});
    defer gpa.free(deep);
    try testing.expectEqual(Format.zip, try detect(gpa, deep, .{}));

    const d3 = try zip.testArchive(&.{.{ .name = "book/x.opf", .data = "<package><dc:Format>ANSI/NISO Z39.86-2005</dc:Format></package>" }});
    defer gpa.free(d3);
    try testing.expectEqual(Format.daisy_3, try detect(gpa, d3, .{}));
    const not_d3 = try zip.testArchive(&.{.{ .name = "x.opf", .data = "<package/>" }});
    defer gpa.free(not_d3);
    try testing.expectEqual(Format.zip, try detect(gpa, not_d3, .{}));

    const other = try zip.testArchive(&.{.{ .name = "a.txt", .data = "x" }});
    defer gpa.free(other);
    try testing.expectEqual(Format.zip, try detect(gpa, other, .{}));
}

test "a tar archive whose first name starts with PK" {
    const gpa = testing.allocator;
    const file = try tar.testArchive(gpa, &.{.{ .name = "PKMN-001.jpg", .data = "x" }});
    defer gpa.free(file);
    try testing.expectEqual(Format.cbt, try detect(gpa, file, .{}));
    // A ZIP is still one first.
    const zipped = try zip.testArchive(&.{.{ .name = "a.png", .data = "x" }});
    defer gpa.free(zipped);
    try testing.expectEqual(Format.cbz, try detect(gpa, zipped, .{}));
}

test "an XZ file that claims a huge size costs nothing, and its open is refused by the limit" {
    const gpa = testing.allocator;
    var header: [512]u8 = @splat(0);
    const tarred = try tar.testArchive(gpa, &.{.{ .name = "1.jpg", .data = "x" }});
    defer gpa.free(tarred);
    @memcpy(&header, tarred[0..512]);
    // Honest: the tar header is found. A lie of 2^40 bytes, with the largest
    // dictionary, is not looked into: `max_unpacked_tar` stops it before any
    // allocation, and opening it reports the limit.
    const honest = try compressed.testXz(gpa, &header, 40, header.len);
    defer gpa.free(honest);
    try testing.expectEqual(Format.cbt, try detect(gpa, honest, .{}));
    const lying = try compressed.testXz(gpa, &header, 40, 1 << 40);
    defer gpa.free(lying);
    try testing.expectEqual(Format.cbt, try detect(gpa, lying, .{}));
    try testing.expectError(error.LimitExceeded, tar.Archive.open(gpa, lying, .{}, null));
    try testing.expectEqual(Format.cbt, try detect(gpa, honest, .{ .max_unpacked_tar = 100 }));
}

test "a DAISY package file beyond 1 MiB is not looked into" {
    const gpa = testing.allocator;
    const marker = "<dc:Format>Z39.86-2005</dc:Format>";
    const big = try gpa.alloc(u8, 1024 * 1024 + 1);
    defer gpa.free(big);
    @memset(big, ' ');
    @memcpy(big[0..marker.len], marker);
    const over = try zip.testArchive(&.{.{ .name = "book/x.opf", .data = big }});
    defer gpa.free(over);
    try testing.expectEqual(Format.zip, try detect(gpa, over, .{}));
    const exactly = try zip.testArchive(&.{.{ .name = "book/x.opf", .data = big[0 .. 1024 * 1024] }});
    defer gpa.free(exactly);
    try testing.expectEqual(Format.daisy_3, try detect(gpa, exactly, .{}));
}
