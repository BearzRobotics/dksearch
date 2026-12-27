// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
const std = @import("std");
const mem = std.mem;
const testing = std.testing;

const ebook = @import("../../root.zig");
const Publication = ebook.Publication;

const book =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!-- <not the root> -->
    \\<FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0" xmlns:l="http://www.w3.org/1999/xlink">
    \\ <description>
    \\  <title-info>
    \\   <genre>prose</genre>
    \\   <author><first-name>Ada</first-name><last-name>Lovelace</last-name></author>
    \\   <book-title>A &amp; B</book-title>
    \\   <annotation><p>About it.</p><p>More.</p></annotation>
    \\   <date value="1843-01-01">1843</date>
    \\   <coverpage><image l:href="#c.png"/></coverpage>
    \\   <lang>en</lang>
    \\   <translator><nickname>tr</nickname></translator>
    \\   <sequence name="Notes" number="2"/>
    \\  </title-info>
    \\  <document-info><id>doc-1</id></document-info>
    \\  <publish-info><publisher>Press</publisher></publish-info>
    \\ </description>
    \\ <body>
    \\  <title><p>A &amp; B</p></title>
    \\  <section id="one">
    \\   <title><p>One</p><p>More</p></title>
    \\   <p>Text<a l:href="#n1" type="note">[1]</a> and <emphasis>this</emphasis> &lt;x&gt;.</p>
    \\   <section><title><p>Inner</p></title><p><a l:href="#two">on</a></p></section>
    \\  </section>
    \\  <section id="two">
    \\   <title><p>Two</p></title>
    \\   <image l:href="#c.png" alt="a &quot;cat&quot;"/>
    \\   <poem><stanza><v>line</v></stanza></poem>
    \\   <empty-line/>
    \\   <table><tr><td colspan="2" align="right">cell</td></tr></table>
    \\  </section>
    \\ </body>
    \\ <body name="notes">
    \\  <title><p>Notes</p></title>
    \\  <section id="n1"><title><p>1</p></title><p>The note.</p></section>
    \\ </body>
    \\ <binary id="c.png" content-type="image/png">iVBO
    \\ Rw0KGgo</binary>
    \\</FictionBook>
;

fn resourceNamed(p: *const Publication, path: []const u8) u32 {
    for (p.resources, 0..) |r, i| if (mem.eql(u8, r.path, path)) return @intCast(i);
    unreachable;
}

test "a FictionBook: metadata, contents, notes, links and pictures" {
    const gpa = testing.allocator;
    try testing.expectEqual(.fb2, try ebook.detectFormat(gpa, book, .{}));
    var p = try Publication.open(gpa, book, .{}, null);
    defer p.deinit();

    const m = p.metadata;
    try testing.expectEqualStrings("A & B", m.titles[0]);
    try testing.expectEqualStrings("Ada Lovelace", m.contributors[0].name);
    try testing.expectEqualStrings("Lovelace, Ada", m.contributors[0].file_as);
    try testing.expectEqualStrings("trl", m.contributors[1].role);
    try testing.expectEqualStrings("About it.\nMore.", m.description);
    try testing.expectEqualStrings("1843-01-01", m.date);
    try testing.expectEqualStrings("Press", m.publisher);
    try testing.expectEqualStrings("doc-1", m.identifier);
    try testing.expectEqualStrings("Notes", m.series);
    try testing.expectEqualStrings("2", m.series_number);

    try testing.expectEqual(3, p.sections.len);
    try testing.expect(p.sections[0].linear and !p.sections[2].linear);
    // The body title, two chapters with one inside the first, and the notes.
    try testing.expectEqual(4, p.toc.len);
    try testing.expectEqualStrings("One More", p.toc[1].label);
    try testing.expectEqualStrings("Inner", p.toc[1].children[0].label);
    try testing.expectEqualStrings("Notes", p.toc[3].label);

    const picture = try p.read(gpa, p.cover.?, null);
    defer gpa.free(picture);
    try testing.expectEqualStrings("\x89PNG\r\n\x1a\n", picture);

    var first = try p.blocks(gpa, p.sections[0].document.?, null);
    defer first.deinit();
    try testing.expect(mem.indexOf(u8, first.text, "Text[1] and this <x>.") != null);
    var noterefs: usize = 0;
    for (first.blocks) |block| for (block.runs) |run| {
        if (!run.noteref) continue;
        noterefs += 1;
        const to = run.link.?.target;
        try testing.expectEqual(2, to.section.?);
        try testing.expectEqualStrings("n1", to.fragment);
    };
    try testing.expectEqual(1, noterefs);

    var notes = try p.blocks(gpa, p.sections[2].document.?, null);
    defer notes.deinit();
    try testing.expectEqual(1, notes.notes.len);

    const second = try p.read(gpa, p.sections[1].document.?, null);
    defer gpa.free(second);
    for ([_][]const u8{ "<img src=\"images/1.png\" alt=\"a &quot;cat&quot;\"/>", "class=\"stanza\"", "colspan=\"2\"", "text-align:right" }) |part| {
        try testing.expect(mem.indexOf(u8, second, part) != null);
    }
    try testing.expectEqual(resourceNamed(&p, "images/1.png"), p.cover.?);
}

test "a zipped FictionBook, and one in windows-1251" {
    const gpa = testing.allocator;
    const cyrillic = "<?xml version=\"1.0\" encoding=\"windows-1251\"?><FictionBook><description><title-info>" ++
        "<book-title>\xcc\xe8\xf0</book-title></title-info></description><body><section><p>\xec\xe8\xf0</p></section></body></FictionBook>";
    const file = try ebook.zip.testArchive(&.{.{ .name = "Book.FB2", .data = cyrillic }});
    defer gpa.free(file);
    var p = try Publication.open(gpa, file, .{}, null);
    defer p.deinit();
    try testing.expectEqual(.fb2, p.format);
    try testing.expectEqualStrings("\u{41c}\u{438}\u{440}", p.metadata.titles[0]);
    const body = try p.read(gpa, 0, null);
    defer gpa.free(body);
    try testing.expect(mem.indexOf(u8, body, "\u{43c}\u{438}\u{440}") != null);
}

test "damaged FictionBooks" {
    const gpa = testing.allocator;
    var d: ebook.Diagnostic = .{};
    try testing.expectError(error.InvalidPublication, Publication.open(gpa, "<FictionBook/>", .{}, &d));
    try testing.expectEqual(.fb2_invalid, d.code.?);
    try testing.expectError(error.MalformedDocument, Publication.open(gpa, "<FictionBook><body>", .{}, null));
    try testing.expectError(error.LimitExceeded, Publication.open(gpa, book, .{ .max_xml_bytes = 10 }, null));
    try testing.expectError(error.LimitExceeded, Publication.open(gpa, book, .{ .max_package_entries = 1 }, null));
    var p = try Publication.open(gpa, "<FictionBook><body><section><p>x</p></section></body><binary id='b' content-type='image/png'>!!!</binary></FictionBook>", .{}, null);
    defer p.deinit();
    try testing.expectError(error.CorruptEntry, p.read(gpa, @intCast(p.resources.len - 1), &d));
    try testing.expectEqual(.fb2_binary_invalid, d.code.?);
}

fn openAndFree(gpa: mem.Allocator, bytes: []const u8) !void {
    var p = try Publication.open(gpa, bytes, .{}, null);
    p.deinit();
}

test "a FictionBook under allocation failure and mutation" {
    try testing.checkAllAllocationFailures(testing.allocator, openAndFree, .{@as([]const u8, book)});
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    const copy = try testing.allocator.dupe(u8, book);
    defer testing.allocator.free(copy);
    var opened: usize = 0;
    var rejected: usize = 0;
    for (0..400) |_| {
        @memcpy(copy, book);
        for (0..random.uintLessThan(usize, 4) + 1) |_| copy[random.uintLessThan(usize, copy.len)] = random.int(u8);
        // Damage may make the book unreadable, but only in the ways a damaged
        // book can fail; any other error is a fault.
        var p = Publication.open(testing.allocator, copy, .{}, null) catch |err| switch (err) {
            error.MalformedDocument, error.InvalidPublication, error.Unsupported, error.UnsupportedVersion, error.LimitExceeded => {
                rejected += 1;
                continue;
            },
            else => return err,
        };
        defer p.deinit();
        opened += 1;
        for (p.resources, 0..) |r, i| {
            const bytes = p.read(testing.allocator, @intCast(i), null) catch |err| {
                // Only a picture can be damaged inside: text is made at `open`.
                try testing.expect(err == error.CorruptEntry and mem.startsWith(u8, r.media_type, "image/"));
                continue;
            };
            testing.allocator.free(bytes);
        }
        for (p.sections) |s| {
            // What is written must be readable.
            var blocks = try p.blocks(testing.allocator, s.document.?, null);
            blocks.deinit();
        }
    }
    // Both outcomes happen, so neither branch is dead.
    try testing.expect(opened > 20 and rejected > 0);
}

test "loose text in a section is kept" {
    var p = try Publication.open(testing.allocator, "<FictionBook><body><section><p>a</p>loose &amp; free</section></body></FictionBook>", .{}, null);
    defer p.deinit();
    var blocks = try p.blocks(testing.allocator, 0, null);
    defer blocks.deinit();
    try testing.expect(mem.indexOf(u8, blocks.text, "loose & free") != null);
}

test "an overlong body language is not copied into every document" {
    const gpa = testing.allocator;
    const long: [200]u8 = @splat('x');
    var buffer: [512]u8 = undefined;
    const bytes = try std.fmt.bufPrint(&buffer, "<FictionBook><body xml:lang='{s}'><section/><section/></body></FictionBook>", .{&long});
    var p = try Publication.open(gpa, bytes, .{}, null);
    defer p.deinit();
    const document = try p.read(gpa, 1, null);
    defer gpa.free(document);
    try testing.expect(mem.indexOf(u8, document, "xxxx") == null);
}

test "an empty id is no id" {
    const gpa = testing.allocator;
    var p = try Publication.open(gpa, "<FictionBook><body><section id=''><title><p>T</p></title><p id=''>x</p><image href='#b' id=''/></section></body><binary id='b' content-type='image/png'>iVBO</binary></FictionBook>", .{}, null);
    defer p.deinit();
    const text = try p.read(gpa, 0, null);
    defer gpa.free(text);
    try testing.expect(mem.indexOf(u8, text, "id=\"\"") == null);
    // The generated one is the only id on the section.
    try testing.expect(mem.indexOf(u8, text, "<section id=\"toc-1\">") != null);
    // Well-formed output, and the table of contents leads to the section.
    var blocks = try p.blocks(gpa, 0, null);
    defer blocks.deinit();
    try testing.expectEqualStrings("toc-1", p.toc[0].target.?.fragment);
    try testing.expect(blocks.anchor("toc-1") != null);
}

test "a prefixed FictionBook is read like an unprefixed one" {
    const gpa = testing.allocator;
    const bytes =
        \\<f:FictionBook xmlns:f="http://www.gribuser.ru/xml/fictionbook/2.0" xmlns:l="http://www.w3.org/1999/xlink">
        \\<f:description><f:title-info><f:book-title>Prefixed</f:book-title><f:lang>en</f:lang>
        \\<f:author><f:first-name>Ada</f:first-name><f:last-name>L</f:last-name></f:author>
        \\<f:coverpage><f:image l:href="#c"/></f:coverpage></f:title-info>
        \\<f:publish-info><f:publisher>Press</f:publisher></f:publish-info></f:description>
        \\<f:body><f:section><f:title><f:p>One</f:p></f:title><f:p>x</f:p></f:section></f:body>
        \\<f:binary id="c" content-type="image/png">iVBO</f:binary></f:FictionBook>
    ;
    var p = try Publication.open(gpa, bytes, .{}, null);
    defer p.deinit();
    try testing.expectEqualStrings("Prefixed", p.metadata.titles[0]);
    try testing.expectEqualStrings("en", p.metadata.languages[0]);
    try testing.expectEqualStrings("Ada L", p.metadata.contributors[0].name);
    try testing.expectEqualStrings("Press", p.metadata.publisher);
    try testing.expect(p.cover != null);
    try testing.expectEqual(1, p.toc.len);
    try testing.expectEqualStrings("One", p.toc[0].label);
}

test "a generated anchor never equals an id of the book" {
    const gpa = testing.allocator;
    // `toc-1` and `toc-2` are taken, in this document and in a later one.
    const bytes = "<FictionBook><body><section><p id='toc-1'>a</p><section><title><p>Inner</p></title><p>b</p></section></section>" ++
        "<section id='s'><title><p>T</p></title><p id='toc-2'>c</p></section></body></FictionBook>";
    var p = try Publication.open(gpa, bytes, .{}, null);
    defer p.deinit();
    try testing.expectEqual(2, p.toc.len);
    var blocks = try p.blocks(gpa, 0, null);
    defer blocks.deinit();
    const generated = p.toc[0].target.?.fragment;
    try testing.expect(!mem.eql(u8, generated, "toc-1"));
    try testing.expect(!mem.eql(u8, generated, "toc-2"));
    // It leads to the heading's section, not to the paragraph that has the other id.
    const para = blocks.anchor("toc-1").?;
    const found = blocks.anchor(generated).?;
    try testing.expect(found != para);
}
