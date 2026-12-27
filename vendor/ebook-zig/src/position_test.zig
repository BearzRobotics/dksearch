// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
const std = @import("std");
const mem = std.mem;
const testing = std.testing;

const ebook = @import("root.zig");
const Publication = ebook.Publication;
const position = ebook.position;

/// A FictionBook with one section, and so one document, per string.
fn book(gpa: mem.Allocator, sections: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "<FictionBook xmlns=\"http://www.gribuser.ru/xml/fictionbook/2.0\"><description><title-info><book-title>t</book-title></title-info></description><body>");
    for (sections) |s| try out.print(gpa, "<section>{s}</section>", .{s});
    try out.appendSlice(gpa, "</body></FictionBook>");
    return out.toOwnedSlice(gpa);
}

const Opened = struct {
    bytes: []u8,
    p: Publication,

    fn init(sections: []const []const u8) !Opened {
        const bytes = try book(testing.allocator, sections);
        errdefer testing.allocator.free(bytes);
        return .{ .bytes = bytes, .p = try Publication.open(testing.allocator, bytes, .{}, null) };
    }

    fn deinit(o: *Opened) void {
        o.p.deinit();
        testing.allocator.free(o.bytes);
    }

    /// The point `skip` bytes into the first `words` of section `section`,
    /// saved and read back.
    fn point(o: *Opened, section: usize, words: []const u8, skip: usize, lean: position.Lean) !position.Point {
        const gpa = testing.allocator;
        const resource = o.p.sections[section].document.?;
        var doc = try o.p.blocks(gpa, resource, null);
        defer doc.deinit();
        const offset: u32 = @intCast(mem.indexOf(u8, doc.text, words).? + skip);
        var made = try position.capture(gpa, &o.p, resource, &doc, offset, lean);
        defer made.deinit(gpa);
        const saved = try made.encode(gpa);
        defer gpa.free(saved);
        try testing.expect(mem.indexOfAny(u8, saved, " \n\t") == null);
        return position.Point.parse(gpa, saved);
    }

    /// Resolves, and checks the quality and the text that follows (or, for a
    /// `.backward` point, precedes) the place.
    fn expect(o: *Opened, at: position.Point, quality: position.Quality, text: []const u8) !void {
        const gpa = testing.allocator;
        const found = (try position.resolve(gpa, &o.p, at)).?;
        try testing.expectEqual(quality, found.quality);
        var doc = try o.p.blocks(gpa, found.resource, null);
        defer doc.deinit();
        if (at.lean == .forward) {
            try testing.expectStringStartsWith(doc.text[found.offset..], text);
        } else try testing.expectStringEndsWith(doc.text[0..found.offset], text);
        try testing.expectEqual(o.p.section_of[found.resource], found.section);
    }
};

const first = "<p>Alpha begins the story of a very long journey north.</p><p>Nobody expected the weather to turn so quickly.</p>";
const second = "<p>Бета продолжает рассказ о долгом пути на север.</p><p>The same words appear here. The same words appear here.</p>";

test "a point is found again where it was made" {
    var o: Opened = try .init(&.{ first, second });
    defer o.deinit();

    var a = try o.point(0, "weather", 0, .forward);
    defer a.deinit(testing.allocator);
    try o.expect(a, .exact, "weather to turn");

    var end = try o.point(0, "journey", "journey".len, .backward);
    defer end.deinit(testing.allocator);
    try o.expect(end, .exact, "very long journey");

    var cyrillic = try o.point(1, "рассказ", 0, .forward);
    defer cyrillic.deinit(testing.allocator);
    try o.expect(cyrillic, .exact, "рассказ о долгом");

    // Of two alike, the one at the saved place.
    var repeated = try o.point(1, "here. The same", "here. ".len, .forward);
    defer repeated.deinit(testing.allocator);
    try o.expect(repeated, .exact, "The same words appear here.");
}

test "a point survives changes to the text and to the documents" {
    var o: Opened = try .init(&.{ first, second });
    defer o.deinit();
    var a = try o.point(0, "weather", 0, .forward);
    defer a.deinit(testing.allocator);

    // Moved to another document, spaced and hyphenated differently.
    var moved: Opened = try .init(&.{ "<p>A new preface.</p>", second, "<p>Alpha begins the story of a very long journey north.</p>\n<p>Nobody   expected the wea\u{ad}ther\tto turn so quickly.</p>" });
    defer moved.deinit();
    try moved.expect(a, .exact, "wea\u{ad}ther");

    // The words before were changed: what follows still leads there.
    var edited: Opened = try .init(&.{"<p>Everything else is new, but weather to turn so quickly.</p>"});
    defer edited.deinit();
    try edited.expect(a, .partial, "weather to turn");

    // Nothing is left: the same fraction of the way, and on a character.
    var gone: Opened = try .init(&.{"<p>Совсем другой текст без единого общего слова.</p>"});
    defer gone.deinit();
    const found = (try position.resolve(testing.allocator, &gone.p, a)).?;
    try testing.expectEqual(.approximate, found.quality);
    var doc = try gone.p.blocks(testing.allocator, found.resource, null);
    defer doc.deinit();
    try testing.expect(found.offset <= doc.text.len);
    try testing.expect(std.unicode.utf8ValidateSlice(doc.text[found.offset..]));
}

test "a comic position is kept by the page's name" {
    const gpa = testing.allocator;
    const before = try ebook.zip.testArchive(&.{ .{ .name = "02.jpg", .data = "b" }, .{ .name = "03.jpg", .data = "c" } });
    defer gpa.free(before);
    var p = try Publication.open(gpa, before, .{}, null);
    defer p.deinit();
    const resource = p.sections[1].document.?;
    var doc = try p.blocks(gpa, resource, null);
    defer doc.deinit();
    var at = try position.capture(gpa, &p, resource, &doc, 0, .forward);
    defer at.deinit(gpa);
    try testing.expectEqualStrings("03.jpg", at.path);

    // A page was added in front.
    const after = try ebook.zip.testArchive(&.{ .{ .name = "01.jpg", .data = "a" }, .{ .name = "02.jpg", .data = "b" }, .{ .name = "03.jpg", .data = "c" } });
    defer gpa.free(after);
    var longer = try Publication.open(gpa, after, .{}, null);
    defer longer.deinit();
    const found = (try position.resolve(gpa, &longer, at)).?;
    try testing.expectEqual(.exact, found.quality);
    try testing.expectEqual(2, found.section.?);
}

test "saved positions that are damaged" {
    const gpa = testing.allocator;
    for ([_][]const u8{ "", "ebz2;r=1;o=1;n=1", "ebz1", "ebz1;r=x;o=1;n=1", "ebz1;r=1;o=1", "ebz1;r=1;o=1;n=1;a=%", "ebz1;r=1;o=1;n=1;a=%zz", "ebz1;r=1;o=1;n=1;a=%FF" }) |bad| {
        try testing.expectError(error.InvalidPosition, position.Point.parse(gpa, bad));
    }
    // Unknown fields are ignored, and numbers that make no sense are survived.
    var odd = try position.Point.parse(gpa, "ebz1;r=4000000000;o=4000000000;n=0;z=later;nonsense;p=%00");
    defer odd.deinit(gpa);
    var o: Opened = try .init(&.{first});
    defer o.deinit();
    try testing.expectEqual(.approximate, (try position.resolve(gpa, &o.p, odd)).?.quality);

    // Random changes parse or fail cleanly, and what parses resolves.
    var good = try o.point(0, "weather", 0, .forward);
    defer good.deinit(gpa);
    const saved = try good.encode(gpa);
    defer gpa.free(saved);
    var random: std.Random.DefaultPrng = .init(1);
    const r = random.random();
    for (0..2000) |_| {
        const copy = try gpa.dupe(u8, saved);
        defer gpa.free(copy);
        for (0..r.intRangeAtMost(usize, 1, 4)) |_| copy[r.uintLessThan(usize, copy.len)] = r.int(u8);
        var at = position.Point.parse(gpa, copy) catch continue;
        defer at.deinit(gpa);
        const found = (try position.resolve(gpa, &o.p, at)).?;
        var doc = try o.p.blocks(gpa, found.resource, null);
        defer doc.deinit();
        try testing.expect(found.offset <= doc.text.len);
    }
}

test "positions under allocation failure" {
    var o: Opened = try .init(&.{ first, second });
    defer o.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: mem.Allocator, p: *Publication) !void {
            const resource = p.sections[1].document.?;
            var doc = try p.blocks(gpa, resource, null);
            defer doc.deinit();
            var made = try position.capture(gpa, p, resource, &doc, 10, .forward);
            defer made.deinit(gpa);
            const saved = try made.encode(gpa);
            defer gpa.free(saved);
            var at = try position.Point.parse(gpa, saved);
            defer at.deinit(gpa);
            _ = try position.resolve(gpa, p, at);
        }
    }.run, .{&o.p});
}

test "a quote goes to another copy and comes back to the same words" {
    const gpa = testing.allocator;
    var a: Opened = try .init(&.{ "<p>Nothing here.</p>", "<p>It was the best of times, it was the worst of times, it was the age of wisdom.</p>" });
    defer a.deinit();
    const resource = a.p.sections[1].document.?;
    var doc = try a.p.blocks(gpa, resource, null);
    defer doc.deinit();
    const start: u32 = @intCast(mem.indexOf(u8, doc.text, "the worst").?);
    const length: u32 = "the worst of times".len;
    var q = try position.quote(gpa, &doc, start, start + length);
    defer q.deinit(gpa);
    try testing.expectEqualStrings("the worst of times", q.exact);
    try testing.expect(mem.endsWith(u8, q.prefix, "it was "));

    const found = (try position.fromQuote(gpa, &a.p, "", q)).?;
    try testing.expectEqual(resource, found.start.resource);
    try testing.expectEqualStrings("the worst of times", doc.text[found.start.offset..found.end.offset]);

    // Another reader's spacing, and no context at all.
    const loose = (try position.fromQuote(gpa, &a.p, "no such path", .{ .prefix = "", .exact = "age  of\nwisdom", .suffix = "" })).?;
    try testing.expectEqualStrings("age of wisdom", doc.text[loose.start.offset..loose.end.offset]);

    try testing.expect(try position.fromQuote(gpa, &a.p, "", .{ .prefix = "", .exact = "the age of reason", .suffix = "" }) == null);
    try testing.expect(try position.fromQuote(gpa, &a.p, "", .{ .prefix = "", .exact = " ", .suffix = "" }) == null);
    try testing.expectError(error.InvalidPosition, position.fromQuote(gpa, &a.p, "", .{ .prefix = "", .exact = "\xff", .suffix = "" }));
}

fn quoted(gpa: mem.Allocator, p: *Publication) !void {
    var doc = try p.blocks(gpa, p.sections[0].document.?, null);
    defer doc.deinit();
    var q = try position.quote(gpa, &doc, 2, 9);
    defer q.deinit(gpa);
    _ = try position.fromQuote(gpa, p, "", q) orelse return error.TestExpectedResult;
}

test "quotes survive allocation failure" {
    var a: Opened = try .init(&.{"<p>Some words to quote from, and some more after them.</p>"});
    defer a.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, quoted, .{&a.p});
}

/// An EPUB with one document `d0.xhtml`, `d1.xhtml`... per string, all in the
/// reading order.
fn epub(gpa: mem.Allocator, bodies: []const []const u8) ![]u8 {
    var opf: std.ArrayList(u8) = .empty;
    defer opf.deinit(gpa);
    try opf.appendSlice(gpa, "<package xmlns='http://www.idpf.org/2007/opf' version='3.0'><metadata/><manifest>");
    for (0..bodies.len) |i| try opf.print(gpa, "<item id='d{d}' href='d{d}.xhtml' media-type='application/xhtml+xml'/>", .{ i, i });
    try opf.appendSlice(gpa, "</manifest><spine>");
    for (0..bodies.len) |i| try opf.print(gpa, "<itemref idref='d{d}'/>", .{i});
    try opf.appendSlice(gpa, "</spine></package>");

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var specs: std.ArrayList(ebook.zip.TestZip.Spec) = .empty;
    defer specs.deinit(gpa);
    try specs.append(gpa, .{ .name = "mimetype", .data = "application/epub+zip" });
    try specs.append(gpa, .{ .name = "META-INF/container.xml", .data = "<container xmlns='urn:oasis:names:tc:opendocument:xmlns:container'><rootfiles><rootfile full-path='p.opf' media-type='application/oebps-package+xml'/></rootfiles></container>" });
    try specs.append(gpa, .{ .name = "p.opf", .data = opf.items });
    var docs: std.ArrayList([]u8) = .empty;
    defer {
        for (docs.items) |d| gpa.free(d);
        docs.deinit(gpa);
    }
    for (bodies, 0..) |body, i| {
        const name = try std.fmt.allocPrint(gpa, "d{d}.xhtml", .{i});
        try names.append(gpa, name);
        const data = try std.fmt.allocPrint(gpa, "<html xmlns='http://www.w3.org/1999/xhtml'><head><title>T</title></head><body>{s}</body></html>", .{body});
        try docs.append(gpa, data);
        try specs.append(gpa, .{ .name = name, .data = data });
    }
    return ebook.zip.testArchive(specs.items);
}

const Epub = struct {
    bytes: []u8,
    p: Publication,

    fn init(bodies: []const []const u8) !Epub {
        const bytes = try epub(testing.allocator, bodies);
        errdefer testing.allocator.free(bytes);
        return .{ .bytes = bytes, .p = try Publication.open(testing.allocator, bytes, .{}, null) };
    }

    fn deinit(e: *Epub) void {
        e.p.deinit();
        testing.allocator.free(e.bytes);
    }

    /// The point at `offset` of document `resource`.
    fn capture(e: *Epub, resource: u32, offset: usize, lean: position.Lean) !position.Point {
        var doc = try e.p.blocks(testing.allocator, resource, null);
        defer doc.deinit();
        return position.capture(testing.allocator, &e.p, resource, &doc, @intCast(offset), lean);
    }
};

test "an EPUB position is found at the start and the end of a document, and in either lean" {
    const gpa = testing.allocator;
    var e: Epub = try .init(&.{ "<p>Alpha begins the story of a very long journey north.</p>", "<p>Second document with words of its own.</p>" });
    defer e.deinit();
    var doc = try e.p.blocks(gpa, 1, null);
    defer doc.deinit();

    // At 0 nothing is before it; at the end nothing is after it.
    var start = try e.capture(1, 0, .forward);
    defer start.deinit(gpa);
    try testing.expectEqualStrings("", start.before);
    try testing.expect(start.after.len != 0);
    const at_start = (try position.resolve(gpa, &e.p, start)).?;
    try testing.expectEqual(position.Quality.exact, at_start.quality);
    try testing.expectEqual(1, at_start.resource);
    try testing.expectEqual(0, at_start.offset);

    var end = try e.capture(1, doc.text.len, .backward);
    defer end.deinit(gpa);
    try testing.expectEqualStrings("", end.after);
    const at_end = (try position.resolve(gpa, &e.p, end)).?;
    try testing.expectEqual(position.Quality.exact, at_end.quality);
    try testing.expectEqual(doc.text.len, at_end.offset);

    // Past the end is the end.
    var past = try e.capture(1, doc.text.len + 100, .forward);
    defer past.deinit(gpa);
    try testing.expectEqual(doc.text.len, past.offset);
    try testing.expectEqual(doc.text.len, (try position.resolve(gpa, &e.p, past)).?.offset);

    // A point with nothing around it is the document itself, by its name.
    var bare = start;
    bare.before = "";
    bare.after = "";
    const named = (try position.resolve(gpa, &e.p, bare)).?;
    try testing.expectEqual(1, named.resource);
    try testing.expectEqual(position.Quality.exact, named.quality);
}

test "a point that leans back is found by what is before it alone" {
    const gpa = testing.allocator;
    var old: Epub = try .init(&.{"<p>Alpha begins the story of a very long journey north. Nobody expected the weather to turn.</p>"});
    defer old.deinit();
    var doc = try old.p.blocks(gpa, 0, null);
    defer doc.deinit();
    const place = mem.indexOf(u8, doc.text, " north").?;
    var back = try old.capture(0, place, .backward);
    defer back.deinit(gpa);
    var forth = try old.capture(0, place + 1, .forward);
    defer forth.deinit(gpa);

    // What comes after was rewritten.
    var edited: Epub = try .init(&.{"<p>Alpha begins the story of a very long journey north. Then, quite unlike before, it rained.</p>"});
    defer edited.deinit();
    var changed = try edited.p.blocks(gpa, 0, null);
    defer changed.deinit();
    const want = mem.indexOf(u8, changed.text, " north").?;

    const partial = (try position.resolve(gpa, &edited.p, back)).?;
    try testing.expectEqual(position.Quality.partial, partial.quality);
    // Held to the text before: the place is just after "journey".
    try testing.expectEqual(want, partial.offset);
    try testing.expectEqual(position.Lean.backward, back.lean);

    // A forward point leans to what follows, which is gone, so the text before
    // is what is left: also partial, and held to the text before.
    const other = (try position.resolve(gpa, &edited.p, forth)).?;
    try testing.expectEqual(position.Quality.partial, other.quality);
    try testing.expectEqual(want, other.offset);

    // What is before was rewritten instead: a forward point finds what follows.
    var before_edited: Epub = try .init(&.{"<p>Something else entirely, and north. Nobody expected the weather to turn.</p>"});
    defer before_edited.deinit();
    var third = try before_edited.p.blocks(gpa, 0, null);
    defer third.deinit();
    const forward = (try position.resolve(gpa, &before_edited.p, forth)).?;
    try testing.expectEqual(position.Quality.partial, forward.quality);
    try testing.expectEqual(mem.indexOf(u8, third.text, "north.").?, forward.offset);
}

test "a point is found among documents that were reordered, by name" {
    const gpa = testing.allocator;
    const x = "<p>The words of the first document are plain and all its own.</p>";
    const y = "<p>The words of the second document are quite different from those.</p>";
    var old: Epub = try .init(&.{ x, y });
    defer old.deinit();
    var at = try old.capture(1, 12, .forward);
    defer at.deinit(gpa);
    var swapped: Epub = try .init(&.{ y, "<p>Inserted.</p>", x });
    defer swapped.deinit();
    const found = (try position.resolve(gpa, &swapped.p, at)).?;
    try testing.expectEqual(position.Quality.exact, found.quality);
    try testing.expectEqual(0, found.resource);
    try testing.expectEqual(0, found.section.?);
}

test "a position keeps paths with ; = % spaces and non-ASCII" {
    const gpa = testing.allocator;
    for ([_][]const u8{ "OEBPS/a;b=c.xhtml", "100%/x.xhtml", "a%3Bb.xhtml", "my book/Ünï cödé 章.xhtml", "=;=;;", "%", "a b\tc\n", "" }) |path| {
        const point: position.Point = .{ .path = path, .resource = 7, .offset = 3, .length = 99, .lean = .backward, .before = "a;b=c%d é", .after = "x y;z=%41" };
        const saved = try point.encode(gpa);
        defer gpa.free(saved);
        // One field each: the separators of the saved form appear only as such.
        try testing.expectEqual(7, mem.count(u8, saved, ";"));
        try testing.expectEqual(7, mem.count(u8, saved, "="));
        try testing.expect(mem.indexOfAny(u8, saved, " \t\n") == null);
        var back = try position.Point.parse(gpa, saved);
        defer back.deinit(gpa);
        try testing.expectEqualStrings(point.path, back.path);
        try testing.expectEqualStrings(point.before, back.before);
        try testing.expectEqualStrings(point.after, back.after);
        try testing.expectEqual(point.lean, back.lean);
        try testing.expectEqual(point.offset, back.offset);
        try testing.expectEqual(point.length, back.length);
        try testing.expectEqual(point.resource, back.resource);
    }
}

test "positions and quotes inside a character" {
    const gpa = testing.allocator;
    var o: Opened = try .init(&.{"<p>Voilà le café, où l'été est très chaud et agréable.</p>"});
    defer o.deinit();
    const resource = o.p.sections[0].document.?;
    var doc = try o.p.blocks(gpa, resource, null);
    defer doc.deinit();
    const whole = mem.indexOf(u8, doc.text, "é").?;
    const inside: u32 = @intCast(whole + 1);
    try testing.expect(doc.text[inside] & 0xc0 == 0x80);

    // The character is whole on one side, whichever way the point leans.
    for ([_]position.Lean{ .forward, .backward }) |lean| {
        var made = try position.capture(gpa, &o.p, resource, &doc, inside, lean);
        defer made.deinit(gpa);
        try testing.expect(std.unicode.utf8ValidateSlice(made.before));
        try testing.expect(std.unicode.utf8ValidateSlice(made.after));
        try testing.expect(mem.endsWith(u8, made.before, "café"));
        try testing.expect(mem.startsWith(u8, made.after, ",où"));
    }

    // Offsets inside a character move back to its first byte.
    const cases = [_]struct { u32, u32, []const u8 }{
        .{ inside, inside, "" },
        .{ inside, inside + 5, "é, o" },
        .{ inside - 5, inside, " caf" },
    };
    for (cases) |c| {
        var q = try position.quote(gpa, &doc, c[0], c[1]);
        defer q.deinit(gpa);
        try testing.expect(std.unicode.utf8ValidateSlice(q.prefix));
        try testing.expect(std.unicode.utf8ValidateSlice(q.exact));
        try testing.expect(std.unicode.utf8ValidateSlice(q.suffix));
        try testing.expectEqualStrings(c[2], q.exact);
    }
    var empty = try position.quote(gpa, &doc, inside, inside);
    defer empty.deinit(gpa);
    try testing.expect(mem.endsWith(u8, empty.prefix, "caf"));
    try testing.expect(mem.startsWith(u8, empty.suffix, "é"));
}

test "a quote of repeated text is told apart by its context" {
    const gpa = testing.allocator;
    var a: Opened = try .init(&.{"<p>He said no. She said no. They all said no, again and again.</p>"});
    defer a.deinit();
    var doc = try a.p.blocks(gpa, a.p.sections[0].document.?, null);
    defer doc.deinit();
    // The second "said no".
    const again: u32 = @intCast(mem.indexOf(u8, doc.text, "She said no").? + "She ".len);
    const said: u32 = "said no".len;
    var q = try position.quote(gpa, &doc, again, again + said);
    defer q.deinit(gpa);
    const found = (try position.fromQuote(gpa, &a.p, "", q)).?;
    try testing.expectEqual(again, found.start.offset);
    try testing.expectEqual(again + said, found.end.offset);
    try testing.expectEqual(position.Quality.exact, found.start.quality);
    try testing.expectEqual(position.Quality.exact, found.end.quality);

    // Without context, the first.
    const first_one = (try position.fromQuote(gpa, &a.p, "", .{ .prefix = "", .exact = "said no", .suffix = "" })).?;
    try testing.expectEqual(mem.indexOf(u8, doc.text, "said no").?, first_one.start.offset);
}

test "a quote whose words are not in the book is not found" {
    const gpa = testing.allocator;
    var a: Opened = try .init(&.{"<p>The quick brown fox jumps over the lazy dog and runs away.</p>"});
    defer a.deinit();
    // Both sides of the context are there, the words between are not.
    try testing.expect(try position.fromQuote(gpa, &a.p, "", .{ .prefix = "The quick brown ", .exact = "ELEPHANT TRAMPLES", .suffix = " the lazy dog and" }) == null);
    // Only the text before is there.
    try testing.expect(try position.fromQuote(gpa, &a.p, "", .{ .prefix = "The quick brown ", .exact = "ELEPHANT", .suffix = " is nowhere" }) == null);
    // Only the text after is there.
    try testing.expect(try position.fromQuote(gpa, &a.p, "", .{ .prefix = "nothing like it ", .exact = "ELEPHANT", .suffix = " the lazy dog and" }) == null);
    // The words are there but the text after was changed: they are still found.
    const found = (try position.fromQuote(gpa, &a.p, "", .{ .prefix = "The quick brown fox ", .exact = "jumps over", .suffix = " the sleepy cat" })).?;
    var doc = try a.p.blocks(gpa, a.p.sections[0].document.?, null);
    defer doc.deinit();
    try testing.expectEqualStrings("jumps over", doc.text[found.start.offset..found.end.offset]);
    try testing.expectEqual(position.Quality.partial, found.end.quality);
}

fn resolveAll(p: *Publication, point: position.Point, expected: u32, failures: *std.atomic.Value(u32)) void {
    for (0..40) |_| {
        const found = position.resolve(testing.allocator, p, point) catch {
            _ = failures.fetchAdd(1, .monotonic);
            return;
        } orelse {
            _ = failures.fetchAdd(1, .monotonic);
            return;
        };
        if (found.quality != .exact or found.offset != expected) _ = failures.fetchAdd(1, .monotonic);
    }
}

test "resolve may run in several threads at once" {
    const gpa = testing.allocator;
    var e: Epub = try .init(&.{ "<p>Alpha begins the story of a very long journey north.</p>", "<p>Nobody expected the weather to turn so quickly.</p>", "<p>Third document, with the words that are looked for.</p>" });
    defer e.deinit();
    var doc = try e.p.blocks(gpa, 2, null);
    defer doc.deinit();
    const offset: u32 = @intCast(mem.indexOf(u8, doc.text, "that are").?);
    var point = try e.capture(2, offset, .forward);
    defer point.deinit(gpa);
    // Move the home to one that does not hold it, so that all are searched.
    var moved = point;
    moved.path = "elsewhere.xhtml";
    moved.resource = 0;
    var failures: std.atomic.Value(u32) = .init(0);
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, resolveAll, .{ &e.p, moved, offset, &failures });
    for (threads) |t| t.join();
    try testing.expectEqual(0, failures.load(.monotonic));
}

test "a search reads no more than its limits" {
    const gpa = testing.allocator;
    const target = "<p>Unique words that only the last document has.</p>";
    var e: Epub = try .init(&.{ "<p>First document.</p>", "<p>Second document.</p>", "<p>Third document.</p>", target });
    defer e.deinit();
    var doc = try e.p.blocks(gpa, 3, null);
    defer doc.deinit();
    var point = try e.capture(3, 6, .forward);
    defer point.deinit(gpa);
    // Saved with the first document as its home, so the others come after.
    var moved = point;
    moved.path = "d0.xhtml";
    moved.resource = 0;

    const all = (try position.resolveWithin(gpa, &e.p, moved, .{})).?;
    try testing.expectEqual(position.Quality.exact, all.quality);
    try testing.expectEqual(3, all.resource);

    // Three documents are read: the home and the two after it.
    const few = (try position.resolveWithin(gpa, &e.p, moved, .{ .documents = 3 })).?;
    try testing.expectEqual(position.Quality.approximate, few.quality);
    const enough = (try position.resolveWithin(gpa, &e.p, moved, .{ .documents = 4 })).?;
    try testing.expectEqual(position.Quality.exact, enough.quality);

    // The text read is counted: the first two documents are over the limit.
    const short = (try position.resolveWithin(gpa, &e.p, moved, .{ .searched = 20 })).?;
    try testing.expectEqual(position.Quality.approximate, short.quality);
    const long = (try position.resolveWithin(gpa, &e.p, moved, .{ .searched = 1000 })).?;
    try testing.expectEqual(position.Quality.exact, long.quality);
}

test "the nearest of several equal places is chosen" {
    const gpa = testing.allocator;
    // The words repeat so that the 32 characters on each side are the same
    // all along: only the saved offset tells the places apart.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "<p>");
    for (0..200) |_| try body.appendSlice(gpa, "abc ");
    try body.appendSlice(gpa, "</p>");
    var e: Epub = try .init(&.{body.items});
    defer e.deinit();
    for ([_]usize{ 4 * 60, 4 * 100, 4 * 140, 4 * 190, 4 * 30 }) |want| {
        var point = try e.capture(0, want, .forward);
        defer point.deinit(gpa);
        const found = (try position.resolve(gpa, &e.p, point)).?;
        try testing.expectEqual(position.Quality.exact, found.quality);
        try testing.expectEqual(want, found.offset);
    }
}
