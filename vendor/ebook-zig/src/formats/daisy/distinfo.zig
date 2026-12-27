// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! The distribution information file of a DAISY 3 book (ANSI/NISO Z39.86-2005
//! §11, distInfo-2005-1.dtd): which books are on a piece of media, which
//! media unit holds each SMIL file of a book that spans several, and the
//! message to show when another unit is wanted.
//!
//! The file is named `distInfo.dinf` and sits in the root of a media unit. It
//! is not part of a book's package, so it is read from bytes the caller finds.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("../../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("../../limits.zig").Limits;
const xmldoc = @import("../../xmldoc.zig");
const smil = @import("../../smil.zig");
const shown = @import("../../text.zig");

pub const namespace = "http://www.daisy.org/z3986/2005/distInfo/";
pub const file_name = "distInfo.dinf";

/// What a book has more of than a real one does.
const max_books = 1000;
const max_refs = 100_000;

/// A media unit as the standard writes it, `x:y`: the number of this unit and
/// the number of units in the distribution. Zero in both for what is not that.
pub const Unit = struct {
    number: u32 = 0,
    of: u32 = 0,

    pub fn valid(u: Unit) bool {
        return u.number != 0 and u.number <= u.of;
    }
};

/// `x:y`, both whole numbers of one or more digits; null for anything else.
pub fn parseUnit(text: []const u8) ?Unit {
    const s = mem.trim(u8, text, " \t\r\n");
    const colon = mem.indexOfScalar(u8, s, ':') orelse return null;
    const number = std.fmt.parseInt(u32, s[0..colon], 10) catch return null;
    const of = std.fmt.parseInt(u32, s[colon + 1 ..], 10) catch return null;
    if (s[0] == '+' or s[colon + 1] == '+') return null;
    return .{ .number = number, .of = of };
}

pub const Audio = struct {
    src: []const u8,
    begin_us: ?u64,
    end_us: ?u64,
};

/// The title or an author of a book, in text and optionally in sound or a
/// picture.
pub const Name = struct {
    lang: []const u8 = "",
    text: []const u8 = "",
    audio: ?Audio = null,
    /// "" for none.
    image: []const u8 = "",
};

/// A SMIL file of the book, and the unit it is on.
pub const SmilRef = struct {
    file: []const u8,
    unit: Unit,
};

/// What to tell the reader when this unit is wanted.
pub const ChangeMsg = struct {
    unit: Unit,
    lang: []const u8 = "",
    text: []const u8 = "",
    audio: ?Audio = null,
};

pub const Book = struct {
    /// The book's unique identifier: the `dc:Identifier` of its package.
    uid: []const u8,
    /// The URI of the book's package file.
    package: []const u8,
    /// The unit in hand, for a book on more than one; not valid otherwise.
    unit: Unit,
    title: Name,
    authors: []const Name,
    /// Which unit each SMIL file is on; empty when the book is on one unit.
    smil_refs: []const SmilRef,
    change_messages: []const ChangeMsg,

    /// The unit that holds a SMIL file, by the name the package gives it.
    pub fn unitOf(b: Book, file: []const u8) ?Unit {
        for (b.smil_refs) |r| if (mem.eql(u8, r.file, file)) return r.unit;
        return null;
    }

    /// The message for asking for a unit; the first of that unit.
    pub fn messageFor(b: Book, unit: Unit) ?ChangeMsg {
        for (b.change_messages) |m| if (m.unit.number == unit.number and m.unit.of == unit.of) return m;
        return null;
    }
};

/// A file of the distribution, and the unit it is on (`fileSet`).
pub const File = struct {
    file: []const u8,
    /// Not valid if the unit is not said.
    unit: Unit,
};

pub const DistInfo = struct {
    arena: std.heap.ArenaAllocator,
    books: []const Book,
    /// Every file of the distribution, if the optional list is there.
    files: []const File,

    pub fn deinit(d: *DistInfo) void {
        d.arena.deinit();
        d.* = undefined;
    }

    /// The book of this unique identifier.
    pub fn book(d: *const DistInfo, uid: []const u8) ?*const Book {
        for (d.books) |*b| if (mem.eql(u8, b.uid, uid)) return b;
        return null;
    }
};

pub fn parse(gpa: mem.Allocator, bytes: []const u8, path: []const u8, limits: Limits, diag: ?*Diagnostic) Error!DistInfo {
    var doc = try xmldoc.parse(gpa, bytes, path, limits, diag);
    defer doc.deinit();
    if (!mem.eql(u8, doc.root.name.local, "distInfo")) {
        Diagnostic.report(diag, .xml_malformed, path, null);
        return error.MalformedDocument;
    }
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var books: std.ArrayList(Book) = .empty;
    var files: std.ArrayList(File) = .empty;
    var budget: usize = max_refs;
    var it = doc.root.elements();
    while (it.next()) |child| {
        if (mem.eql(u8, child.name.local, "book")) {
            if (books.items.len >= max_books) continue;
            try books.append(a, try readBook(a, child, &budget));
        } else if (mem.eql(u8, child.name.local, "fileSet")) {
            var inside = child.elements();
            while (inside.next()) |f| {
                if (!mem.eql(u8, f.name.local, "file")) continue;
                if (budget == 0) break;
                budget -= 1;
                const ref = f.attr("fileRef") orelse continue;
                try files.append(a, .{
                    .file = try clean(a, ref),
                    .unit = parseUnit(f.attr("mediaRef") orelse "") orelse .{},
                });
            }
        }
    }
    return .{ .arena = arena, .books = books.items, .files = files.items };
}

fn clean(a: mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    return shown.clean(a, try a.dupe(u8, mem.trim(u8, text, " \t\r\n")), .one);
}

fn readBook(a: mem.Allocator, el: *const xmldoc.Element, budget: *usize) error{OutOfMemory}!Book {
    var book: Book = .{
        .uid = try clean(a, el.attr("uid") orelse ""),
        .package = try clean(a, el.attr("pkgRef") orelse ""),
        .unit = parseUnit(el.attr("media") orelse "") orelse .{},
        .title = .{},
        .authors = &.{},
        .smil_refs = &.{},
        .change_messages = &.{},
    };
    var authors: std.ArrayList(Name) = .empty;
    var refs: std.ArrayList(SmilRef) = .empty;
    var messages: std.ArrayList(ChangeMsg) = .empty;
    var it = el.elements();
    while (it.next()) |child| {
        const n = child.name.local;
        if (mem.eql(u8, n, "docTitle")) {
            book.title = try readName(a, child);
        } else if (mem.eql(u8, n, "docAuthor")) {
            if (budget.* == 0) continue;
            budget.* -= 1;
            try authors.append(a, try readName(a, child));
        } else if (mem.eql(u8, n, "distMap")) {
            var inside = child.elements();
            while (inside.next()) |ref| {
                if (!mem.eql(u8, ref.name.local, "smilRef")) continue;
                if (budget.* == 0) break;
                budget.* -= 1;
                const file = ref.attr("file") orelse continue;
                try refs.append(a, .{ .file = try clean(a, file), .unit = parseUnit(ref.attr("mediaRef") orelse "") orelse .{} });
            }
        } else if (mem.eql(u8, n, "changeMsg")) {
            if (budget.* == 0) continue;
            budget.* -= 1;
            const named = try readName(a, child);
            try messages.append(a, .{
                .unit = parseUnit(child.attr("mediaRef") orelse "") orelse .{},
                .lang = named.lang,
                .text = named.text,
                .audio = named.audio,
            });
        }
    }
    book.authors = authors.items;
    book.smil_refs = refs.items;
    book.change_messages = messages.items;
    return book;
}

/// The `text`, `audio` and `img` inside `docTitle`, `docAuthor` or
/// `changeMsg`.
fn readName(a: mem.Allocator, el: *const xmldoc.Element) error{OutOfMemory}!Name {
    var out: Name = .{ .lang = try clean(a, el.attrNs(xmldoc.xml_namespace, "lang") orelse "") };
    var it = el.elements();
    while (it.next()) |child| {
        if (mem.eql(u8, child.name.local, "text")) {
            out.text = try shown.clean(a, mem.trim(u8, try xmldoc.ownText(a, child), " \t\r\n"), .one);
        } else if (mem.eql(u8, child.name.local, "audio")) {
            out.audio = .{
                .src = try clean(a, child.attr("src") orelse continue),
                .begin_us = smil.parseClock(child.attr("clipBegin") orelse ""),
                .end_us = smil.parseClock(child.attr("clipEnd") orelse ""),
            };
        } else if (mem.eql(u8, child.name.local, "img")) {
            out.image = try clean(a, child.attr("src") orelse continue);
        }
    }
    return out;
}

const testing = std.testing;

const sample =
    \\<distInfo xmlns="http://www.daisy.org/z3986/2005/distInfo/" version="2005-1">
    \\ <book uid="urn:x:1" pkgRef="book.opf" media="1:3">
    \\  <docTitle><text>The Book</text><audio src="t.mp3" clipBegin="npt=0s" clipEnd="npt=2s"/><img src="t.png"/></docTitle>
    \\  <docAuthor xml:lang="en"><text>An Author</text></docAuthor><docAuthor><text>Another</text></docAuthor>
    \\  <distMap><smilRef file="a.smil" mediaRef="1:3"/><smilRef file="b.smil" mediaRef="2:3"/><smilRef file="c.smil" mediaRef="3:3"/><smilRef file="bad.smil" mediaRef="x"/><smilRef mediaRef="1:3"/></distMap>
    \\  <changeMsg mediaRef="2:3" xml:lang="en"><text>Insert disk 2</text><audio src="m2.mp3" clipBegin="0s" clipEnd="1s"/></changeMsg>
    \\  <changeMsg mediaRef="3:3"><audio src="m3.mp3" clipBegin="0s" clipEnd="1s"/></changeMsg>
    \\ </book>
    \\ <book uid="urn:x:2" pkgRef="two/book.opf"><docTitle><text>Two</text></docTitle></book>
    \\ <fileSet><file fileRef="distInfo.dinf" mediaRef="1:3"/><file fileRef="a.smil"/></fileSet>
    \\</distInfo>
;

test "units" {
    try testing.expectEqual(Unit{ .number = 2, .of = 3 }, parseUnit(" 2:3 ").?);
    try testing.expect(parseUnit("2") == null);
    try testing.expect(parseUnit("a:3") == null);
    try testing.expect(parseUnit("+2:3") == null);
    try testing.expect(parseUnit("2:") == null);
    try testing.expect(parseUnit("") == null);
    try testing.expect((Unit{ .number = 4, .of = 3 }).valid() == false);
    try testing.expect((Unit{ .number = 3, .of = 3 }).valid());
}

test "a distribution information file" {
    var d = try parse(testing.allocator, sample, "distInfo.dinf", .{}, null);
    defer d.deinit();
    try testing.expectEqual(2, d.books.len);
    const b = d.book("urn:x:1").?;
    try testing.expectEqualStrings("book.opf", b.package);
    try testing.expectEqual(Unit{ .number = 1, .of = 3 }, b.unit);
    try testing.expectEqualStrings("The Book", b.title.text);
    try testing.expectEqualStrings("t.mp3", b.title.audio.?.src);
    try testing.expectEqual(2_000_000, b.title.audio.?.end_us.?);
    try testing.expectEqualStrings("t.png", b.title.image);
    try testing.expectEqual(2, b.authors.len);
    try testing.expectEqualStrings("en", b.authors[0].lang);
    // One SMIL file has no unit and one no name.
    try testing.expectEqual(4, b.smil_refs.len);
    try testing.expectEqual(Unit{ .number = 2, .of = 3 }, b.unitOf("b.smil").?);
    try testing.expect(!b.unitOf("bad.smil").?.valid());
    try testing.expect(b.unitOf("zzz.smil") == null);
    const message = b.messageFor(.{ .number = 2, .of = 3 }).?;
    try testing.expectEqualStrings("Insert disk 2", message.text);
    try testing.expectEqualStrings("m2.mp3", message.audio.?.src);
    try testing.expectEqualStrings("", b.messageFor(.{ .number = 3, .of = 3 }).?.text);
    try testing.expect(b.messageFor(.{ .number = 1, .of = 3 }) == null);
    // A book on one unit says nothing of units.
    try testing.expect(!d.book("urn:x:2").?.unit.valid());
    try testing.expectEqual(2, d.files.len);
    try testing.expect(d.files[0].unit.valid());
    try testing.expect(!d.files[1].unit.valid());
}

test "distribution information: not the right file, and out of memory" {
    try testing.expectError(error.MalformedDocument, parse(testing.allocator, "<x/>", "d", .{}, null));
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: mem.Allocator) !void {
            var d = try parse(gpa, sample, "d", .{}, null);
            d.deinit();
        }
    }.run, .{});
}
