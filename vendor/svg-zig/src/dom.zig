// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! An SVG document as an editable tree (docs/decisions/0001).
//!
//! Everything a file holds is kept and written back: elements and attributes of any namespace in the order they
//! were written (Inkscape's `sodipodi:` and `inkscape:` data included), text and white space, CDATA sections,
//! comments, processing instructions, the XML declaration and a DOCTYPE. What is not kept is how a start tag was
//! laid out: the quotes used and the line breaks between attributes.
//!
//! All memory of a document belongs to its arena and is freed by `deinit`. Removing or replacing something does not
//! free it before then.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const xml = @import("xml");
const Tag = @import("tables.zig").Tag;

pub const ns = struct {
    pub const svg = "http://www.w3.org/2000/svg";
    pub const xlink = "http://www.w3.org/1999/xlink";
    pub const xml_ = "http://www.w3.org/XML/1998/namespace";
    pub const inkscape = "http://www.inkscape.org/namespaces/inkscape";
    pub const sodipodi = "http://sodipodi.sourceforge.net/DTD/sodipodi-0.dtd";
};

pub const Attribute = struct {
    /// As written: `x`, `xlink:href`, `inkscape:label`.
    name: []const u8,
    value: []const u8,

    pub fn prefix(self: Attribute) []const u8 {
        const colon = std.mem.indexOfScalar(u8, self.name, ':') orelse return "";
        return self.name[0..colon];
    }

    pub fn local(self: Attribute) []const u8 {
        const colon = std.mem.indexOfScalar(u8, self.name, ':') orelse return self.name;
        return self.name[colon + 1 ..];
    }
};

pub const Node = union(enum) {
    element: *Element,
    text: []const u8,
    cdata: []const u8,
    comment: []const u8,
    processing_instruction: struct { target: []const u8, data: []const u8 },
    /// Only outside the root element.
    doctype: []const u8,
};

pub const Element = struct {
    document: *Document,
    parent: ?*Element = null,
    /// As written, with its prefix if it has one.
    name: []const u8,
    /// The namespace URI; empty when the file declares none.
    uri: []const u8,
    attributes: std.ArrayList(Attribute) = .empty,
    children: std.ArrayList(Node) = .empty,
    /// Written as `<a></a>` rather than `<a/>` when it has no children.
    expanded: bool = false,

    pub fn local(self: *const Element) []const u8 {
        const colon = std.mem.indexOfScalar(u8, self.name, ':') orelse return self.name;
        return self.name[colon + 1 ..];
    }

    /// Which SVG element this is; null for one of another namespace, or one SVG does not define. A file with no
    /// namespace declaration at all is read as SVG.
    pub fn tag(self: *const Element) ?Tag {
        const is_svg = std.mem.eql(u8, self.uri, ns.svg) or (self.uri.len == 0 and std.mem.indexOfScalar(u8, self.name, ':') == null);
        return if (is_svg) Tag.fromName(self.local()) else null;
    }

    /// The value of the attribute written exactly as `name`.
    pub fn get(self: *const Element, name: []const u8) ?[]const u8 {
        for (self.attributes.items) |a| if (std.mem.eql(u8, a.name, name)) return a.value;
        return null;
    }

    /// The value of the attribute `name` of namespace `uri`, whatever prefix the file uses for it.
    pub fn getNs(self: *const Element, uri: []const u8, name: []const u8) ?[]const u8 {
        for (self.attributes.items) |a| {
            const p = a.prefix();
            if (p.len == 0 or !std.mem.eql(u8, a.local(), name)) continue;
            const bound = self.namespaceOf(p) orelse continue;
            if (std.mem.eql(u8, bound, uri)) return a.value;
        }
        return null;
    }

    /// `href`, or the `xlink:href` of SVG 1.1; SVG 2 says the plain one wins.
    pub fn href(self: *const Element) ?[]const u8 {
        return self.get("href") orelse self.getNs(ns.xlink, "href");
    }

    /// The namespace a prefix stands for here.
    pub fn namespaceOf(self: *const Element, prefix: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, prefix, "xml")) return ns.xml_;
        var at: ?*const Element = self;
        while (at) |e| : (at = e.parent) {
            for (e.attributes.items) |a| {
                if (prefix.len == 0) {
                    if (std.mem.eql(u8, a.name, "xmlns")) return a.value;
                } else if (std.mem.startsWith(u8, a.name, "xmlns:") and std.mem.eql(u8, a.name[6..], prefix)) return a.value;
            }
        }
        return null;
    }

    /// Sets an attribute, keeping its place if it is there already. Both strings are copied.
    pub fn set(self: *Element, name: []const u8, value: []const u8) Allocator.Error!void {
        const a = self.document.allocator();
        const copy = try a.dupe(u8, value);
        for (self.attributes.items) |*at| if (std.mem.eql(u8, at.name, name)) {
            at.value = copy;
            return;
        };
        try self.attributes.append(a, .{ .name = try a.dupe(u8, name), .value = copy });
    }

    pub fn setFmt(self: *Element, name: []const u8, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        const value = try std.fmt.allocPrint(self.document.allocator(), fmt, args);
        try self.set(name, value);
    }

    /// Returns whether there was one.
    pub fn unset(self: *Element, name: []const u8) bool {
        for (self.attributes.items, 0..) |a, i| if (std.mem.eql(u8, a.name, name)) {
            _ = self.attributes.orderedRemove(i);
            return true;
        };
        return false;
    }

    /// Adds `child`, which must belong to the same document, as the last child; it leaves where it was.
    pub fn appendChild(self: *Element, child: *Element) (Allocator.Error || error{WouldLoop})!void {
        try self.insertChild(self.children.items.len, child);
    }

    pub fn insertChild(self: *Element, at_index: usize, child: *Element) (Allocator.Error || error{WouldLoop})!void {
        std.debug.assert(child.document == self.document);
        var at: ?*const Element = self;
        while (at) |e| : (at = e.parent) if (e == child) return error.WouldLoop;
        var where = @min(at_index, self.children.items.len);
        try self.children.ensureUnusedCapacity(self.document.allocator(), 1);
        if (child.parent == self and child.position().? < where) where -= 1;
        child.remove();
        self.children.insertAssumeCapacity(where, .{ .element = child });
        child.parent = self;
    }

    /// The position of this element among its parent's children.
    pub fn position(self: *const Element) ?usize {
        const parent = self.parent orelse return null;
        for (parent.children.items, 0..) |c, i| if (c == .element and c.element == self) return i;
        return null;
    }

    /// Takes the element out of its parent. The root stays where it is.
    pub fn remove(self: *Element) void {
        const i = self.position() orelse return;
        _ = self.parent.?.children.orderedRemove(i);
        self.parent = null;
    }

    pub fn appendText(self: *Element, text: []const u8) Allocator.Error!void {
        const a = self.document.allocator();
        try self.children.append(a, .{ .text = try a.dupe(u8, text) });
    }

    /// The first child element with this local name.
    pub fn childNamed(self: *const Element, name: []const u8) ?*Element {
        for (self.children.items) |c| if (c == .element and std.mem.eql(u8, c.element.local(), name)) return c.element;
        return null;
    }

    pub fn childElements(self: *const Element) ChildIterator {
        return .{ .nodes = self.children.items };
    }

    /// All text inside, in document order. The caller frees it.
    pub fn textContent(self: *Element, gpa: Allocator) Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var stack: std.ArrayList(Node) = .empty;
        defer stack.deinit(gpa);
        try stack.append(gpa, .{ .element = self });
        while (stack.pop()) |n| switch (n) {
            .element => |e| {
                var i = e.children.items.len;
                while (i > 0) {
                    i -= 1;
                    try stack.append(gpa, e.children.items[i]);
                }
            },
            .text, .cdata => |t| try out.appendSlice(gpa, t),
            else => {},
        };
        return out.toOwnedSlice(gpa);
    }

    /// This element and every element inside it, in document order.
    pub fn walk(self: *Element, gpa: Allocator) Walker {
        return .{ .gpa = gpa, .first = self };
    }
};

pub const ChildIterator = struct {
    nodes: []const Node,

    pub fn next(self: *ChildIterator) ?*Element {
        while (self.nodes.len > 0) {
            const n = self.nodes[0];
            self.nodes = self.nodes[1..];
            if (n == .element) return n.element;
        }
        return null;
    }
};

pub const Walker = struct {
    gpa: Allocator,
    first: ?*Element,
    stack: std.ArrayList(*Element) = .empty,

    pub fn deinit(self: *Walker) void {
        self.stack.deinit(self.gpa);
    }

    pub fn next(self: *Walker) Allocator.Error!?*Element {
        const e = if (self.first) |f| f else self.stack.pop() orelse return null;
        self.first = null;
        var i = e.children.items.len;
        while (i > 0) {
            i -= 1;
            const c = e.children.items[i];
            if (c == .element) try self.stack.append(self.gpa, c.element);
        }
        return e;
    }
};

pub const Declaration = struct { version: []const u8 = "1.0", encoding: ?[]const u8 = "UTF-8", standalone: ?bool = null };

pub const ParseOptions = struct {
    /// Most bytes of XML read, after any decompression.
    max_input_bytes: usize = 256 * 1024 * 1024,
    /// Deepest element nesting.
    max_depth: u32 = 256,
    /// Longest run of text or attribute value; pictures held as `data:` addresses are long.
    max_token_bytes: u32 = 64 * 1024 * 1024,
};

pub const ParseError = xml.Error || error{ NotSvg, BadCompression, TooLarge };

pub const WriteOptions = struct {
    /// Compress as `.svgz`.
    gzip: bool = false,
};

/// The general entities a file declares in its own DOCTYPE with a literal value, which Adobe Illustrator and
/// parts of the W3C suite use for whole pieces of markup. They are put in place before parsing, in one pass: a
/// value that refers to another entity is left alone (so no expansion can grow without end) and nothing outside
/// the file is ever read. Null when there is nothing to expand.
fn expandEntities(gpa: Allocator, source: []const u8, limit: usize) (Allocator.Error || error{TooLarge})!?[]u8 {
    const declared = std.mem.indexOf(u8, source[0..@min(source.len, 64 * 1024)], "<!DOCTYPE") orelse return null;
    const open = std.mem.indexOfScalarPos(u8, source, declared, '[') orelse return null;
    // A `>` before the `[` ends the DOCTYPE: there is no internal subset.
    if (std.mem.indexOfScalarPos(u8, source, declared, '>').? < open) return null;

    const Entity = struct { name: []const u8, value: []const u8 };
    var found: [64]Entity = undefined;
    var count: usize = 0;
    var i = open + 1;
    const spaces = " \t\r\n";
    while (i < source.len and source[i] != ']') {
        if (std.mem.startsWith(u8, source[i..], "<!--")) {
            i = if (std.mem.indexOfPos(u8, source, i + 4, "-->")) |end| end + 3 else source.len;
            continue;
        }
        if (source[i] == '"' or source[i] == '\'') {
            i = 1 + (std.mem.indexOfScalarPos(u8, source, i + 1, source[i]) orelse return null);
            continue;
        }
        if (!std.mem.startsWith(u8, source[i..], "<!ENTITY")) {
            i += 1;
            continue;
        }
        var at = i + "<!ENTITY".len;
        while (at < source.len and std.mem.indexOfScalar(u8, spaces, source[at]) != null) at += 1;
        const name_start = at;
        while (at < source.len and std.mem.indexOfScalar(u8, spaces, source[at]) == null) at += 1;
        const name = source[name_start..at];
        while (at < source.len and std.mem.indexOfScalar(u8, spaces, source[at]) != null) at += 1;
        i = at;
        // Parameter (`%`) and external (`SYSTEM`, `PUBLIC`) entities are not taken.
        if (at >= source.len or (source[at] != '"' and source[at] != '\'')) continue;
        const end = std.mem.indexOfScalarPos(u8, source, at + 1, source[at]) orelse return null;
        const value = source[at + 1 .. end];
        i = end + 1;
        if (name.len == 0 or name[0] == '%' or count == found.len or value.len > 64 * 1024) continue;
        found[count] = .{ .name = name, .value = value };
        count += 1;
    }
    if (count == 0 or i >= source.len) return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, source[0..i]);
    while (i < source.len) {
        const c = source[i];
        // References inside comments and CDATA sections are text.
        if (c == '<') {
            const close: ?[]const u8 = if (std.mem.startsWith(u8, source[i..], "<!--")) "-->" else if (std.mem.startsWith(u8, source[i..], "<![CDATA[")) "]]>" else null;
            if (close) |mark| {
                const end = if (std.mem.indexOfPos(u8, source, i + 4, mark)) |e| e + mark.len else source.len;
                try out.appendSlice(gpa, source[i..end]);
                i = end;
                continue;
            }
        }
        if (c == '&') if (std.mem.indexOfScalarPos(u8, source[0..@min(source.len, i + 256)], i + 1, ';')) |semi| {
            const name = source[i + 1 .. semi];
            const value: ?[]const u8 = for (found[0..count]) |e| {
                if (std.mem.eql(u8, e.name, name)) break e.value;
            } else null;
            if (value) |v| {
                try out.appendSlice(gpa, v);
                i = semi + 1;
                if (out.items.len > limit) return error.TooLarge;
                continue;
            }
        };
        try out.append(gpa, c);
        i += 1;
    }
    return try out.toOwnedSlice(gpa);
}

pub const Document = struct {
    arena: *std.heap.ArenaAllocator,
    root: *Element,
    declaration: ?Declaration = null,
    /// Comments, processing instructions and a DOCTYPE before the root element.
    prolog: std.ArrayList(Node) = .empty,
    epilog: std.ArrayList(Node) = .empty,

    pub fn allocator(self: *Document) Allocator {
        return self.arena.allocator();
    }

    /// A new drawing: an `svg` element with its namespace. The document is on the heap so that elements can
    /// point to it; `destroy` frees it.
    pub fn create(gpa: Allocator) Allocator.Error!*Document {
        const self = try empty(gpa);
        errdefer self.destroy();
        self.declaration = .{};
        self.root = try self.newElement("svg", ns.svg);
        try self.root.set("xmlns", ns.svg);
        return self;
    }

    fn empty(gpa: Allocator) Allocator.Error!*Document {
        const self = try gpa.create(Document);
        errdefer gpa.destroy(self);
        const arena = try gpa.create(std.heap.ArenaAllocator);
        arena.* = .init(gpa);
        self.* = .{ .arena = arena, .root = undefined };
        return self;
    }

    pub fn destroy(self: *Document) void {
        const gpa = self.arena.child_allocator;
        self.arena.deinit();
        gpa.destroy(self.arena);
        gpa.destroy(self);
    }

    fn newElement(self: *Document, name: []const u8, uri: []const u8) Allocator.Error!*Element {
        const a = self.allocator();
        const e = try a.create(Element);
        e.* = .{ .document = self, .name = try a.dupe(u8, name), .uri = try a.dupe(u8, uri) };
        return e;
    }

    /// An SVG element not yet in the tree.
    pub fn createElement(self: *Document, name: []const u8) Allocator.Error!*Element {
        return self.newElement(name, if (std.mem.eql(u8, self.root.uri, "")) "" else ns.svg);
    }

    /// Declares `prefix` on the root unless the root declares it already, so that attributes such as
    /// `inkscape:label` can be written.
    pub fn declareNamespace(self: *Document, prefix: []const u8, uri: []const u8) Allocator.Error!void {
        const name = try std.fmt.allocPrint(self.allocator(), "xmlns:{s}", .{prefix});
        if (self.root.get(name) == null) try self.root.set(name, uri);
    }

    /// The first element, in document order, whose `id` (or `xml:id`) is `wanted`.
    pub fn byId(self: *Document, gpa: Allocator, wanted: []const u8) Allocator.Error!?*Element {
        var it = self.root.walk(gpa);
        defer it.deinit();
        while (try it.next()) |e| {
            const id = e.get("id") orelse e.get("xml:id") orelse continue;
            if (std.mem.eql(u8, id, wanted)) return e;
        }
        return null;
    }

    /// Reads SVG, or gzipped SVG (`.svgz`). `diag` receives the line and column of a fault.
    pub fn parse(gpa: Allocator, source: []const u8, options: ParseOptions, diag: ?*xml.Diagnostic) ParseError!*Document {
        var inflated: ?[]u8 = null;
        defer if (inflated) |b| gpa.free(b);
        var bytes = source;
        if (source.len >= 2 and source[0] == 0x1f and source[1] == 0x8b) {
            var in: Io.Reader = .fixed(source);
            const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
            defer gpa.free(window);
            var z: std.compress.flate.Decompress = .init(&in, .gzip, window);
            inflated = z.reader.allocRemaining(gpa, .limited(options.max_input_bytes)) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.StreamTooLong => error.TooLarge,
                error.ReadFailed => error.BadCompression,
            };
            bytes = inflated.?;
        }
        if (bytes.len > options.max_input_bytes) return error.TooLarge;
        const expanded = try expandEntities(gpa, bytes, options.max_input_bytes);
        defer if (expanded) |b| gpa.free(b);
        if (expanded) |b| bytes = b;

        var src: Io.Reader = .fixed(bytes);
        var rd = xml.Reader.init(gpa, &src, .{
            .max_depth = options.max_depth,
            .max_token_bytes = options.max_token_bytes,
            // A tag holds its values, so it may be as long as the longest of them and the rest.
            .max_tag_bytes = options.max_token_bytes +| 16 * 1024 * 1024,
            .entities = &.{},
        }, diag);
        defer rd.deinit();

        const self = try empty(gpa);
        errdefer self.destroy();
        const a = self.allocator();
        var root: ?*Element = null;
        var open: ?*Element = null;
        // Text the reader gives in pieces is joined before it is stored.
        var run: std.ArrayList(u8) = .empty;
        defer run.deinit(gpa);

        while (true) {
            const event = try rd.next();
            if (event != .text and run.items.len > 0) {
                try open.?.children.append(a, .{ .text = try a.dupe(u8, run.items) });
                run.clearRetainingCapacity();
            }
            const outside: *std.ArrayList(Node) = if (root == null) &self.prolog else &self.epilog;
            switch (event) {
                .xml_decl => |d| self.declaration = .{
                    .version = try a.dupe(u8, d.version),
                    // The text is UTF-8 from here on, whatever the file was.
                    .encoding = if (d.encoding != null) "UTF-8" else null,
                    .standalone = d.standalone,
                },
                .doctype => |t| try outside.append(a, .{ .doctype = try a.dupe(u8, t) }),
                .start_element => |s| {
                    const e = try self.newElement(s.name.qualified, s.name.uri);
                    try e.attributes.ensureTotalCapacityPrecise(a, s.attributes.len);
                    for (s.attributes) |at| e.attributes.appendAssumeCapacity(.{ .name = try a.dupe(u8, at.name.qualified), .value = try a.dupe(u8, at.value) });
                    e.expanded = !s.empty;
                    e.parent = open;
                    if (open) |parent| try parent.children.append(a, .{ .element = e }) else root = e;
                    open = e;
                },
                .end_element => open = open.?.parent,
                .text => |t| if (open != null) try run.appendSlice(gpa, t),
                .cdata => |t| if (open) |p| try p.children.append(a, .{ .cdata = try a.dupe(u8, t) }),
                .comment => |t| {
                    const n: Node = .{ .comment = try a.dupe(u8, t) };
                    if (open) |p| try p.children.append(a, n) else try outside.append(a, n);
                },
                .processing_instruction => |p| {
                    const n: Node = .{ .processing_instruction = .{ .target = try a.dupe(u8, p.target), .data = try a.dupe(u8, p.data) } };
                    if (open) |parent| try parent.children.append(a, n) else try outside.append(a, n);
                },
                .end_of_document => break,
            }
        }
        self.root = root orelse return error.NotSvg;
        if (self.root.tag() != .svg) return error.NotSvg;
        return self;
    }

    pub fn write(self: *const Document, gpa: Allocator, out: *Io.Writer, options: WriteOptions) (xml.WriteError || error{WriteFailed})!void {
        if (!options.gzip) return self.writeXml(gpa, out);
        const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
        defer gpa.free(window);
        var buffered: Io.Writer.Allocating = try .initCapacity(gpa, 64);
        defer buffered.deinit();
        var z = try std.compress.flate.Compress.init(&buffered.writer, window, .gzip, .default);
        try self.writeXml(gpa, &z.writer);
        try z.finish();
        try out.writeAll(buffered.written());
    }

    fn writeXml(self: *const Document, gpa: Allocator, out: *Io.Writer) !void {
        var w = xml.Writer.init(gpa, out, .{});
        defer w.deinit();
        if (self.declaration) |d| {
            try w.declarationWith(d.version, d.encoding, d.standalone);
        }
        for (self.prolog.items) |n| {
            try writeLeaf(&w, n);
            try w.lineBreak();
        }
        const Frame = struct { element: *const Element, next: usize };
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(gpa);
        try startElement(&w, self.root);
        try stack.append(gpa, .{ .element = self.root, .next = 0 });
        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            if (top.next == top.element.children.items.len) {
                if (top.element.expanded and top.element.children.items.len == 0) try w.endExpanded() else try w.end();
                _ = stack.pop();
                continue;
            }
            const n = top.element.children.items[top.next];
            top.next += 1;
            if (n == .element) {
                try startElement(&w, n.element);
                try stack.append(gpa, .{ .element = n.element, .next = 0 });
            } else try writeLeaf(&w, n);
        }
        for (self.epilog.items) |n| {
            try w.lineBreak();
            try writeLeaf(&w, n);
        }
        try w.finish();
        try out.writeByte('\n');
    }

    fn startElement(w: *xml.Writer, e: *const Element) !void {
        try w.start(e.name);
        for (e.attributes.items) |a| try w.attribute(a.name, a.value);
    }

    fn writeLeaf(w: *xml.Writer, n: Node) !void {
        switch (n) {
            .text => |t| try w.text(t),
            .cdata => |t| try w.cdata(t),
            .comment => |t| try w.comment(t),
            .processing_instruction => |p| try w.processingInstruction(p.target, p.data),
            .doctype => |t| try w.doctype(t),
            .element => unreachable,
        }
    }

    /// The document as a string. The caller frees it.
    pub fn toString(self: *const Document, gpa: Allocator) (xml.WriteError || error{WriteFailed})![]u8 {
        var aw: Io.Writer.Allocating = .init(gpa);
        errdefer aw.deinit();
        // The only way writing to memory fails is for want of it.
        self.write(gpa, &aw.writer, .{}) catch |e| return if (e == error.WriteFailed) error.OutOfMemory else e;
        return aw.toOwnedSlice();
    }
};

const testing = std.testing;

test "an Inkscape file is written back as it was read" {
    const source =
        \\<?xml version="1.0" encoding="UTF-8" standalone="no"?>
        \\<!-- Created with Inkscape -->
        \\<svg xmlns="http://www.w3.org/2000/svg" xmlns:inkscape="http://www.inkscape.org/namespaces/inkscape" xmlns:sodipodi="http://sodipodi.sourceforge.net/DTD/sodipodi-0.dtd" width="10mm">
        \\  <sodipodi:namedview inkscape:zoom="2"/>
        \\  <g inkscape:groupmode="layer" inkscape:label="Layer 1">
        \\    <text x="1">a &amp; <tspan>b</tspan></text>
        \\    <style><![CDATA[rect { fill: red }]]></style>
        \\    <desc></desc>
        \\  </g>
        \\</svg>
        \\
    ;
    const doc = try Document.parse(testing.allocator, source, .{}, null);
    defer doc.destroy();
    const out = try doc.toString(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(source, out);
    const layer = doc.root.childNamed("g").?;
    try testing.expectEqualStrings("Layer 1", layer.getNs(ns.inkscape, "label").?);
    try testing.expectEqual(Tag.g, layer.tag().?);
    try testing.expect(doc.root.childNamed("namedview").?.tag() == null);
}

test "editing: add, move, remove, look up by id" {
    const gpa = testing.allocator;
    const doc = try Document.create(gpa);
    defer doc.destroy();
    const g = try doc.createElement("g");
    const rect = try doc.createElement("rect");
    try doc.root.appendChild(g);
    try doc.root.appendChild(rect);
    try rect.set("id", "r");
    try rect.setFmt("width", "{d}", .{5});
    try g.appendChild(rect);
    try testing.expectEqual(rect, (try doc.byId(gpa, "r")).?);
    try testing.expectError(error.WouldLoop, rect.appendChild(g));
    try doc.declareNamespace("inkscape", ns.inkscape);
    try g.set("inkscape:label", "one");
    const out = try doc.toString(gpa);
    defer gpa.free(out);
    try testing.expectEqualStrings(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<svg xmlns="http://www.w3.org/2000/svg" xmlns:inkscape="http://www.inkscape.org/namespaces/inkscape"><g inkscape:label="one"><rect id="r" width="5"/></g></svg>
        \\
    , out);
    g.remove();
    try testing.expect(try doc.byId(gpa, "r") == null);
}

test "svgz is read and written, and what is not SVG is refused" {
    const gpa = testing.allocator;
    const doc = try Document.parse(gpa, "<svg xmlns='http://www.w3.org/2000/svg'><title>t</title></svg>", .{}, null);
    defer doc.destroy();
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try doc.write(gpa, &aw.writer, .{ .gzip = true });
    const again = try Document.parse(gpa, aw.written(), .{}, null);
    defer again.destroy();
    try testing.expect(again.root.childNamed("title") != null);
    try testing.expectError(error.NotSvg, Document.parse(gpa, "<html/>", .{}, null));
    try testing.expectError(error.BadCompression, Document.parse(gpa, "\x1f\x8bnonsense", .{}, null));
    try testing.expectError(error.TooLarge, Document.parse(gpa, aw.written(), .{ .max_input_bytes = 20 }, null));
}

test "a document survives every allocation failing in turn" {
    const run = struct {
        fn f(gpa: Allocator) !void {
            const doc = try Document.parse(gpa, "<!--c--><svg xmlns='http://www.w3.org/2000/svg' a='1'><g>t<![CDATA[x]]><?p d?></g></svg>", .{}, null);
            defer doc.destroy();
            const out = try doc.toString(gpa);
            gpa.free(out);
        }
    }.f;
    try testing.checkAllAllocationFailures(testing.allocator, run, .{});
}

test "entities a file declares are put in place, once" {
    const gpa = testing.allocator;
    const doc = try Document.parse(gpa,
        \\<!DOCTYPE svg [
        \\  <!ENTITY box "<rect width='1'/>">
        \\  <!ENTITY c "red">
        \\]>
        \\<svg xmlns="http://www.w3.org/2000/svg" fill="&c;">&box;&box;<!-- &box; --></svg>
    , .{}, null);
    defer doc.destroy();
    try testing.expectEqualStrings("red", doc.root.get("fill").?);
    var it = doc.root.childElements();
    try testing.expectEqualStrings("rect", it.next().?.local());
    try testing.expect(it.next() != null and it.next() == null);
    // One that refers to another is not expanded, so nothing can grow without end.
    try testing.expectError(error.UndefinedEntity, Document.parse(gpa, "<!DOCTYPE svg [<!ENTITY a 'x'><!ENTITY b '&a;&a;'>]><svg>&b;</svg>", .{}, null));
    const big = "<!DOCTYPE svg [<!ENTITY a 'xxxxxxxxxxxxxxxx'>]><svg>&a;&a;&a;&a;</svg>";
    try testing.expectError(error.TooLarge, Document.parse(gpa, big, .{ .max_input_bytes = big.len + 4 }, null));
}

test "a picture of tens of megabytes held in one attribute is read" {
    const gpa = testing.allocator;
    const head = "<svg xmlns='http://www.w3.org/2000/svg'><image href='data:image/png;base64,";
    const tail = "'/></svg>";
    const big = try gpa.alloc(u8, head.len + 40 * 1024 * 1024 + tail.len);
    defer gpa.free(big);
    @memset(big, 'A');
    @memcpy(big[0..head.len], head);
    @memcpy(big[big.len - tail.len ..], tail);
    const d = try Document.parse(gpa, big, .{}, null);
    d.destroy();
}
