// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! A DAISY 3 digital talking book (ANSI/NISO Z39.86-2005) in a ZIP: the OEB
//! 1.2 package file (§3), the NCX (§8, the same format EPUB 2 borrowed), SMIL
//! files (§7) and DTBook text (§4).
//!
//! The resource file (§10) is read with `resourceFile`, and exported bookmarks
//! (§9) with `bookmarks.zig`, and the distribution information of a book on
//! several media units (§11) with `distinfo.zig`. The NCX's `navList`s are read (`nav.zig`).

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("../../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("../../limits.zig").Limits;
const zip = @import("../../zip.zig");
const xmldoc = @import("../../xmldoc.zig");
const smil = @import("../../smil.zig");
const package = @import("../epub/package.zig");
const nav = @import("../epub/nav.zig");
const content = @import("../epub/content.zig");
const resources = @import("resources.zig");

pub const oeb_namespace = "http://openebook.org/namespaces/oeb-package/1.0/";
pub const ncx_media_type = "application/x-dtbncx+xml";

pub const Dc = struct {
    /// The Dublin Core element name in lower case: `title`, `creator`, ...
    term: []const u8,
    value: []const u8,
    id: []const u8,
    role: []const u8,
    file_as: []const u8,
};

pub const Meta = struct { name: []const u8, content: []const u8 };

pub const Item = struct {
    id: []const u8,
    /// As written.
    href: []const u8,
    media_type: []const u8,
    location: package.Location,
};

pub const Package = struct {
    arena: std.heap.ArenaAllocator,
    /// Archive path of the package file.
    path: []const u8,
    unique_identifier: []const u8,
    dc: []const Dc,
    meta: []const Meta,
    items: []const Item,
    /// Reading order: indexes into `items` (SMIL files), null for an
    /// `idref` that names nothing.
    spine: []const ?u32,
    item_index: std.StringHashMapUnmanaged(u32),

    pub fn parse(gpa: mem.Allocator, bytes: []const u8, path: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Package {
        var doc = try xmldoc.parse(gpa, bytes, path, limits, diag);
        defer doc.deinit();
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        const root = doc.root;
        const ns = root.name.uri;
        if (!mem.eql(u8, root.name.local, "package") or (ns.len != 0 and !mem.eql(u8, ns, oeb_namespace)))
            return invalid(diag, path, "root element is not an OEB package");
        const manifest_el = root.childNs(ns, "manifest") orelse return invalid(diag, path, "no manifest element");
        const spine_el = root.childNs(ns, "spine") orelse return invalid(diag, path, "no spine element");

        var dc: std.ArrayList(Dc) = .empty;
        var meta: std.ArrayList(Meta) = .empty;
        if (root.childNs(ns, "metadata")) |metadata| {
            var groups = metadata.elements();
            while (groups.next()) |group| {
                var it = group.elements();
                while (it.next()) |el| {
                    if (mem.eql(u8, el.name.local, "meta")) {
                        try meta.append(a, .{ .name = try a.dupe(u8, el.attr("name") orelse ""), .content = try a.dupe(u8, el.attr("content") orelse "") });
                    } else if (mem.startsWith(u8, el.name.uri, "http://purl.org/dc/elements/")) {
                        const term = try a.alloc(u8, el.name.local.len);
                        _ = std.ascii.lowerString(term, el.name.local);
                        try dc.append(a, .{
                            .term = term,
                            .value = mem.trim(u8, try el.textContent(a), " \t\r\n"),
                            .id = try a.dupe(u8, el.attr("id") orelse ""),
                            .role = try a.dupe(u8, el.attr("role") orelse ""),
                            .file_as = try a.dupe(u8, el.attr("file-as") orelse ""),
                        });
                    }
                }
            }
        }

        const base = baseDir(path);
        var items: std.ArrayList(Item) = .empty;
        var item_index: std.StringHashMapUnmanaged(u32) = .empty;
        var it = manifest_el.elements();
        while (it.next()) |el| {
            if (!mem.eql(u8, el.name.local, "item")) continue;
            const id = try a.dupe(u8, el.attr("id") orelse "");
            const href = try a.dupe(u8, el.attr("href") orelse "");
            if (items.items.len == limits.max_package_entries) return tooMany(diag, path);
            const slot = try item_index.getOrPut(a, id);
            if (!slot.found_existing) slot.value_ptr.* = @intCast(items.items.len);
            try items.append(a, .{
                .id = id,
                .href = href,
                .media_type = try a.dupe(u8, el.attr("media-type") orelse ""),
                .location = try package.resolveHref(a, base, href),
            });
        }

        var spine: std.ArrayList(?u32) = .empty;
        it = spine_el.elements();
        while (it.next()) |el| {
            if (!mem.eql(u8, el.name.local, "itemref")) continue;
            if (spine.items.len == limits.max_package_entries) return tooMany(diag, path);
            try spine.append(a, item_index.get(el.attr("idref") orelse ""));
        }
        const own_path = try a.dupe(u8, path);
        const unique_identifier = try a.dupe(u8, root.attr("unique-identifier") orelse "");
        return .{
            // Copied last: it must hold everything allocated from it.
            .arena = arena,
            .path = own_path,
            .unique_identifier = unique_identifier,
            .dc = dc.items,
            .meta = meta.items,
            .items = items.items,
            .spine = spine.items,
            .item_index = item_index,
        };
    }

    pub fn deinit(p: *Package) void {
        p.arena.deinit();
        p.* = undefined;
    }

    pub fn findItem(p: *const Package, id: []const u8) ?*const Item {
        return &p.items[p.item_index.get(id) orelse return null];
    }

    pub fn metaValue(p: *const Package, name: []const u8) ?[]const u8 {
        for (p.meta) |m| if (mem.eql(u8, m.name, name)) return m.content;
        return null;
    }

    /// §3.3: the NCX item has the id `ncx`; the media type is the fallback.
    pub fn ncxItem(p: *const Package) ?*const Item {
        if (p.findItem("ncx")) |i| return i;
        for (p.items) |*i| if (mem.eql(u8, i.media_type, ncx_media_type)) return i;
        return null;
    }
};

fn tooMany(diag: ?*Diagnostic, path: []const u8) Error {
    Diagnostic.report(diag, .limit_package_entries, path, null);
    return error.LimitExceeded;
}

pub const Book = struct {
    archive: zip.Archive,
    package: Package,

    pub fn open(gpa: mem.Allocator, bytes: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Book {
        return openArchive(gpa, try zip.Archive.open(gpa, bytes, limits, diag), diag);
    }

    /// Takes ownership of `archive`, also on failure.
    pub fn openArchive(gpa: mem.Allocator, archive: zip.Archive, diag: ?*Diagnostic) Error!Book {
        var owned = archive;
        errdefer owned.deinit();
        const entry = for (owned.entries) |*e| {
            if (e.isDirectory() or mem.count(u8, e.name, "/") > 1) continue;
            if (std.ascii.endsWithIgnoreCase(e.name, ".opf")) break e;
        } else {
            Diagnostic.report(diag, .daisy_missing_package, "", null);
            return error.EntryNotFound;
        };
        const bytes = try owned.read(gpa, entry, diag);
        defer gpa.free(bytes);
        var pkg = try Package.parse(gpa, bytes, entry.name, owned.limits, diag);
        errdefer pkg.deinit();
        try owned.seal();
        return .{ .archive = owned, .package = pkg };
    }

    pub fn deinit(b: *Book) void {
        b.package.deinit();
        b.archive.deinit();
        b.* = undefined;
    }

    /// Reads a manifest item. §3.3.2 makes names case sensitive; books that
    /// get that wrong are read anyway.
    pub fn readItem(b: *Book, gpa: mem.Allocator, item: *const Item, diag: ?*Diagnostic) Error![]u8 {
        const path = switch (item.location) {
            .archive => |p| p,
            .remote, .invalid => {
                Diagnostic.report(diag, .zip_entry_not_found, item.href, null);
                return error.EntryNotFound;
            },
        };
        const entry = (try b.archive.findIgnoreCase(path)) orelse {
            Diagnostic.report(diag, .zip_entry_not_found, path, null);
            return error.EntryNotFound;
        };
        return b.archive.read(gpa, entry, diag);
    }

    /// The NCX, or null if the manifest names none.
    pub fn navigation(b: *Book, gpa: mem.Allocator, diag: ?*Diagnostic) Error!?nav.Navigation {
        const item = b.package.ncxItem() orelse return null;
        const bytes = try b.readItem(gpa, item, diag);
        defer gpa.free(bytes);
        return try nav.parseNcx(gpa, bytes, item.location.archive, b.archive.limits, diag);
    }

    /// The resource file, or null if the manifest names none.
    pub fn resourceFile(b: *Book, gpa: mem.Allocator, diag: ?*Diagnostic) Error!?resources.ResourceFile {
        // §3.2: its id is "resource".
        const item = b.package.findItem("resource") orelse for (b.package.items) |*item| {
            if (mem.eql(u8, item.media_type, resources.media_type)) break item;
        } else return null;
        const bytes = try b.readItem(gpa, item, diag);
        defer gpa.free(bytes);
        return try resources.parse(gpa, bytes, item.location.archive, b.archive.limits, diag);
    }

    pub fn readSmil(b: *Book, gpa: mem.Allocator, item: *const Item, diag: ?*Diagnostic) Error!smil.Smil {
        const bytes = try b.readItem(gpa, item, diag);
        defer gpa.free(bytes);
        return smil.parse(gpa, bytes, item.location.archive, b.archive.limits, diag);
    }

    /// Parses a DTBook text document.
    pub fn readContent(b: *Book, gpa: mem.Allocator, item: *const Item, diag: ?*Diagnostic) Error!content.Content {
        const bytes = try b.readItem(gpa, item, diag);
        defer gpa.free(bytes);
        return content.parse(gpa, bytes, item.location.archive, b.archive.limits, diag);
    }
};

fn baseDir(path: []const u8) []const u8 {
    return path[0 .. mem.lastIndexOfScalar(u8, path, '/') orelse 0];
}

fn invalid(diag: ?*Diagnostic, path: []const u8, detail: []const u8) Error {
    Diagnostic.report(diag, .daisy_package_invalid, path, null);
    Diagnostic.locate(diag, 0, 0, detail);
    return error.InvalidPublication;
}

const testing = std.testing;

pub const test_opf =
    \\<package xmlns="http://openebook.org/namespaces/oeb-package/1.0/" unique-identifier="uid">
    \\<metadata><dc-metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    \\ <dc:Format>ANSI/NISO Z39.86-2005</dc:Format><dc:Title>Three</dc:Title><dc:Creator role="aut">A</dc:Creator>
    \\ <dc:Identifier id="uid">id-3</dc:Identifier></dc-metadata>
    \\ <x-metadata><meta name="dtb:narrator" content="N"/><meta name="dtb:totalTime" content="0:00:02"/></x-metadata></metadata>
    \\<manifest>
    \\ <item id="ncx" href="b.ncx" media-type="application/x-dtbncx+xml"/>
    \\ <item id="s1" href="s1.smil" media-type="application/smil"/>
    \\ <item id="t" href="t.xml" media-type="application/x-dtbook+xml"/>
    \\ <item id="a" href="a.mp3" media-type="audio/mpeg"/>
    \\</manifest><spine><itemref idref="s1"/><itemref idref="none"/></spine></package>
;

pub const test_files = [_]struct { name: []const u8, data: []const u8 }{
    .{ .name = "d/b.opf", .data = test_opf },
    .{ .name = "d/b.ncx", .data = "<ncx xmlns='http://www.daisy.org/z3986/2005/ncx/'><navMap><navPoint id='n' playOrder='1'><navLabel><text>One</text></navLabel><content src='s1.smil#p'/></navPoint></navMap></ncx>" },
    .{ .name = "d/s1.smil", .data = "<smil xmlns='http://www.w3.org/2001/SMIL20/'><body><seq><par id='p'><text src='t.xml#h'/><audio src='a.mp3' clipBegin='0s' clipEnd='2s'/></par></seq></body></smil>" },
    .{ .name = "d/t.xml", .data = "<dtbook xmlns='http://www.daisy.org/z3986/2005/dtbook/'><head/><book><frontmatter><doctitle>Three</doctitle></frontmatter><bodymatter><level1><h1 id='h'>One</h1><p>Text<img src='i.png' alt=' pic'/></p></level1></bodymatter></book></dtbook>" },
    .{ .name = "d/a.mp3", .data = "ID3" },
};

pub fn testBook() ![]u8 {
    var specs: [test_files.len]zip.TestZip.Spec = undefined;
    for (test_files, &specs) |f, *s| s.* = .{ .name = f.name, .data = f.data };
    return zip.testArchive(&specs);
}

test "package, navigation, SMIL and DTBook" {
    const file = try testBook();
    defer testing.allocator.free(file);
    var book = try Book.open(testing.allocator, file, .{}, null);
    defer book.deinit();
    try testing.expectEqualStrings("title", book.package.dc[1].term);
    try testing.expectEqualStrings("N", book.package.metaValue("dtb:narrator").?);
    try testing.expectEqual(2, book.package.spine.len);
    try testing.expectEqual(null, book.package.spine[1]);

    var n = (try book.navigation(testing.allocator, null)).?;
    defer n.deinit();
    try testing.expectEqualStrings("d/s1.smil", n.toc[0].path.?);

    var s = try book.readSmil(testing.allocator, &book.package.items[book.package.spine[0].?], null);
    defer s.deinit();
    try testing.expectEqual(2_000_000, s.audioDurationUs());

    var text = try book.readContent(testing.allocator, book.package.findItem("t").?, null);
    defer text.deinit();
    try testing.expectEqualStrings("Three", text.title);
    try testing.expectEqualStrings("d/i.png", text.references[0].location.archive);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try text.writeText(testing.allocator, &out.writer);
    try testing.expectEqualStrings("Three\nOne\nText pic", out.written());
}

test "not a package" {
    var d: Diagnostic = .{};
    try testing.expectError(error.InvalidPublication, Package.parse(testing.allocator, "<html/>", "x.opf", .{}, &d));
    try testing.expectEqual(.daisy_package_invalid, d.code.?);
    try testing.expectError(error.InvalidPublication, Package.parse(testing.allocator, "<package/>", "x.opf", .{}, &d));
}

test "the manifest and spine are bounded" {
    const many = "<package><metadata/><manifest><item id='a' href='a'/><item id='b' href='b'/></manifest><spine/></package>";
    const long = "<package><metadata/><manifest/><spine><itemref/><itemref/></spine></package>";
    for ([_][]const u8{ many, long }) |opf| {
        try testing.expectError(error.LimitExceeded, Package.parse(testing.allocator, opf, "x.opf", .{ .max_package_entries = 1 }, null));
    }
}
