// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! EPUB navigation: the EPUB 3 navigation document and the EPUB 2 NCX.
//!
//! References:
//! - EPUB 3.3 §7 "Navigation document": §7.3 `toc`, `page-list`, `landmarks`
//!   `nav` elements, ordered lists of `a` / `span` items.
//! - OPF 2.0.1 §2.4.1 "NCX" and ANSI/NISO Z39.86-2005 §8 (NCX): `navMap`,
//!   `navPoint`, `pageList`, `pageTarget`, `navList`, `navTarget`. (EPUB 2 uses the same NCX as DAISY 3.)
//!
//! Both produce the same tree of `Node`s, so a reader needs one navigation
//! code path. Hrefs are kept as written and also resolved against the
//! navigation document's own location. Nothing is validated beyond what is
//! needed to build the tree: an item that points nowhere keeps `path == null`.
//!
//! Not parsed: NCX `docAuthor`, NCX `smilCustomTest`, nav
//! documents' `hidden` state and any `nav` types other than the three above
//! (counted in `ignored_navs`).
//!
//! Recursion depth is bounded by `Limits.max_xml_depth`: a list cannot nest
//! deeper than the XML parser allows elements to nest.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("../../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("../../limits.zig").Limits;
const xmldoc = @import("../../xmldoc.zig");
const package = @import("package.zig");

pub const xhtml_ns = "http://www.w3.org/1999/xhtml";
pub const ops_ns = "http://www.idpf.org/2007/ops";
pub const ncx_ns = "http://www.daisy.org/z3986/2005/ncx/";

pub const Source = enum { nav_document, ncx };

pub const Node = struct {
    /// Visible text with runs of white space collapsed to one space.
    label: []const u8,
    /// As written; "" for a heading that links nowhere.
    href: []const u8,
    /// Archive path the href points into, null when there is no href, it is
    /// remote, or it cannot be resolved safely.
    path: ?[]const u8,
    /// Part after `#`, as written; "".
    fragment: []const u8,
    /// NCX `id`; "" otherwise.
    id: []const u8,
    /// NCX `playOrder`.
    play_order: ?u32,
    /// `epub:type` of the link (landmarks: `cover`, `bodymatter`, ...), NCX
    /// `type` of a page target; "" if none.
    kind: []const u8,
    children: []const Node,
};

/// An NCX `navList`: a list of targets of one kind, such as the illustrations
/// or the tables of a book (Z39.86 §8.1.2.5).
pub const NavList = struct {
    /// `class`, as written; "" if none.
    kind: []const u8,
    /// Its `navLabel`.
    label: []const u8,
    targets: []const Node,
};

pub const Navigation = struct {
    arena: std.heap.ArenaAllocator,
    source: Source,
    /// NCX `docTitle`; for a navigation document the heading of the `toc` nav, if any.
    title: []const u8,
    toc: []const Node,
    page_list: []const Node,
    landmarks: []const Node,
    /// NCX `navList`s; none for a navigation document.
    nav_lists: []const NavList = &.{},
    /// `nav` elements (or NCX lists) found but not interpreted.
    ignored_navs: u32,

    pub fn deinit(n: *Navigation) void {
        n.arena.deinit();
        n.* = undefined;
    }

    /// Number of nodes in a tree, children included.
    pub fn count(nodes: []const Node) usize {
        var n: usize = 0;
        for (nodes) |node| n += 1 + count(node.children);
        return n;
    }
};

// ------------------------------------------------------------ EPUB 3 nav

/// Parses an EPUB 3 navigation document found at archive path `path`.
pub fn parseNavDocument(gpa: mem.Allocator, bytes: []const u8, path: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Navigation {
    var doc = try xmldoc.parseWith(gpa, bytes, path, limits, .{ .xhtml_entities = true }, diag);
    defer doc.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    try checkEntries(doc.root, "li", path, limits, diag);
    var navs: std.ArrayList(*const xmldoc.Element) = .empty;
    try collectNavs(a, doc.root, &navs);

    var toc: ?[]const Node = null;
    var title: []const u8 = "";
    var page_list: []const Node = &.{};
    var landmarks: []const Node = &.{};
    var ignored: u32 = 0;
    for (navs.items) |nav| {
        const types = nav.attrNs(ops_ns, "type") orelse "";
        if (hasToken(types, "toc") and toc == null) {
            toc = try parseNavList(a, path, nav);
            title = try heading(a, nav);
        } else if (hasToken(types, "page-list") and page_list.len == 0) {
            page_list = try parseNavList(a, path, nav);
        } else if (hasToken(types, "landmarks") and landmarks.len == 0) {
            landmarks = try parseNavList(a, path, nav);
        } else ignored += 1;
    }
    const toc_nodes = toc orelse {
        Diagnostic.report(diag, .epub_nav_invalid, path, null);
        Diagnostic.locate(diag, 0, 0, "no nav element of type toc");
        return error.InvalidPublication;
    };
    return .{ .arena = arena, .source = .nav_document, .title = title, .toc = toc_nodes, .page_list = page_list, .landmarks = landmarks, .ignored_navs = ignored };
}

fn collectNavs(a: mem.Allocator, el: *const xmldoc.Element, out: *std.ArrayList(*const xmldoc.Element)) mem.Allocator.Error!void {
    var it = el.elements();
    while (it.next()) |child| {
        if (child.name.is(xhtml_ns, "nav")) {
            try out.append(a, child);
        } else try collectNavs(a, child, out);
    }
}

/// The first `h1`-`h6` child of a `nav`, as text.
fn heading(a: mem.Allocator, nav: *const xmldoc.Element) mem.Allocator.Error![]const u8 {
    var it = nav.elements();
    while (it.next()) |child| {
        if (!mem.eql(u8, child.name.uri, xhtml_ns)) continue;
        const n = child.name.local;
        if (n.len == 2 and n[0] == 'h' and n[1] >= '1' and n[1] <= '6') return label(a, child);
    }
    return "";
}

fn parseNavList(a: mem.Allocator, own: []const u8, nav: *const xmldoc.Element) mem.Allocator.Error![]const Node {
    var it = nav.elements();
    while (it.next()) |child| if (child.name.is(xhtml_ns, "ol")) return parseOl(a, own, child);
    return &.{};
}

fn parseOl(a: mem.Allocator, own: []const u8, ol: *const xmldoc.Element) mem.Allocator.Error![]const Node {
    var nodes: std.ArrayList(Node) = .empty;
    var items = ol.elements();
    while (items.next()) |li| {
        if (!li.name.is(xhtml_ns, "li")) continue;
        var head: ?*const xmldoc.Element = null;
        var nested: []const Node = &.{};
        var kids = li.elements();
        while (kids.next()) |k| {
            if (head == null and (k.name.is(xhtml_ns, "a") or k.name.is(xhtml_ns, "span"))) {
                head = k;
            } else if (k.name.is(xhtml_ns, "ol") and nested.len == 0) {
                nested = try parseOl(a, own, k);
            }
        }
        var node: Node = .{ .label = "", .href = "", .path = null, .fragment = "", .id = "", .play_order = null, .kind = "", .children = nested };
        if (head) |h| {
            node.label = try label(a, h);
            node.kind = try a.dupe(u8, h.attrNs(ops_ns, "type") orelse "");
            if (h.name.is(xhtml_ns, "a")) try setTarget(a, own, &node, h.attr("href") orelse "");
        }
        try nodes.append(a, node);
    }
    return nodes.items;
}

/// Refuses a document with more entries than the limit. Each one keeps a
/// resolved path, so their number bounds the memory.
fn checkEntries(root: *const xmldoc.Element, name: []const u8, path: []const u8, limits: Limits, diag: ?*Diagnostic) Error!void {
    if (countNamed(root, name) <= limits.max_references) return;
    Diagnostic.report(diag, .limit_references, path, null);
    return error.LimitExceeded;
}

/// The depth is bounded by `Limits.max_xml_depth`.
fn countNamed(el: *const xmldoc.Element, name: []const u8) usize {
    var n: usize = @intFromBool(mem.eql(u8, el.name.local, name));
    var it = el.elements();
    while (it.next()) |child| n += countNamed(child, name);
    return n;
}

// ------------------------------------------------------------------ NCX

/// Parses an NCX document found at archive path `path`.
pub fn parseNcx(gpa: mem.Allocator, bytes: []const u8, path: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Navigation {
    var doc = try xmldoc.parseWith(gpa, bytes, path, limits, .{ .xhtml_entities = true }, diag);
    defer doc.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const root = doc.root;
    if (!root.name.is(ncx_ns, "ncx")) return ncxInvalid(diag, path, "root element is not ncx in the NCX namespace");
    const nav_map = root.childNs(ncx_ns, "navMap") orelse return ncxInvalid(diag, path, "no navMap element");
    try checkEntries(root, "navPoint", path, limits, diag);
    try checkEntries(root, "pageTarget", path, limits, diag);
    try checkEntries(root, "navTarget", path, limits, diag);
    const toc = try parseNavPoints(a, path, nav_map);
    var page_list: []const Node = &.{};
    var lists: std.ArrayList(NavList) = .empty;
    var it = root.elements();
    while (it.next()) |el| {
        if (el.name.is(ncx_ns, "pageList")) {
            var targets: std.ArrayList(Node) = .empty;
            var ts = el.elements();
            while (ts.next()) |t| {
                if (t.name.is(ncx_ns, "pageTarget")) try targets.append(a, try ncxNode(a, path, t, &.{}));
            }
            page_list = targets.items;
        } else if (el.name.is(ncx_ns, "navList")) {
            var targets: std.ArrayList(Node) = .empty;
            var ts = el.elements();
            while (ts.next()) |t| {
                if (t.name.is(ncx_ns, "navTarget")) try targets.append(a, try ncxNode(a, path, t, &.{}));
            }
            try lists.append(a, .{
                .kind = try a.dupe(u8, el.attr("class") orelse ""),
                .label = if (el.childNs(ncx_ns, "navLabel")) |l| try ncxText(a, l) else "",
                .targets = targets.items,
            });
        }
    }
    const title = if (root.childNs(ncx_ns, "docTitle")) |t| try ncxText(a, t) else "";
    return .{ .arena = arena, .source = .ncx, .title = title, .toc = toc, .page_list = page_list, .landmarks = &.{}, .nav_lists = lists.items, .ignored_navs = 0 };
}

fn ncxInvalid(diag: ?*Diagnostic, path: []const u8, why: []const u8) Error {
    Diagnostic.report(diag, .epub_nav_invalid, path, null);
    Diagnostic.locate(diag, 0, 0, why);
    return error.InvalidPublication;
}

fn parseNavPoints(a: mem.Allocator, own: []const u8, parent: *const xmldoc.Element) mem.Allocator.Error![]const Node {
    var nodes: std.ArrayList(Node) = .empty;
    var it = parent.elements();
    while (it.next()) |el| {
        if (!el.name.is(ncx_ns, "navPoint")) continue;
        try nodes.append(a, try ncxNode(a, own, el, try parseNavPoints(a, own, el)));
    }
    return nodes.items;
}

/// A `navPoint` or `pageTarget`.
fn ncxNode(a: mem.Allocator, own: []const u8, el: *const xmldoc.Element, children: []const Node) mem.Allocator.Error!Node {
    var node: Node = .{
        .label = "",
        .href = "",
        .path = null,
        .fragment = "",
        .id = try a.dupe(u8, el.attr("id") orelse ""),
        .play_order = if (el.attr("playOrder")) |v| std.fmt.parseInt(u32, v, 10) catch null else null,
        .kind = try a.dupe(u8, el.attr("type") orelse el.attr("class") orelse ""),
        .children = children,
    };
    if (el.childNs(ncx_ns, "navLabel")) |l| node.label = try ncxText(a, l);
    if (el.childNs(ncx_ns, "content")) |c| try setTarget(a, own, &node, c.attr("src") orelse "");
    return node;
}

fn ncxText(a: mem.Allocator, el: *const xmldoc.Element) mem.Allocator.Error![]const u8 {
    if (el.childNs(ncx_ns, "text")) |t| return label(a, t);
    return "";
}

// --------------------------------------------------------------- shared

fn setTarget(a: mem.Allocator, own: []const u8, node: *Node, written: []const u8) mem.Allocator.Error!void {
    const href = mem.trim(u8, written, " \t\r\n\x0c");
    node.href = try a.dupe(u8, href);
    if (mem.indexOfScalar(u8, href, '#')) |i| node.fragment = node.href[i + 1 ..];
    node.path = switch (try package.resolveRef(a, own, href)) {
        .archive => |p| p,
        .remote, .invalid => null,
    };
}

/// Text that stands for the element: its character data, and the `alt` of
/// pictures in it. An element with neither is named by its `title`.
fn appendLabel(a: mem.Allocator, out: *std.ArrayList(u8), el: *const xmldoc.Element) mem.Allocator.Error!void {
    if (mem.eql(u8, el.name.local, "img")) return out.appendSlice(a, el.attr("alt") orelse "");
    for (el.children) |child| switch (child) {
        .element => |e| try appendLabel(a, out, e),
        .text, .cdata => |t| try out.appendSlice(a, t),
        .comment, .processing_instruction => {},
    };
}

/// The label with white space runs collapsed to single spaces.
fn label(a: mem.Allocator, el: *const xmldoc.Element) mem.Allocator.Error![]const u8 {
    var found: std.ArrayList(u8) = .empty;
    try appendLabel(a, &found, el);
    const raw = if (mem.trim(u8, found.items, " \t\r\n").len != 0) found.items else el.attr("title") orelse "";
    var out: std.ArrayList(u8) = .empty;
    var pending_space = false;
    for (raw) |c| switch (c) {
        ' ', '\t', '\r', '\n' => pending_space = out.items.len != 0,
        else => {
            if (pending_space) try out.append(a, ' ');
            pending_space = false;
            try out.append(a, c);
        },
    };
    return out.items;
}

fn hasToken(list: []const u8, token: []const u8) bool {
    var it = mem.tokenizeAny(u8, list, " \t\r\n");
    while (it.next()) |t| if (mem.eql(u8, t, token)) return true;
    return false;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const nav3 =
    \\<?xml version="1.0"?>
    \\<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
    \\<head><title>t</title></head>
    \\<body>
    \\  <nav epub:type="toc" id="toc">
    \\    <h1>Contents
    \\    </h1>
    \\    <ol>
    \\      <li><a href="ch1.xhtml">Chapter   <em>One</em></a>
    \\        <ol>
    \\          <li><a href="ch1.xhtml#s1">Section 1</a></li>
    \\          <li><span>No link</span></li>
    \\        </ol>
    \\      </li>
    \\      <li><a href="../x/ch%202.xhtml">Two</a></li>
    \\      <li><a href="http://example.com/">Remote</a></li>
    \\    </ol>
    \\  </nav>
    \\  <nav epub:type="page-list"><ol><li><a href="ch1.xhtml#p1">1</a></li></ol></nav>
    \\  <nav epub:type="landmarks"><ol><li><a epub:type="cover" href="cover.xhtml">Cover</a></li></ol></nav>
    \\  <nav epub:type="lot"><ol><li><a href="t.xhtml">Tables</a></li></ol></nav>
    \\</body></html>
;

test "EPUB 3 navigation document" {
    var n = try parseNavDocument(testing.allocator, nav3, "OEBPS/nav/nav.xhtml", .{}, null);
    defer n.deinit();
    try testing.expectEqual(Source.nav_document, n.source);
    try testing.expectEqualStrings("Contents", n.title);
    try testing.expectEqual(@as(usize, 3), n.toc.len);
    try testing.expectEqual(@as(usize, 5), Navigation.count(n.toc));
    try testing.expectEqualStrings("Chapter One", n.toc[0].label);
    try testing.expectEqualStrings("OEBPS/nav/ch1.xhtml", n.toc[0].path.?);
    try testing.expectEqual(@as(usize, 2), n.toc[0].children.len);
    try testing.expectEqualStrings("s1", n.toc[0].children[0].fragment);
    try testing.expectEqualStrings("No link", n.toc[0].children[1].label);
    try testing.expect(n.toc[0].children[1].path == null);
    try testing.expectEqualStrings("OEBPS/x/ch 2.xhtml", n.toc[1].path.?);
    try testing.expect(n.toc[2].path == null);
    try testing.expectEqualStrings("http://example.com/", n.toc[2].href);
    try testing.expectEqual(@as(usize, 1), n.page_list.len);
    try testing.expectEqualStrings("cover", n.landmarks[0].kind);
    try testing.expectEqual(@as(u32, 1), n.ignored_navs);
}

const ncx2 =
    \\<?xml version="1.0"?>
    \\<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
    \\  <head><meta name="dtb:uid" content="x"/></head>
    \\  <docTitle><text>The Book</text></docTitle>
    \\  <navMap>
    \\    <navPoint id="a" playOrder="1">
    \\      <navLabel><text>Part  I</text></navLabel><content src="p1.html"/>
    \\      <navPoint id="b" playOrder="2"><navLabel><text>Ch 1</text></navLabel><content src="p1.html#c1"/></navPoint>
    \\    </navPoint>
    \\    <navPoint id="c" playOrder="x"><navLabel><text>Bad order</text></navLabel><content src="/abs"/></navPoint>
    \\  </navMap>
    \\  <pageList><pageTarget id="pt" type="normal" value="1" playOrder="9"><navLabel><text>1</text></navLabel><content src="p1.html#pg1"/></pageTarget></pageList>
    \\  <navList class="illustrations"><navLabel><text>Illustrations</text></navLabel>
    \\    <navTarget id="i1" value="1" playOrder="12"><navLabel><text>Fig. 1</text></navLabel><content src="p1.html#f1"/></navTarget>
    \\    <navTarget id="i2"><navLabel><text>Fig. 2</text></navLabel><content src="http://x/y"/></navTarget>
    \\  </navList>
    \\</ncx>
;

test "EPUB 2 NCX" {
    var n = try parseNcx(testing.allocator, ncx2, "OEBPS/toc.ncx", .{}, null);
    defer n.deinit();
    try testing.expectEqual(Source.ncx, n.source);
    try testing.expectEqualStrings("The Book", n.title);
    try testing.expectEqual(@as(usize, 2), n.toc.len);
    try testing.expectEqualStrings("Part I", n.toc[0].label);
    try testing.expectEqual(@as(?u32, 1), n.toc[0].play_order);
    try testing.expectEqualStrings("OEBPS/p1.html", n.toc[0].path.?);
    try testing.expectEqualStrings("c1", n.toc[0].children[0].fragment);
    try testing.expectEqual(@as(?u32, null), n.toc[1].play_order);
    try testing.expect(n.toc[1].path == null);
    try testing.expectEqualStrings("normal", n.page_list[0].kind);
    try testing.expectEqual(@as(u32, 0), n.ignored_navs);
    try testing.expectEqual(@as(usize, 1), n.nav_lists.len);
    try testing.expectEqualStrings("illustrations", n.nav_lists[0].kind);
    try testing.expectEqualStrings("Illustrations", n.nav_lists[0].label);
    try testing.expectEqual(@as(usize, 2), n.nav_lists[0].targets.len);
    try testing.expectEqualStrings("OEBPS/p1.html", n.nav_lists[0].targets[0].path.?);
    try testing.expectEqualStrings("f1", n.nav_lists[0].targets[0].fragment);
    try testing.expect(n.nav_lists[0].targets[1].path == null);
}

test "invalid navigation documents" {
    var d: Diagnostic = .{};
    try testing.expectError(error.InvalidPublication, parseNavDocument(testing.allocator, "<html xmlns='http://www.w3.org/1999/xhtml'><body/></html>", "n.xhtml", .{}, &d));
    try testing.expectEqual(diagnostics.Code.epub_nav_invalid, d.code.?);
    try testing.expectError(error.InvalidPublication, parseNcx(testing.allocator, "<ncx xmlns='http://www.daisy.org/z3986/2005/ncx/'/>", "t.ncx", .{}, &d));
    try testing.expectError(error.InvalidPublication, parseNcx(testing.allocator, "<ncx/>", "t.ncx", .{}, &d));
    try testing.expectError(error.MalformedDocument, parseNcx(testing.allocator, "<ncx", "t.ncx", .{}, &d));
}

test "empty lists and a toc nav with no list" {
    var n = try parseNavDocument(testing.allocator, "<html xmlns='http://www.w3.org/1999/xhtml' xmlns:epub='http://www.idpf.org/2007/ops'><body><nav epub:type='toc'/></body></html>", "n.xhtml", .{}, null);
    defer n.deinit();
    try testing.expectEqual(@as(usize, 0), n.toc.len);
}

test "deep nesting stops at the XML depth limit instead of the stack" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try buf.appendSlice(testing.allocator, "<html xmlns='http://www.w3.org/1999/xhtml' xmlns:epub='http://www.idpf.org/2007/ops'><body><nav epub:type='toc'>");
    for (0..2000) |_| try buf.appendSlice(testing.allocator, "<ol><li><a href='a'>x</a>");
    try testing.expectError(error.LimitExceeded, parseNavDocument(testing.allocator, buf.items, "n.xhtml", .{}, null));
}

test "out of memory is clean" {
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        if (parseNavDocument(fa.allocator(), nav3, "n.xhtml", .{}, null)) |ok| {
            var n = ok;
            n.deinit();
            break;
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
    }
}

test "a picture in an entry is named by its alt text or the link's title" {
    var n = try parseNavDocument(testing.allocator,
        \\<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="toc"><ol>
        \\<li><a href="a.xhtml"><img src="a.png" alt="First"/></a></li>
        \\<li><a href="b.xhtml" title="Second"><img src="b.png"/></a></li>
        \\</ol></nav></body></html>
    , "nav.xhtml", .{}, null);
    defer n.deinit();
    try testing.expectEqualStrings("First", n.toc[0].label);
    try testing.expectEqualStrings("Second", n.toc[1].label);
}

test "bare fragment hrefs name the navigation document; entities are read" {
    const doc =
        \\<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><body>
        \\<nav epub:type="toc"><ol><li><a href="#toc">A&nbsp;B</a></li><li><a href="c.xhtml#x">Next &amp; more</a></li></ol></nav>
        \\<nav epub:type="landmarks"><ol><li><a epub:type="toc" href="#toc">Contents</a></li></ol></nav>
        \\</body></html>
    ;
    var n = try parseNavDocument(testing.allocator, doc, "OEBPS/nav.xhtml", .{}, null);
    defer n.deinit();
    try testing.expectEqualStrings("OEBPS/nav.xhtml", n.toc[0].path.?);
    try testing.expectEqualStrings("toc", n.toc[0].fragment);
    try testing.expectEqualStrings("A\u{a0}B", n.toc[0].label);
    try testing.expectEqualStrings("OEBPS/c.xhtml", n.toc[1].path.?);
    try testing.expectEqualStrings("OEBPS/nav.xhtml", n.landmarks[0].path.?);

    const ncx = "<ncx xmlns='http://www.daisy.org/z3986/2005/ncx/'><navMap><navPoint><navLabel><text>A&nbsp;B</text></navLabel><content src='#top'/></navPoint></navMap></ncx>";
    var c = try parseNcx(testing.allocator, ncx, "OEBPS/toc.ncx", .{}, null);
    defer c.deinit();
    try testing.expectEqualStrings("OEBPS/toc.ncx", c.toc[0].path.?);
    try testing.expectEqualStrings("A\u{a0}B", c.toc[0].label);
}
