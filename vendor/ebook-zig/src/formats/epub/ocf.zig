// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! The EPUB Open Container Format: `mimetype` and `META-INF/`.
//!
//! References:
//! - EPUB Open Container Format (OCF) 3.3, W3C Recommendation, §4 (OCF ZIP
//!   container: §4.3.1 `mimetype`) and §3.5.1 (`container.xml`).
//! - OPF/OCF 2.0.1 (IDPF), §3.1-3.3, which has the same `mimetype` and
//!   `container.xml` rules.
//!
//! This module parses; it does not validate. Where a rule is broken but the
//! book can still be read (a misplaced `mimetype`), the finding is recorded in
//! `Container.mimetype` for a later validation pass, not turned into an error.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("../../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("../../limits.zig").Limits;
const xmldoc = @import("../../xmldoc.zig");
const zip = @import("../../zip.zig");

pub const mimetype_path = "mimetype";
pub const mimetype_content = "application/epub+zip";
pub const container_path = "META-INF/container.xml";
pub const container_ns = "urn:oasis:names:tc:opendocument:xmlns:container";
pub const package_media_type = "application/oebps-package+xml";

/// What was found about the `mimetype` entry (OCF 3.3 §4.3.1: first in the
/// archive, stored, exactly `application/epub+zip`).
pub const MimetypeStatus = enum {
    ok,
    missing,
    not_first,
    compressed,
    wrong_content,
};

/// A `rootfile` of `container.xml`. The strings belong to the `Container`.
pub const Rootfile = struct {
    /// Path of the package document inside the archive, as written.
    full_path: []const u8,
    /// Empty when the attribute is absent (it is required; see `Container.open`).
    media_type: []const u8,
};

pub const Container = struct {
    arena: std.heap.ArenaAllocator,
    mimetype: MimetypeStatus,
    /// `version` attribute of the `container` element.
    version: []const u8,
    /// In document order; the first is the default rendition (OCF 3.3 §3.5.1).
    rootfiles: []const Rootfile,
    /// Which optional files of META-INF exist. Contents are not read here:
    /// `encryption.xml` covers both font obfuscation and DRM, and DRM stays
    /// separate from parsing (SPEC §6.2).
    has_encryption: bool,
    has_signatures: bool,
    has_metadata: bool,
    has_rights: bool,

    pub fn open(gpa: mem.Allocator, ar: *zip.Archive, limits: Limits, diag: ?*Diagnostic) Error!Container {
        const mimetype = try checkMimetype(gpa, ar);

        const entry = ar.find(container_path) orelse {
            Diagnostic.report(diag, .epub_missing_container, container_path, null);
            return error.EntryNotFound;
        };
        const bytes = try ar.read(gpa, entry, diag);
        defer gpa.free(bytes);
        var doc = try xmldoc.parse(gpa, bytes, container_path, limits, diag);
        defer doc.deinit();

        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        const root = doc.root;
        if (!root.name.is(container_ns, "container")) return invalid(diag, "root element is not container in the OCF namespace");
        const rootfiles_el = root.childNs(container_ns, "rootfiles") orelse return invalid(diag, "no rootfiles element");

        var list: std.ArrayList(Rootfile) = .empty;
        var it = rootfiles_el.elements();
        while (it.next()) |el| {
            if (!el.name.is(container_ns, "rootfile")) continue;
            const full_path = el.attr("full-path") orelse return invalid(diag, "rootfile without full-path");
            try list.append(a, .{
                .full_path = try a.dupe(u8, full_path),
                .media_type = try a.dupe(u8, el.attr("media-type") orelse ""),
            });
        }
        if (list.items.len == 0) return invalid(diag, "no rootfile element");

        const version = try a.dupe(u8, root.attr("version") orelse "");
        // `arena` moves into the container last: its allocator points at this
        // local until then.
        return .{
            .arena = arena,
            .mimetype = mimetype,
            .version = version,
            .rootfiles = list.items,
            .has_encryption = ar.find("META-INF/encryption.xml") != null,
            .has_signatures = ar.find("META-INF/signatures.xml") != null,
            .has_metadata = ar.find("META-INF/metadata.xml") != null,
            .has_rights = ar.find("META-INF/rights.xml") != null,
        };
    }

    pub fn deinit(c: *Container) void {
        c.arena.deinit();
        c.* = undefined;
    }

    /// The first rootfile that claims to be a package document.
    pub fn packageRootfile(c: *const Container) ?Rootfile {
        for (c.rootfiles) |r| if (mem.eql(u8, r.media_type, package_media_type)) return r;
        return null;
    }
};

fn invalid(diag: ?*Diagnostic, why: []const u8) Error {
    Diagnostic.report(diag, .epub_container_invalid, container_path, null);
    Diagnostic.locate(diag, 0, 0, why);
    return error.InvalidPublication;
}

fn checkMimetype(gpa: mem.Allocator, ar: *zip.Archive) Error!MimetypeStatus {
    const entry = ar.find(mimetype_path) orelse return .missing;
    if (!mem.eql(u8, ar.entries[0].name, mimetype_path)) return .not_first;
    if (entry.method != .stored) return .compressed;
    if (entry.uncompressed_size != mimetype_content.len) return .wrong_content;
    const data = ar.read(gpa, entry, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .wrong_content,
    };
    defer gpa.free(data);
    return if (mem.eql(u8, data, mimetype_content)) .ok else .wrong_content;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const good_container =
    \\<?xml version="1.0"?>
    \\<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
    \\  <rootfiles>
    \\    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
    \\    <rootfile full-path="alt.opf" media-type="application/oebps-package+xml"/>
    \\  </rootfiles>
    \\</container>
;

fn openFrom(specs: []const zip.TestZip.Spec, diag: ?*Diagnostic) !Container {
    const file = try zip.testArchive(specs);
    // The archive borrows `file`; tests that need the container only keep what
    // the container copied, so freeing the file after opening is fine.
    defer testing.allocator.free(file);
    var ar = try zip.Archive.open(testing.allocator, file, .{}, null);
    defer ar.deinit();
    return Container.open(testing.allocator, &ar, .{}, diag);
}

test "a well-formed container" {
    var c = try openFrom(&.{
        .{ .name = "mimetype", .data = mimetype_content },
        .{ .name = "META-INF/container.xml", .data = good_container },
        .{ .name = "META-INF/encryption.xml", .data = "<x/>" },
    }, null);
    defer c.deinit();
    try testing.expectEqual(MimetypeStatus.ok, c.mimetype);
    try testing.expectEqualStrings("1.0", c.version);
    try testing.expectEqual(@as(usize, 2), c.rootfiles.len);
    try testing.expectEqualStrings("OEBPS/content.opf", c.packageRootfile().?.full_path);
    try testing.expect(c.has_encryption);
    try testing.expect(!c.has_signatures);
}

test "mimetype problems are recorded, not fatal" {
    const cases = [_]struct { []const zip.TestZip.Spec, MimetypeStatus }{
        .{ &.{.{ .name = "META-INF/container.xml", .data = good_container }}, .missing },
        .{ &.{
            .{ .name = "META-INF/container.xml", .data = good_container },
            .{ .name = "mimetype", .data = mimetype_content },
        }, .not_first },
        .{ &.{
            .{ .name = "mimetype", .data = "\x4b\x04\x00", .method = 8, .plain = "a" },
            .{ .name = "META-INF/container.xml", .data = good_container },
        }, .compressed },
        .{ &.{
            .{ .name = "mimetype", .data = "application/epub+zip\n" },
            .{ .name = "META-INF/container.xml", .data = good_container },
        }, .wrong_content },
    };
    for (cases) |case| {
        var c = try openFrom(case[0], null);
        defer c.deinit();
        try testing.expectEqual(case[1], c.mimetype);
    }
}

test "missing and invalid container.xml" {
    var d: Diagnostic = .{};
    try testing.expectError(error.EntryNotFound, openFrom(&.{.{ .name = "mimetype", .data = mimetype_content }}, &d));
    try testing.expectEqual(diagnostics.Code.epub_missing_container, d.code.?);

    const bad = [_][]const u8{
        "<container><rootfiles><rootfile full-path='a'/></rootfiles></container>", // no namespace
        "<container xmlns='urn:oasis:names:tc:opendocument:xmlns:container'/>", // no rootfiles
        "<container xmlns='urn:oasis:names:tc:opendocument:xmlns:container'><rootfiles/></container>",
        "<container xmlns='urn:oasis:names:tc:opendocument:xmlns:container'><rootfiles><rootfile media-type='x'/></rootfiles></container>",
    };
    for (bad) |xml_text| {
        try testing.expectError(error.InvalidPublication, openFrom(&.{
            .{ .name = "mimetype", .data = mimetype_content },
            .{ .name = "META-INF/container.xml", .data = xml_text },
        }, &d));
        try testing.expectEqual(diagnostics.Code.epub_container_invalid, d.code.?);
    }
    try testing.expectError(error.MalformedDocument, openFrom(&.{
        .{ .name = "mimetype", .data = mimetype_content },
        .{ .name = "META-INF/container.xml", .data = "<container>" },
    }, &d));
}

test "no package rootfile" {
    var c = try openFrom(&.{
        .{ .name = "mimetype", .data = mimetype_content },
        .{ .name = "META-INF/container.xml", .data = "<container xmlns='urn:oasis:names:tc:opendocument:xmlns:container'><rootfiles><rootfile full-path='a.pdf' media-type='application/pdf'/></rootfiles></container>" },
    }, null);
    defer c.deinit();
    try testing.expect(c.packageRootfile() == null);
}
