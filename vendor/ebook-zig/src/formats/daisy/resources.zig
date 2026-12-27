// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! The DAISY 3 resource file (Z39.86-2005 §10): names, in text, audio and
//! pictures, for the structures of a book, such as the ones a reader can skip
//! or escape.
//!
//! A player asks `find` for the element it is at, then `NodeSet.label` for the
//! language it wants.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("../../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("../../limits.zig").Limits;
const xmldoc = @import("../../xmldoc.zig");
const smil = @import("../../smil.zig");
const shown = @import("../../text.zig");

pub const media_type = "application/x-dtbresource+xml";
/// Bounds on what `find` looks through. A real file has a few dozen.
const max_sets = 10_000;
const max_select = 1024;

pub const Attribute = struct { name: []const u8, value: []const u8 };

pub const Clip = struct {
    /// As written: relative to the resource file.
    src: []const u8,
    begin_us: ?u64,
    end_us: ?u64,
};

pub const Label = struct {
    lang: []const u8,
    text: []const u8,
    right_to_left: bool,
    audio: ?Clip,
    /// As written; "" for none.
    image: []const u8,
};

pub const NodeSet = struct {
    /// The vocabulary the elements belong to, as a namespace URI.
    namespace: []const u8,
    /// The element name selected; "*" for any.
    element: []const u8,
    /// All of these must be on the element.
    attributes: []const Attribute,
    labels: []const Label,

    /// The label in `lang`, else in the same language of another region, else
    /// the first.
    pub fn label(s: *const NodeSet, lang: []const u8) ?Label {
        for (s.labels) |l| if (std.ascii.eqlIgnoreCase(l.lang, lang)) return l;
        for (s.labels) |l| if (std.ascii.eqlIgnoreCase(primary(l.lang), primary(lang))) return l;
        return if (s.labels.len != 0) s.labels[0] else null;
    }

    fn primary(lang: []const u8) []const u8 {
        return lang[0 .. mem.indexOfScalar(u8, lang, '-') orelse lang.len];
    }
};

pub const ResourceFile = struct {
    arena: std.heap.ArenaAllocator,
    /// In the order of the file, which is the order of precedence.
    sets: []const NodeSet,

    pub fn deinit(r: *ResourceFile) void {
        r.arena.deinit();
        r.* = undefined;
    }

    /// The first set that selects this element (§10.3).
    pub fn find(r: *const ResourceFile, namespace: []const u8, element: []const u8, attributes: []const Attribute) ?*const NodeSet {
        next: for (r.sets) |*s| {
            if (!mem.eql(u8, s.namespace, namespace)) continue;
            if (!mem.eql(u8, s.element, "*") and !mem.eql(u8, s.element, element)) continue;
            for (s.attributes) |wanted| {
                for (attributes) |a| {
                    if (mem.eql(u8, a.name, wanted.name) and mem.eql(u8, a.value, wanted.value)) break;
                } else continue :next;
            }
            return s;
        }
        return null;
    }
};

pub fn parse(gpa: mem.Allocator, bytes: []const u8, path: []const u8, limits: Limits, diag: ?*Diagnostic) Error!ResourceFile {
    var doc = try xmldoc.parse(gpa, bytes, path, limits, diag);
    defer doc.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var sets: std.ArrayList(NodeSet) = .empty;
    var scopes = doc.root.elements();
    while (scopes.next()) |scope| {
        if (!mem.eql(u8, scope.name.local, "scope")) continue;
        const namespace = try a.dupe(u8, scope.attr("nsuri") orelse continue);
        var nodes = scope.elements();
        while (nodes.next()) |node| {
            if (sets.items.len >= max_sets) break;
            if (!mem.eql(u8, node.name.local, "nodeSet")) continue;
            // One that selects in a way the standard does not allow is left out.
            var set = try select(a, node.attr("select") orelse continue) orelse continue;
            set.namespace = namespace;
            var labels: std.ArrayList(Label) = .empty;
            var resources = node.elements();
            while (resources.next()) |resource| {
                if (!mem.eql(u8, resource.name.local, "resource")) continue;
                try labels.append(a, try labelOf(a, resource));
            }
            set.labels = labels.items;
            try sets.append(a, set);
        }
    }
    return .{ .arena = arena, .sets = sets.items };
}

fn labelOf(a: mem.Allocator, resource: *const xmldoc.Element) error{OutOfMemory}!Label {
    var out: Label = .{
        .lang = try shown.clean(a, try a.dupe(u8, resource.attrNs(xmldoc.xml_namespace, "lang") orelse ""), .one),
        .text = "",
        .right_to_left = false,
        .audio = null,
        .image = "",
    };
    var it = resource.elements();
    while (it.next()) |child| {
        if (mem.eql(u8, child.name.local, "text")) {
            out.text = try shown.clean(a, mem.trim(u8, try xmldoc.ownText(a, child), " \t\r\n"), .one);
            out.right_to_left = mem.eql(u8, child.attr("dir") orelse "", "rtl");
        } else if (mem.eql(u8, child.name.local, "audio")) {
            out.audio = .{
                .src = try a.dupe(u8, child.attr("src") orelse continue),
                .begin_us = smil.parseClock(child.attr("clipBegin") orelse ""),
                .end_us = smil.parseClock(child.attr("clipEnd") orelse ""),
            };
        } else if (mem.eql(u8, child.name.local, "img")) {
            out.image = try a.dupe(u8, child.attr("src") orelse "");
        }
    }
    return out;
}

/// The XPath subset of §10.3: `//name[@a='v']...`.
fn select(a: mem.Allocator, text: []const u8) error{OutOfMemory}!?NodeSet {
    var rest = mem.trim(u8, text, " \t\r\n");
    if (rest.len > max_select or !mem.startsWith(u8, rest, "//")) return null;
    rest = rest[2..];
    const end = mem.indexOfScalar(u8, rest, '[') orelse rest.len;
    const element = mem.trim(u8, rest[0..end], " ");
    if (element.len == 0 or mem.indexOfAny(u8, element, "/@=()") != null) return null;
    rest = rest[end..];

    var attributes: std.ArrayList(Attribute) = .empty;
    while (rest.len != 0) {
        if (!mem.startsWith(u8, rest, "[@")) return null;
        const equals = mem.indexOfScalar(u8, rest, '=') orelse return null;
        const name = mem.trim(u8, rest[2..equals], " ");
        rest = mem.trimStart(u8, rest[equals + 1 ..], " ");
        if (rest.len == 0 or (rest[0] != '\'' and rest[0] != '"')) return null;
        const close = mem.indexOfScalarPos(u8, rest, 1, rest[0]) orelse return null;
        const value = rest[1..close];
        rest = mem.trimStart(u8, rest[close + 1 ..], " ");
        if (name.len == 0 or rest.len == 0 or rest[0] != ']') return null;
        rest = mem.trimStart(u8, rest[1..], " ");
        try attributes.append(a, .{ .name = try a.dupe(u8, name), .value = try a.dupe(u8, value) });
    }
    return .{ .namespace = "", .element = try a.dupe(u8, element), .attributes = attributes.items, .labels = &.{} };
}

const test_file =
    \\<resources xmlns="http://www.daisy.org/z3986/2005/resource/" version="2005-1">
    \\<scope nsuri="http://www.daisy.org/z3986/2005/ncx/">
    \\<nodeSet id="a" select="//smilCustomTest[@bookStruct='PAGE_NUMBER']">
    \\<resource xml:lang="en"><text>page</text><audio src="r.mp3" clipBegin="0.2s" clipEnd="0.4s"/></resource>
    \\<resource xml:lang="he"><text dir="rtl">x</text><img src="p.png"/></resource></nodeSet>
    \\<nodeSet id="b" select="//*[@id=&quot;foo&quot;][@class='c']"><resource xml:lang="en"><text>foo</text></resource></nodeSet>
    \\<nodeSet id="c" select="/ncx/head"><resource xml:lang="en"><text>not the subset</text></resource></nodeSet>
    \\<nodeSet id="d" select="//smilCustomTest"><resource xml:lang="en"><text>other</text></resource></nodeSet>
    \\</scope></resources>
;

test "resource file: selection and language" {
    var r = try parse(std.testing.allocator, test_file, "b.res", .{}, null);
    defer r.deinit();
    const ncx = "http://www.daisy.org/z3986/2005/ncx/";
    try std.testing.expectEqual(3, r.sets.len);

    const page = r.find(ncx, "smilCustomTest", &.{.{ .name = "bookStruct", .value = "PAGE_NUMBER" }}).?;
    try std.testing.expectEqualStrings("page", page.label("en-GB").?.text);
    try std.testing.expectEqual(200_000, page.label("en").?.audio.?.begin_us.?);
    try std.testing.expect(page.label("he").?.right_to_left);
    try std.testing.expectEqualStrings("page", page.label("fi").?.text);
    const both = [_]Attribute{ .{ .name = "class", .value = "c" }, .{ .name = "id", .value = "foo" } };
    try std.testing.expectEqualStrings("foo", r.find(ncx, "navPoint", &both).?.labels[0].text);
    try std.testing.expectEqualStrings("other", r.find(ncx, "smilCustomTest", &.{}).?.labels[0].text);
    try std.testing.expect(r.find(ncx, "navPoint", both[0..1]) == null);
    try std.testing.expect(r.find("other", "smilCustomTest", &.{}) == null);
}

test "resource file: out of memory" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: mem.Allocator) !void {
            var r = try parse(gpa, test_file, "b.res", .{}, null);
            r.deinit();
        }
    }.run, .{});
}
