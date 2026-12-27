// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! `META-INF/encryption.xml`: which resources are encrypted, and how.
//!
//! References:
//! - EPUB 3.3 §4.2.6.3.2 (`encryption.xml`) and §4.4 "Font obfuscation"
//!   (algorithm URI `http://www.idpf.org/2008/embedding`).
//! - W3C XML Encryption Syntax and Processing 1.0 (`EncryptedData`,
//!   `EncryptionMethod`, `CipherReference`).
//! - Adobe's font mangling (`http://ns.adobe.com/pdf/enc#RC`) is a widely used
//!   producer convention for the same purpose; it is not in the EPUB
//!   specification (see `obfuscation.zig`).
//!
//! This module only **classifies**; `obfuscation.zig` undoes font
//! obfuscation. Font obfuscation is not content
//! protection; every other algorithm is treated as protection that this
//! library does not remove (SPEC §6.2: DRM stays separate, and no
//! circumvention is implemented).

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("../../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("../../limits.zig").Limits;
const xmldoc = @import("../../xmldoc.zig");
const package = @import("package.zig");
const fold = @import("../../unicode/fold.zig");

pub const path = "META-INF/encryption.xml";
pub const container_ns = "urn:oasis:names:tc:opendocument:xmlns:container";
pub const enc_ns = "http://www.w3.org/2001/04/xmlenc#";
pub const idpf_obfuscation = "http://www.idpf.org/2008/embedding";
pub const adobe_obfuscation = "http://ns.adobe.com/pdf/enc#RC";

pub const Kind = enum {
    /// IDPF or Adobe font obfuscation: the bytes are the font, mangled.
    font_obfuscation,
    /// Anything else, including an entry with no algorithm. The bytes are
    /// not usable as they are and are not decrypted here.
    protected,
};

pub const Entry = struct {
    /// Archive path of the encrypted resource; null if the URI could not be
    /// resolved to a safe path.
    resource: ?[]const u8,
    /// `CipherReference@URI` as written.
    uri: []const u8,
    /// `EncryptionMethod@Algorithm` as written; "" if absent.
    algorithm: []const u8,
    kind: Kind,
};

pub const Encryption = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const Entry,
    /// The entry that counts for each listed path.
    by_path: std.StringHashMapUnmanaged(u32) = .empty,
    /// The same by the path in Unicode normalization form D, for the names
    /// that are not ASCII.
    by_normal: std.StringHashMapUnmanaged(u32) = .empty,

    pub fn deinit(e: *Encryption) void {
        e.arena.deinit();
        e.* = undefined;
    }

    /// The entry for the resource at archive path `p`; null if it is not
    /// listed. A resource listed more than once counts as protected if any of
    /// its entries says so.
    pub fn find(e: *const Encryption, p: []const u8) ?*const Entry {
        return &e.entries[e.by_path.get(p) orelse return null];
    }

    /// Like `find`, but a path spelled in another Unicode normalization form
    /// (precomposed against decomposed) than the one in `encryption.xml` is
    /// found too. `gpa` is for temporary storage. A name the archive keeps in
    /// one form and `encryption.xml` in another must not be taken for
    /// unprotected.
    pub fn findNormalized(e: *const Encryption, gpa: mem.Allocator, p: []const u8) mem.Allocator.Error!?*const Entry {
        if (e.find(p)) |entry| return entry;
        for (p) |c| {
            if (c >= 0x80) break;
        } else return null;
        const form_d = try fold.nfdUtf8(gpa, p);
        defer gpa.free(form_d);
        return &e.entries[e.by_normal.get(form_d) orelse return null];
    }

    /// How the resource at archive path `p` is protected; null if it is not listed.
    pub fn kindOf(e: *const Encryption, p: []const u8) ?Kind {
        return if (e.find(p)) |entry| entry.kind else null;
    }

    /// True if any resource is protected beyond font obfuscation.
    pub fn hasProtectedResources(e: *const Encryption) bool {
        for (e.entries) |entry| if (entry.kind == .protected) return true;
        return false;
    }
};

pub fn parse(gpa: mem.Allocator, bytes: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Encryption {
    var doc = try xmldoc.parse(gpa, bytes, path, limits, diag);
    defer doc.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    if (!doc.root.name.is(container_ns, "encryption")) {
        Diagnostic.report(diag, .epub_encryption_invalid, path, null);
        Diagnostic.locate(diag, 0, 0, "root element is not encryption in the OCF namespace");
        return error.InvalidPublication;
    }
    var entries: std.ArrayList(Entry) = .empty;
    var it = doc.root.elements();
    while (it.next()) |data| {
        if (!data.name.is(enc_ns, "EncryptedData")) continue;
        const algorithm = if (data.childNs(enc_ns, "EncryptionMethod")) |m| m.attr("Algorithm") orelse "" else "";
        const uri = blk: {
            const cd = data.childNs(enc_ns, "CipherData") orelse break :blk "";
            const cr = cd.childNs(enc_ns, "CipherReference") orelse break :blk "";
            break :blk cr.attr("URI") orelse "";
        };
        const resolved = switch (try package.resolveHref(a, "", uri)) {
            .archive => |p| p,
            .remote, .invalid => null,
        };
        try entries.append(a, .{
            .resource = resolved,
            .uri = try a.dupe(u8, uri),
            .algorithm = try a.dupe(u8, algorithm),
            .kind = if (mem.eql(u8, algorithm, idpf_obfuscation) or mem.eql(u8, algorithm, adobe_obfuscation)) .font_obfuscation else .protected,
        });
    }
    var by_path: std.StringHashMapUnmanaged(u32) = .empty;
    for (entries.items, 0..) |entry, i| {
        const slot = try by_path.getOrPut(a, entry.resource orelse continue);
        // A resource listed more than once is protected if any entry says so.
        if (!slot.found_existing or entry.kind == .protected) slot.value_ptr.* = @intCast(i);
    }
    var by_normal: std.StringHashMapUnmanaged(u32) = .empty;
    for (entries.items, 0..) |entry, i| {
        const resource = entry.resource orelse continue;
        for (resource) |c| {
            if (c >= 0x80) break;
        } else continue;
        const slot = try by_normal.getOrPut(a, try fold.nfdUtf8(a, resource));
        if (!slot.found_existing or entry.kind == .protected) slot.value_ptr.* = @intCast(i);
    }
    return .{ .arena = arena, .entries = entries.items, .by_path = by_path, .by_normal = by_normal };
}

const testing = std.testing;

const sample =
    \\<encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container" xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
    \\ <enc:EncryptedData><enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/>
    \\  <enc:CipherData><enc:CipherReference URI="OEBPS/fonts/a.otf"/></enc:CipherData></enc:EncryptedData>
    \\ <enc:EncryptedData><enc:EncryptionMethod Algorithm="http://ns.adobe.com/pdf/enc#RC"/>
    \\  <enc:CipherData><enc:CipherReference URI="OEBPS/fonts/b%20b.otf"/></enc:CipherData></enc:EncryptedData>
    \\ <enc:EncryptedData><enc:EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes128-cbc"/>
    \\  <enc:CipherData><enc:CipherReference URI="OEBPS/ch1.xhtml"/></enc:CipherData></enc:EncryptedData>
    \\ <enc:EncryptedData><enc:CipherData><enc:CipherReference URI="../escape"/></enc:CipherData></enc:EncryptedData>
    \\</encryption>
;

test "classify font obfuscation and protection" {
    var e = try parse(testing.allocator, sample, .{}, null);
    defer e.deinit();
    try testing.expectEqual(@as(usize, 4), e.entries.len);
    try testing.expectEqual(Kind.font_obfuscation, e.kindOf("OEBPS/fonts/a.otf").?);
    try testing.expectEqual(Kind.font_obfuscation, e.kindOf("OEBPS/fonts/b b.otf").?);
    try testing.expectEqual(Kind.protected, e.kindOf("OEBPS/ch1.xhtml").?);
    try testing.expect(e.kindOf("OEBPS/other.xhtml") == null);
    try testing.expect(e.entries[3].resource == null); // unsafe URI kept, unresolved
    try testing.expectEqual(Kind.protected, e.entries[3].kind); // no algorithm: not assumed harmless
    try testing.expect(e.hasProtectedResources());
}

test "only obfuscation is not protection" {
    var e = try parse(testing.allocator, "<encryption xmlns='urn:oasis:names:tc:opendocument:xmlns:container' xmlns:enc='http://www.w3.org/2001/04/xmlenc#'><enc:EncryptedData><enc:EncryptionMethod Algorithm='http://www.idpf.org/2008/embedding'/><enc:CipherData><enc:CipherReference URI='f.otf'/></enc:CipherData></enc:EncryptedData></encryption>", .{}, null);
    defer e.deinit();
    try testing.expect(!e.hasProtectedResources());
}

test "invalid" {
    var d: Diagnostic = .{};
    try testing.expectError(error.InvalidPublication, parse(testing.allocator, "<encryption/>", .{}, &d));
    try testing.expectEqual(diagnostics.Code.epub_encryption_invalid, d.code.?);
    try testing.expectError(error.MalformedDocument, parse(testing.allocator, "<encryption", .{}, &d));
}
