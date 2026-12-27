//! Reading an e-book in the browser (`/doc/<id>/read`, ADR 0098), one part of its reading order a page. The page is
//! written here from the book's blocks: nothing of the book's own markup, styles or scripts reaches the browser, and
//! works without scripts.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const dk = @import("dksearch");
const html = @import("html.zig");

const Publication = dk.ebooks.lib.Publication;
const Blocks = dk.ebooks.lib.blocks.Blocks;
const Node = std.meta.Elem(@FieldType(Publication, "toc"));

pub const Picture = struct { bytes: []const u8, content_type: []const u8 };

/// Only pictures a browser draws without running anything, told by their first bytes rather than by what the book says.
pub fn pictureType(bytes: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n")) return "image/png";
    if (std.mem.startsWith(u8, bytes, "\xff\xd8\xff")) return "image/jpeg";
    if (std.mem.startsWith(u8, bytes, "GIF8")) return "image/gif";
    if (bytes.len > 12 and std.mem.startsWith(u8, bytes, "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return "image/webp";
    return null;
}

/// Resource `r` of the book, if it is a picture.
pub fn picture(arena: Allocator, book: *Publication, r: u32) Allocator.Error!?Picture {
    const bytes = book.read(arena, r, null) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return .{ .bytes = bytes, .content_type = pictureType(bytes) orelse return null };
}

fn contents(w: *Writer, base: []const u8, nodes: []const Node, depth: u8) Writer.Error!void {
    if (nodes.len == 0 or depth > 6) return;
    try w.writeAll("<ul>");
    for (nodes) |n| {
        try w.writeAll("<li>");
        const to = if (n.target) |t| t.section else null;
        if (to) |s| {
            try w.print("<a href=\"{s}?s={d}", .{ base, s });
            if (n.target.?.fragment.len > 0) {
                try w.writeAll("#a-");
                try html.writeEscaped(w, n.target.?.fragment);
            }
            try w.writeAll("\">");
        }
        try html.writeEscaped(w, n.label);
        if (to != null) try w.writeAll("</a>");
        try contents(w, base, n.children, depth + 1);
        try w.writeAll("</li>");
    }
    try w.writeAll("</ul>");
}

/// Text with its line breaks kept and the rest escaped.
fn lines(w: *Writer, text: []const u8, pre: bool) Writer.Error!void {
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try w.writeAll(if (pre) "\n" else "<br>");
        first = false;
        try html.writeEscaped(w, line);
    }
}

fn writeBlocks(w: *Writer, base: []const u8, doc: *const Blocks) Writer.Error!void {
    var anchor: usize = 0;
    for (doc.blocks) |block| {
        while (anchor < doc.anchors.len and doc.anchors[anchor].offset <= block.end) : (anchor += 1) {
            try w.writeAll("<span id=\"a-");
            try html.writeEscaped(w, doc.anchors[anchor].id);
            try w.writeAll("\"></span>");
        }
        if (block.image) |img| {
            if (img.resource) |r| {
                try w.print("<p class=\"book-picture\"><img loading=\"lazy\" src=\"{s}?r={d}\" alt=\"", .{ base, r });
                try html.writeEscaped(w, img.alt);
                try w.writeAll("\"></p>\n");
            }
            continue;
        }
        if (block.kind == .rule) {
            try w.writeAll("<hr>\n");
            continue;
        }
        const level: u8 = std.math.clamp(block.level, 1, 5) + 1;
        switch (block.kind) {
            .heading => try w.print("<h{d}>", .{level}),
            .pre => try w.writeAll("<pre>"),
            .list_item => {
                try w.print("<p class=\"book-item depth-{d}\">", .{@min(block.level, 4)});
                if (block.marker.len > 0) try html.writeEscaped(w, block.marker) else try w.writeAll("\u{2022}");
                try w.writeAll(" ");
            },
            else => try w.writeAll(if (block.quote_depth > 0) "<p class=\"book-quote\">" else "<p>"),
        }
        for (block.runs) |run| {
            const from = @min(run.start, doc.text.len);
            const to = @max(from, @min(run.end, doc.text.len));
            var close: []const u8 = "";
            if (run.link) |link| switch (link) {
                .target => |t| if (t.section) |s| {
                    try w.print("<a href=\"{s}?s={d}", .{ base, s });
                    if (t.fragment.len > 0) {
                        try w.writeAll("#a-");
                        try html.writeEscaped(w, t.fragment);
                    }
                    try w.writeAll("\">");
                    close = "</a>";
                },
                .url => |u| if (std.mem.startsWith(u8, u, "https://") or std.mem.startsWith(u8, u, "http://")) {
                    try w.writeAll("<a rel=\"noopener noreferrer\" href=\"");
                    try html.writeEscaped(w, u);
                    try w.writeAll("\">");
                    close = "</a>";
                },
            };
            if (run.bold) try w.writeAll("<b>");
            if (run.italic) try w.writeAll("<i>");
            if (run.code and block.kind != .pre) try w.writeAll("<code>");
            const script: []const u8 = if (run.script_level > 0) "sup" else if (run.script_level < 0) "sub" else "";
            if (script.len > 0) try w.print("<{s}>", .{script});
            try lines(w, doc.text[from..to], block.kind == .pre);
            if (script.len > 0) try w.print("</{s}>", .{script});
            if (run.code and block.kind != .pre) try w.writeAll("</code>");
            if (run.italic) try w.writeAll("</i>");
            if (run.bold) try w.writeAll("</b>");
            try w.writeAll(close);
        }
        switch (block.kind) {
            .heading => try w.print("</h{d}>\n", .{level}),
            .pre => try w.writeAll("</pre>\n"),
            else => try w.writeAll("</p>\n"),
        }
    }
}

fn turns(w: *Writer, base: []const u8, section: u32, count: usize) Writer.Error!void {
    try w.writeAll("<nav class=\"book-turns\">");
    if (section > 0) try w.print("<a class=\"button\" href=\"{s}?s={d}\">Previous</a> ", .{ base, section - 1 });
    try w.print("<span class=\"muted small\">{d} of {d}</span>", .{ section + 1, count });
    if (section + 1 < count) try w.print(" <a class=\"button\" href=\"{s}?s={d}\">Next</a>", .{ base, section + 1 });
    try w.writeAll("</nav>\n");
}

/// The page of part `section` of `book`; false when there is no such part. `doc_href` is the document's own page.
pub fn writePage(gpa: Allocator, w: *Writer, book: *Publication, doc_href: []const u8, title: []const u8, section: u32) (Allocator.Error || Writer.Error)!bool {
    if (section >= book.sections.len) return false;
    var buf: [128]u8 = undefined;
    const base = std.fmt.bufPrint(&buf, "{s}/read", .{doc_href}) catch return false;
    try html.writeHead(w, title);
    try w.writeAll("<body>");
    try html.writeTopBar(w, .all);
    try w.print("<main class=\"docpage book\"><p class=\"small\"><a href=\"{s}\">&larr; ", .{doc_href});
    try html.writeEscaped(w, title);
    try w.writeAll("</a></p>\n");
    if (book.toc.len > 0) {
        try w.writeAll("<details><summary>Contents</summary>");
        try contents(w, base, book.toc, 0);
        try w.writeAll("</details>\n");
    }
    try turns(w, base, section, book.sections.len);
    if (book.pageImage(section)) |r| {
        try w.print("<p class=\"book-picture\"><img src=\"{s}?r={d}\" alt=\"Page {d}\"></p>\n", .{ base, r, section + 1 });
    } else if (book.sections[section].document) |index| {
        if (book.blocks(gpa, index, null)) |got| {
            var doc = got;
            defer doc.deinit();
            try writeBlocks(w, base, &doc);
        } else |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try w.writeAll("<p class=\"notice\">This part of the book cannot be read.</p>\n"),
        }
    } else try w.writeAll("<p class=\"notice\">This part has no text.</p>\n");
    try turns(w, base, section, book.sections.len);
    try html.writeFooter(w);
    try w.writeAll("</main></body></html>\n");
    return true;
}

test "a book becomes a page without its markup, and pictures are told by their bytes" {
    const testing = std.testing;
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const xml =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0"><description><title-info>
        \\<book-title>The Quarry</book-title></title-info></description><body><section><title><p>One</p></title>
        \\<p>A <emphasis>bold</emphasis> &lt;script&gt;alert(1)&lt;/script&gt; claim.</p></section></body></FictionBook>
    ;
    var book = try Publication.open(testing.allocator, xml, .{}, null);
    defer book.deinit();
    var aw: Writer.Allocating = .init(ar.allocator());
    var found = false;
    for (0..book.sections.len) |s| {
        try testing.expect(try writePage(testing.allocator, &aw.writer, &book, "/doc/ab", "The Quarry", @intCast(s)));
        found = found or std.mem.indexOf(u8, aw.written(), "<i>bold") != null;
    }
    try testing.expect(found);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "<script>alert") == null);
    try testing.expect(!try writePage(testing.allocator, &aw.writer, &book, "/doc/ab", "x", 99));
    try testing.expectEqualStrings("image/png", pictureType("\x89PNG\r\n\x1a\n").?);
    try testing.expect(pictureType("<svg xmlns=") == null);
}
