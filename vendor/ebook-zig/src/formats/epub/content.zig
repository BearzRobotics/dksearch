// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Content documents (XHTML and SVG): the parsed tree, what it refers to, and
//! its plain text.
//!
//! References:
//! - EPUB 3.3 §6 (XHTML and SVG content documents).
//! - HTML Living Standard (which attributes hold URLs); SVG 2 (`href`, and the
//!   older `xlink:href`).
//!
//! Documents are parsed as XML, as EPUB requires; there is no HTML error
//! recovery. XHTML named entities (`&nbsp;`) are accepted because EPUB 2's
//! XHTML 1.1 documents use them.
//!
//! URLs inside CSS are collected from `<style>` elements and `style`
//! attributes, and from style sheet files with `parseStylesheet`. `srcset` is
//! split as the HTML standard's "parse a srcset attribute" does, keeping only
//! the URLs. Fixed-layout dimensions follow EPUB 3.3 §8.2.2.6.

const std = @import("std");
const mem = std.mem;
const Io = std.Io;

const diagnostics = @import("../../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("../../limits.zig").Limits;
const xmldoc = @import("../../xmldoc.zig");
const package = @import("package.zig");
const css = @import("../../css/parser.zig");
const css_references = @import("../../css/references.zig");

pub const xhtml_ns = "http://www.w3.org/1999/xhtml";
pub const svg_ns = "http://www.w3.org/2000/svg";
/// DAISY 3 text documents (ANSI/NISO Z39.86-2005 §4) are read here too.
pub const dtbook_ns = "http://www.daisy.org/z3986/2005/dtbook/";
const xlink_ns = "http://www.w3.org/1999/xlink";
const mathml_ns = "http://www.w3.org/1998/Math/MathML";

pub const ReferenceKind = enum {
    /// `a` or `area`: somewhere the reader can go.
    link,
    image,
    /// `link rel=stylesheet`, or CSS `@import`.
    stylesheet,
    /// A CSS `url()`: a font, a background image and so on.
    css_url,
    /// `audio`, `video`, `source`, `track`.
    media,
    script,
    /// `iframe`, `embed`, `object`, SVG `use`.
    other,
    /// A `link` that is not a style sheet, or a `cite`: it names something but
    /// nothing is loaded to show the page.
    metadata,
};

pub const Reference = struct {
    kind: ReferenceKind,
    /// As written.
    href: []const u8,
    /// Resolved against the document's directory. A bare `#fragment` is the
    /// document itself. Whether an archive path exists is not checked here.
    location: package.Location,
    /// After `#`, as written; "" if none.
    fragment: []const u8,
};

pub const Length = union(enum) {
    pixels: f32,
    /// `device-width` or `device-height`: all of the reader's viewport.
    device,
};

/// The size of a fixed-layout page.
pub const Viewport = struct { width: Length, height: Length };

/// A parsed content document. Owns its tree and reference list.
pub const Content = struct {
    arena: std.heap.ArenaAllocator,
    document: xmldoc.Document,
    /// `head/title` with white space collapsed; "" if none.
    title: []const u8,
    /// In document order.
    references: []const Reference,
    /// From the first `viewport` meta of an XHTML head, or an SVG root's
    /// `viewBox`; null if absent or not usable.
    viewport: ?Viewport,

    pub fn deinit(c: *Content) void {
        c.document.deinit();
        c.arena.deinit();
        c.* = undefined;
    }

    /// Writes the readable text: the `body` (or the whole of an SVG document)
    /// without scripts and styles, white space collapsed except in `pre`, one
    /// line per block, and images replaced by their `alt` text. This follows
    /// the markup only; CSS that hides or reorders text is not applied. `gpa`
    /// is for temporary storage.
    pub fn writeText(c: *const Content, gpa: mem.Allocator, w: *Io.Writer) (Io.Writer.Error || mem.Allocator.Error)!void {
        const root = c.document.root;
        const start = root.childNs(xhtml_ns, "body") orelse root;
        var text: Text = .{ .w = w };

        // An explicit stack: `Limits.max_xml_depth` can be raised.
        const Frame = struct { rest: []const @TypeOf(start.children[0]), block: bool, pre: bool };
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(gpa);
        var frame: Frame = .{ .rest = start.children, .block = false, .pre = false };
        while (true) {
            if (frame.rest.len == 0) {
                if (frame.block) text.newline();
                frame = stack.pop() orelse return;
                continue;
            }
            const node = frame.rest[0];
            frame.rest = frame.rest[1..];
            switch (node) {
                .text, .cdata => |t| try text.add(t, frame.pre),
                .element => |e| {
                    const name = e.name.local;
                    if (oneOf(name, &.{ "script", "style" })) continue;
                    const dtbook = mem.eql(u8, e.name.uri, dtbook_ns);
                    const html = dtbook or mem.eql(u8, e.name.uri, xhtml_ns);
                    if (html and mem.eql(u8, name, "br")) text.newline();
                    if (html and mem.eql(u8, name, "img")) try text.add(e.attr("alt") orelse "", false);
                    const block = oneOf(name, &block_elements);
                    if (block) text.newline();
                    try stack.append(gpa, frame);
                    frame = .{ .rest = e.children, .block = block, .pre = frame.pre or (html and mem.eql(u8, name, "pre")) };
                },
                else => {},
            }
        }
    }
};

const block_elements = [_][]const u8{
    "address",    "article",    "aside",      "blockquote", "caption",     "dd",   "details",   "dialog", "div",
    "dl",         "dt",         "figcaption", "figure",     "footer",      "h1",   "h2",        "h3",     "h4",
    "h5",         "h6",         "header",     "hr",         "li",          "main", "nav",       "ol",     "p",
    "pre",        "section",    "summary",    "table",      "td",          "th",   "tr",        "ul",
    // DTBook.
        "annotation",
    "bodymatter", "bridgehead", "docauthor",  "doctitle",   "frontmatter", "hd",   "imggroup",  "level",  "level1",
    "level2",     "level3",     "level4",     "level5",     "level6",      "line", "linegroup", "list",   "note",
    "prodnote",   "rearmatter", "sidebar",
};

fn oneOf(name: []const u8, set: []const []const u8) bool {
    for (set) |s| if (mem.eql(u8, name, s)) return true;
    return false;
}

/// Holds back white space until there is something to separate.
const Text = struct {
    w: *Io.Writer,
    written: bool = false,
    pending: enum { none, space, newline } = .none,

    fn newline(t: *Text) void {
        t.pending = .newline;
    }

    fn add(t: *Text, s: []const u8, pre: bool) Io.Writer.Error!void {
        for (s) |ch| {
            const white = ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
            if (white and !pre) {
                if (t.pending == .none) t.pending = .space;
                continue;
            }
            if (t.written) switch (t.pending) {
                .none => {},
                .space => try t.w.writeByte(' '),
                .newline => try t.w.writeByte('\n'),
            };
            t.pending = .none;
            t.written = true;
            try t.w.writeByte(ch);
        }
    }
};

/// Parses `bytes`, the content document found at archive path `path`.
pub fn parse(gpa: mem.Allocator, bytes: []const u8, path: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Content {
    var document = try xmldoc.parseWith(gpa, bytes, path, limits, .{ .xhtml_entities = true }, diag);
    errdefer document.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const base = if (mem.lastIndexOfScalar(u8, path, '/')) |i| path[0..i] else "";
    const own_path = try a.dupe(u8, path);
    var references: std.ArrayList(Reference) = .empty;

    // `<?xml-stylesheet?>` comes before the root element.
    var before = Prolog.init(bytes);
    while (before.next()) |item| {
        if (item != .instruction or !mem.eql(u8, item.instruction.target, "xml-stylesheet")) continue;
        if (pseudoAttribute(item.instruction.data, "href")) |v| {
            if (references.items.len > limits.max_references) break;
            try references.append(a, try reference(a, .stylesheet, base, own_path, try a.dupe(u8, v)));
        }
    }

    var stack: std.ArrayList(*const xmldoc.Element) = .empty;
    try stack.append(a, document.root);
    while (stack.pop()) |el| {
        if (references.items.len > limits.max_references) {
            Diagnostic.report(diag, .limit_references, path, null);
            return error.LimitExceeded;
        }
        var found: [2]?struct { ReferenceKind, []const u8 } = .{ null, null };
        const name = el.name.local;
        if (mem.eql(u8, el.name.uri, xhtml_ns)) {
            if (oneOf(name, &.{ "a", "area" })) {
                if (el.attr("href")) |v| found[0] = .{ .link, v };
            } else if (mem.eql(u8, name, "img")) {
                if (el.attr("src")) |v| found[0] = .{ .image, v };
            } else if (mem.eql(u8, name, "link")) {
                if (el.attr("href")) |v| found[0] = .{ if (isStylesheet(el.attr("rel") orelse "")) .stylesheet else .metadata, v };
            } else if (oneOf(name, &.{ "blockquote", "q", "ins", "del" })) {
                if (el.attr("cite")) |v| found[0] = .{ .metadata, v };
            } else if (mem.eql(u8, name, "input")) {
                if (std.ascii.eqlIgnoreCase(el.attr("type") orelse "", "image")) {
                    if (el.attr("src")) |v| found[0] = .{ .image, v };
                }
            } else if (mem.eql(u8, name, "script")) {
                if (el.attr("src")) |v| found[0] = .{ .script, v };
            } else if (oneOf(name, &.{ "audio", "video", "source", "track" })) {
                if (el.attr("src")) |v| found[0] = .{ .media, v };
                if (el.attr("poster")) |v| found[1] = .{ .image, v };
            } else if (oneOf(name, &.{ "iframe", "embed" })) {
                if (el.attr("src")) |v| found[0] = .{ .other, v };
            } else if (mem.eql(u8, name, "object")) {
                if (el.attr("data")) |v| found[0] = .{ .other, v };
            }
        } else if (mem.eql(u8, el.name.uri, dtbook_ns)) {
            if (mem.eql(u8, name, "a")) {
                if (el.attr("href")) |v| found[0] = .{ .link, v };
            } else if (mem.eql(u8, name, "img")) {
                if (el.attr("src")) |v| found[0] = .{ .image, v };
            } else if (mem.eql(u8, name, "link")) {
                if (el.attr("href")) |v| found[0] = .{ if (isStylesheet(el.attr("rel") orelse "")) .stylesheet else .metadata, v };
            }
        } else if (mem.eql(u8, el.name.uri, svg_ns)) {
            const kind: ?ReferenceKind = if (mem.eql(u8, name, "a")) .link else if (mem.eql(u8, name, "image")) .image else if (mem.eql(u8, name, "use")) .other else if (mem.eql(u8, name, "font-face-uri")) .css_url else null;
            // SVG 2 prefers `href`, but a stale `xlink:href` is still a fault.
            if (kind) |k| {
                if (el.attr("href")) |v| found[0] = .{ k, v };
                if (el.attrNs(xlink_ns, "href")) |v| {
                    if (found[0] == null or !mem.eql(u8, found[0].?[1], v)) found[1] = .{ k, v };
                }
            }
        } else if (mem.eql(u8, el.name.uri, mathml_ns) and mem.eql(u8, name, "math")) {
            if (el.attr("altimg")) |v| found[0] = .{ .image, v };
        }
        if (mem.eql(u8, el.name.uri, xhtml_ns) and oneOf(name, &.{ "img", "source" })) {
            // `srcset` is HTML only.
            if (el.attr("srcset")) |srcset| {
                var candidates: Srcset = .{ .rest = srcset };
                while (candidates.next()) |url| {
                    try room(&references, limits, diag, path);
                    try references.append(a, try reference(a, .image, base, own_path, url));
                    // A base64 `data:` URL broken over lines: the rest of the
                    // value is its data, not more candidates.
                    if (mem.startsWith(u8, url, "data:") and mem.endsWith(u8, url, ";base64")) break;
                }
            }
        }
        for (found) |maybe| {
            const kind, const value = maybe orelse continue;
            try room(&references, limits, diag, path);
            try references.append(a, try reference(a, kind, base, own_path, value));
        }
        if (el.attr("style")) |style| {
            var block = try css.parse(.block_contents, gpa, style, path, limits, diag);
            defer block.deinit();
            var urls: css_references.List = .empty;
            try css_references.fromItems(a, &urls, block.value);
            try appendCss(a, &references, urls.items, base, own_path, limits, diag, path);
        }
        if (mem.eql(u8, name, "style") and (mem.eql(u8, el.name.uri, xhtml_ns) or mem.eql(u8, el.name.uri, svg_ns))) {
            const text = try xmldoc.ownText(a, el);
            var sheet = try css.parse(.stylesheet, gpa, text, path, limits, diag);
            defer sheet.deinit();
            var urls: css_references.List = .empty;
            try css_references.fromRules(a, &urls, sheet.value);
            try appendCss(a, &references, urls.items, base, own_path, limits, diag, path);
        }
        // Pushed last child first, so they are visited in document order.
        var i = el.children.len;
        while (i > 0) {
            i -= 1;
            if (el.children[i] == .element) try stack.append(a, el.children[i].element);
        }
    }

    var title: []const u8 = "";
    if (titleElement(document.root)) |t| {
        var out: Io.Writer.Allocating = .init(a);
        var text: Text = .{ .w = &out.writer };
        const raw = try t.textContent(a);
        text.add(raw, false) catch return error.OutOfMemory;
        title = out.written();
    }

    return .{ .arena = arena, .document = document, .title = title, .references = references.items, .viewport = viewportOf(document.root) };
}

/// What precedes the root element of an XML document: processing instructions
/// and the document type declaration, which the tree does not keep. Reads
/// UTF-8 and other ASCII supersets; gives nothing for UTF-16.
pub const Prolog = struct {
    rest: []const u8,

    pub const Item = union(enum) {
        instruction: struct { target: []const u8, data: []const u8 },
        /// From after `<!DOCTYPE` to before the closing `>`.
        doctype: []const u8,
    };

    pub fn init(bytes: []const u8) Prolog {
        return .{ .rest = if (mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes };
    }

    pub fn next(p: *Prolog) ?Item {
        while (true) {
            p.rest = mem.trimStart(u8, p.rest, " \t\r\n");
            if (mem.startsWith(u8, p.rest, "<!--")) {
                const end = mem.indexOfPos(u8, p.rest, 4, "-->") orelse return null;
                p.rest = p.rest[end + 3 ..];
            } else if (mem.startsWith(u8, p.rest, "<?")) {
                const end = mem.indexOfPos(u8, p.rest, 2, "?>") orelse return null;
                const body = p.rest[2..end];
                p.rest = p.rest[end + 2 ..];
                const space = mem.indexOfAny(u8, body, " \t\r\n") orelse body.len;
                return .{ .instruction = .{ .target = body[0..space], .data = body[space..] } };
            } else if (mem.startsWith(u8, p.rest, "<!DOCTYPE")) {
                var quote: u8 = 0;
                var depth: usize = 0;
                for (p.rest[9..], 9..) |c, i| {
                    if (quote != 0) {
                        if (c == quote) quote = 0;
                    } else switch (c) {
                        '"', '\'' => quote = c,
                        '[' => depth += 1,
                        ']' => depth -|= 1,
                        '>' => if (depth == 0) {
                            const body = p.rest[9..i];
                            p.rest = p.rest[i + 1 ..];
                            return .{ .doctype = body };
                        },
                        else => {},
                    }
                }
                return null;
            } else return null;
        }
    }
};

/// `name="value"` in the data of a processing instruction.
fn pseudoAttribute(data: []const u8, name: []const u8) ?[]const u8 {
    var at: usize = 0;
    while (mem.indexOfPos(u8, data, at, name)) |i| {
        at = i + 1;
        if (i != 0 and mem.indexOfScalar(u8, " \t\r\n", data[i - 1]) == null) continue;
        const rest = mem.trimStart(u8, data[i + name.len ..], " \t\r\n");
        if (rest.len == 0 or rest[0] != '=') continue;
        const value = mem.trimStart(u8, rest[1..], " \t\r\n");
        if (value.len == 0 or (value[0] != '"' and value[0] != '\'')) continue;
        const end = mem.indexOfScalarPos(u8, value, 1, value[0]) orelse return null;
        return value[1..end];
    }
    return null;
}

/// `head/title`; in DTBook, else the `doctitle` of the front matter.
fn titleElement(root: *const xmldoc.Element) ?*const xmldoc.Element {
    for ([_][]const u8{ xhtml_ns, dtbook_ns }) |ns| {
        if (root.childNs(ns, "head")) |head| if (head.childNs(ns, "title")) |t| return t;
    }
    const book = root.childNs(dtbook_ns, "book") orelse return null;
    const front = book.childNs(dtbook_ns, "frontmatter") orelse return null;
    return front.childNs(dtbook_ns, "doctitle");
}

/// The URLs of a `srcset` value. A URL runs to white space; commas that end it
/// separate candidates, otherwise a descriptor runs to the next comma that is
/// not inside parentheses.
pub const Srcset = struct {
    rest: []const u8,

    pub fn next(s: *Srcset) ?[]const u8 {
        const white = " \t\r\n\x0c";
        var i: usize = 0;
        while (i < s.rest.len and (s.rest[i] == ',' or mem.indexOfScalar(u8, white, s.rest[i]) != null)) i += 1;
        if (i == s.rest.len) return null;
        const start = i;
        while (i < s.rest.len and mem.indexOfScalar(u8, white, s.rest[i]) == null) i += 1;
        var url = s.rest[start..i];
        if (url[url.len - 1] == ',') {
            url = mem.trimEnd(u8, url, ",");
        } else {
            var depth: usize = 0;
            while (i < s.rest.len) : (i += 1) switch (s.rest[i]) {
                '(' => depth += 1,
                ')' => depth -|= 1,
                ',' => if (depth == 0) break,
                else => {},
            };
        }
        s.rest = s.rest[i..];
        return url;
    }
};

fn viewportOf(root: *const xmldoc.Element) ?Viewport {
    if (root.name.is(svg_ns, "svg")) {
        var parts = mem.tokenizeAny(u8, root.attr("viewBox") orelse return null, " ,\t\r\n");
        _ = parts.next();
        _ = parts.next();
        const width = pixels(parts.next() orelse return null) orelse return null;
        const height = pixels(parts.next() orelse return null) orelse return null;
        return .{ .width = width, .height = height };
    }
    const head = root.childNs(xhtml_ns, "head") orelse return null;
    var it = head.elements();
    while (it.next()) |el| {
        if (!el.name.is(xhtml_ns, "meta") or !std.ascii.eqlIgnoreCase(el.attr("name") orelse "", "viewport")) continue;
        var width: ?Length = null;
        var height: ?Length = null;
        var pairs = mem.tokenizeAny(u8, el.attr("content") orelse "", ",;");
        while (pairs.next()) |pair| {
            const eq = mem.indexOfScalar(u8, pair, '=') orelse continue;
            const key = mem.trim(u8, pair[0..eq], " \t\r\n");
            const value = mem.trim(u8, pair[eq + 1 ..], " \t\r\n");
            if (mem.eql(u8, key, "width")) width = if (mem.eql(u8, value, "device-width")) .device else pixels(value);
            if (mem.eql(u8, key, "height")) height = if (mem.eql(u8, value, "device-height")) .device else pixels(value);
        }
        // Only the first viewport meta counts.
        return .{ .width = width orelse return null, .height = height orelse return null };
    }
    return null;
}

/// A positive, finite number. Reading systems ignore a unit and take the
/// number as pixels (EPUB RS 3.3, fixed layout).
fn pixels(text: []const u8) ?Length {
    const bare = mem.trimEnd(u8, text, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ%");
    const n = std.fmt.parseFloat(f32, bare) catch return null;
    return if (n > 0 and std.math.isFinite(n)) .{ .pixels = n } else null;
}

/// The references of a style sheet file. Owns its list.
pub const Stylesheet = struct {
    arena: std.heap.ArenaAllocator,
    /// `stylesheet` for `@import`, `css_url` for `url()`.
    references: []const Reference,

    pub fn deinit(s: *Stylesheet) void {
        s.arena.deinit();
        s.* = undefined;
    }
};

/// Reads the style sheet at archive path `path` and resolves what it refers
/// to against its own directory.
pub fn parseStylesheet(gpa: mem.Allocator, bytes: []const u8, path: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Stylesheet {
    var sheet = try css.parse(.stylesheet, gpa, bytes, path, limits, diag);
    defer sheet.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var urls: css_references.List = .empty;
    try css_references.fromRules(a, &urls, sheet.value);
    var references: std.ArrayList(Reference) = .empty;
    const base = if (mem.lastIndexOfScalar(u8, path, '/')) |i| path[0..i] else "";
    try appendCss(a, &references, urls.items, base, try a.dupe(u8, path), limits, diag, path);
    return .{ .arena = arena, .references = references.items };
}

/// Fails before one more reference is added once `Limits.max_references` are
/// held, so a single element (a long `srcset`, a large `<style>`) cannot
/// add an unbounded number.
fn room(list: *const std.ArrayList(Reference), limits: Limits, diag: ?*Diagnostic, path: []const u8) Error!void {
    if (list.items.len < limits.max_references) return;
    Diagnostic.report(diag, .limit_references, path, null);
    return error.LimitExceeded;
}

fn appendCss(a: mem.Allocator, list: *std.ArrayList(Reference), urls: []const css_references.Url, base: []const u8, own_path: []const u8, limits: Limits, diag: ?*Diagnostic, path: []const u8) Error!void {
    for (urls) |u| {
        try room(list, limits, diag, path);
        try list.append(a, try reference(a, if (u.kind == .import) .stylesheet else .css_url, base, own_path, u.text));
    }
}

/// `value` is copied. An empty value or a bare fragment is the source itself.
fn reference(a: mem.Allocator, kind: ReferenceKind, base: []const u8, own_path: []const u8, value: []const u8) mem.Allocator.Error!Reference {
    const href = try a.dupe(u8, mem.trim(u8, value, " \t\r\n"));
    const hash = mem.indexOfScalar(u8, href, '#');
    return .{
        .kind = kind,
        .href = href,
        .location = if (href.len == 0 or href[0] == '#') .{ .archive = own_path } else try package.resolveHref(a, base, href),
        .fragment = if (hash) |i| href[i + 1 ..] else "",
    };
}

fn isStylesheet(rel: []const u8) bool {
    var it = mem.tokenizeAny(u8, rel, " \t\r\n");
    while (it.next()) |token| if (std.ascii.eqlIgnoreCase(token, "stylesheet")) return true;
    return false;
}

const testing = std.testing;

const sample =
    \\<html xmlns="http://www.w3.org/1999/xhtml" xmlns:svg="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink">
    \\<head><title>  A
    \\ title </title><link rel="Stylesheet" href="../css/a.css"/><style>p{}</style></head>
    \\<body>
    \\  <h1>One</h1>
    \\  <p>Two&nbsp;<em>three</em>
    \\     four<br/>five <a href="#x">six</a> <a href="b.xhtml#y">seven</a></p>
    \\  <script src="s.js">var hidden;</script>
    \\  <img src="http://example.com/i.png" alt="eight"/>
    \\  <svg:svg><svg:image xlink:href="i.svg"/></svg:svg>
    \\  <pre>a  b
    \\c</pre>
    \\</body></html>
;

test "title, references and text" {
    var c = try parse(testing.allocator, sample, "OEBPS/text/a.xhtml", .{}, null);
    defer c.deinit();
    try testing.expectEqualStrings("A title", c.title);

    const want = [_]struct { ReferenceKind, ?[]const u8, []const u8 }{
        .{ .stylesheet, "OEBPS/css/a.css", "" },
        .{ .link, "OEBPS/text/a.xhtml", "x" },
        .{ .link, "OEBPS/text/b.xhtml", "y" },
        .{ .script, "OEBPS/text/s.js", "" },
        .{ .image, null, "" },
        .{ .image, "OEBPS/text/i.svg", "" },
    };
    try testing.expectEqual(want.len, c.references.len);
    for (want, c.references) |w, got| {
        try testing.expectEqual(w[0], got.kind);
        if (w[1]) |p| try testing.expectEqualStrings(p, got.location.archive) else try testing.expect(got.location == .remote);
        try testing.expectEqualStrings(w[2], got.fragment);
    }

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try c.writeText(testing.allocator, &out.writer);
    try testing.expectEqualStrings("One\nTwo\u{a0}three four\nfive six seven\neight\na  b\nc", out.written());
}

test "URLs in style elements, style attributes and style sheet files" {
    const doc = "<html xmlns='http://www.w3.org/1999/xhtml'><head><style>@import 'a.css'; p { b: url(i.png) }</style></head><body style='x: url(&quot;../j.png&quot;)'/></html>";
    var c = try parse(testing.allocator, doc, "OEBPS/text/a.xhtml", .{}, null);
    defer c.deinit();
    const want = [_]struct { ReferenceKind, []const u8 }{
        .{ .stylesheet, "OEBPS/text/a.css" },
        .{ .css_url, "OEBPS/text/i.png" },
        .{ .css_url, "OEBPS/j.png" },
    };
    try testing.expectEqual(want.len, c.references.len);
    for (want, c.references) |w, got| {
        try testing.expectEqual(w[0], got.kind);
        try testing.expectEqualStrings(w[1], got.location.archive);
    }

    var sheet = try parseStylesheet(testing.allocator, "@font-face { src: url(../fonts/f.otf#x), url(data:font/otf;base64,AA) }", "OEBPS/css/s.css", .{}, null);
    defer sheet.deinit();
    try testing.expectEqualStrings("OEBPS/fonts/f.otf", sheet.references[0].location.archive);
    try testing.expectEqualStrings("x", sheet.references[0].fragment);
    try testing.expect(sheet.references[1].location == .remote);
}

test "srcset candidates" {
    var s: Srcset = .{ .rest = " a.png 1x, b.png 2x,c.png,, d,e.png 100w, f.png calc(1,2) , g.png" };
    for ([_][]const u8{ "a.png", "b.png", "c.png", "d,e.png", "f.png", "g.png" }) |want| try testing.expectEqualStrings(want, s.next().?);
    try testing.expect(s.next() == null);
}

test "max_references holds inside one element" {
    const head = "<html xmlns='http://www.w3.org/1999/xhtml'><body>";
    const tail = "</body></html>";
    const limits: Limits = .{ .max_references = 10 };
    const many_srcset = head ++ "<img srcset='a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p'/>" ++ tail;
    const many_style = head ++ "<style>a{background:url(a)} b{background:url(b)} c{background:url(c)} d{background:url(d)} e{background:url(e)} f{background:url(f)} g{background:url(g)} h{background:url(h)} i{background:url(i)} j{background:url(j)} k{background:url(k)} l{background:url(l)}</style>" ++ tail;
    const many_attr = head ++ "<p style='background:url(a),url(b),url(c),url(d),url(e),url(f),url(g),url(h),url(i),url(j),url(k),url(l)'/>" ++ tail;
    for ([_][]const u8{ many_srcset, many_style, many_attr }) |doc| {
        var d: Diagnostic = .{};
        try testing.expectError(error.LimitExceeded, parse(testing.allocator, doc, "a.xhtml", limits, &d));
    }
    // Exactly at the limit is fine.
    var ok = try parse(testing.allocator, head ++ "<img srcset='a, b, c, d, e, f, g, h, i, j'/>" ++ tail, "a.xhtml", limits, null);
    defer ok.deinit();
    try testing.expectEqual(@as(usize, 10), ok.references.len);
}

test "viewport of a fixed-layout page" {
    const cases = [_]struct { []const u8, ?Viewport }{
        .{ "<html xmlns='http://www.w3.org/1999/xhtml'><head><meta name='viewport' content='width=1200, height = 600'/><meta name='viewport' content='width=1,height=1'/></head></html>", .{ .width = .{ .pixels = 1200 }, .height = .{ .pixels = 600 } } },
        .{ "<html xmlns='http://www.w3.org/1999/xhtml'><head><meta name='viewport' content='width=device-width,height=device-height'/></head></html>", .{ .width = .device, .height = .device } },
        .{ "<html xmlns='http://www.w3.org/1999/xhtml'><head><meta name='viewport' content='width=-5,height=nan'/></head></html>", null },
        .{ "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 844 1200'/>", .{ .width = .{ .pixels = 844 }, .height = .{ .pixels = 1200 } } },
        .{ "<html xmlns='http://www.w3.org/1999/xhtml'/>", null },
        .{ "<html xmlns='http://www.w3.org/1999/xhtml'><head><meta name='viewport' content='width=1000px, height=600mm'/></head></html>", .{ .width = .{ .pixels = 1000 }, .height = .{ .pixels = 600 } } },
    };
    for (cases) |case| {
        var c = try parse(testing.allocator, case[0], "a.xhtml", .{}, null);
        defer c.deinit();
        try testing.expectEqualDeep(case[1], c.viewport);
    }
}

test "malformed documents are errors; out of memory leaks nothing" {
    var d: Diagnostic = .{};
    try testing.expectError(error.MalformedDocument, parse(testing.allocator, "<html><p></html>", "a.xhtml", .{}, &d));
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        if (parse(fa.allocator(), sample, "a.xhtml", .{}, null)) |ok| {
            var c = ok;
            c.deinit();
            break;
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
    }
}
