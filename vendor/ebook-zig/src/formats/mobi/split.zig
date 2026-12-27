// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Cuts the one XHTML document of a MOBI book into parts a viewer can handle,
//! at its page breaks and, where those are far apart, between blocks. Elements
//! open at a cut are closed and opened again, and links that now lead to
//! another part are rewritten.
//!
//! The input is `markup.convert`'s output: well formed, with quoted attributes
//! and no comments.

const std = @import("std");
const mem = std.mem;

/// A part much longer than this is cut at the next block.
pub const target_bytes = 256 * 1024;
/// No more cuts after this many, so a book of page breaks stays cheap.
pub const max_parts = 2048;
/// A longer start tag is opened again without its attributes.
const max_reopened = 100;

pub const Split = struct {
    /// Whole XHTML documents.
    parts: []const []const u8,
    /// The part that holds each id.
    ids: std.StringHashMapUnmanaged(u32),
};

pub fn partName(a: mem.Allocator, i: usize) mem.Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "part{d:0>4}.xhtml", .{i});
}

/// Everything returned is in `a`, which should be an arena.
pub fn split(a: mem.Allocator, xhtml: []const u8, target: usize) mem.Allocator.Error!Split {
    const open = "<body>";
    const close = "</body>";
    const body_start = if (mem.indexOf(u8, xhtml, open)) |i| i + open.len else null;
    const body_end = mem.lastIndexOf(u8, xhtml, close);
    var parts: std.ArrayList([]const u8) = .empty;
    var ids: std.StringHashMapUnmanaged(u32) = .empty;
    if (body_start == null or body_end == null or body_end.? < body_start.?) {
        try parts.append(a, try a.dupe(u8, xhtml));
        return .{ .parts = parts.items, .ids = ids };
    }
    const head = xhtml[0..body_start.?];
    const body = xhtml[body_start.?..body_end.?];

    var stack: std.ArrayList([]const u8) = .empty;
    // What was open where the current part starts.
    var reopen: []const []const u8 = &.{};
    var start: usize = 0;
    var content = false;
    // Where the anchors just before the current token begin: they point at
    // what follows, so a cut goes before them.
    var anchors: ?usize = null;
    var i: usize = 0;
    while (i < body.len) {
        if (body[i] != '<') {
            const next = mem.indexOfScalarPos(u8, body, i, '<') orelse body.len;
            if (mem.trim(u8, body[i..next], " \t\r\n").len != 0) {
                content = true;
                anchors = null;
            }
            i = next;
            continue;
        }
        const end = tagEnd(body, i);
        const tag = body[i..end];
        if (tag.len > 1 and tag[1] == '/') {
            _ = stack.pop();
            anchors = null;
            i = end;
            continue;
        }
        const empty = mem.endsWith(u8, tag, "/>");
        const name = tagName(tag);
        const anchor = empty and mem.eql(u8, name, "a") and mem.startsWith(u8, tag, "<a id=\"filepos-");
        const page_break = mem.startsWith(u8, tag, "<div class=\"mbp-pagebreak\"");
        const long = i - start >= target and isBlock(name);
        if (content and (page_break or long) and parts.items.len + 1 < max_parts) {
            const cut = anchors orelse i;
            try parts.append(a, try document(a, head, reopen, body[start..cut], stack.items));
            start = cut;
            reopen = try a.dupe([]const u8, stack.items);
            content = false;
        }
        if (anchor) {
            anchors = anchors orelse i;
        } else {
            anchors = null;
            // A page break alone does not make a part worth keeping.
            if (!page_break) content = true;
        }
        if (!empty) try stack.append(a, tag);
        i = end;
    }
    try parts.append(a, try document(a, head, reopen, body[start..], stack.items));

    for (parts.items, 0..) |part, n| {
        var tags: Tags = .{ .bytes = part };
        while (tags.next()) |tag| {
            // Old HTML names a place with `<a name>`, and links to it the same
            // way as to an id.
            const names = [2]?[]const u8{ attribute(tag, " id=\""), if (mem.eql(u8, tagName(tag), "a")) attribute(tag, " name=\"") else null };
            for (names) |maybe| {
                const id = maybe orelse continue;
                const slot = try ids.getOrPut(a, id);
                if (!slot.found_existing) slot.value_ptr.* = @intCast(n);
            }
        }
    }
    for (parts.items, 0..) |*part, n| part.* = try relink(a, part.*, @intCast(n), &ids);
    return .{ .parts = parts.items, .ids = ids };
}

fn document(a: mem.Allocator, head: []const u8, reopen: []const []const u8, body: []const u8, open: []const []const u8) mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, head);
    for (reopen) |tag| {
        // Without its id (and, for a link, its name), which stay with the
        // first piece.
        if (tag.len > max_reopened) {
            try out.print(a, "<{s}>", .{tagName(tag)});
            continue;
        }
        var cuts: [2]?[2]usize = .{ attributeSpan(tag, " id=\""), null };
        if (mem.eql(u8, tagName(tag), "a")) cuts[1] = attributeSpan(tag, " name=\"");
        if (cuts[0] == null) mem.swap(?[2]usize, &cuts[0], &cuts[1]);
        if (cuts[0] != null and cuts[1] != null and cuts[1].?[0] < cuts[0].?[0]) mem.swap(?[2]usize, &cuts[0], &cuts[1]);
        var from: usize = 0;
        for (cuts) |cut| if (cut) |range| {
            try out.appendSlice(a, tag[from..range[0]]);
            from = range[1];
        };
        try out.appendSlice(a, tag[from..]);
    }
    try out.appendSlice(a, body);
    var i = open.len;
    while (i > 0) {
        i -= 1;
        try out.print(a, "</{s}>", .{tagName(open[i])});
    }
    try out.appendSlice(a, "</body></html>");
    return out.items;
}

/// Where ` name="value"` is in a start tag: from its space to past its closing
/// quote.
fn attributeSpan(tag: []const u8, opening: []const u8) ?[2]usize {
    const at = mem.indexOf(u8, tag, opening) orelse return null;
    const close = mem.indexOfScalarPos(u8, tag, at + opening.len, '"') orelse return null;
    return .{ at, close + 1 };
}

/// Points `href="#id"` at the part that has the id.
fn relink(a: mem.Allocator, part: []const u8, own: u32, ids: *const std.StringHashMapUnmanaged(u32)) mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var tags: Tags = .{ .bytes = part };
    while (tags.next()) |tag| {
        const id = attribute(tag, " href=\"#") orelse continue;
        const to = ids.get(id) orelse continue;
        if (to == own) continue;
        // The `#` that precedes the id.
        const at = @intFromPtr(id.ptr) - @intFromPtr(part.ptr) - 1;
        try out.appendSlice(a, part[copied..at]);
        try out.print(a, "part{d:0>4}.xhtml", .{to});
        copied = at;
    }
    if (copied == 0) return part;
    try out.appendSlice(a, part[copied..]);
    return out.items;
}

const Tags = struct {
    bytes: []const u8,
    at: usize = 0,

    /// The next start tag.
    fn next(t: *Tags) ?[]const u8 {
        while (mem.indexOfScalarPos(u8, t.bytes, t.at, '<')) |i| {
            const end = tagEnd(t.bytes, i);
            t.at = end;
            if (i + 1 < end and std.ascii.isAlphabetic(t.bytes[i + 1])) return t.bytes[i..end];
        }
        return null;
    }
};

fn attribute(tag: []const u8, opening: []const u8) ?[]const u8 {
    const at = mem.indexOf(u8, tag, opening) orelse return null;
    const from = at + opening.len;
    const end = mem.indexOfScalarPos(u8, tag, from, '"') orelse return null;
    return tag[from..end];
}

fn tagEnd(bytes: []const u8, start: usize) usize {
    var quote = false;
    for (bytes[start..], start..) |c, i| {
        if (c == '"') quote = !quote;
        if (c == '>' and !quote) return i + 1;
    }
    return bytes.len;
}

fn tagName(tag: []const u8) []const u8 {
    var end: usize = 1;
    while (end < tag.len and mem.indexOfScalar(u8, " />\t\r\n", tag[end]) == null) end += 1;
    return tag[1..end];
}

fn isBlock(name: []const u8) bool {
    for ([_][]const u8{ "p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "ul", "ol", "table", "pre", "hr" }) |block| {
        if (mem.eql(u8, name, block)) return true;
    }
    return false;
}

const testing = std.testing;

test "cut at page breaks, reopening and relinking" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = "<html><body><div id=\"d\" class=\"c\"><p><a href=\"#filepos-9\">go</a></p>" ++
        "<a id=\"filepos-9\"/><div class=\"mbp-pagebreak\"/><div class=\"mbp-pagebreak\"/><p>two <a href=\"#d\">back</a> href=\"#d\"</p></div></body></html>";
    const s = try split(arena.allocator(), doc, target_bytes);
    try testing.expectEqual(2, s.parts.len);
    try testing.expectEqualStrings("<html><body><div id=\"d\" class=\"c\"><p><a href=\"part0001.xhtml#filepos-9\">go</a></p></div></body></html>", s.parts[0]);
    try testing.expectEqualStrings("<html><body><div class=\"c\"><a id=\"filepos-9\"/><div class=\"mbp-pagebreak\"/><div class=\"mbp-pagebreak\"/>" ++
        "<p>two <a href=\"part0000.xhtml#d\">back</a> href=\"#d\"</p></div></body></html>", s.parts[1]);
    try testing.expectEqual(1, s.ids.get("filepos-9").?);
}

test "long stretches are cut between blocks; odd input stays whole" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try split(a, "<html><body><p>0123456789</p><p>abc</p><p>def</p></body></html>", 20);
    try testing.expectEqual(2, s.parts.len);
    try testing.expectEqualStrings("<html><body><p>def</p></body></html>", s.parts[1]);
    for ([_][]const u8{ "", "<html/>", "</body><body>", "<body></p></p></body>", "<body><p", "<body><a id=\"</body>" }) |odd| {
        _ = try split(a, odd, 1);
    }
}

test "links to an <a name> in another part are rewritten, as links to an id are" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = "<html><body><p><a href=\"#BdToc_2\">go</a> <a href=\"#same\">same</a><a name=\"same\">here</a></p>" ++
        "<div class=\"mbp-pagebreak\"/><p>two <a name=\"BdToc_2\">target</a> <a href=\"#BdToc_2\">self</a> <a href=\"#nowhere\">x</a></p></body></html>";
    const s = try split(arena.allocator(), doc, target_bytes);
    try testing.expectEqual(2, s.parts.len);
    try testing.expectEqual(1, s.ids.get("BdToc_2").?);
    try testing.expectEqual(0, s.ids.get("same").?);
    try testing.expect(mem.indexOf(u8, s.parts[0], "<a href=\"part0001.xhtml#BdToc_2\">go</a>") != null);
    try testing.expect(mem.indexOf(u8, s.parts[0], "<a href=\"#same\">same</a>") != null);
    // Within its own part, and to nothing, a link stays as it is.
    try testing.expect(mem.indexOf(u8, s.parts[1], "<a href=\"#BdToc_2\">self</a> <a href=\"#nowhere\">x</a>") != null);
}

test "a link left open across a cut is opened again without its name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = "<html><body><a name=\"n\" id=\"i\" href=\"#m\">x<div class=\"mbp-pagebreak\"/>y</a><div class=\"mbp-pagebreak\"/>z <a name=\"m\">m</a></body></html>";
    const s = try split(arena.allocator(), doc, target_bytes);
    try testing.expectEqual(3, s.parts.len);
    // The name and id stay in the first part, so each is defined once.
    try testing.expect(mem.indexOf(u8, s.parts[0], "<a name=\"n\" id=\"i\" href=\"part0002.xhtml#m\">") != null);
    try testing.expect(mem.indexOf(u8, s.parts[1], "<a href=\"part0002.xhtml#m\">") != null);
    try testing.expect(mem.indexOf(u8, s.parts[1], "name=\"n\"") == null);
    try testing.expect(mem.indexOf(u8, s.parts[1], "id=\"i\"") == null);
    try testing.expectEqual(0, s.ids.get("n").?);
    try testing.expectEqual(0, s.ids.get("i").?);
    try testing.expectEqual(2, s.ids.get("m").?);
}
