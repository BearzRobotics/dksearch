// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
const std = @import("std");
const testing = std.testing;

const Diagnostic = @import("diagnostics.zig").Diagnostic;
const Publication = @import("publication.zig").Publication;
const zip = @import("zip.zig");
const tar = @import("tar.zig");
const daisy3 = @import("formats/daisy/daisy3.zig");
const kf8 = @import("formats/mobi/kf8.zig");

const container = "<container xmlns='urn:oasis:names:tc:opendocument:xmlns:container'><rootfiles><rootfile full-path='p.opf' media-type='application/oebps-package+xml'/></rootfiles></container>";
const opf =
    \\<package xmlns="http://www.idpf.org/2007/opf" xmlns:opf="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="u">
    \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    \\ <dc:identifier id="u">urn:x</dc:identifier><dc:title>T</dc:title><dc:language>en</dc:language>
    \\ <dc:creator id="c">A B</dc:creator><meta refines="#c" property="role">aut</meta>
    \\ <dc:contributor opf:role="ill" opf:file-as="D, C">C D</dc:contributor>
    \\ <meta property="schema:accessMode">textual</meta>
    \\</metadata><manifest>
    \\ <item id="n" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    \\ <item id="a" href="a.xhtml" media-type="application/xhtml+xml" media-overlay="o"/>
    \\ <item id="o" href="a.smil" media-type="application/smil+xml"/>
    \\ <item id="r" href="http://example.com/x.mp3" media-type="audio/mpeg"/>
    \\</manifest><spine><itemref idref="a"/><itemref idref="missing" linear="no"/></spine>
    \\<guide><reference type="text" title="Start" href="a.xhtml#s"/></guide>
    \\<collection role="index"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Idx</dc:title></metadata><link href="a.xhtml#x"/><link href="gone.xhtml"/></collection></package>
;
const nav_doc =
    \\<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><body>
    \\<nav epub:type="toc"><ol><li><a href="a.xhtml#one">One</a><ol><li><a href="gone.xhtml">Gone</a></li></ol></li></ol></nav>
    \\</body></html>
;

fn epubFile(nav_bytes: []const u8) ![]u8 {
    return zip.testArchive(&.{
        .{ .name = "mimetype", .data = "application/epub+zip" },
        .{ .name = "META-INF/container.xml", .data = container },
        .{ .name = "p.opf", .data = opf },
        .{ .name = "nav.xhtml", .data = nav_bytes },
        .{ .name = "a.xhtml", .data = "<html xmlns='http://www.w3.org/1999/xhtml'/>" },
        .{ .name = "a.smil", .data = "<smil/>" },
    });
}

test "EPUB" {
    const file = try epubFile(nav_doc);
    defer testing.allocator.free(file);
    var p = try Publication.open(testing.allocator, file, .{}, null);
    defer p.deinit();
    try testing.expectEqual(.epub, p.format);
    try testing.expectEqual(1, p.collections.len);
    try testing.expectEqualStrings("index", p.collections[0].role);
    try testing.expectEqualStrings("Idx", p.collections[0].title);
    // The link that leads out of the book is left out.
    try testing.expectEqual(1, p.collections[0].targets.len);
    try testing.expectEqualStrings("x", p.collections[0].targets[0].fragment);
    try testing.expectEqualStrings("T", p.metadata.titles[0]);
    try testing.expectEqualStrings("urn:x", p.metadata.identifier);
    try testing.expectEqualStrings("aut", p.metadata.contributors[0].role);
    try testing.expectEqualStrings("D, C", p.metadata.contributors[1].file_as);
    try testing.expect(!p.metadata.contributors[1].creator);
    try testing.expectEqualStrings("textual", p.metadata.accessibility[0].value);
    try testing.expect(!p.resources[3].local);
    try testing.expectEqual(2, p.sections.len);
    try testing.expectEqual(1, p.sections[0].document.?);
    try testing.expectEqual(2, p.sections[0].overlay.?);
    try testing.expect(p.sections[1].document == null and !p.sections[1].linear);
    try testing.expectEqualStrings("one", p.toc[0].target.?.fragment);
    try testing.expectEqual(0, p.toc[0].target.?.section.?);
    try testing.expect(p.toc[0].children[0].target == null);
    try testing.expectEqualStrings("Start", p.landmarks[0].label);
    try testing.expectEqualStrings("s", p.landmarks[0].target.?.fragment);
    try testing.expect(p.problem == null);
    const bytes = try p.read(testing.allocator, 2, null);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("<smil/>", bytes);
    try testing.expectError(error.EntryNotFound, p.read(testing.allocator, 3, null));
    try testing.expectError(error.EntryNotFound, p.read(testing.allocator, 99, null));
}

test "a broken table of contents does not fail open" {
    const file = try epubFile("<html");
    defer testing.allocator.free(file);
    var p = try Publication.open(testing.allocator, file, .{}, null);
    defer p.deinit();
    try testing.expectEqual(0, p.toc.len);
    try testing.expect(p.problem.?.code != null);
    try testing.expectEqual(2, p.sections.len);
}

fn daisyFile() ![]u8 {
    return zip.testArchive(&.{
        .{ .name = "b/ncc.html", .data =
        \\<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Fallback</title>
        \\<meta name="dc:title" content="Talking"/><meta name="dc:creator" content="A"/><meta name="ncc:narrator" content="N"/></head><body>
        \\<h1><a href="1.smil#a">One</a></h1><h2><a href="1.smil#b">One A</a></h2><span class="page-normal"><a href="2.smil#p">1</a></span>
        \\<h1><a href="2.smil#c">Two</a></h1><h3><a href="gone.smil#d">Deep</a></h3></body></html>
        },
        .{ .name = "b/1.smil", .data = "<smil><body><seq><par><text src='Text.html#a'/></par></seq></body></smil>" },
        .{ .name = "b/2.smil", .data = "<smil><body><seq><par><text src='ncc.html#c'/></par></seq></body></smil>" },
        .{ .name = "b/text.html", .data = "<html/>" },
    });
}

test "DAISY 2.02" {
    const file = try daisyFile();
    defer testing.allocator.free(file);
    var p = try Publication.open(testing.allocator, file, .{}, null);
    defer p.deinit();
    try testing.expectEqual(.daisy_2_02, p.format);
    try testing.expectEqualStrings("Talking", p.metadata.titles[0]);
    try testing.expectEqualStrings("nrt", p.metadata.contributors[1].role);
    try testing.expectEqual(2, p.sections.len);
    try testing.expectEqualStrings("b/text.html", p.resources[p.sections[0].document.?].path);
    try testing.expect(p.sections[1].document == null);
    try testing.expectEqual(2, p.toc.len);
    try testing.expectEqualStrings("One A", p.toc[0].children[0].label);
    try testing.expect(p.toc[1].children[0].target == null);
    try testing.expectEqual(1, p.page_list[0].target.?.section.?);
}

test "DAISY 3" {
    const file = try daisy3.testBook();
    defer testing.allocator.free(file);
    var p = try Publication.open(testing.allocator, file, .{}, null);
    defer p.deinit();
    try testing.expectEqual(.daisy_3, p.format);
    try testing.expectEqualStrings("Three", p.metadata.titles[0]);
    try testing.expectEqualStrings("id-3", p.metadata.identifier);
    try testing.expectEqual(2_000_000, p.metadata.duration_us.?);
    try testing.expectEqual(2, p.sections.len);
    try testing.expectEqualStrings("d/t.xml", p.resources[p.sections[0].document.?].path);
    try testing.expectEqualStrings("d/s1.smil", p.resources[p.sections[0].overlay.?].path);
    try testing.expectEqual(0, p.toc[0].target.?.section.?);
    try testing.checkAllAllocationFailures(testing.allocator, openAndClose, .{file});
}

test "an unzipped book, ignoring links out of it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "d");
    for (daisy3.test_files) |f| try tmp.dir.writeFile(io, .{ .sub_path = f.name, .data = f.data });
    try tmp.dir.symLink(io, "/etc/hostname", "d/outside", .{});

    var p = try Publication.openDirectory(testing.allocator, io, tmp.dir, .{}, null);
    defer p.deinit();
    try testing.expectEqual(.daisy_3, p.format);
    try testing.expectEqualStrings("Three", p.metadata.titles[0]);
    const archive = &p.source.daisy3.archive;
    try testing.expectEqual(daisy3.test_files.len, archive.entries.len);
    try testing.expect(archive.find("d/outside") == null);
    const audio = try p.read(testing.allocator, 3, null);
    defer testing.allocator.free(audio);
    try testing.expectEqualStrings("ID3", audio);

    // A file that changed size since it was listed is refused.
    try tmp.dir.writeFile(io, .{ .sub_path = "d/a.mp3", .data = "ID3ID3" });
    try testing.expectError(error.CorruptEntry, p.read(testing.allocator, 3, null));
    try testing.expectError(error.LimitExceeded, Publication.openDirectory(testing.allocator, io, tmp.dir, .{ .max_archive_entries = 2 }, null));
}

test "AZW3" {
    const file = try kf8.testBook(testing.allocator);
    defer testing.allocator.free(file);
    var p = try Publication.open(testing.allocator, file, .{}, null);
    defer p.deinit();
    try testing.expectEqual(.azw3, p.format);
    try testing.expect(p.problem == null);
    try testing.expectEqual(1, p.sections.len);
    try testing.expectEqualStrings("Chapter", p.toc[0].label);
    try testing.expectEqualStrings("aid-1", p.toc[0].target.?.fragment);
    const wanted = [_][]const u8{ "part0000.xhtml", "flow0001.css", "images/1", "fonts/2" };
    for (wanted, p.resources, 0..) |name, r, i| {
        try testing.expectEqualStrings(name, r.path);
        const bytes = try p.read(testing.allocator, @intCast(i), null);
        testing.allocator.free(bytes);
    }
    try testing.checkAllAllocationFailures(testing.allocator, openAndClose, .{file});
}

test "other input" {
    var d: Diagnostic = .{};
    const file = try zip.testArchive(&.{.{ .name = "x", .data = "x" }});
    defer testing.allocator.free(file);
    try testing.expectError(error.Unsupported, Publication.open(testing.allocator, file, .{}, &d));
    try testing.expectEqual(.format_unsupported, d.code.?);
    try testing.expectError(error.Unsupported, Publication.open(testing.allocator, "text", .{}, &d));
    try testing.expectError(error.InvalidArchive, Publication.open(testing.allocator, "PK\x03\x04", .{}, &d));
}

fn openAndClose(gpa: std.mem.Allocator, file: []const u8) !void {
    var p = try Publication.open(gpa, file, .{}, null);
    p.deinit();
}

test "every allocation failure is clean" {
    const epub = try epubFile(nav_doc);
    defer testing.allocator.free(epub);
    try testing.checkAllAllocationFailures(testing.allocator, openAndClose, .{epub});
    const talking = try daisyFile();
    defer testing.allocator.free(talking);
    try testing.checkAllAllocationFailures(testing.allocator, openAndClose, .{talking});
}

test "reading again does not use up the unpacking limit" {
    const epub_file = try epubFile(nav_doc);
    defer testing.allocator.free(epub_file);
    const daisy_file = try daisyFile();
    defer testing.allocator.free(daisy_file);
    for ([_][]const u8{ epub_file, daisy_file }) |file| {
        // Enough to open; far less than the reads below add up to.
        var p = try Publication.open(testing.allocator, file, .{ .max_inflated_bytes = 8192 }, null);
        defer p.deinit();
        var total: usize = 0;
        while (total < 10 * 8192) {
            const bytes = try p.read(testing.allocator, 0, null);
            defer testing.allocator.free(bytes);
            try testing.expect(bytes.len != 0);
            total += bytes.len;
        }
    }
    // Opening itself is still bounded.
    try testing.expectError(error.LimitExceeded, Publication.open(testing.allocator, epub_file, .{ .max_inflated_bytes = 64 }, null));
}

test "a timeline cannot unpack without bound" {
    const overlay = "<smil xmlns='http://www.w3.org/ns/SMIL'><body/><!--" ++ @as([8192]u8, @splat('x')) ++ "--></smil>";
    const file = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = "application/epub+zip" },
        .{ .name = "META-INF/container.xml", .data = container },
        .{ .name = "p.opf", .data = opf },
        .{ .name = "nav.xhtml", .data = nav_doc },
        .{ .name = "a.xhtml", .data = "<html xmlns='http://www.w3.org/1999/xhtml'/>" },
        .{ .name = "a.smil", .data = overlay },
    });
    defer testing.allocator.free(file);
    var p = try Publication.open(testing.allocator, file, .{ .max_inflated_bytes = 6000 }, null);
    defer p.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(error.LimitExceeded, @import("playback.zig").Timeline.build(testing.allocator, &p, &diag));
}

fn readMany(p: *Publication, expected: []const ?[]const u8, failed: *std.atomic.Value(bool)) void {
    for (0..200) |_| {
        for (expected, 0..) |want, i| {
            const bytes = p.read(testing.allocator, @intCast(i), null) catch {
                if (want != null) failed.store(true, .monotonic);
                continue;
            };
            defer testing.allocator.free(bytes);
            if (want == null or !std.mem.eql(u8, want.?, bytes)) failed.store(true, .monotonic);
        }
    }
}

test "several threads may read one publication" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    // Names that are only found by ignoring Unicode normalization or case.
    const package = "<package xmlns='http://www.idpf.org/2007/opf' version='3.0'><metadata/><manifest>" ++
        "<item id='n' href='nav.xhtml' media-type='application/xhtml+xml' properties='nav'/>" ++
        "<item id='e' href='caf%C3%A9.css' media-type='text/css'/>" ++
        "<item id='g' href='gone%C3%A9.css' media-type='text/css'/></manifest><spine><itemref idref='n'/></spine></package>";
    const epub_file = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = "application/epub+zip" },
        .{ .name = "META-INF/container.xml", .data = container },
        .{ .name = "p.opf", .data = package },
        .{ .name = "nav.xhtml", .data = nav_doc },
        .{ .name = "cafe\u{301}.css", .data = "p {}" },
    });
    defer testing.allocator.free(epub_file);
    const daisy_file = try daisyFile();
    defer testing.allocator.free(daisy_file);

    for ([_][]const u8{ epub_file, daisy_file }) |file| {
        var p = try Publication.open(testing.allocator, file, .{}, null);
        defer p.deinit();
        const expected = try testing.allocator.alloc(?[]const u8, p.resources.len);
        @memset(expected, null);
        defer {
            for (expected) |e| if (e) |bytes| testing.allocator.free(bytes);
            testing.allocator.free(expected);
        }
        for (expected, 0..) |*e, i| e.* = p.read(testing.allocator, @intCast(i), null) catch null;
        // The expectations are known, not whatever `read` gave: names that
        // normalization or case reach must be found, names it cannot must not.
        if (file.ptr == epub_file.ptr) {
            try testing.expectEqualStrings(nav_doc, expected[0].?);
            try testing.expectEqualStrings("p {}", expected[1].?);
            try testing.expect(expected[2] == null);
        } else {
            try testing.expect(expected.len > 0 and expected[0] != null);
        }

        var failed: std.atomic.Value(bool) = .init(false);
        var threads: [4]std.Thread = undefined;
        for (&threads) |*t| t.* = try std.Thread.spawn(.{}, readMany, .{ &p, expected, &failed });
        for (threads) |t| t.join();
        try testing.expect(!failed.load(.monotonic));
    }
}

test "no control characters reach shown strings" {
    // DEL and C1 are legal in XML, so a book can carry them to a terminal.
    const package = "<package xmlns='http://www.idpf.org/2007/opf' version='3.0' unique-identifier='u'>" ++
        "<metadata xmlns:dc='http://purl.org/dc/elements/1.1/'><dc:identifier id='u'>a&#x9b;b</dc:identifier>" ++
        "<dc:title>T&#x9d;0;x&#x7f;\ny</dc:title><dc:description>one&#10;two&#x9b;</dc:description></metadata><manifest>" ++
        "<item id='n' href='nav.xhtml' media-type='application/xhtml+xml' properties='nav'/></manifest><spine><itemref idref='n'/></spine></package>";
    const navigation = "<html xmlns='http://www.w3.org/1999/xhtml' xmlns:epub='http://www.idpf.org/2007/ops'><body>" ++
        "<nav epub:type='toc'><ol><li><a href='nav.xhtml'>L&#x9b;31m</a></li></ol></nav></body></html>";
    const file = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = "application/epub+zip" },
        .{ .name = "META-INF/container.xml", .data = container },
        .{ .name = "p.opf", .data = package },
        .{ .name = "nav.xhtml", .data = navigation },
    });
    defer testing.allocator.free(file);
    var p = try Publication.open(testing.allocator, file, .{}, null);
    defer p.deinit();
    try testing.expectEqualStrings("ab", p.metadata.identifier);
    try testing.expectEqualStrings("T0;x y", p.metadata.titles[0]);
    try testing.expectEqualStrings("one\ntwo", p.metadata.description);
    try testing.expectEqualStrings("L31m", p.toc[0].label);

    var diag: Diagnostic = .{};
    Diagnostic.report(&diag, .zip_entry_not_found, "a\x1b[2Jb\xff", null);
    try testing.expectEqualStrings("a?[2Jb?", diag.resource());
}

test "references resolve and covers are found" {
    const package = "<package xmlns='http://www.idpf.org/2007/opf' version='3.0'><metadata><meta name='cover' content='c'/></metadata><manifest>" ++
        "<item id='n' href='t/nav.xhtml' media-type='application/xhtml+xml' properties='nav'/>" ++
        "<item id='c' href='i/Cover%201.png' media-type='image/png'/></manifest><spine><itemref idref='n'/></spine></package>";
    const file = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = "application/epub+zip" },
        .{ .name = "META-INF/container.xml", .data = container },
        .{ .name = "p.opf", .data = package },
        .{ .name = "t/nav.xhtml", .data = nav_doc },
        .{ .name = "i/Cover 1.png", .data = "x" },
    });
    defer testing.allocator.free(file);
    var p = try Publication.open(testing.allocator, file, .{}, null);
    defer p.deinit();
    try testing.expectEqual(1, p.cover.?);
    try testing.expectEqual(1, p.resolve(0, "../i/Cover%201.png").?.resource);
    try testing.expectEqual(1, p.resolve(0, "../I/cover%201.PNG").?.resource);
    const self = p.resolve(0, "#top").?;
    try testing.expectEqualStrings("top", self.fragment);
    try testing.expectEqual(0, self.section.?);
    for ([_][]const u8{ "http://x/y", "data:,x", "gone", "../../..", "" }) |href| try testing.expectEqual(null, p.resolve(0, href));
    try testing.expectEqual(null, p.resolve(99, "#a"));
    const long: [20000]u8 = @splat('a');
    try testing.expectEqual(null, p.resolve(0, &long));
}

const link_package = "<package xmlns='http://www.idpf.org/2007/opf' version='3.0'><metadata/><manifest>" ++
    "<item id='n' href='nav.xhtml' media-type='application/xhtml+xml' properties='nav'/>" ++
    "<item id='c' href='c.xhtml' media-type='application/xhtml+xml'/>" ++
    "<item id='e' href='caf%C3%A9.xhtml' media-type='application/xhtml+xml'/></manifest><spine><itemref idref='c'/></spine>" ++
    "<guide><reference type='text' title='Start' href=' c.xhtml#%C3%A9 '/></guide></package>";

fn linkEpub(nav_bytes: []const u8) ![]u8 {
    return zip.testArchive(&.{
        .{ .name = "mimetype", .data = "application/epub+zip" },
        .{ .name = "META-INF/container.xml", .data = container },
        .{ .name = "p.opf", .data = link_package },
        .{ .name = "nav.xhtml", .data = nav_bytes },
        .{ .name = "c.xhtml", .data = "<html xmlns='http://www.w3.org/1999/xhtml'/>" },
        .{ .name = "caf\u{e9}.xhtml", .data = "<html xmlns='http://www.w3.org/1999/xhtml'/>" },
    });
}

test "navigation links: bare fragments, escapes, spellings and entities" {
    const navigation =
        \\<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><body>
        \\<nav epub:type="toc"><ol>
        \\<li><a href="#toc">Contents&nbsp;page</a></li>
        \\<li><a href="c.xhtml#%C3%A9t%C3%A9">Escaped</a></li>
        \\<li><a href="c.xhtml#a%zz">Not an escape</a></li>
        \\<li><a href="cafe%CC%81.xhtml">Decomposed</a></li>
        \\<li><a href="caf%C3%A9.xhtml">Precomposed</a></li>
        \\<li><a href="C.xhtml">Other case</a></li>
        \\<li><a href="c.xhtml#a&#x85;b">Control in id</a></li>
        \\</ol></nav>
        \\<nav epub:type="landmarks"><ol><li><a epub:type="toc" href="#toc">Contents</a></li></ol></nav>
        \\</body></html>
    ;
    const file = try linkEpub(navigation);
    defer testing.allocator.free(file);
    var p = try Publication.open(testing.allocator, file, .{}, null);
    defer p.deinit();
    try testing.expect(p.problem == null);
    try testing.expectEqual(7, p.toc.len);
    try testing.expectEqualStrings("Contents\u{a0}page", p.toc[0].label);
    try testing.expectEqual(0, p.toc[0].target.?.resource);
    try testing.expectEqualStrings("toc", p.toc[0].target.?.fragment);
    try testing.expectEqual(1, p.toc[1].target.?.resource);
    try testing.expectEqualStrings("\u{e9}t\u{e9}", p.toc[1].target.?.fragment);
    try testing.expectEqualStrings("a%zz", p.toc[2].target.?.fragment);
    // Both spellings of the name reach the one file.
    try testing.expectEqual(2, p.toc[3].target.?.resource);
    try testing.expectEqual(2, p.toc[4].target.?.resource);
    try testing.expectEqual(1, p.toc[5].target.?.resource);
    // Fragments are not cleaned of control characters: they must equal the id.
    try testing.expectEqualStrings("a\u{85}b", p.toc[6].target.?.fragment);
    try testing.expectEqual(1, p.landmarks.len);
    try testing.expectEqual(0, p.landmarks[0].target.?.resource);
    try testing.expectEqualStrings("toc", p.landmarks[0].target.?.fragment);

    // `resolve` accepts the same spellings and gives the fragment as written.
    try testing.expectEqual(2, p.resolve(1, "cafe%CC%81.xhtml").?.resource);
    try testing.expectEqual(1, p.resolve(2, "C.xhtml#%C3%A9").?.resource);
    try testing.expectEqualStrings("%C3%A9", p.resolve(2, "C.xhtml#%C3%A9").?.fragment);
}

test "the EPUB 2 guide is trimmed and its fragments decoded" {
    const file = try linkEpub("<html xmlns='http://www.w3.org/1999/xhtml' xmlns:epub='http://www.idpf.org/2007/ops'><body><nav epub:type='toc'><ol><li><a href='c.xhtml'>C</a></li></ol></nav></body></html>");
    defer testing.allocator.free(file);
    var p = try Publication.open(testing.allocator, file, .{}, null);
    defer p.deinit();
    try testing.expectEqual(1, p.landmarks.len);
    try testing.expectEqual(1, p.landmarks[0].target.?.resource);
    try testing.expectEqualStrings("\u{e9}", p.landmarks[0].target.?.fragment);
}

test "a tar comic whose first member is named PK is still a tar" {
    const gpa = testing.allocator;
    const bytes = try tar.testArchive(gpa, &.{.{ .name = "PK1.png", .data = "x" }});
    defer gpa.free(bytes);
    try testing.expect(std.mem.startsWith(u8, bytes, "PK"));
    var p = try Publication.open(gpa, bytes, .{}, null);
    defer p.deinit();
    try testing.expectEqual(@import("detect.zig").Format.cbt, p.format);
    try testing.expectEqual(@as(usize, 1), p.sections.len);
}
