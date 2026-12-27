// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Opening an EPUB: archive, container, package document.
//!
//! `Epub` owns all three and exposes them as they are; the common publication
//! model will be built from them later, not instead of them (SPEC §4.3).

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("../../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("../../limits.zig").Limits;
const zip = @import("../../zip.zig");
const ocf = @import("ocf.zig");
const package = @import("package.zig");
const smil = @import("../../smil.zig");
const nav = @import("nav.zig");
const encryption = @import("encryption.zig");
const content = @import("content.zig");
const obfuscation = @import("obfuscation.zig");

pub const Epub = struct {
    gpa: mem.Allocator,
    archive: zip.Archive,
    container: ocf.Container,
    /// The package document of the default rendition (the first package
    /// rootfile). Other renditions are listed in `container.rootfiles` but not
    /// read yet.
    package: package.Package,
    /// What `META-INF/encryption.xml` says; null if the file is absent.
    encryption: ?encryption.Encryption,

    /// Opens a publication held in `bytes`, which must outlive the `Epub`.
    pub fn open(gpa: mem.Allocator, bytes: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Epub {
        return openArchive(gpa, try zip.Archive.open(gpa, bytes, limits, diag), diag);
    }

    /// Opens from an archive or directory; takes ownership of it, also on
    /// failure.
    pub fn openArchive(gpa: mem.Allocator, opened: zip.Archive, diag: ?*Diagnostic) Error!Epub {
        var archive = opened;
        errdefer archive.deinit();
        const limits = archive.limits;

        var container = try ocf.Container.open(gpa, &archive, limits, diag);
        errdefer container.deinit();

        const rootfile = container.packageRootfile() orelse {
            Diagnostic.report(diag, .epub_no_package, ocf.container_path, null);
            return error.EntryNotFound;
        };
        var pkg = try loadPackage(gpa, &archive, rootfile.full_path, limits, diag);
        errdefer pkg.deinit();

        // A resource's protection must be known before its bytes are handed
        // out, so an unreadable encryption.xml fails the open.
        var enc: ?encryption.Encryption = null;
        if (container.has_encryption) {
            const entry_bytes = try archive.readByName(gpa, encryption.path, diag);
            defer gpa.free(entry_bytes);
            enc = try encryption.parse(gpa, entry_bytes, limits, diag);
        }
        errdefer if (enc) |*e| e.deinit();
        try archive.seal();
        return .{ .gpa = gpa, .archive = archive, .container = container, .package = pkg, .encryption = enc };
    }

    /// Reads the package document of another rendition, named by an index
    /// into `container.rootfiles`; the caller frees it with `deinit`. Items
    /// can be read with `readItem`, but font obfuscation is always keyed from
    /// the default rendition.
    pub fn readRendition(e: *Epub, gpa: mem.Allocator, index: usize, diag: ?*Diagnostic) Error!package.Package {
        if (index >= e.container.rootfiles.len) {
            Diagnostic.report(diag, .epub_no_package, ocf.container_path, null);
            return error.EntryNotFound;
        }
        return loadPackage(gpa, &e.archive, e.container.rootfiles[index].full_path, e.archive.limits, diag);
    }

    pub fn deinit(e: *Epub) void {
        if (e.encryption) |*enc| enc.deinit();
        e.package.deinit();
        e.container.deinit();
        e.archive.deinit();
        e.* = undefined;
    }

    /// Reads the table of contents from the item with the `nav` property
    /// (EPUB 3), else from the NCX named by `spine@toc`. Null if the package names neither. A navigation resource
    /// that is named but missing or malformed is an error, not null.
    pub fn navigation(e: *Epub, gpa: mem.Allocator, diag: ?*Diagnostic) Error!?nav.Navigation {
        const pkg = &e.package;
        // Not tied to `version`: a package that declares an odd old version
        // may still carry a nav document, and EPUB 2 has no such property.
        for (pkg.items) |*item| {
            if (!item.hasProperty("nav")) continue;
            const bytes = try e.readItem(gpa, item, diag);
            defer gpa.free(bytes);
            return try nav.parseNavDocument(gpa, bytes, item.location.archive, e.archive.limits, diag);
        }
        return e.ncxNavigation(gpa, diag);
    }

    /// The NCX named by `spine@toc`; null if the package names none. Used by
    /// `navigation`, and as the fallback when a navigation document cannot be
    /// read.
    pub fn ncxNavigation(e: *Epub, gpa: mem.Allocator, diag: ?*Diagnostic) Error!?nav.Navigation {
        const pkg = &e.package;
        if (pkg.spine_toc.len != 0) {
            if (pkg.findItem(pkg.spine_toc)) |item| {
                const bytes = try e.readItem(gpa, item, diag);
                defer gpa.free(bytes);
                return try nav.parseNcx(gpa, bytes, item.location.archive, e.archive.limits, diag);
            }
        }
        return null;
    }

    /// Reads and parses a media overlay document (§9), usually named by a
    /// content item's `media_overlay`.
    pub fn readOverlay(e: *Epub, gpa: mem.Allocator, item: *const package.Item, diag: ?*Diagnostic) Error!smil.Smil {
        const bytes = try e.readItem(gpa, item, diag);
        defer gpa.free(bytes);
        return smil.parse(gpa, bytes, item.location.archive, e.archive.limits, diag);
    }

    /// Reads and parses an XHTML or SVG manifest item. Any other media type
    /// is `error.Unsupported`; `package.contentDocument` finds the fallback.
    pub fn readContent(e: *Epub, gpa: mem.Allocator, item: *const package.Item, diag: ?*Diagnostic) Error!content.Content {
        if (!package.isContentDocument(item.media_type)) {
            Diagnostic.report(diag, .epub_not_content_document, item.href, null);
            return error.Unsupported;
        }
        const bytes = try e.readItem(gpa, item, diag);
        defer gpa.free(bytes);
        return content.parse(gpa, bytes, item.location.archive, e.archive.limits, diag);
    }

    /// Reads a manifest item's bytes; the caller frees them with `gpa`. An item
    /// that is remote or has an unusable `href` is `error.EntryNotFound`. An
    /// item protected by anything other than font obfuscation is
    /// `error.Unsupported`: its bytes would be ciphertext, and this library
    /// does not decrypt. Font obfuscation is undone; if the package has no
    /// identifier to make the key from, that is `error.InvalidPublication`.
    /// `archive.readByName` gives the bytes as stored.
    pub fn readItem(e: *Epub, gpa: mem.Allocator, item: *const package.Item, diag: ?*Diagnostic) Error![]u8 {
        const path = switch (item.location) {
            .archive => |p| p,
            .remote, .invalid => {
                Diagnostic.report(diag, .zip_entry_not_found, item.href, null);
                return error.EntryNotFound;
            },
        };
        // `encryption.xml`, the manifest and the archive may spell the name in different Unicode normalization forms.
        const listed = if (e.encryption) |*enc| try enc.findNormalized(gpa, path) else null;
        if (listed) |l| if (l.kind == .protected) {
            Diagnostic.report(diag, .epub_resource_protected, path, null);
            return error.Unsupported;
        };
        // The name may be spelled in another Unicode normalization form.
        const found = try e.archive.findNormalized(gpa, path);
        const bytes = if (found) |entry| try e.archive.read(gpa, entry, diag) else try e.archive.readByName(gpa, path, diag);
        errdefer gpa.free(bytes);
        if (listed) |l| {
            // `font_obfuscation` is only given to algorithms `Scheme` knows.
            const scheme = obfuscation.Scheme.fromAlgorithm(l.algorithm).?;
            if (!obfuscation.apply(scheme, &e.package, bytes)) {
                Diagnostic.report(diag, .epub_font_key_missing, path, null);
                return error.InvalidPublication;
            }
        }
        return bytes;
    }
};

fn loadPackage(gpa: mem.Allocator, archive: *zip.Archive, full_path: []const u8, limits: Limits, diag: ?*Diagnostic) Error!package.Package {
    // `full-path` is a relative reference like any other, so it may be
    // percent-encoded; resolve it the same way as manifest hrefs.
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const path = switch (try package.resolveHref(scratch.allocator(), "", full_path)) {
        .archive => |p| p,
        .remote, .invalid => {
            Diagnostic.report(diag, .epub_no_package, full_path, null);
            return error.EntryNotFound;
        },
    };
    const entry = archive.find(path) orelse {
        Diagnostic.report(diag, .epub_no_package, path, null);
        return error.EntryNotFound;
    };
    const bytes = try archive.read(gpa, entry, diag);
    defer gpa.free(bytes);
    return package.Package.parse(gpa, bytes, path, limits, diag);
}

const testing = std.testing;

const opf =
    \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
    \\  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">x</dc:identifier><dc:title>T</dc:title></metadata>
    \\  <manifest>
    \\    <item id="c" href="c.xhtml" media-type="application/xhtml+xml"/>
    \\    <item id="r" href="http://example.com/x" media-type="text/css"/>
    \\  </manifest>
    \\  <spine><itemref idref="c"/></spine>
    \\</package>
;
const container_xml =
    \\<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
    \\<rootfiles><rootfile full-path="OEBPS/content%2Eopf" media-type="application/oebps-package+xml"/></rootfiles></container>
;

test "open, read an item, close" {
    const file = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = ocf.mimetype_content },
        .{ .name = "META-INF/container.xml", .data = container_xml },
        .{ .name = "OEBPS/content.opf", .data = opf },
        .{ .name = "OEBPS/c.xhtml", .data = "<html/>" },
    });
    defer testing.allocator.free(file);
    var epub = try Epub.open(testing.allocator, file, .{}, null);
    defer epub.deinit();
    try testing.expectEqualStrings("OEBPS/content.opf", epub.package.path);
    try testing.expectEqualStrings("T", epub.package.firstDc("title").?.value);
    const item = epub.package.spine[0].item.?;
    const data = try epub.readItem(testing.allocator, &epub.package.items[item], null);
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("<html/>", data);
    var doc = try epub.readContent(testing.allocator, &epub.package.items[item], null);
    defer doc.deinit();
    try testing.expectEqualStrings("html", doc.document.root.name.local);
    var d: Diagnostic = .{};
    try testing.expectError(error.Unsupported, epub.readContent(testing.allocator, &epub.package.items[1], &d));
    try testing.expectEqual(diagnostics.Code.epub_not_content_document, d.code.?);
    try testing.expectError(error.EntryNotFound, epub.readItem(testing.allocator, &epub.package.items[1], null));
}

test "navigation: nav document, NCX, none" {
    const opf3 = "<package xmlns='http://www.idpf.org/2007/opf' version='3.0'><manifest><item id='n' href='nav.xhtml' media-type='application/xhtml+xml' properties='nav'/></manifest><spine/></package>";
    const opf2 = "<package xmlns='http://www.idpf.org/2007/opf' version='2.0'><manifest><item id='ncx' href='toc.ncx' media-type='application/x-dtbncx+xml'/></manifest><spine toc='ncx'/></package>";
    const opf_none = "<package xmlns='http://www.idpf.org/2007/opf' version='2.0'><manifest/><spine/></package>";
    const nav_xhtml = "<html xmlns='http://www.w3.org/1999/xhtml' xmlns:epub='http://www.idpf.org/2007/ops'><body><nav epub:type='toc'><ol><li><a href='c.xhtml'>C</a></li></ol></nav></body></html>";
    const ncx = "<ncx xmlns='http://www.daisy.org/z3986/2005/ncx/'><navMap><navPoint><navLabel><text>C</text></navLabel><content src='c.xhtml'/></navPoint></navMap></ncx>";
    const cases = [_]struct { []const u8, ?[]const u8, ?nav.Source }{
        .{ opf3, nav_xhtml, .nav_document },
        .{ opf2, ncx, .ncx },
        .{ opf_none, null, null },
    };
    for (cases) |c| {
        const cx = "<container xmlns='urn:oasis:names:tc:opendocument:xmlns:container'><rootfiles><rootfile full-path='content.opf' media-type='application/oebps-package+xml'/></rootfiles></container>";
        const file = try zip.testArchive(&.{
            .{ .name = "mimetype", .data = ocf.mimetype_content },
            .{ .name = "META-INF/container.xml", .data = cx },
            .{ .name = "content.opf", .data = c[0] },
            .{ .name = "nav.xhtml", .data = c[1] orelse "" },
            .{ .name = "toc.ncx", .data = c[1] orelse "" },
        });
        defer testing.allocator.free(file);
        var epub = try Epub.open(testing.allocator, file, .{}, null);
        defer epub.deinit();
        if (try epub.navigation(testing.allocator, null)) |n| {
            var nn = n;
            defer nn.deinit();
            try testing.expectEqual(c[2].?, nn.source);
            try testing.expectEqualStrings("c.xhtml", nn.toc[0].path.?);
        } else try testing.expect(c[2] == null);
    }
}

test "protected resources are refused; an obfuscated font without a key is an error" {
    const enc_xml =
        \\<encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container" xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
        \\<enc:EncryptedData><enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/><enc:CipherData><enc:CipherReference URI="OEBPS/f.otf"/></enc:CipherData></enc:EncryptedData>
        \\<enc:EncryptedData><enc:EncryptionMethod Algorithm="urn:vendor:drm"/><enc:CipherData><enc:CipherReference URI="OEBPS/c.xhtml"/></enc:CipherData></enc:EncryptedData>
        \\</encryption>
    ;
    const opf_enc = "<package xmlns='http://www.idpf.org/2007/opf' version='3.0'><manifest><item id='f' href='f.otf' media-type='font/otf'/><item id='c' href='c.xhtml' media-type='application/xhtml+xml'/></manifest><spine/></package>";
    const file = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = ocf.mimetype_content },
        .{ .name = "META-INF/container.xml", .data = container_xml },
        .{ .name = "META-INF/encryption.xml", .data = enc_xml },
        .{ .name = "OEBPS/content.opf", .data = opf_enc },
        .{ .name = "OEBPS/f.otf", .data = "mangled" },
        .{ .name = "OEBPS/c.xhtml", .data = "cipher" },
    });
    defer testing.allocator.free(file);
    var epub = try Epub.open(testing.allocator, file, .{}, null);
    defer epub.deinit();
    try testing.expect(epub.encryption.?.hasProtectedResources());
    // This package has no unique identifier.
    var d: Diagnostic = .{};
    try testing.expectError(error.InvalidPublication, epub.readItem(testing.allocator, &epub.package.items[0], &d));
    try testing.expectEqual(diagnostics.Code.epub_font_key_missing, d.code.?);
    try testing.expectError(error.Unsupported, epub.readItem(testing.allocator, &epub.package.items[1], &d));
    try testing.expectEqual(diagnostics.Code.epub_resource_protected, d.code.?);
}

test "obfuscated fonts are restored, with both schemes" {
    const enc_xml =
        \\<encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container" xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
        \\<enc:EncryptedData><enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/><enc:CipherData><enc:CipherReference URI="OEBPS/i.otf"/></enc:CipherData></enc:EncryptedData>
        \\<enc:EncryptedData><enc:EncryptionMethod Algorithm="http://ns.adobe.com/pdf/enc#RC"/><enc:CipherData><enc:CipherReference URI="OEBPS/a.otf"/></enc:CipherData></enc:EncryptedData>
        \\</encryption>
    ;
    const opf_fonts = "<package xmlns='http://www.idpf.org/2007/opf' version='3.0' unique-identifier='id'><metadata xmlns:dc='http://purl.org/dc/elements/1.1/'><dc:identifier id='id'>urn:uuid:00112233-4455-6677-8899-aabbccddeeff</dc:identifier></metadata><manifest><item id='i' href='i.otf' media-type='font/otf'/><item id='a' href='a.otf' media-type='font/otf'/></manifest><spine/></package>";
    const plain: [1200]u8 = @splat('f');

    var pkg = try package.Package.parse(testing.allocator, opf_fonts, "OEBPS/content.opf", .{}, null);
    defer pkg.deinit();
    var idpf = plain;
    var adobe = plain;
    try testing.expect(obfuscation.apply(.idpf, &pkg, &idpf));
    try testing.expect(obfuscation.apply(.adobe, &pkg, &adobe));
    try testing.expectEqual(@as(u8, 'f' ^ 0x11), adobe[1]);

    const file = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = ocf.mimetype_content },
        .{ .name = "META-INF/container.xml", .data = container_xml },
        .{ .name = "META-INF/encryption.xml", .data = enc_xml },
        .{ .name = "OEBPS/content.opf", .data = opf_fonts },
        .{ .name = "OEBPS/i.otf", .data = &idpf },
        .{ .name = "OEBPS/a.otf", .data = &adobe },
    });
    defer testing.allocator.free(file);
    var epub = try Epub.open(testing.allocator, file, .{}, null);
    defer epub.deinit();
    for (epub.package.items) |*item| {
        const font = try epub.readItem(testing.allocator, item, null);
        defer testing.allocator.free(font);
        try testing.expectEqualSlices(u8, &plain, font);
    }
}

test "another rendition" {
    const two = "<container xmlns='urn:oasis:names:tc:opendocument:xmlns:container'><rootfiles><rootfile full-path='a.opf' media-type='application/oebps-package+xml'/><rootfile full-path='b.opf' media-type='application/oebps-package+xml'/></rootfiles></container>";
    const file = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = ocf.mimetype_content },
        .{ .name = "META-INF/container.xml", .data = two },
        .{ .name = "a.opf", .data = opf },
        .{ .name = "b.opf", .data = opf },
    });
    defer testing.allocator.free(file);
    var epub = try Epub.open(testing.allocator, file, .{}, null);
    defer epub.deinit();
    var second = try epub.readRendition(testing.allocator, 1, null);
    defer second.deinit();
    try testing.expectEqualStrings("b.opf", second.path);
    try testing.expectError(error.EntryNotFound, epub.readRendition(testing.allocator, 2, null));
}

test "failures free everything (leak-checked) and say why" {
    var d: Diagnostic = .{};
    // Package document missing from the archive.
    const no_opf = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = ocf.mimetype_content },
        .{ .name = "META-INF/container.xml", .data = container_xml },
    });
    defer testing.allocator.free(no_opf);
    try testing.expectError(error.EntryNotFound, Epub.open(testing.allocator, no_opf, .{}, &d));
    try testing.expectEqual(diagnostics.Code.epub_no_package, d.code.?);

    // Not a ZIP at all.
    try testing.expectError(error.InvalidArchive, Epub.open(testing.allocator, "nope", .{}, &d));

    // Out of memory at every allocation point.
    const good = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = ocf.mimetype_content },
        .{ .name = "META-INF/container.xml", .data = container_xml },
        .{ .name = "OEBPS/content.opf", .data = opf },
    });
    defer testing.allocator.free(good);
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        if (Epub.open(fa.allocator(), good, .{}, null)) |ok| {
            var e = ok;
            e.deinit();
            break;
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
    }
    try testing.expect(i > 5);
}

const unit_container = "<container xmlns='urn:oasis:names:tc:opendocument:xmlns:container'><rootfiles><rootfile full-path='content.opf' media-type='application/oebps-package+xml'/></rootfiles></container>";
const unit_identifier = "<metadata xmlns:dc='http://purl.org/dc/elements/1.1/'><dc:identifier id='id'>urn:uuid:12345678-1234-5678-9abc-def012345678</dc:identifier></metadata>";

test "font de-obfuscation against fixed vectors" {
    // Independent of `obfuscation.apply`: zero bytes are stored, so what is
    // read is the key stream. Keys and digests computed with Python's hashlib:
    //   idpf:  SHA-1("urn:uuid:12345678-1234-5678-9abc-def012345678"), repeated over 1040 bytes
    //   adobe: the UUID's 16 bytes, repeated over 1024 bytes
    const enc_xml =
        \\<encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container" xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
        \\<enc:EncryptedData><enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/><enc:CipherData><enc:CipherReference URI="i.otf"/></enc:CipherData></enc:EncryptedData>
        \\<enc:EncryptedData><enc:EncryptionMethod Algorithm="http://ns.adobe.com/pdf/enc#RC"/><enc:CipherData><enc:CipherReference URI="a.otf"/></enc:CipherData></enc:EncryptedData>
        \\</encryption>
    ;
    const opf_fonts = "<package xmlns='http://www.idpf.org/2007/opf' version='3.0' unique-identifier='id'>" ++ unit_identifier ++
        "<manifest><item id='i' href='i.otf' media-type='font/otf'/><item id='a' href='a.otf' media-type='font/otf'/></manifest><spine/></package>";
    const zeros: [1100]u8 = @splat(0);
    const file = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = ocf.mimetype_content },
        .{ .name = "META-INF/container.xml", .data = unit_container },
        .{ .name = "META-INF/encryption.xml", .data = enc_xml },
        .{ .name = "content.opf", .data = opf_fonts },
        .{ .name = "i.otf", .data = &zeros },
        .{ .name = "a.otf", .data = &zeros },
    });
    defer testing.allocator.free(file);
    var epub = try Epub.open(testing.allocator, file, .{}, null);
    defer epub.deinit();
    const want = [_]struct { []const u8, []const u8 }{
        .{ "\xe5\xf8\x3f\xa7\xd1\x49\x01\x86\x11\x90\x28\xa5\xd1\xdf\xaf\xf7\xad\x2c\x39\xf5", "da19c27c81c5f47a51fbc2183a1f2f34962496d0db6eb31e44b935374856d1b2" },
        .{ "\x12\x34\x56\x78\x12\x34\x56\x78\x9a\xbc\xde\xf0\x12\x34\x56\x78\x12\x34\x56\x78", "930cf4cccfbd2b2ab37b20e709c3d2f1037cf3afec896116df404d8274965b5a" },
    };
    for (want, 0..) |w, i| {
        const font = try epub.readItem(testing.allocator, &epub.package.items[i], null);
        defer testing.allocator.free(font);
        try testing.expectEqualSlices(u8, w[0], font[0..20]);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(font, &digest, .{});
        try testing.expectEqualStrings(w[1], &std.fmt.bytesToHex(digest, .lower));
    }
}

test "encryption.xml is matched whatever normalization form names are in" {
    // The manifest says é precomposed; the archive and encryption.xml say e + U+0301.
    const enc_xml =
        \\<encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container" xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
        \\<enc:EncryptedData><enc:EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes128-cbc"/><enc:CipherData><enc:CipherReference URI="cafe%CC%81.xhtml"/></enc:CipherData></enc:EncryptedData>
        \\<enc:EncryptedData><enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/><enc:CipherData><enc:CipherReference URI="fonte%CC%81.otf"/></enc:CipherData></enc:EncryptedData>
        \\</encryption>
    ;
    const opf_nfc = "<package xmlns='http://www.idpf.org/2007/opf' version='3.0' unique-identifier='id'>" ++ unit_identifier ++
        "<manifest><item id='c' href='caf%C3%A9.xhtml' media-type='application/xhtml+xml'/><item id='f' href='font%C3%A9.otf' media-type='font/otf'/></manifest><spine/></package>";
    const zeros: [1100]u8 = @splat(0);
    const file = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = ocf.mimetype_content },
        .{ .name = "META-INF/container.xml", .data = unit_container },
        .{ .name = "META-INF/encryption.xml", .data = enc_xml },
        .{ .name = "content.opf", .data = opf_nfc },
        .{ .name = "cafe\u{301}.xhtml", .data = "CIPHERTEXT" },
        .{ .name = "fonte\u{301}.otf", .data = &zeros },
    });
    defer testing.allocator.free(file);
    var epub = try Epub.open(testing.allocator, file, .{}, null);
    defer epub.deinit();
    var d: Diagnostic = .{};
    try testing.expectError(error.Unsupported, epub.readItem(testing.allocator, &epub.package.items[0], &d));
    try testing.expectEqual(diagnostics.Code.epub_resource_protected, d.code.?);
    // The obfuscated font is restored too: not returned as it is stored.
    const font = try epub.readItem(testing.allocator, &epub.package.items[1], null);
    defer testing.allocator.free(font);
    try testing.expectEqualSlices(u8, "\xe5\xf8\x3f\xa7", font[0..4]);
}

test "a navigation document that cannot be read falls back to the NCX" {
    const opf_both = "<package xmlns='http://www.idpf.org/2007/opf' version='3.0'><manifest><item id='n' href='nav.xhtml' media-type='application/xhtml+xml' properties='nav'/><item id='ncx' href='toc.ncx' media-type='application/x-dtbncx+xml'/></manifest><spine toc='ncx'/></package>";
    const ncx = "<ncx xmlns='http://www.daisy.org/z3986/2005/ncx/'><navMap><navPoint><navLabel><text>C</text></navLabel><content src='#top'/></navPoint></navMap></ncx>";
    const file = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = ocf.mimetype_content },
        .{ .name = "META-INF/container.xml", .data = unit_container },
        .{ .name = "content.opf", .data = opf_both },
        .{ .name = "nav.xhtml", .data = "<html" },
        .{ .name = "toc.ncx", .data = ncx },
    });
    defer testing.allocator.free(file);
    var p = try @import("../../publication.zig").Publication.open(testing.allocator, file, .{}, null);
    defer p.deinit();
    try testing.expectEqual(@as(usize, 1), p.toc.len);
    try testing.expectEqualStrings("C", p.toc[0].label);
    // A reference that is only a fragment names the NCX itself.
    try testing.expectEqualStrings("top", p.toc[0].target.?.fragment);
    // The reason the navigation document was passed over is kept.
    try testing.expect(p.problem != null);
}
