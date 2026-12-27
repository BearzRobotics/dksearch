// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! The markup inside a MOBI book's text, converted to well-formed XHTML.
//!
//! MOBI text is HTML 3.2-era markup, not XML: attribute values are often
//! unquoted, `<br>` and `<img>` are never closed, tags may be left open, and
//! links point at byte offsets in the text (`<a filepos=0001234>`) instead of
//! names. There is no specification; the behaviour below was derived from the
//! community documentation (https://wiki.mobileread.com/wiki/MOBI) and from
//! what 47 real books contain (see docs/standards.md).
//!
//! The conversion, in order of what a reader needs:
//! - Tags and attribute names are lower-cased; attribute values are quoted and
//!   escaped; void elements (`br`, `hr`, `img`, ...) are written closed.
//! - Elements are balanced: an end tag closes everything opened since its
//!   start tag; one with no start tag is dropped; open elements are closed at
//!   the end. Each repair is counted in `Stats`.
//! - `filepos` links become `href="#filepos-N"`, and an empty
//!   `<a id="filepos-N"/>` is written where byte N of the source text is.
//! - `<img recindex=N>` becomes `<img src="images/N">`; `Mobi.image` returns
//!   the picture. (`images/N` is a name for the reader to resolve, not a file.)
//! - `mbp:*` tags (page breaks, sections) become `div class="mbp-..."`;
//!   `idx:*` and other prefixed tags become `span class="..."`.
//! - `<head>` is dropped except `<guide><reference>`, which is returned as
//!   `Xhtml.guide`; `<html>` and `<body>` are replaced by this module's own. A
//!   head that is not closed ends at `<body>`, at an element that a head
//!   cannot hold or at text, as in HTML (`Stats.unclosed_head`).
//! - Text is converted to UTF-8 from UTF-8 or windows-1252. Named entities
//!   are the XHTML set; an unknown `&name;` is kept as literal text. Bytes
//!   that cannot be valid XML (bad UTF-8, control characters) are replaced
//!   with U+FFFD or dropped, and counted.
//!
//! The result is a faithful transcription, not a restyling: presentation
//! attributes such as `size` and `color` are kept for a renderer to interpret.

const std = @import("std");
const mem = std.mem;
const xml = @import("xml");

const diagnostics = @import("../../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("../../limits.zig").Limits;

pub const Charset = enum { utf8, windows_1252 };

pub const GuideRef = struct {
    /// `toc`, `start`, `text`, ... as written.
    type: []const u8,
    title: []const u8,
    /// Byte offset in the source text; null if absent or not a number.
    filepos: ?u32,
};

/// What had to be repaired. All zero for a book that was well formed.
pub const Stats = struct {
    unmatched_end_tags: u32 = 0,
    /// Elements closed implicitly (by an end tag of an ancestor, or at the end).
    auto_closed: u32 = 0,
    invalid_bytes: u32 = 0,
    unknown_entities: u32 = 0,
    duplicate_attributes: u32 = 0,
    bad_attribute_names: u32 = 0,
    /// A `filepos` that points past the end of the text (anchor placed at the end).
    filepos_past_end: u32 = 0,
    /// Elements nested deeper than the limit, written as empty elements instead.
    depth_clamped: u32 = 0,
    /// A `<head>` that was never closed; the first element or text that
    /// cannot belong to a head ended it, as in HTML.
    unclosed_head: u32 = 0,
    /// A byte offset that fell inside a character or entity; the anchor was
    /// moved to the end of it.
    split_positions: u32 = 0,
};

pub const Xhtml = struct {
    arena: std.heap.ArenaAllocator,
    /// UTF-8 XHTML document.
    bytes: []const u8,
    guide: []const GuideRef,
    stats: Stats,
    /// Largest `recindex` seen; 0 if there are no pictures.
    max_image_index: u32,

    pub fn deinit(x: *Xhtml) void {
        x.arena.deinit();
        x.* = undefined;
    }
};

const void_elements = [_][]const u8{ "br", "hr", "img", "meta", "link", "input", "col", "area", "base", "param", "wbr", "embed", "source", "track", "basefont", "frame", "isindex" };

/// Elements a head may hold; any other start tag, or text, ends a head that
/// was not closed.
fn isHeadElement(name: []const u8) bool {
    for ([_][]const u8{ "title", "meta", "link", "style", "script", "base", "basefont", "noscript", "template" }) |h| {
        if (mem.eql(u8, h, name)) return true;
    }
    return isMetadata(name);
}

/// The Open eBook (OEB 1.x) metadata that Mobipocket books carry in their
/// head: `<metadata>`, `<dc-metadata>`, `<x-metadata>` and `<dc:Title>`, ...
fn isMetadata(name: []const u8) bool {
    return mem.endsWith(u8, name, "metadata") or mem.startsWith(u8, name, "dc:") or mem.startsWith(u8, name, "dc-");
}

/// Head elements whose content is text that is not for the reader.
fn isHeadText(name: []const u8) bool {
    for ([_][]const u8{ "title", "style", "script", "noscript", "template" }) |h| {
        if (mem.eql(u8, h, name)) return true;
    }
    return isMetadata(name);
}

fn isVoid(name: []const u8) bool {
    for (void_elements) |v| if (mem.eql(u8, v, name)) return true;
    return false;
}

// -------------------------------------------------------------- lexer

const Attr = struct { name: []const u8, value: []const u8 };

const Token = union(enum) {
    text: struct { start: usize, end: usize },
    start: struct { start: usize, name: []const u8, self_closing: bool },
    end: struct { start: usize, name: []const u8 },
    /// A comment, declaration or processing instruction.
    skipped: usize,
};

const Lexer = struct {
    text: []const u8,
    pos: usize = 0,
    /// Attributes of the last start tag; borrowed from `text`.
    attrs: std.ArrayList(Attr) = .empty,

    fn isTagStart(l: *const Lexer, i: usize) bool {
        if (l.text[i] != '<' or i + 1 >= l.text.len) return false;
        const c = l.text[i + 1];
        return std.ascii.isAlphabetic(c) or c == '/' or c == '!' or c == '?';
    }

    fn next(l: *Lexer, gpa: mem.Allocator) mem.Allocator.Error!?Token {
        const t = l.text;
        if (l.pos >= t.len) return null;
        const start = l.pos;
        if (!l.isTagStart(start)) {
            var i = start + 1;
            while (i < t.len and !l.isTagStart(i)) i += 1;
            l.pos = i;
            return .{ .text = .{ .start = start, .end = i } };
        }
        const c = t[start + 1];
        if (c == '!' or c == '?') {
            if (mem.startsWith(u8, t[start..], "<!-->")) {
                // An empty comment (HTML Standard, "abrupt closing of empty comment").
                l.pos = start + 5;
            } else if (mem.startsWith(u8, t[start..], "<!--->")) {
                l.pos = start + 6;
            } else if (mem.startsWith(u8, t[start..], "<!--")) {
                l.pos = if (mem.indexOfPos(u8, t, start + 4, "-->")) |e| e + 3 else t.len;
            } else l.pos = if (mem.indexOfScalarPos(u8, t, start + 2, '>')) |e| e + 1 else t.len;
            return .{ .skipped = start };
        }
        if (c == '/') {
            var i = start + 2;
            const name_start = i;
            while (i < t.len and isNameChar(t[i])) i += 1;
            const name = t[name_start..i];
            l.pos = if (mem.indexOfScalarPos(u8, t, i, '>')) |e| e + 1 else t.len;
            if (name.len == 0) return .{ .skipped = start };
            return .{ .end = .{ .start = start, .name = name } };
        }
        // Start tag.
        var i = start + 1;
        const name_start = i;
        while (i < t.len and isNameChar(t[i])) i += 1;
        const name = t[name_start..i];
        l.attrs.clearRetainingCapacity();
        var self_closing = false;
        while (i < t.len) {
            while (i < t.len and isSpace(t[i])) i += 1;
            if (i >= t.len) break;
            if (t[i] == '>') {
                i += 1;
                break;
            }
            if (t[i] == '/') {
                i += 1;
                if (i < t.len and t[i] == '>') {
                    self_closing = true;
                    i += 1;
                    break;
                }
                continue;
            }
            const an_start = i;
            while (i < t.len and !isSpace(t[i]) and t[i] != '=' and t[i] != '>' and t[i] != '/') i += 1;
            const an = t[an_start..i];
            while (i < t.len and isSpace(t[i])) i += 1;
            var value: []const u8 = "";
            if (i < t.len and t[i] == '=') {
                i += 1;
                while (i < t.len and isSpace(t[i])) i += 1;
                if (i < t.len and (t[i] == '"' or t[i] == '\'')) {
                    const q = t[i];
                    const v_start = i + 1;
                    const close = mem.indexOfScalarPos(u8, t, v_start, q);
                    const v_end = close orelse (mem.indexOfScalarPos(u8, t, v_start, '>') orelse t.len);
                    value = t[v_start..v_end];
                    i = if (close) |c2| c2 + 1 else v_end;
                } else {
                    const v_start = i;
                    // `<br clear=all/>`: the slash that closes the tag is not the value's.
                    while (i < t.len and !isSpace(t[i]) and t[i] != '>' and !(t[i] == '/' and i + 1 < t.len and t[i + 1] == '>')) i += 1;
                    value = t[v_start..i];
                }
            }
            // Far more than any real tag has.
            if (an.len != 0 and l.attrs.items.len < 256) try l.attrs.append(gpa, .{ .name = an, .value = value });
        }
        l.pos = i;
        return .{ .start = .{ .start = start, .name = name, .self_closing = self_closing } };
    }
};

/// A UTF-8 byte order mark is not text, in either character set. Positions
/// still count it, so the lexer starts after it instead of the text being cut.
fn bomLength(text: []const u8) usize {
    return if (mem.startsWith(u8, text, "\xef\xbb\xbf")) 3 else 0;
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == ':' or c == '_' or c == '-' or c == '.';
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0c;
}

// ------------------------------------------------------------ converter

/// Converts `text` (the decompressed MOBI text) to XHTML.
pub fn convert(gpa: mem.Allocator, text: []const u8, charset: Charset, limits: Limits, diag: ?*Diagnostic) Error!Xhtml {
    return convertAnchored(gpa, text, charset, limits, &.{}, diag);
}

/// `convert`, also putting a `filepos-N` anchor at each of `anchors`, for
/// places that something outside the text (the table of contents) refers to.
pub fn convertAnchored(gpa: mem.Allocator, text: []const u8, charset: Charset, limits: Limits, anchors: []const u32, diag: ?*Diagnostic) Error!Xhtml {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    // Pass 1: where do `filepos` links point?
    var targets: std.ArrayList(u32) = .empty;
    try targets.appendSlice(a, anchors);
    {
        var lx: Lexer = .{ .text = text, .pos = bomLength(text) };
        defer lx.attrs.deinit(gpa);
        while (try lx.next(gpa)) |tok| switch (tok) {
            // Guide references need anchors too.
            .start => |s| if (std.ascii.eqlIgnoreCase(s.name, "a") or std.ascii.eqlIgnoreCase(s.name, "reference")) {
                for (lx.attrs.items) |at| if (std.ascii.eqlIgnoreCase(at.name, "filepos")) {
                    if (parseNumber(at.value)) |n| try targets.append(a, n);
                };
            },
            else => {},
        };
    }
    mem.sort(u32, targets.items, {}, std.sort.asc(u32));

    var c: Converter = .{
        .a = a,
        .gpa = gpa,
        .text = text,
        .charset = charset,
        .limits = limits,
        .diag = diag,
        .targets = targets.items,
    };
    defer c.names.deinit(gpa);
    defer c.stack.deinit(gpa);
    try c.run();
    return .{
        .arena = arena,
        .bytes = c.out.items,
        .guide = c.guide.items,
        .stats = c.stats,
        .max_image_index = c.max_image,
    };
}

const Open = struct { start: u32, len: u16 };

const Converter = struct {
    a: mem.Allocator,
    gpa: mem.Allocator,
    text: []const u8,
    charset: Charset,
    limits: Limits,
    diag: ?*Diagnostic,
    targets: []const u32,
    next_target: usize = 0,
    out: std.ArrayList(u8) = .empty,
    /// Source names of open elements, lower-cased, in one buffer.
    names: std.ArrayList(u8) = .empty,
    stack: std.ArrayList(Open) = .empty,
    guide: std.ArrayList(GuideRef) = .empty,
    stats: Stats = .{},
    in_head: bool = false,
    /// Inside a `<title>`, `<style>` or similar of the head: text there is not
    /// body text, whatever it is.
    head_text: bool = false,
    /// Where the output ended after the last `<br/>`.
    br_end: usize = std.math.maxInt(usize),
    max_image: u32 = 0,

    const max_name = 64;

    fn run(c: *Converter) Error!void {
        const a = c.a;
        try c.out.appendSlice(a, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<html xmlns=\"http://www.w3.org/1999/xhtml\"><body>");
        var lx: Lexer = .{ .text = c.text, .pos = bomLength(c.text) };
        defer lx.attrs.deinit(c.gpa);
        while (try lx.next(c.gpa)) |tok| {
            const at = switch (tok) {
                .text => |t| t.start,
                .start => |s| s.start,
                .end => |e| e.start,
                .skipped => |p| p,
            };
            // Text that a head cannot hold ends it (the head was left open).
            if (c.in_head and !c.head_text and tok == .text and mem.trim(u8, c.text[tok.text.start..tok.text.end], " \t\r\n\x0c").len != 0) c.endUnclosedHead();
            if (!c.in_head) try c.anchorsUpTo(at);
            if (c.out.items.len > c.limits.max_entry_bytes *| 2) return c.limit();
            switch (tok) {
                .text => |t| if (!c.in_head) try c.emitText(t.start, t.end),
                .start => |s| try c.startTag(s.name, s.self_closing, lx.attrs.items),
                .end => |e| try c.endTag(e.name),
                .skipped => {},
            }
        }
        // Anchors that point at or past the end go here.
        while (c.next_target < c.targets.len) : (c.next_target += 1) {
            if (c.targets[c.next_target] > c.text.len) c.stats.filepos_past_end += 1;
            try c.anchor(c.targets[c.next_target]);
        }
        while (c.stack.items.len != 0) {
            c.stats.auto_closed += 1;
            try c.closeTop();
        }
        try c.out.appendSlice(a, "</body></html>\n");
    }

    fn endUnclosedHead(c: *Converter) void {
        c.in_head = false;
        c.head_text = false;
        c.stats.unclosed_head += 1;
    }

    fn limit(c: *Converter) Error {
        Diagnostic.report(c.diag, .limit_entry_bytes, "", null);
        return error.LimitExceeded;
    }

    fn anchorsUpTo(c: *Converter, pos: usize) mem.Allocator.Error!void {
        while (c.next_target < c.targets.len and c.targets[c.next_target] <= pos) : (c.next_target += 1) {
            try c.anchor(c.targets[c.next_target]);
        }
    }

    fn anchor(c: *Converter, n: u32) mem.Allocator.Error!void {
        // Several links to one offset share one anchor.
        if (c.next_target > 0 and c.targets[c.next_target - 1] == n) return;
        try c.out.print(c.a, "<a id=\"filepos-{d}\"/>", .{n});
    }

    /// Elements that a start tag ends when one is the open element nearest to
    /// it (HTML Standard §13.2.6.4.7 "in body", for the elements old MOBI text
    /// leaves open: paragraphs, list items, definitions, headings, table parts
    /// and options). An open `<p>` under inline elements such as `<b>` is left
    /// open; a browser would close it and reopen them.
    fn impliedEnds(c: *Converter, name: []const u8) mem.Allocator.Error!void {
        const ends_p = [_][]const u8{
            "address", "article", "aside",   "blockquote", "center", "details", "dialog", "dir",    "div",     "dl",  "fieldset", "figcaption", "figure", "footer",
            "form",    "h1",      "h2",      "h3",         "h4",     "h5",      "h6",     "header", "hgroup",  "hr",  "main",     "menu",       "nav",    "ol",
            "p",       "pre",     "section", "summary",    "ul",     "li",      "dd",     "dt",     "listing", "xmp",
        };
        var closes: []const []const u8 = &.{};
        const heading = name.len == 2 and name[0] == 'h' and name[1] >= '1' and name[1] <= '6';
        if (mem.eql(u8, name, "li")) {
            closes = &.{ "p", "li" };
        } else if (mem.eql(u8, name, "dt") or mem.eql(u8, name, "dd")) {
            closes = &.{ "p", "dt", "dd" };
        } else if (mem.eql(u8, name, "tr")) {
            closes = &.{ "td", "th", "tr" };
        } else if (mem.eql(u8, name, "td") or mem.eql(u8, name, "th")) {
            closes = &.{ "td", "th" };
        } else if (mem.eql(u8, name, "thead") or mem.eql(u8, name, "tbody") or mem.eql(u8, name, "tfoot")) {
            closes = &.{ "td", "th", "tr", "thead", "tbody", "tfoot" };
        } else if (mem.eql(u8, name, "option")) {
            closes = &.{"option"};
        } else if (heading) {
            closes = &.{ "p", "h1", "h2", "h3", "h4", "h5", "h6" };
        } else for (ends_p) |b| if (mem.eql(u8, b, name)) {
            closes = &.{"p"};
            break;
        };
        while (c.stack.items.len != 0) {
            const top = c.stack.items[c.stack.items.len - 1];
            const open = c.names.items[top.start..][0..top.len];
            const found = for (closes) |x| {
                if (mem.eql(u8, x, open)) break true;
            } else false;
            if (!found) return;
            c.stats.auto_closed += 1;
            try c.closeTop();
        }
    }

    fn startTag(c: *Converter, raw_name: []const u8, self_closing: bool, attrs: []const Attr) Error!void {
        var lower_buf: [max_name]u8 = undefined;
        if (raw_name.len > max_name) return;
        const name = std.ascii.lowerString(&lower_buf, raw_name);
        if (mem.eql(u8, name, "html")) return;
        if (mem.eql(u8, name, "body")) {
            // `<body>` ends a head that was left open.
            if (c.in_head) c.endUnclosedHead();
            return;
        }
        if (mem.eql(u8, name, "head")) {
            c.in_head = !self_closing;
            c.head_text = false;
            return;
        }
        if (mem.eql(u8, name, "guide")) return;
        if (mem.eql(u8, name, "reference")) return c.guideRef(attrs);
        if (c.in_head) {
            if (isHeadElement(name)) {
                if (isHeadText(name) and !self_closing) c.head_text = true;
                return; // title, meta, link and the like
            }
            // A paragraph, heading or anything else is body content: the head ended.
            c.endUnclosedHead();
        }
        try c.impliedEnds(name);

        var emit_name: []const u8 = name;
        var class_buf: [max_name + 8]u8 = undefined;
        var class: ?[]const u8 = null;
        if (mem.indexOfScalar(u8, name, ':')) |i| {
            const prefix = name[0..i];
            const local = name[i + 1 ..];
            emit_name = if (mem.eql(u8, prefix, "mbp")) "div" else "span";
            class = std.fmt.bufPrint(&class_buf, "{s}-{s}", .{ prefix, local }) catch return;
        }
        // Page breaks mark a place; they never contain anything.
        var empty = isVoid(emit_name) or self_closing or mem.eql(u8, name, "mbp:pagebreak");
        if (!empty and c.stack.items.len + 4 >= c.limits.max_xml_depth) {
            // Real books leave hundreds of `<div>` open. Keep the text, lose the nesting.
            c.stats.depth_clamped += 1;
            empty = true;
        }

        const a = c.a;
        try c.out.append(a, '<');
        try c.out.appendSlice(a, emit_name);
        if (class) |cl| try c.out.print(a, " class=\"{s}\"", .{cl});
        try c.attributes(emit_name, attrs, class != null);
        try c.out.appendSlice(a, if (empty) "/>" else ">");
        if (mem.eql(u8, name, "br")) c.br_end = c.out.items.len;
        if (!empty) {
            try c.names.appendSlice(c.gpa, name);
            try c.stack.append(c.gpa, .{ .start = @intCast(c.names.items.len - name.len), .len = @intCast(name.len) });
        }
    }

    fn attributes(c: *Converter, element: []const u8, attrs: []const Attr, has_class: bool) Error!void {
        const a = c.a;
        // Names already written to this element, so no attribute appears twice.
        var pool: [32][max_name]u8 = undefined;
        var lens: [32]u8 = undefined;
        var n_seen: usize = 0;
        var from_recindex = false;
        const is_a = mem.eql(u8, element, "a");
        const is_img = mem.eql(u8, element, "img");
        for (attrs) |at| {
            var lower_buf: [max_name]u8 = undefined;
            if (at.name.len > max_name) {
                c.stats.bad_attribute_names += 1;
                continue;
            }
            var name: []const u8 = std.ascii.lowerString(&lower_buf, at.name);
            if (!validAttrName(name)) {
                c.stats.bad_attribute_names += 1;
                continue;
            }
            // Translate the MOBI-specific attributes.
            var value: ?[]const u8 = at.value;
            var fixed: [40]u8 = undefined;
            if (is_a and mem.eql(u8, name, "filepos")) {
                const v = parseNumber(at.value) orelse {
                    c.stats.bad_attribute_names += 1;
                    continue;
                };
                name = "href";
                value = std.fmt.bufPrint(&fixed, "#filepos-{d}", .{v}) catch unreachable;
            } else if (is_img and mem.eql(u8, name, "recindex")) {
                const v = parseNumber(at.value) orelse continue;
                c.max_image = @max(c.max_image, v);
                from_recindex = true;
                name = "src";
                value = std.fmt.bufPrint(&fixed, "images/{d}", .{v}) catch unreachable;
            } else if (mem.eql(u8, name, "aid")) {
                name = "data-aid";
            } else if (has_class and mem.eql(u8, name, "class")) continue; // ours wins

            var dup = false;
            for (0..n_seen) |i| if (mem.eql(u8, pool[i][0..lens[i]], name)) {
                dup = true;
            };
            if (dup or n_seen == pool.len) {
                c.stats.duplicate_attributes += 1;
                continue;
            }
            @memcpy(pool[n_seen][0..name.len], name);
            lens[n_seen] = @intCast(name.len);
            n_seen += 1;
            try c.out.print(a, " {s}=\"", .{name});
            try c.emitAttrValue(value.?);
            try c.out.append(a, '"');
        }
        // A picture from `recindex` gets empty alt text unless it has its own.
        if (from_recindex) {
            for (0..n_seen) |i| if (mem.eql(u8, pool[i][0..lens[i]], "alt")) return;
            try c.out.appendSlice(a, " alt=\"\"");
        }
    }

    fn emitAttrValue(c: *Converter, v: []const u8) mem.Allocator.Error!void {
        try c.emitBytes(v, true);
    }

    fn guideRef(c: *Converter, attrs: []const Attr) mem.Allocator.Error!void {
        var ref: GuideRef = .{ .type = "", .title = "", .filepos = null };
        for (attrs) |at| {
            if (std.ascii.eqlIgnoreCase(at.name, "type")) ref.type = try plainText(c.a, at.value, c.charset == .windows_1252);
            if (std.ascii.eqlIgnoreCase(at.name, "title")) ref.title = try plainText(c.a, at.value, c.charset == .windows_1252);
            if (std.ascii.eqlIgnoreCase(at.name, "filepos")) ref.filepos = parseNumber(at.value);
        }
        try c.guide.append(c.a, ref);
    }

    fn endTag(c: *Converter, raw_name: []const u8) Error!void {
        var lower_buf: [max_name]u8 = undefined;
        if (raw_name.len > max_name) return;
        const name = std.ascii.lowerString(&lower_buf, raw_name);
        if (mem.eql(u8, name, "head")) {
            c.in_head = false;
            c.head_text = false;
            return;
        }
        if (c.in_head and isHeadText(name)) c.head_text = false;
        if (mem.eql(u8, name, "html") or mem.eql(u8, name, "body") or mem.eql(u8, name, "guide") or mem.eql(u8, name, "reference")) return;
        if (c.in_head) return;
        // A lone `</br>` is a line break to a browser (HTML Standard, "in
        // body"). Directly after `<br>` it is the end of that element, as
        // XML tools write an empty one (`<br></br>`): one break, not two.
        if (mem.eql(u8, name, "br")) {
            if (c.br_end == c.out.items.len) return;
            return c.out.appendSlice(c.a, "<br/>");
        }
        const emit_void = isVoid(name) or mem.eql(u8, name, "mbp:pagebreak");
        if (emit_void) return;
        // Find the nearest open element of this name.
        var i = c.stack.items.len;
        while (i > 0) {
            i -= 1;
            const o = c.stack.items[i];
            if (mem.eql(u8, c.names.items[o.start..][0..o.len], name)) {
                while (c.stack.items.len > i + 1) {
                    c.stats.auto_closed += 1;
                    try c.closeTop();
                }
                try c.closeTop();
                return;
            }
        }
        c.stats.unmatched_end_tags += 1;
    }

    fn closeTop(c: *Converter) mem.Allocator.Error!void {
        const o = c.stack.pop().?;
        const name = c.names.items[o.start..][0..o.len];
        const emit: []const u8 = if (mem.indexOfScalar(u8, name, ':')) |_| (if (mem.startsWith(u8, name, "mbp:")) "div" else "span") else name;
        try c.out.print(c.a, "</{s}>", .{emit});
        c.names.items.len = o.start;
    }

    fn emitText(c: *Converter, start: usize, end: usize) mem.Allocator.Error!void {
        // Anchors inside a text run split it.
        var s = start;
        while (c.next_target < c.targets.len and c.targets[c.next_target] < end and c.targets[c.next_target] >= s) {
            // Not inside a character or a reference: the anchor goes after it.
            const t = c.boundary(c.targets[c.next_target], s, end);
            if (t != c.targets[c.next_target]) c.stats.split_positions += 1;
            try c.emitBytes(c.text[s..t], false);
            try c.anchorsUpTo(t);
            s = t;
        }
        try c.emitBytes(c.text[s..end], false);
    }

    /// The first place at or after `t` (within `from..end` of one text run)
    /// that is not inside a UTF-8 sequence or an `&...;` reference.
    fn boundary(c: *const Converter, t: usize, from: usize, end: usize) usize {
        var at = t;
        if (c.charset == .utf8) {
            while (at < end and c.text[at] & 0xc0 == 0x80 and at > from) at += 1;
        }
        // A reference that started before `at` and ends after it.
        var back = at;
        const limit_back = at -| 11;
        while (back > from and back > limit_back) {
            back -= 1;
            if (c.text[back] == ';') break;
            if (c.text[back] == '&') {
                if (entityAt(c.text[back..end])) |e| {
                    if (back + e.len > at) at = back + e.len;
                }
                break;
            }
        }
        return @min(at, end);
    }

    /// Writes source bytes as UTF-8 XML text (or attribute value).
    fn emitBytes(c: *Converter, bytes: []const u8, in_attr: bool) mem.Allocator.Error!void {
        const a = c.a;
        var i: usize = 0;
        while (i < bytes.len) {
            const b = bytes[i];
            var cp: u21 = undefined;
            var len: usize = 1;
            if (b == '&') {
                if (entityAt(bytes[i..])) |e| {
                    for (e.value) |ch| try c.appendEscaped(ch, in_attr);
                    i += e.len;
                    continue;
                }
                if (isEntityLike(bytes[i..])) c.stats.unknown_entities += 1;
                try c.out.appendSlice(a, "&amp;");
                i += 1;
                continue;
            }
            if (b < 0x80) {
                cp = b;
            } else switch (c.charset) {
                .windows_1252 => cp = cp1252(b),
                .utf8 => {
                    const n = std.unicode.utf8ByteSequenceLength(b) catch 0;
                    if (n == 0 or i + n > bytes.len) {
                        cp = 0xFFFD;
                        c.stats.invalid_bytes += 1;
                    } else if (std.unicode.utf8Decode(bytes[i..][0..n])) |d| {
                        cp = d;
                        len = n;
                    } else |_| {
                        cp = 0xFFFD;
                        c.stats.invalid_bytes += 1;
                    }
                },
            }
            i += len;
            if (!validXmlChar(cp)) {
                c.stats.invalid_bytes += 1;
                continue;
            }
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
            if (cp < 0x80) try c.appendEscaped(@intCast(cp), in_attr) else try c.out.appendSlice(a, buf[0..n]);
        }
    }

    fn appendEscaped(c: *Converter, ch: u8, in_attr: bool) mem.Allocator.Error!void {
        switch (ch) {
            '&' => try c.out.appendSlice(c.a, "&amp;"),
            '<' => try c.out.appendSlice(c.a, "&lt;"),
            '>' => try c.out.appendSlice(c.a, "&gt;"),
            '"' => try c.out.appendSlice(c.a, if (in_attr) "&quot;" else "\""),
            '\n', '\r', '\t' => try c.out.appendSlice(c.a, if (in_attr) " " else &[_]u8{ch}),
            else => try c.out.append(c.a, ch),
        }
    }
};

fn validXmlChar(cp: u21) bool {
    return cp == 0x9 or cp == 0xA or cp == 0xD or (cp >= 0x20 and cp <= 0xD7FF) or (cp >= 0xE000 and cp <= 0xFFFD) or (cp >= 0x10000 and cp <= 0x10FFFF);
}

fn validAttrName(n: []const u8) bool {
    // The one prefix that XML defines without a declaration.
    if (mem.eql(u8, n, "xml:lang") or mem.eql(u8, n, "xml:space")) return true;
    if (n.len == 0) return false;
    if (!(std.ascii.isAlphabetic(n[0]) or n[0] == '_')) return false;
    for (n) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-' or ch == '.')) return false;
    return true;
}

fn parseNumber(v: []const u8) ?u32 {
    const t = mem.trim(u8, v, " \t\r\n");
    if (t.len == 0) return null;
    return std.fmt.parseInt(u32, t, 10) catch null;
}

const Entity = struct { value: []const u8, len: usize };

/// Decodes `&name;` / `&#N;` / `&#xH;` at the start of `s`. The value is UTF-8 in
/// a buffer that lives until the next call.
fn entityAt(s: []const u8) ?struct { value: []const u8, len: usize } {
    const Static = struct {
        threadlocal var buf: [4]u8 = undefined;
    };
    const end = mem.indexOfScalar(u8, s[0..@min(s.len, 12)], ';') orelse return null;
    const ref = s[1..end];
    if (ref.len == 0) return null;
    if (ref[0] == '#') {
        const cp = (if (ref.len > 1 and (ref[1] == 'x' or ref[1] == 'X'))
            std.fmt.parseInt(u21, ref[2..], 16)
        else
            std.fmt.parseInt(u21, ref[1..], 10)) catch return null;
        if (!validXmlChar(cp)) return null;
        // As in HTML (Standard, "numeric character reference end state"), a
        // reference to a C1 control means the windows-1252 character; old
        // Word-made books write `&#146;` for an apostrophe.
        const mapped: u21 = if (cp >= 0x80 and cp < 0xa0) cp1252_high[cp - 0x80] else cp;
        const n = std.unicode.utf8Encode(mapped, &Static.buf) catch return null;
        return .{ .value = Static.buf[0..n], .len = end + 1 };
    }
    for ([_]struct { []const u8, []const u8 }{ .{ "amp", "&" }, .{ "lt", "<" }, .{ "gt", ">" }, .{ "quot", "\"" }, .{ "apos", "'" } }) |p| {
        if (mem.eql(u8, ref, p[0])) return .{ .value = p[1], .len = end + 1 };
    }
    for (xml.entities.xhtml) |e| {
        if (mem.eql(u8, ref, e.name)) return .{ .value = e.value, .len = end + 1 };
    }
    return null;
}

/// True if `&` starts something shaped like a reference that is not known.
fn isEntityLike(s: []const u8) bool {
    const end = mem.indexOfScalar(u8, s[0..@min(s.len, 12)], ';') orelse return false;
    for (s[1..end]) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '#') return false;
    return end > 1;
}

const cp1252_high = [32]u16{
    0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
    0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
    0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
    0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
};

/// windows-1252 byte to code point (WHATWG table; the five unassigned bytes
/// map to the C1 control of the same value).
/// The media type of a picture record, or null if it is not a picture.
pub fn imageType(data: []const u8) ?[]const u8 {
    if (mem.startsWith(u8, data, "\xff\xd8\xff")) return "image/jpeg";
    if (mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) return "image/png";
    if (mem.startsWith(u8, data, "GIF87a") or mem.startsWith(u8, data, "GIF89a")) return "image/gif";
    if (mem.startsWith(u8, data, "BM")) return "image/bmp";
    return null;
}

/// Markup text without tags: entities and the book's character set decoded.
pub fn plainText(a: mem.Allocator, bytes: []const u8, is_cp1252: bool) mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] == '&') if (entityAt(bytes[i..])) |e| {
            try out.appendSlice(a, e.value);
            i += e.len;
            continue;
        };
        var j = i + 1;
        while (j < bytes.len and bytes[j] != '&') j += 1;
        try out.appendSlice(a, try decodeString(a, bytes[i..j], is_cp1252));
        i = j;
    }
    return out.items;
}

/// A short string from a header or index, as valid UTF-8.
pub fn decodeString(a: mem.Allocator, bytes: []const u8, is_cp1252: bool) mem.Allocator.Error![]const u8 {
    if (is_cp1252) {
        var out: std.ArrayList(u8) = .empty;
        for (bytes) |byte| {
            var utf8: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp1252(byte), &utf8) catch unreachable;
            try out.appendSlice(a, utf8[0..n]);
        }
        return out.items;
    }
    if (std.unicode.utf8ValidateSlice(bytes)) return a.dupe(u8, bytes);
    return std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf8(bytes)});
}

pub fn cp1252(b: u8) u21 {
    return if (b >= 0x80 and b < 0xA0) cp1252_high[b - 0x80] else b;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn convertTest(text: []const u8, charset: Charset) !Xhtml {
    return convert(testing.allocator, text, charset, .{}, null);
}

fn body(x: *const Xhtml) []const u8 {
    const open = "<body>";
    const i = mem.indexOf(u8, x.bytes, open).? + open.len;
    const j = mem.lastIndexOf(u8, x.bytes, "</body>").?;
    return x.bytes[i..j];
}

test "tags are lower-cased, attributes quoted, void elements closed" {
    var x = try convertTest("<P ALIGN=center CLASS='a b'>Hi<BR>there<IMG recindex=00012 width=10></P>", .utf8);
    defer x.deinit();
    try testing.expectEqualStrings("<p align=\"center\" class=\"a b\">Hi<br/>there<img src=\"images/12\" width=\"10\" alt=\"\"/></p>", body(&x));
    try testing.expectEqual(@as(u32, 12), x.max_image_index);
    try testing.expectEqual(Stats{}, x.stats);
}

test "elements are balanced and repairs counted" {
    var x = try convertTest("<b><i>a</b>b</i></u><p>c", .utf8);
    defer x.deinit();
    try testing.expectEqualStrings("<b><i>a</i></b>b<p>c</p>", body(&x));
    try testing.expectEqual(@as(u32, 2), x.stats.unmatched_end_tags); // `</i>` after its parent closed, and `</u>`
    try testing.expectEqual(@as(u32, 2), x.stats.auto_closed); // `<i>` by `</b>`, `<p>` at the end
}

test "a guide target gets an anchor without any link to it" {
    var x = try convertTest("<head><guide><reference type=text filepos=70></guide></head><p>0123456789012345678901234567890123456789</p>", .utf8);
    defer x.deinit();
    try testing.expect(mem.indexOf(u8, body(&x), "<a id=\"filepos-70\"/>") != null);
}

test "filepos links and anchors" {
    // Real books pad the offset to seven digits, so the text length is known.
    const prefix = "<a filepos=0000048>go</a> and <b>bold</b>";
    const src = prefix ++ "<h1 id=x>Target</h1>";
    try testing.expectEqual(@as(usize, 41), prefix.len);
    // Offset 48 falls inside the `<h1>` tag, so the anchor goes before the next token.
    var x = try convertTest(src, .utf8);
    defer x.deinit();
    try testing.expectEqualStrings("<a href=\"#filepos-48\">go</a> and <b>bold</b><h1 id=\"x\"><a id=\"filepos-48\"/>Target</h1>", body(&x));
    var y = try convertTest("<a filepos=0000041>go</a> and <b>bold</b><h1 id=x>Target</h1>", .utf8);
    defer y.deinit();
    try testing.expectEqualStrings("<a href=\"#filepos-41\">go</a> and <b>bold</b><a id=\"filepos-41\"/><h1 id=\"x\">Target</h1>", body(&y));
}

test "a filepos inside text splits the text; past the end goes to the end" {
    var x = try convertTest("<a filepos=5>x</a>abcdefgh<a filepos=999>y</a>", .utf8);
    defer x.deinit();
    // "<a filepos=5>" is 13 bytes; offset 5 falls inside that tag, so the anchor goes before the next token.
    try testing.expect(mem.indexOf(u8, body(&x), "<a id=\"filepos-5\"/>") != null);
    try testing.expect(mem.indexOf(u8, body(&x), "<a id=\"filepos-999\"/>") != null);
    try testing.expectEqual(@as(u32, 1), x.stats.filepos_past_end);
    var y = try convertTest("<a filepos=21>x</a>0123456789", .utf8);
    defer y.deinit();
    try testing.expectEqualStrings("<a href=\"#filepos-21\">x</a>01<a id=\"filepos-21\"/>23456789", body(&y));
}

test "head and guide, html and body, comments" {
    var x = try convertTest("<html><head><title>T</title><guide><reference type=toc title=\"Contents\" filepos=0000100 /><reference type=start></guide></head><body><!-- c --><p>x</p></body></html>", .utf8);
    defer x.deinit();
    try testing.expectEqualStrings("<a id=\"filepos-100\"/><p>x</p>", body(&x));
    try testing.expectEqual(@as(usize, 2), x.guide.len);
    try testing.expectEqualStrings("toc", x.guide[0].type);
    try testing.expectEqualStrings("Contents", x.guide[0].title);
    try testing.expectEqual(@as(?u32, 100), x.guide[0].filepos);
    try testing.expectEqual(@as(?u32, null), x.guide[1].filepos);
}

test "guide titles are decoded like text" {
    var x = try convertTest("<guide><reference type=toc title=\"Table &amp; caf\xe9 &#x20AC; \x93q\x94\" filepos=1 /></guide>x", .windows_1252);
    defer x.deinit();
    try testing.expectEqualStrings("Table & caf\u{e9} \u{20ac} \u{201c}q\u{201d}", x.guide[0].title);
    var y = try convertTest("<guide><reference title=\"a\xffb\" filepos=1 /></guide>x", .utf8);
    defer y.deinit();
    try testing.expectEqualStrings("a\u{fffd}b", y.guide[0].title);
}

test "mbp and idx tags" {
    var x = try convertTest("<mbp:section><idx:entry><idx:orth>w</idx:orth></idx:entry><mbp:pagebreak/></mbp:section><mbp:pagebreak></mbp:pagebreak>", .utf8);
    defer x.deinit();
    try testing.expectEqualStrings("<div class=\"mbp-section\"><span class=\"idx-entry\"><span class=\"idx-orth\">w</span></span><div class=\"mbp-pagebreak\"/></div><div class=\"mbp-pagebreak\"/>", body(&x));
}

test "entities and characters" {
    var x = try convertTest("a &amp; b &lt; &nbsp;&eacute;&#233;&#x20AC; &bogus; &lone & <3 \"q\"", .utf8);
    defer x.deinit();
    try testing.expectEqualStrings("a &amp; b &lt; \u{a0}\u{e9}\u{e9}\u{20ac} &amp;bogus; &amp;lone &amp; &lt;3 \"q\"", body(&x));
    try testing.expectEqual(@as(u32, 1), x.stats.unknown_entities);
    var y = try convertTest("<a title=\"x &amp; \"y\" &quot;z\">t</a>", .utf8);
    defer y.deinit();
    try testing.expect(mem.indexOf(u8, y.bytes, "title=\"x &amp; \"") != null);
}

test "windows-1252, invalid UTF-8 and illegal characters" {
    var x = try convertTest("caf\xe9 \x93q\x94", .windows_1252);
    defer x.deinit();
    try testing.expectEqualStrings("caf\u{e9} \u{201c}q\u{201d}", body(&x));
    var y = try convertTest("ok \xff\xc3 caf\xc3\xa9 a\x00b\x01c", .utf8);
    defer y.deinit();
    try testing.expectEqualStrings("ok \u{fffd}\u{fffd} caf\u{e9} abc", body(&y));
    try testing.expectEqual(@as(u32, 4), y.stats.invalid_bytes);
}

test "attributes: duplicates, bad names, aid, no value" {
    var x = try convertTest("<p a=1 A=2 5x=3 aid=7 hidden id=\"i\" b=>t</p>", .utf8);
    defer x.deinit();
    try testing.expectEqualStrings("<p a=\"1\" data-aid=\"7\" hidden=\"\" id=\"i\" b=\"\">t</p>", body(&x));
    try testing.expectEqual(@as(u32, 1), x.stats.duplicate_attributes);
    try testing.expectEqual(@as(u32, 1), x.stats.bad_attribute_names);
}

test "malformed tags never crash" {
    for ([_][]const u8{ "<", "<p", "<p a=\"unterminated", "</", "</>", "<!--", "<!x", "<?x", "<p/", "<p a='b", "&", "&#", "&#xZZ;", "<<<>>>", "<a filepos=>" }) |src| {
        var x = try convertTest(src, .utf8);
        defer x.deinit();
        // Whatever came out must be well-formed XML.
        var d = try xml.Document.parse(testing.allocator, x.bytes, .{}, null);
        d.deinit();
    }
}

test "depth is limited and everything is freed" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    for (0..400) |_| try buf.appendSlice(testing.allocator, "<div>");
    try buf.appendSlice(testing.allocator, "deep");
    var deep = try convert(testing.allocator, buf.items, .utf8, .{}, null);
    defer deep.deinit();
    try testing.expect(deep.stats.depth_clamped > 100);
    try testing.expect(mem.indexOf(u8, deep.bytes, "deep") != null);
    var d = try xml.Document.parse(testing.allocator, deep.bytes, .{}, null);
    d.deinit();
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        if (convert(fa.allocator(), "<p a=1>x &amp; y<br><a filepos=3>z</a></p>", .utf8, .{}, null)) |ok| {
            var x = ok;
            x.deinit();
            break;
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
    }
}

test "fuzz: output is always well-formed XML" {
    var prng = std.Random.DefaultPrng.init(0xA11CE);
    const rnd = prng.random();
    const pieces = [_][]const u8{ "<p>", "</p>", "<b ", "x=1 ", "y='2'>", "</b>", "&amp;", "&", "<br>", "<a filepos=", "7", ">", "text ", "\xe9", "\xff", "<!--", "-->", "<mbp:pagebreak/>", "<", "/", "\"", "'", "=", "<img recindex=3>", "<head>", "</head>", "<guide><reference type=a filepos=1></guide>", "\x00" };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    for (0..1500) |_| {
        buf.clearRetainingCapacity();
        for (0..rnd.uintLessThan(usize, 40)) |_| try buf.appendSlice(testing.allocator, pieces[rnd.uintLessThan(usize, pieces.len)]);
        for ([_]Charset{ .utf8, .windows_1252 }) |cs| {
            var x = try convertTest(buf.items, cs);
            defer x.deinit();
            var d = xml.Document.parse(testing.allocator, x.bytes, .{}, null) catch |err| {
                std.debug.print("not well-formed ({t}) from: {any}\noutput: {s}\n", .{ err, buf.items, x.bytes });
                return error.TestUnexpectedResult;
            };
            d.deinit();
        }
    }
}

test "a start tag ends the paragraph, item or cell left open before it" {
    var x = try convertTest("<p>a<p>b<div>c</div><ul><li>d<li>e</ul><table><tr><td>f<td>g<tr><td>h</table><h1>t<h2>u", .utf8);
    defer x.deinit();
    try testing.expectEqualStrings("<p>a</p><p>b</p><div>c</div><ul><li>d</li><li>e</li></ul><table><tr><td>f</td><td>g</td></tr><tr><td>h</td></tr></table><h1>t</h1><h2>u</h2>", body(&x));
    try testing.expectEqual(@as(u32, 0), x.stats.unmatched_end_tags);
    // A paragraph under a `<b>` is left as it was.
    var y = try convertTest("<p><b>a<p>b</b>", .utf8);
    defer y.deinit();
    try testing.expectEqualStrings("<p><b>a<p>b</p></b></p>", body(&y));
}

test "markup repair: an unclosed head does not drop the book" {
    // HTML lets `<body>` end the head. The book used to convert to nothing.
    var x = try convertTest("<html><head><title>T</title><body><p>The whole book</p></body></html>", .utf8);
    defer x.deinit();
    try testing.expectEqualStrings("<p>The whole book</p>", body(&x));
    try testing.expectEqual(@as(u32, 1), x.stats.unclosed_head);
    // So does any element, or text, that a head cannot hold.
    var y = try convertTest("<head><title>T</title><meta name=a><p>after</p>", .utf8);
    defer y.deinit();
    try testing.expectEqualStrings("<p>after</p>", body(&y));
    try testing.expectEqual(@as(u32, 1), y.stats.unclosed_head);
    var z = try convertTest("<head><title>Title text</title>\n  Plain words <b>x</b>", .utf8);
    defer z.deinit();
    try testing.expectEqualStrings("Plain words <b>x</b>", mem.trim(u8, body(&z), " \n"));
    try testing.expectEqual(@as(u32, 1), z.stats.unclosed_head);
    // The guide of an unclosed head is still read.
    var g = try convertTest("<head><guide><reference type=toc filepos=5></guide><body>abcdefgh", .utf8);
    defer g.deinit();
    try testing.expectEqual(@as(usize, 1), g.guide.len);
    try testing.expect(mem.indexOf(u8, body(&g), "abcdefgh") != null);
    // The metadata that these books keep in the head is not body text either.
    var meta = try convertTest("<head><metadata><dc-metadata><dc:Title>A name</dc:Title>\n<dc:Date>2007</dc:Date></dc-metadata></metadata><body>shown", .utf8);
    defer meta.deinit();
    try testing.expectEqualStrings("shown", body(&meta));
    try testing.expectEqual(@as(u32, 1), meta.stats.unclosed_head);
    // A head that is closed is no repair, and its title is not body text.
    var ok = try convertTest("<head><title>Not shown</title><style>p { x: y }</style></head><body>shown", .utf8);
    defer ok.deinit();
    try testing.expectEqualStrings("shown", body(&ok));
    try testing.expectEqual(@as(u32, 0), ok.stats.unclosed_head);
}

test "markup repair: numeric references to C1 controls are windows-1252 characters" {
    var x = try convertTest("<p>it&#146;s &#147;q&#148; &#151; &#x85; &#128; &#160;</p>", .utf8);
    defer x.deinit();
    try testing.expectEqualStrings("<p>it\u{2019}s \u{201c}q\u{201d} \u{2014} \u{2026} \u{20ac} \u{a0}</p>", body(&x));
    // Attributes and guide titles read them the same way.
    var y = try convertTest("<a title=\"&#147;t&#148;\">x</a>", .windows_1252);
    defer y.deinit();
    try testing.expect(mem.indexOf(u8, y.bytes, "title=\"\u{201c}t\u{201d}\"") != null);
}

test "markup repair: a position inside a character or a reference is moved past it" {
    const prefix = "<a filepos=0000026>x</a>";
    try testing.expectEqual(@as(usize, 24), prefix.len);
    // 26 is inside `&amp;` (which starts at 25).
    var x = try convertTest(prefix ++ "a&amp;b", .utf8);
    defer x.deinit();
    try testing.expectEqualStrings("<a href=\"#filepos-26\">x</a>a&amp;<a id=\"filepos-26\"/>b", body(&x));
    try testing.expectEqual(@as(u32, 1), x.stats.split_positions);
    // Inside the two bytes of an e acute.
    var y = try convertTest("<a filepos=0000028>x</a>caf\xc3\xa9 y", .utf8);
    defer y.deinit();
    try testing.expectEqualStrings("<a href=\"#filepos-28\">x</a>caf\u{e9}<a id=\"filepos-28\"/> y", body(&y));
    try testing.expect(mem.indexOf(u8, y.bytes, "\u{fffd}") == null);
    // Several in one reference share the move; a position on a boundary is not moved.
    const two = "<a filepos=0000051>x</a><a filepos=0000052>y</a>";
    try testing.expectEqual(@as(usize, 48), two.len);
    var z = try convertTest(two ++ "a&amp;b&lt;c", .utf8);
    defer z.deinit();
    try testing.expect(mem.indexOf(u8, body(&z), "a&amp;<a id=\"filepos-51\"/><a id=\"filepos-52\"/>b&lt;c") != null);
    var w = try convertTest("<a filepos=0000024>x</a>a&amp;b", .utf8);
    defer w.deinit();
    try testing.expectEqual(@as(u32, 0), w.stats.split_positions);
}

test "markup repair: end tag br, xml:lang, a slash after an unquoted value, an empty comment" {
    var x = try convertTest("<p>one</br>two<br></br>three<br>\n</br>four</p>", .utf8);
    defer x.deinit();
    // A lone end tag is a break; `<br></br>` is one element, as written by XML tools.
    try testing.expectEqualStrings("<p>one<br/>two<br/>three<br/>\n<br/>four</p>", body(&x));
    var y = try convertTest("<p lang=en xml:lang=en xml:space=preserve a:b=1>t</p>", .utf8);
    defer y.deinit();
    try testing.expectEqualStrings("<p lang=\"en\" xml:lang=\"en\" xml:space=\"preserve\">t</p>", body(&y));
    try testing.expectEqual(@as(u32, 1), y.stats.bad_attribute_names);
    var z = try convertTest("<a filepos=0000012/>go<br clear=all/>x<a href=a/b>y</a>", .utf8);
    defer z.deinit();
    try testing.expectEqualStrings("<a href=\"#filepos-12\"/><a id=\"filepos-12\"/>go<br clear=\"all\"/>x<a href=\"a/b\">y</a>", body(&z));
    var c = try convertTest("<p>a<!-->b<!--->c<!-- d -->e</p>", .utf8);
    defer c.deinit();
    try testing.expectEqualStrings("<p>abce</p>", body(&c));
}

test "markup repair: a byte order mark is not text, and positions still count it" {
    var x = try convertTest("\xef\xbb\xbf<p>x</p>", .windows_1252);
    defer x.deinit();
    try testing.expectEqualStrings("<p>x</p>", body(&x));
    var y = try convertTest("\xef\xbb\xbf<a filepos=0000025>go</a>abc", .utf8);
    defer y.deinit();
    // The mark is bytes 0 to 2, `<a filepos=0000025>go</a>` ends at 28: 25 is inside the tag.
    try testing.expect(mem.indexOf(u8, body(&y), "<a id=\"filepos-25\"/>") != null);
}

test "fuzz: nothing the converter keeps is lost, whatever came before" {
    // Unlike the well-formedness fuzz, this fails when a book converts to an
    // empty body: whatever random markup comes first, the paragraph after it
    // is in the output (as long as no comment or tag is left open).
    var prng = std.Random.DefaultPrng.init(0xFEED);
    const rnd = prng.random();
    const pieces = [_][]const u8{ "<p>", "</p>", "<b>", "</b>", "<br>", "</br>", "&amp;", "&#146;", "text ", "<head>", "</head>", "<html>", "<body>", "</body>", "<title>T</title>", "<guide><reference type=a filepos=1></guide>", "<div>", "</div>", "\n", "<!-->" };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    for (0..1500) |_| {
        buf.clearRetainingCapacity();
        for (0..rnd.uintLessThan(usize, 30)) |_| try buf.appendSlice(testing.allocator, pieces[rnd.uintLessThan(usize, pieces.len)]);
        try buf.appendSlice(testing.allocator, "<p>KEEPME</p>");
        var x = try convertTest(buf.items, .utf8);
        defer x.deinit();
        if (mem.indexOf(u8, x.bytes, "KEEPME") == null) {
            std.debug.print("lost the text from: {s}\noutput: {s}\n", .{ buf.items, x.bytes });
            return error.TestUnexpectedResult;
        }
        var d = try xml.Document.parse(testing.allocator, x.bytes, .{}, null);
        d.deinit();
    }
}
