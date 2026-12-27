// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Portable bookmarks and highlights (Z39.86-2005 §9, bookmark-2005-1.dtd):
//! reading and writing the file a DAISY 3 player exports.
//!
//! The library keeps no bookmarks of its own. A position names a `par` or
//! `seq` of a SMIL file, with an offset in time or in characters.

const std = @import("std");
const mem = std.mem;
const Writer = std.Io.Writer;

const diagnostics = @import("../../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("../../limits.zig").Limits;
const xmldoc = @import("../../xmldoc.zig");
const smil = @import("../../smil.zig");
const shown = @import("../../text.zig");

pub const namespace = "http://www.daisy.org/z3986/2005/bookmark/";

pub const Position = struct {
    /// The id of the NCX entry that was current.
    ncx_ref: []const u8 = "",
    /// SMIL file and id, such as `ch1.smil#par7`.
    uri: []const u8,
    /// From the start of that SMIL element.
    time_offset_us: ?u64 = null,
    /// Characters from the start of the text it reads, white space collapsed.
    char_offset: ?u64 = null,
};

pub const Audio = struct { src: []const u8, begin_us: ?u64 = null, end_us: ?u64 = null };

pub const Note = struct { text: []const u8 = "", audio: ?Audio = null };

pub const Bookmark = struct { label: []const u8 = "", lang: []const u8 = "", at: Position, note: ?Note = null };

pub const Highlight = struct { label: []const u8 = "", start: Position, end: Position, note: ?Note = null };

pub const Mark = union(enum) { bookmark: Bookmark, highlight: Highlight };

pub const Set = struct {
    title: []const u8 = "",
    title_audio: ?Audio = null,
    /// The book's unique identifier.
    uid: []const u8,
    /// Where the reader left off.
    last: ?Position = null,
    marks: []const Mark = &.{},
};

pub const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    set: Set,

    pub fn deinit(p: *Parsed) void {
        p.arena.deinit();
        p.* = undefined;
    }
};

/// A mark without a SMIL reference points nowhere and is left out.
pub fn parse(gpa: mem.Allocator, bytes: []const u8, path: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Parsed {
    var doc = try xmldoc.parse(gpa, bytes, path, limits, diag);
    defer doc.deinit();
    if (!mem.eql(u8, doc.root.name.local, "bookmarkSet")) {
        Diagnostic.report(diag, .xml_malformed, path, null);
        return error.MalformedDocument;
    }
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var set: Set = .{ .uid = "" };
    var marks: std.ArrayList(Mark) = .empty;
    var it = doc.root.elements();
    while (it.next()) |el| {
        const name = el.name.local;
        if (mem.eql(u8, name, "title")) {
            const title = try noteOf(a, el);
            set.title = title.text;
            set.title_audio = title.audio;
        } else if (mem.eql(u8, name, "uid")) {
            set.uid = try textOf(a, el, .one);
        } else if (mem.eql(u8, name, "lastmark")) {
            set.last = try positionOf(a, el);
        } else if (mem.eql(u8, name, "bookmark")) {
            if (marks.items.len >= limits.max_references) continue;
            try marks.append(a, .{ .bookmark = .{
                .label = try shown.clean(a, try a.dupe(u8, el.attr("label") orelse ""), .one),
                .lang = try shown.clean(a, try a.dupe(u8, el.attrNs(xmldoc.xml_namespace, "lang") orelse ""), .one),
                .at = try positionOf(a, el) orelse continue,
                .note = if (child(el, "note")) |n| try noteOf(a, n) else null,
            } });
        } else if (mem.eql(u8, name, "hilite")) {
            if (marks.items.len >= limits.max_references) continue;
            const start = child(el, "hiliteStart") orelse continue;
            const end = child(el, "hiliteEnd") orelse continue;
            try marks.append(a, .{ .highlight = .{
                .label = try shown.clean(a, try a.dupe(u8, el.attr("label") orelse ""), .one),
                .start = try positionOf(a, start) orelse continue,
                .end = try positionOf(a, end) orelse continue,
                .note = if (child(el, "note")) |n| try noteOf(a, n) else null,
            } });
        }
    }
    set.marks = marks.items;
    return .{ .arena = arena, .set = set };
}

fn child(el: *const xmldoc.Element, name: []const u8) ?*const xmldoc.Element {
    var it = el.elements();
    while (it.next()) |c| if (mem.eql(u8, c.name.local, name)) return c;
    return null;
}

fn textOf(a: mem.Allocator, el: *const xmldoc.Element, lines: anytype) error{OutOfMemory}![]const u8 {
    return shown.clean(a, mem.trim(u8, try xmldoc.ownText(a, el), " \t\r\n"), lines);
}

fn positionOf(a: mem.Allocator, el: *const xmldoc.Element) error{OutOfMemory}!?Position {
    const uri = child(el, "URI") orelse return null;
    var out: Position = .{ .uri = try textOf(a, uri, .one) };
    if (out.uri.len == 0) return null;
    if (child(el, "ncxRef")) |c| out.ncx_ref = try textOf(a, c, .one);
    if (child(el, "timeOffset")) |c| out.time_offset_us = smil.parseClock(try textOf(a, c, .one));
    if (child(el, "charOffset")) |c| out.char_offset = std.fmt.parseInt(u64, try textOf(a, c, .one), 10) catch null;
    return out;
}

/// A `note` or `title`: text, audio or both.
fn noteOf(a: mem.Allocator, el: *const xmldoc.Element) error{OutOfMemory}!Note {
    var out: Note = .{};
    if (child(el, "text")) |t| out.text = try textOf(a, t, .many);
    if (child(el, "audio")) |c| if (c.attr("src")) |src| {
        out.audio = .{
            .src = try a.dupe(u8, src),
            .begin_us = smil.parseClock(c.attr("clipBegin") orelse ""),
            .end_us = smil.parseClock(c.attr("clipEnd") orelse ""),
        };
    };
    return out;
}

/// Writes `set` as a bookmark file.
pub fn write(w: *Writer, set: Set) Writer.Error!void {
    try w.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
        "<!DOCTYPE bookmarkSet PUBLIC \"-//NISO//DTD bookmark 2005-1//EN\" \"http://www.daisy.org/z3986/2005/bookmark-2005-1.dtd\">\n" ++
        "<bookmarkSet xmlns=\"" ++ namespace ++ "\">\n<title>");
    try element(w, "text", set.title);
    if (set.title_audio) |a| try audio(w, a);
    try w.writeAll("</title>\n");
    try element(w, "uid", set.uid);
    if (set.last) |p| {
        try w.writeAll("\n<lastmark>");
        try position(w, p);
        try w.writeAll("</lastmark>");
    }
    for (set.marks) |mark| switch (mark) {
        .bookmark => |b| {
            try w.writeAll("\n<bookmark");
            try attribute(w, "label", b.label);
            try attribute(w, "xml:lang", b.lang);
            try w.writeByte('>');
            try position(w, b.at);
            if (b.note) |n| try note(w, n);
            try w.writeAll("</bookmark>");
        },
        .highlight => |h| {
            try w.writeAll("\n<hilite");
            try attribute(w, "label", h.label);
            try w.writeAll("><hiliteStart>");
            try position(w, h.start);
            try w.writeAll("</hiliteStart><hiliteEnd>");
            try position(w, h.end);
            try w.writeAll("</hiliteEnd>");
            if (h.note) |n| try note(w, n);
            try w.writeAll("</hilite>");
        },
    };
    try w.writeAll("\n</bookmarkSet>\n");
}

fn position(w: *Writer, p: Position) Writer.Error!void {
    try element(w, "ncxRef", p.ncx_ref);
    try element(w, "URI", p.uri);
    // The DTD wants one offset or the other.
    if (p.time_offset_us != null or p.char_offset == null) {
        try w.writeAll("<timeOffset>");
        try clock(w, p.time_offset_us orelse 0);
        try w.writeAll("</timeOffset>");
    }
    if (p.char_offset) |c| try w.print("<charOffset>{d}</charOffset>", .{c});
}

fn note(w: *Writer, n: Note) Writer.Error!void {
    try w.writeAll("<note>");
    if (n.text.len != 0) try element(w, "text", n.text);
    if (n.audio) |a| try audio(w, a);
    try w.writeAll("</note>");
}

fn audio(w: *Writer, a: Audio) Writer.Error!void {
    try w.writeAll("<audio");
    try attribute(w, "src", a.src);
    if (a.begin_us) |t| {
        try w.writeAll(" clipBegin=\"");
        try clock(w, t);
        try w.writeByte('"');
    }
    if (a.end_us) |t| {
        try w.writeAll(" clipEnd=\"");
        try clock(w, t);
        try w.writeByte('"');
    }
    try w.writeAll("/>");
}

/// A SMIL timecount in seconds.
fn clock(w: *Writer, us: u64) Writer.Error!void {
    try w.print("{d}.{d:0>6}s", .{ us / 1_000_000, us % 1_000_000 });
}

fn element(w: *Writer, name: []const u8, text: []const u8) Writer.Error!void {
    try w.print("<{s}>", .{name});
    try escape(w, text);
    try w.print("</{s}>", .{name});
}

/// Left out when empty.
fn attribute(w: *Writer, name: []const u8, value: []const u8) Writer.Error!void {
    if (value.len == 0) return;
    try w.print(" {s}=\"", .{name});
    try escape(w, value);
    try w.writeByte('"');
}

/// Characters XML 1.0 cannot hold, and bytes that are not UTF-8, are dropped.
fn escape(w: *Writer, text: []const u8) Writer.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            i += 1;
            continue;
        };
        if (i + n > text.len) {
            i += 1;
            continue;
        }
        const bytes = text[i..][0..n];
        const cp = std.unicode.utf8Decode(bytes) catch {
            i += 1;
            continue;
        };
        i += n;
        switch (cp) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            '\r' => try w.writeAll("&#13;"),
            '\t', '\n' => try w.writeAll(bytes),
            0xfffe, 0xffff => {},
            else => if (cp >= 0x20) try w.writeAll(bytes),
        }
    }
}

test "bookmarks survive writing and reading" {
    const set: Set = .{
        .title = "T & <co>",
        .uid = "book-1",
        .last = .{ .ncx_ref = "n1", .uri = "a.smil#p1", .time_offset_us = 3_500_000 },
        .marks = &.{
            .{ .bookmark = .{ .label = "\"here\"", .lang = "en", .at = .{ .uri = "a.smil#p2", .char_offset = 12 }, .note = .{ .text = "two\nlines\x01\xff" } } },
            .{ .highlight = .{ .start = .{ .uri = "a.smil#p3" }, .end = .{ .uri = "a.smil#p4", .time_offset_us = 1, .char_offset = 4 }, .note = .{ .audio = .{ .src = "n.mp3", .begin_us = 0 } } } },
        },
    };
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer, set);
    var p = try parse(std.testing.allocator, out.written(), "b.bmk", .{}, null);
    defer p.deinit();
    try std.testing.expectEqualStrings(set.title, p.set.title);
    try std.testing.expectEqualStrings("book-1", p.set.uid);
    try std.testing.expectEqual(3_500_000, p.set.last.?.time_offset_us.?);
    const first = p.set.marks[0].bookmark;
    try std.testing.expectEqualStrings("\"here\"", first.label);
    try std.testing.expectEqual(12, first.at.char_offset.?);
    try std.testing.expect(first.at.time_offset_us == null);
    try std.testing.expectEqualStrings("two\nlines", first.note.?.text);
    const second = p.set.marks[1].highlight;
    // The DTD requires an offset, so a start of 0 is written.
    try std.testing.expectEqual(0, second.start.time_offset_us.?);
    try std.testing.expectEqual(1, second.end.time_offset_us.?);
    try std.testing.expectEqualStrings("n.mp3", second.note.?.audio.?.src);
}

test "bookmarks: wrong root and out of memory" {
    try std.testing.expectError(error.MalformedDocument, parse(std.testing.allocator, "<x/>", "b", .{}, null));
    const file = "<bookmarkSet><title><text>t</text></title><uid>u</uid><bookmark label='l'><URI>a#b</URI><note><text>n</text></note></bookmark><hilite/></bookmarkSet>";
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: mem.Allocator) !void {
            var p = try parse(gpa, file, "b", .{}, null);
            p.deinit();
        }
    }.run, .{});
}

test "a cut-off character loses only itself, and languages are cleaned" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer, .{ .uid = "\xf0ab" });
    try std.testing.expect(mem.indexOf(u8, out.written(), "<uid>ab</uid>") != null);
    var p = try parse(std.testing.allocator, "<bookmarkSet><bookmark xml:lang='e&#x9b;n'><URI>a#b</URI></bookmark></bookmarkSet>", "b", .{}, null);
    defer p.deinit();
    try std.testing.expect(mem.indexOfScalar(u8, p.set.marks[0].bookmark.lang, 0x9b) == null);
}
