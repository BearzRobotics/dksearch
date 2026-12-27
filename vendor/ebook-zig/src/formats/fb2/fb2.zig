// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! FictionBook 2 (`.fb2`), after the schema `FictionBook.xsd`
//! (github.com/gribuser/fb2, namespace
//! `http://www.gribuser.ru/xml/fictionbook/2.0`).
//!
//! The one XML file is turned into XHTML documents at `open`: each section
//! directly in the main body is a document, and each further body (notes,
//! comments) is one more. Links, footnotes and pictures are rewritten to
//! match, so the rest of the library treats the book like any other.
//!
//! The book's own `stylesheet` is not applied: it is written for FictionBook's
//! element names. Elements the schema does not have are replaced by their
//! content.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("../../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("../../limits.zig").Limits;
const xmldoc = @import("../../xmldoc.zig");
const charset = @import("charset.zig");
const Element = xmldoc.Element;

const OOM = mem.Allocator.Error;

pub const namespace = "http://www.gribuser.ru/xml/fictionbook/2.0";
const xlink = "http://www.w3.org/1999/xlink";

pub const style_path = "style.css";
const style_sheet =
    \\h1, h2, h3, h4, h5, h6 { text-align: center }
    \\p { margin-top: 0; margin-bottom: 0; text-indent: 1.5em }
    \\.title { text-indent: 0 }
    \\.subtitle { text-align: center; font-weight: bold; text-indent: 0; margin-top: 1em; margin-bottom: 1em }
    \\.epigraph { margin-left: 4em; font-style: italic }
    \\.cite { margin-left: 2em; margin-right: 2em; margin-top: 1em; margin-bottom: 1em }
    \\.annotation { margin-left: 2em; margin-right: 2em }
    \\.poem { margin-left: 3em; margin-top: 1em; margin-bottom: 1em }
    \\.stanza { margin-bottom: 1em }
    \\.v { text-indent: 0 }
    \\.text-author { text-align: right; font-style: italic }
    \\
;

pub const File = struct {
    name: []const u8,
    bytes: []const u8,
    /// False for notes and comments, which are reached through links.
    linear: bool,
};

pub const Picture = struct {
    name: []const u8,
    media_type: []const u8,
    /// As written; `Book.picture` decodes it.
    base64: []const u8,
};

pub const Person = struct {
    name: []const u8,
    file_as: []const u8,
    translator: bool,
};

pub const Entry = struct {
    label: []const u8,
    part: u32,
    fragment: []const u8,
    /// Index of the enclosing entry, which comes earlier.
    parent: ?u32,
};

pub const Info = struct {
    title: []const u8 = "",
    people: []const Person = &.{},
    genres: []const []const u8 = &.{},
    language: []const u8 = "",
    description: []const u8 = "",
    date: []const u8 = "",
    publisher: []const u8 = "",
    identifier: []const u8 = "",
    series: []const u8 = "",
    series_number: []const u8 = "",
};

pub const Book = struct {
    arena: std.heap.ArenaAllocator,
    limits: Limits,
    info: Info,
    parts: []const File,
    pictures: []const Picture,
    toc: []const Entry,
    /// Index into `pictures`.
    cover: ?u32,

    pub fn open(gpa: mem.Allocator, bytes: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Book {
        if (bytes.len > limits.max_xml_bytes) {
            Diagnostic.report(diag, .limit_xml, "", null);
            return error.LimitExceeded;
        }
        const utf8 = try charset.transcode(gpa, bytes);
        defer if (utf8) |u| gpa.free(u);
        // Cyrillic letters double in length.
        var widened = limits;
        if (utf8 != null) widened.max_xml_bytes = limits.max_xml_bytes *| 3;
        var doc = try xmldoc.parseWith(gpa, utf8 orelse bytes, "", widened, .{ .xhtml_entities = true }, diag);
        defer doc.deinit();
        if (!mem.eql(u8, doc.root.name.local, "FictionBook")) {
            Diagnostic.report(diag, .fb2_invalid, "", null);
            return error.InvalidPublication;
        }

        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        var b: Builder = .{ .a = arena.allocator(), .limits = limits, .diag = diag };
        try b.read(doc.root);
        return .{
            .limits = limits,
            .info = b.info,
            .parts = b.parts.items,
            .pictures = b.pictures.items,
            .toc = b.toc.items,
            .cover = b.cover,
            // Copied last: it must hold everything allocated from it.
            .arena = arena,
        };
    }

    pub fn deinit(b: *Book) void {
        b.arena.deinit();
        b.* = undefined;
    }

    /// The decoded bytes of `pictures[index]`; the caller frees them.
    pub fn picture(b: *const Book, gpa: mem.Allocator, index: usize, diag: ?*Diagnostic) Error![]u8 {
        // Spaces, line breaks and missing padding are all common.
        var packed_text = try gpa.alloc(u8, b.pictures[index].base64.len);
        defer gpa.free(packed_text);
        var n: usize = 0;
        for (b.pictures[index].base64) |c| {
            if (std.ascii.isWhitespace(c) or c == '=') continue;
            packed_text[n] = c;
            n += 1;
        }
        const decoder = std.base64.standard_no_pad.Decoder;
        const length = decoder.calcSizeForSlice(packed_text[0..n]) catch return bad(diag);
        const out = try gpa.alloc(u8, length);
        errdefer gpa.free(out);
        decoder.decode(out, packed_text[0..n]) catch return bad(diag);
        return out;
    }

    fn bad(diag: ?*Diagnostic) Error {
        Diagnostic.report(diag, .fb2_binary_invalid, "", null);
        return error.CorruptEntry;
    }
};

/// A section that becomes, or is part of, one document.
const Plan = struct {
    body: *const Element,
    /// The sections of this document; the whole body for notes.
    section: ?*const Element,
    /// The first document of the main body also has the body's own title.
    front: bool,
    notes: ?Notes,
};

const Notes = enum { footnote, endnote };

const Builder = struct {
    a: mem.Allocator,
    limits: Limits,
    diag: ?*Diagnostic,
    info: Info = .{},
    parts: std.ArrayList(File) = .empty,
    pictures: std.ArrayList(Picture) = .empty,
    toc: std.ArrayList(Entry) = .empty,
    cover: ?u32 = null,
    /// Picture index by the `binary` id.
    picture_ids: std.StringHashMapUnmanaged(u32) = .empty,
    /// The document that holds each id.
    ids: std.StringHashMapUnmanaged(Place) = .empty,
    // The document being written.
    out: std.ArrayList(u8) = .empty,
    part: u32 = 0,
    notes: ?Notes = null,
    made_ids: u32 = 0,

    const Place = struct { part: u32, note: bool };

    fn read(b: *Builder, root: *const Element) Error!void {
        // Pictures first: the description and the text refer to them.
        var it = root.elements();
        while (it.next()) |el| {
            if (!mem.eql(u8, el.name.local, "binary")) continue;
            const id = idOf(el) orelse continue;
            if (b.pictures.items.len == b.limits.max_package_entries) return b.tooMany();
            const slot = try b.picture_ids.getOrPut(b.a, try b.a.dupe(u8, id));
            if (slot.found_existing) continue;
            slot.value_ptr.* = @intCast(b.pictures.items.len);
            const declared = el.attr("content-type") orelse "";
            const media_type = imageType(declared);
            try b.pictures.append(b.a, .{
                .name = try std.fmt.allocPrint(b.a, "images/{d}{s}", .{ b.pictures.items.len + 1, extension(media_type) }),
                .media_type = media_type,
                .base64 = try b.a.dupe(u8, try xmldoc.ownText(b.a, el)),
            });
        }
        if (childOf(root, "description")) |d| try b.description(d);

        var plans: std.ArrayList(Plan) = .empty;
        var main = true;
        it = root.elements();
        while (it.next()) |body| {
            if (!mem.eql(u8, body.name.local, "body")) continue;
            if (!main) {
                const name = body.attr("name") orelse "";
                const kind: Notes = if (mem.eql(u8, name, "comments")) .endnote else .footnote;
                try plans.append(b.a, .{ .body = body, .section = null, .front = true, .notes = kind });
                continue;
            }
            main = false;
            var front = true;
            var sections = body.elements();
            while (sections.next()) |s| {
                if (!mem.eql(u8, s.name.local, "section")) continue;
                if (plans.items.len == b.limits.max_package_entries) return b.tooMany();
                try plans.append(b.a, .{ .body = body, .section = s, .front = front, .notes = null });
                front = false;
            }
            // A body without sections is still shown.
            if (front) try plans.append(b.a, .{ .body = body, .section = null, .front = true, .notes = null });
        }
        if (plans.items.len == 0) {
            Diagnostic.report(b.diag, .fb2_invalid, "", null);
            return error.InvalidPublication;
        }

        // Where every id is, so that links can be written.
        for (plans.items, 0..) |plan, i| {
            const place: Place = .{ .part = @intCast(i), .note = plan.notes != null };
            if (plan.section) |s| {
                try b.index(s, place);
                if (plan.front) {
                    var front = plan.body.elements();
                    while (front.next()) |el| {
                        if (!mem.eql(u8, el.name.local, "section")) try b.index(el, place);
                    }
                }
            } else try b.index(plan.body, place);
        }
        for (plans.items, 0..) |plan, i| try b.document(plan, @intCast(i));
    }

    fn tooMany(b: *Builder) Error {
        Diagnostic.report(b.diag, .limit_package_entries, "", null);
        return error.LimitExceeded;
    }

    /// Recursion is bounded by the XML depth limit, here and below.
    fn index(b: *Builder, el: *const Element, place: Place) OOM!void {
        if (idOf(el)) |id| {
            const slot = try b.ids.getOrPut(b.a, id);
            if (!slot.found_existing) {
                slot.key_ptr.* = try b.a.dupe(u8, id);
                slot.value_ptr.* = place;
            }
        }
        var it = el.elements();
        while (it.next()) |child| try b.index(child, place);
    }

    // ------------------------------------------------------------ documents

    fn document(b: *Builder, plan: Plan, number: u32) Error!void {
        b.out = .empty;
        b.part = number;
        b.notes = plan.notes;
        try b.raw("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<html xmlns=\"http://www.w3.org/1999/xhtml\" xmlns:epub=\"http://www.idpf.org/2007/ops\"><head><link rel=\"stylesheet\" href=\"" ++ style_path ++ "\"/></head><body>");
        const body_lang = langOf(plan.body);
        if (body_lang.len != 0) {
            try b.raw("<div lang=\"");
            try b.escaped(body_lang);
            try b.raw("\">");
        }
        if (plan.front) {
            var it = plan.body.elements();
            while (it.next()) |el| {
                if (mem.eql(u8, el.name.local, "section")) continue;
                if (mem.eql(u8, el.name.local, "title")) {
                    const anchor = try b.heading(el, 1);
                    if (plan.notes != null or plan.section != null) try b.entry(el, anchor, null);
                } else try b.element(el, 1);
            }
        }
        if (plan.section) |s| {
            try b.section(s, 1, null);
        } else {
            var it = plan.body.elements();
            while (it.next()) |el| {
                if (mem.eql(u8, el.name.local, "section")) try b.section(el, 1, null);
            }
        }
        if (body_lang.len != 0) try b.raw("</div>");
        try b.raw("</body></html>\n");
        try b.parts.append(b.a, .{
            .name = try partName(b.a, number),
            .bytes = b.out.items,
            .linear = plan.notes == null,
        });
    }

    fn section(b: *Builder, el: *const Element, depth: u32, parent: ?u32) Error!void {
        // A note is a section of the notes body, however deep its siblings go.
        const title = childOf(el, "title");
        const note = b.notes != null and idOf(el) != null;
        try b.raw(if (note) "<aside" else "<section");
        if (note) try b.raw(if (b.notes.? == .footnote) " epub:type=\"footnote\"" else " epub:type=\"endnote\"");
        try b.common(el);
        var anchor: []const u8 = idOf(el) orelse "";
        // The contents list what has a title, outside the notes.
        const listed = title != null and b.notes == null;
        if (listed and anchor.len == 0) {
            // Not an id the book has.
            while (true) {
                b.made_ids += 1;
                anchor = try std.fmt.allocPrint(b.a, "toc-{d}", .{b.made_ids});
                if (!b.ids.contains(anchor)) break;
            }
            try b.raw(" id=\"");
            try b.raw(anchor);
            try b.raw("\"");
        }
        try b.raw(">");
        var inside = parent;
        if (listed) {
            const before = b.toc.items.len;
            try b.entry(title.?, anchor, parent);
            if (b.toc.items.len > before) inside = @intCast(before);
        }
        for (el.children) |node| switch (node) {
            .element => |child| {
                if (mem.eql(u8, child.name.local, "section")) {
                    try b.section(child, depth + 1, inside);
                } else if (mem.eql(u8, child.name.local, "title")) {
                    _ = try b.heading(child, depth);
                } else try b.element(child, depth);
            },
            // Not allowed here, but a reader should still see it.
            .text, .cdata => |t| if (mem.trim(u8, t, " \t\r\n").len != 0) try b.escaped(t),
            else => {},
        };
        try b.raw(if (note) "</aside>" else "</section>");
    }

    fn entry(b: *Builder, title: *const Element, anchor: []const u8, parent: ?u32) OOM!void {
        const label = try b.plain(title, " ");
        if (label.len == 0 or b.toc.items.len == b.limits.max_package_entries) return;
        try b.toc.append(b.a, .{ .label = label, .part = b.part, .fragment = try b.a.dupe(u8, anchor), .parent = parent });
    }

    /// A `title`: its paragraphs as lines of one heading. Returns its anchor.
    fn heading(b: *Builder, el: *const Element, depth: u32) Error![]const u8 {
        const level: u8 = @intCast(@min(depth, 6));
        try b.raw("<h");
        try b.out.append(b.a, '0' + level);
        try b.raw(" class=\"title\"");
        try b.common(el);
        try b.raw(">");
        var first = true;
        var it = el.elements();
        while (it.next()) |line| {
            if (!first) try b.raw("<br/>");
            first = false;
            if (mem.eql(u8, line.name.local, "empty-line")) continue;
            if (idOf(line)) |id| {
                try b.raw("<span id=\"");
                try b.escaped(id);
                try b.raw("\"></span>");
            }
            try b.content(line, depth);
        }
        try b.raw("</h");
        try b.out.append(b.a, '0' + level);
        try b.raw(">");
        return idOf(el) orelse "";
    }

    /// `id` and `xml:lang`.
    fn common(b: *Builder, el: *const Element) OOM!void {
        if (idOf(el)) |id| {
            try b.raw(" id=\"");
            try b.escaped(id);
            try b.raw("\"");
        }
        const lang = langOf(el);
        if (lang.len != 0) {
            try b.raw(" lang=\"");
            try b.escaped(lang);
            try b.raw("\"");
        }
    }

    fn wrap(b: *Builder, el: *const Element, tag: []const u8, class: []const u8, depth: u32) Error!void {
        try b.raw("<");
        try b.raw(tag);
        if (class.len != 0) {
            try b.raw(" class=\"");
            try b.raw(class);
            try b.raw("\"");
        }
        try b.common(el);
        try b.raw(">");
        try b.content(el, depth);
        try b.raw("</");
        try b.raw(tag);
        try b.raw(">");
    }

    fn content(b: *Builder, el: *const Element, depth: u32) Error!void {
        for (el.children) |c| switch (c) {
            .text, .cdata => |t| {
                // Line breaks between block elements are not text.
                if (isBlockContainer(el.name.local) and mem.trim(u8, t, " \t\r\n").len == 0) continue;
                try b.escaped(t);
            },
            .element => |child| try b.element(child, depth),
            else => {},
        };
    }

    fn element(b: *Builder, el: *const Element, depth: u32) Error!void {
        // Output is a bounded multiple of the input; this catches a mistake.
        if (b.out.items.len > b.limits.max_entry_bytes) {
            Diagnostic.report(b.diag, .limit_entry_bytes, "", null);
            return error.LimitExceeded;
        }
        const name = el.name.local;
        const blocks = [_][3][]const u8{
            .{ "p", "p", "" },                         .{ "v", "p", "v" },
            .{ "subtitle", "p", "subtitle" },          .{ "text-author", "p", "text-author" },
            .{ "epigraph", "blockquote", "epigraph" }, .{ "cite", "blockquote", "cite" },
            .{ "poem", "div", "poem" },                .{ "stanza", "div", "stanza" },
            .{ "annotation", "div", "annotation" },    .{ "date", "p", "text-author" },
            .{ "emphasis", "em", "" },                 .{ "strong", "strong", "" },
            .{ "strikethrough", "s", "" },             .{ "sub", "sub", "" },
            .{ "sup", "sup", "" },                     .{ "code", "code", "" },
        };
        for (blocks) |known| if (mem.eql(u8, name, known[0])) return b.wrap(el, known[1], known[2], depth);
        if (mem.eql(u8, name, "title")) {
            _ = try b.heading(el, depth + 1);
        } else if (mem.eql(u8, name, "empty-line")) {
            try b.raw("<p class=\"empty-line\">\u{a0}</p>");
        } else if (mem.eql(u8, name, "image")) {
            try b.image(el);
        } else if (mem.eql(u8, name, "a")) {
            try b.link(el, depth);
        } else if (mem.eql(u8, name, "style")) {
            try b.wrap(el, "span", "", depth);
        } else if (mem.eql(u8, name, "table") or mem.eql(u8, name, "tr") or mem.eql(u8, name, "th") or mem.eql(u8, name, "td")) {
            try b.raw("<");
            try b.raw(name);
            try b.common(el);
            for ([_][]const u8{ "colspan", "rowspan" }) |attribute| {
                const value = std.fmt.parseInt(u16, el.attr(attribute) orelse continue, 10) catch continue;
                try b.out.print(b.a, " {s}=\"{d}\"", .{ attribute, value });
            }
            if (el.attr("align")) |value| for ([_][]const u8{ "left", "right", "center" }) |known| {
                if (mem.eql(u8, value, known)) try b.out.print(b.a, " style=\"text-align:{s}\"", .{known});
            };
            try b.raw(">");
            try b.content(el, depth);
            try b.raw("</");
            try b.raw(name);
            try b.raw(">");
        } else try b.content(el, depth);
    }

    fn image(b: *Builder, el: *const Element) OOM!void {
        const found = hrefOf(el);
        const id = if (mem.startsWith(u8, found, "#")) found[1..] else return;
        const n = b.picture_ids.get(id) orelse return;
        try b.raw("<img src=\"");
        try b.raw(b.pictures.items[n].name);
        try b.raw("\" alt=\"");
        try b.escaped(el.attr("alt") orelse "");
        try b.raw("\"");
        if (idOf(el)) |own| {
            try b.raw(" id=\"");
            try b.escaped(own);
            try b.raw("\"");
        }
        try b.raw("/>");
    }

    fn link(b: *Builder, el: *const Element, depth: u32) Error!void {
        const href = hrefOf(el);
        try b.raw("<a");
        if (mem.startsWith(u8, href, "#")) {
            if (b.ids.get(href[1..])) |place| {
                try b.raw(" href=\"");
                if (place.part != b.part) try b.raw(try partName(b.a, place.part));
                try b.raw("#");
                try b.escaped(href[1..]);
                try b.raw("\"");
                const marked = mem.eql(u8, el.attr("type") orelse "", "note");
                if (marked or (place.note and b.notes == null)) try b.raw(" epub:type=\"noteref\"");
            }
        } else if (href.len != 0) {
            try b.raw(" href=\"");
            try b.escaped(href);
            try b.raw("\"");
        }
        try b.raw(">");
        try b.content(el, depth);
        try b.raw("</a>");
    }

    fn raw(b: *Builder, bytes: []const u8) OOM!void {
        try b.out.appendSlice(b.a, bytes);
    }

    fn escaped(b: *Builder, bytes: []const u8) OOM!void {
        for (bytes) |c| switch (c) {
            '&' => try b.raw("&amp;"),
            '<' => try b.raw("&lt;"),
            '>' => try b.raw("&gt;"),
            '"' => try b.raw("&quot;"),
            else => try b.out.append(b.a, c),
        };
    }

    // ------------------------------------------------------------ description

    /// The text of `el` on one line, with `between` its child elements.
    fn plain(b: *Builder, el: *const Element, between: []const u8) OOM![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var it = el.elements();
        var any = false;
        while (it.next()) |child| {
            any = true;
            const found = mem.trim(u8, try child.textContent(b.a), " \t\r\n");
            if (found.len == 0) continue;
            if (out.items.len != 0) try out.appendSlice(b.a, between);
            try out.appendSlice(b.a, found);
        }
        if (any) return out.items;
        return mem.trim(u8, try el.textContent(b.a), " \t\r\n");
    }

    fn childText(b: *Builder, el: *const Element, name: []const u8) OOM![]const u8 {
        const found = childOf(el, name) orelse return "";
        return b.plain(found, " ");
    }

    fn person(b: *Builder, el: *const Element, translator: bool) OOM!?Person {
        var name: std.ArrayList(u8) = .empty;
        for ([_][]const u8{ "first-name", "middle-name", "last-name" }) |field| {
            const value = try b.childText(el, field);
            if (value.len == 0) continue;
            if (name.items.len != 0) try name.append(b.a, ' ');
            try name.appendSlice(b.a, value);
        }
        if (name.items.len == 0) {
            const nickname = try b.childText(el, "nickname");
            if (nickname.len == 0) return null;
            return .{ .name = nickname, .file_as = "", .translator = translator };
        }
        const last = try b.childText(el, "last-name");
        var file_as: []const u8 = "";
        if (last.len != 0 and last.len + 1 < name.items.len) {
            file_as = try std.fmt.allocPrint(b.a, "{s}, {s}", .{ last, mem.trimEnd(u8, name.items[0 .. name.items.len - last.len], " ") });
        }
        return .{ .name = name.items, .file_as = file_as, .translator = translator };
    }

    fn description(b: *Builder, el: *const Element) Error!void {
        const info = &b.info;
        var people: std.ArrayList(Person) = .empty;
        var genres: std.ArrayList([]const u8) = .empty;
        if (childOf(el, "title-info")) |title| {
            info.title = try b.childText(title, "book-title");
            info.language = try b.childText(title, "lang");
            if (childOf(title, "annotation")) |a| info.description = try b.plain(a, "\n");
            if (childOf(title, "date")) |d| info.date = try b.a.dupe(u8, d.attr("value") orelse try b.plain(d, " "));
            if (childOf(title, "sequence")) |s| {
                info.series = try b.a.dupe(u8, s.attr("name") orelse "");
                info.series_number = try b.a.dupe(u8, s.attr("number") orelse "");
            }
            var it = title.elements();
            while (it.next()) |child| {
                if (people.items.len + genres.items.len >= 256) break;
                const translator = mem.eql(u8, child.name.local, "translator");
                if (translator or mem.eql(u8, child.name.local, "author")) {
                    if (try b.person(child, translator)) |p| try people.append(b.a, p);
                } else if (mem.eql(u8, child.name.local, "genre")) {
                    try genres.append(b.a, try b.plain(child, " "));
                }
            }
            if (childOf(title, "coverpage")) |cover| if (childOf(cover, "image")) |img| {
                const href = hrefOf(img);
                if (mem.startsWith(u8, href, "#")) b.cover = b.picture_ids.get(href[1..]);
            };
        }
        if (childOf(el, "publish-info")) |publish| {
            info.publisher = try b.childText(publish, "publisher");
            info.identifier = try b.childText(publish, "isbn");
        }
        if (info.identifier.len == 0) {
            if (childOf(el, "document-info")) |d| info.identifier = try b.childText(d, "id");
        }
        info.people = people.items;
        info.genres = genres.items;
    }
};

/// The first child element named `local`, whatever prefix the file gives the
/// FictionBook namespace (the rest of this module matches local names too).
fn childOf(el: *const Element, local: []const u8) ?*const Element {
    var it = el.elements();
    while (it.next()) |c| if (mem.eql(u8, c.name.local, local)) return c;
    return null;
}

/// `id`, if it is not empty: `id=""` is no id (the schema's type is xs:ID).
fn idOf(el: *const Element) ?[]const u8 {
    const id = el.attr("id") orelse return null;
    return if (id.len == 0) null else id;
}

fn partName(a: mem.Allocator, number: u32) OOM![]const u8 {
    return std.fmt.allocPrint(a, "part{d:0>4}.xhtml", .{number});
}

/// `xml:lang`, unless it is longer than a language tag: the body's is repeated
/// in every document made from it.
fn langOf(el: *const Element) []const u8 {
    const lang = el.attrNs(xmldoc.xml_namespace, "lang") orelse "";
    return if (lang.len > 64) "" else lang;
}

/// `xlink:href`, whatever prefix the file gave the namespace.
fn hrefOf(el: *const Element) []const u8 {
    return el.attrNs(xlink, "href") orelse el.attr("href") orelse "";
}

fn isBlockContainer(name: []const u8) bool {
    const names = [_][]const u8{ "body", "section", "title", "epigraph", "cite", "poem", "stanza", "annotation", "table", "tr" };
    for (names) |n| if (mem.eql(u8, name, n)) return true;
    return false;
}

fn imageType(declared: []const u8) []const u8 {
    const known = [_][]const u8{ "image/jpeg", "image/png", "image/gif", "image/svg+xml", "image/webp" };
    for (known) |k| if (std.ascii.eqlIgnoreCase(declared, k)) return k;
    if (std.ascii.eqlIgnoreCase(declared, "image/jpg")) return "image/jpeg";
    return "application/octet-stream";
}

fn extension(media_type: []const u8) []const u8 {
    const known = [_][2][]const u8{
        .{ "image/jpeg", ".jpg" },    .{ "image/png", ".png" },   .{ "image/gif", ".gif" },
        .{ "image/svg+xml", ".svg" }, .{ "image/webp", ".webp" },
    };
    for (known) |k| if (mem.eql(u8, media_type, k[0])) return k[1];
    return "";
}

/// The style sheet every converted document links.
pub fn styleSheet() []const u8 {
    return style_sheet;
}
