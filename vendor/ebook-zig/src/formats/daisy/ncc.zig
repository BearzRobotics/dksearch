// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! The DAISY 2.02 Navigation Control Centre, `ncc.html`.
//!
//! References:
//! - DAISY Format 2.02 Specification (DAISY Consortium, 2001), §3 "The
//!   Navigation Control Centre": an XHTML 1.0 document whose `head` carries
//!   Dublin Core and `ncc:` metadata, and whose `body` is a flat sequence of
//!   `h1`-`h6` headings and `span`s (page numbers, sidebars, notes), each
//!   holding an `a` that points into a SMIL file. The order is the book's
//!   navigation order; the heading levels give the hierarchy.
//!
//! Items are kept as a flat list in document order with their level. The
//! tree can be derived from the levels; keeping it flat keeps what the file
//! says (a book that skips from `h1` to `h3` stays that way).
//!
//! Parsed as XML. XHTML named entities are accepted (see entities.zig). A
//! book written as sloppy HTML rather than XHTML is `MalformedDocument`; an
//! HTML parser is a Milestone 2 decision.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("../../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("../../limits.zig").Limits;
const xmldoc = @import("../../xmldoc.zig");
const package = @import("../epub/package.zig");

pub const xhtml_ns = "http://www.w3.org/1999/xhtml";

pub const Meta = struct {
    name: []const u8,
    content: []const u8,
    scheme: []const u8,
};

pub const Kind = enum {
    /// `h1` to `h6`; `Item.level` says which.
    heading,
    /// `span class="page-front"`, `"page-normal"` and `"page-special"`.
    page_front,
    page_normal,
    page_special,
    /// Any other `span` or `div` that holds a link: sidebars, notes,
    /// production notes. `Item.class` says which.
    other,
};

pub const Item = struct {
    kind: Kind,
    /// 1-6 for headings, 0 otherwise.
    level: u8,
    class: []const u8,
    id: []const u8,
    /// Link text, white space collapsed.
    label: []const u8,
    /// `a@href` as written: `file.smil#id`.
    href: []const u8,
    /// Archive path of the SMIL file; null if the href is not a usable local path.
    path: ?[]const u8,
    fragment: []const u8,
};

pub const Ncc = struct {
    arena: std.heap.ArenaAllocator,
    /// `title` element of the head.
    title: []const u8,
    meta: []const Meta,
    items: []const Item,

    pub fn deinit(n: *Ncc) void {
        n.arena.deinit();
        n.* = undefined;
    }

    pub fn metaValue(n: *const Ncc, name: []const u8) ?[]const u8 {
        for (n.meta) |m| if (mem.eql(u8, m.name, name)) return m.content;
        return null;
    }
};

/// Parses the NCC found at archive path `path`.
pub fn parse(gpa: mem.Allocator, bytes: []const u8, path: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Ncc {
    var doc = try xmldoc.parseWith(gpa, bytes, path, limits, .{ .xhtml_entities = true }, diag);
    defer doc.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const root = doc.root;
    if (!root.name.is(xhtml_ns, "html")) {
        Diagnostic.report(diag, .daisy_ncc_invalid, path, null);
        Diagnostic.locate(diag, 0, 0, "root element is not html in the XHTML namespace");
        return error.InvalidPublication;
    }
    const base = baseDir(path);

    var meta: std.ArrayList(Meta) = .empty;
    var title: []const u8 = "";
    if (root.childNs(xhtml_ns, "head")) |head| {
        var it = head.elements();
        while (it.next()) |el| {
            if (el.name.is(xhtml_ns, "meta")) {
                // `http-equiv` metas have no name; they are not DAISY metadata.
                const name = el.attr("name") orelse continue;
                try meta.append(a, .{
                    .name = try a.dupe(u8, name),
                    .content = try a.dupe(u8, el.attr("content") orelse ""),
                    .scheme = try a.dupe(u8, el.attr("scheme") orelse ""),
                });
            } else if (el.name.is(xhtml_ns, "title")) {
                title = try collapse(a, el);
            }
        }
    }
    var items: std.ArrayList(Item) = .empty;
    if (root.childNs(xhtml_ns, "body")) |body| try collect(a, base, body, &items);
    return .{ .arena = arena, .title = title, .meta = meta.items, .items = items.items };
}

fn collect(a: mem.Allocator, base: []const u8, el: *const xmldoc.Element, items: *std.ArrayList(Item)) mem.Allocator.Error!void {
    var it = el.elements();
    while (it.next()) |child| {
        if (!mem.eql(u8, child.name.uri, xhtml_ns)) continue;
        const n = child.name.local;
        const level: u8 = if (n.len == 2 and n[0] == 'h' and n[1] >= '1' and n[1] <= '6') n[1] - '0' else 0;
        const is_span = mem.eql(u8, n, "span");
        const is_div = mem.eql(u8, n, "div");
        if (level != 0 or is_span or is_div) {
            if (child.childNs(xhtml_ns, "a")) |link| {
                const class = child.attr("class") orelse "";
                const href = link.attr("href") orelse "";
                var item: Item = .{
                    .kind = if (level != 0) .heading else kindOfClass(class),
                    .level = level,
                    .class = try a.dupe(u8, class),
                    .id = try a.dupe(u8, child.attr("id") orelse ""),
                    .label = try collapse(a, link),
                    .href = try a.dupe(u8, href),
                    .path = null,
                    .fragment = "",
                };
                if (mem.indexOfScalar(u8, href, '#')) |i| item.fragment = item.href[i + 1 ..];
                item.path = switch (try package.resolveHref(a, base, href)) {
                    .archive => |p| p,
                    .remote, .invalid => null,
                };
                try items.append(a, item);
                continue;
            }
        }
        // Groups (`div class="group"`) hold further items.
        if (is_div) try collect(a, base, child, items);
    }
}

fn kindOfClass(class: []const u8) Kind {
    if (mem.eql(u8, class, "page-front")) return .page_front;
    if (mem.eql(u8, class, "page-normal")) return .page_normal;
    if (mem.eql(u8, class, "page-special")) return .page_special;
    return .other;
}

fn collapse(a: mem.Allocator, el: *const xmldoc.Element) mem.Allocator.Error![]const u8 {
    const raw = try el.textContent(a);
    var out: std.ArrayList(u8) = .empty;
    var pending = false;
    for (raw) |c| switch (c) {
        ' ', '\t', '\r', '\n' => pending = out.items.len != 0,
        else => {
            if (pending) try out.append(a, ' ');
            pending = false;
            try out.append(a, c);
        },
    };
    return out.items;
}

fn baseDir(path: []const u8) []const u8 {
    const i = mem.lastIndexOfScalar(u8, path, '/') orelse return "";
    return path[0..i];
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const sample =
    \\<?xml version="1.0" encoding="utf-8"?>
    \\<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.0 Transitional//EN" "xhtml1-transitional.dtd">
    \\<html xmlns="http://www.w3.org/1999/xhtml">
    \\<head><title>A  light
    \\ Man</title>
    \\ <meta name="dc:format" content="Daisy 2.02"/>
    \\ <meta name="dc:date" content="2009-06-22" scheme="yyyy-mm-dd"/>
    \\ <meta http-equiv="Content-type" content="text/html; charset=utf-8"/>
    \\</head>
    \\<body>
    \\ <h1 class="title" id="a"><a href="s1.smil#a">Caf&eacute;&nbsp;One</a></h1>
    \\ <span class="page-normal" id="p1"><a href="s2.smil#pg">1</a></span>
    \\ <h2 id="b"><a href="s2.smil#b">Sub</a></h2>
    \\ <div class="group" id="g"><span class="sidebar" id="sb"><a href="s3.smil#sb">Aside</a></span></div>
    \\ <span class="page-front"><a href="http://example.com/">remote</a></span>
    \\ <h3 id="c">no link</h3>
    \\ <p>ignored</p>
    \\</body></html>
;

test "ncc items, metadata and entities" {
    var n = try parse(testing.allocator, sample, "book/ncc.html", .{}, null);
    defer n.deinit();
    try testing.expectEqualStrings("A light Man", n.title);
    try testing.expectEqual(@as(usize, 2), n.meta.len); // http-equiv meta skipped
    try testing.expectEqualStrings("Daisy 2.02", n.metaValue("dc:format").?);
    try testing.expectEqualStrings("yyyy-mm-dd", n.meta[1].scheme);
    try testing.expectEqual(@as(usize, 5), n.items.len);
    try testing.expectEqual(Kind.heading, n.items[0].kind);
    try testing.expectEqual(@as(u8, 1), n.items[0].level);
    try testing.expectEqualStrings("Caf\u{e9}\u{a0}One", n.items[0].label);
    try testing.expectEqualStrings("book/s1.smil", n.items[0].path.?);
    try testing.expectEqualStrings("a", n.items[0].fragment);
    try testing.expectEqual(Kind.page_normal, n.items[1].kind);
    try testing.expectEqual(@as(u8, 0), n.items[1].level);
    try testing.expectEqual(@as(u8, 2), n.items[2].level);
    try testing.expectEqual(Kind.other, n.items[3].kind);
    try testing.expectEqualStrings("sidebar", n.items[3].class); // found inside the group div
    try testing.expectEqual(Kind.page_front, n.items[4].kind);
    try testing.expect(n.items[4].path == null); // remote
}

test "invalid" {
    var d: Diagnostic = .{};
    try testing.expectError(error.InvalidPublication, parse(testing.allocator, "<html/>", "ncc.html", .{}, &d));
    try testing.expectEqual(diagnostics.Code.daisy_ncc_invalid, d.code.?);
    try testing.expectError(error.MalformedDocument, parse(testing.allocator, "<html xmlns='http://www.w3.org/1999/xhtml'><body><br></body></html>", "ncc.html", .{}, &d));
    var n = try parse(testing.allocator, "<html xmlns='http://www.w3.org/1999/xhtml'/>", "ncc.html", .{}, null);
    n.deinit();
}

test "out of memory is clean" {
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        if (parse(fa.allocator(), sample, "ncc.html", .{}, null)) |ok| {
            var n = ok;
            n.deinit();
            break;
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
    }
}
