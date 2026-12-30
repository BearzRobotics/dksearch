// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Makes a document from someone else safe to hand to a browser: an SVG file is a program as much as a picture.
//!
//! What stays is what draws. Elements must be SVG's own and not one that runs or embeds code; event handlers go;
//! references must stay inside the document, except pictures carried as `data:` URIs; styles that would fetch from
//! elsewhere go. Other programs' elements and attributes (Inkscape's among them) are removed unless asked for.
//!
//! The document is changed in place. This makes the file inert; it does not make a hostile one cheap to draw.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("dom.zig");
const Element = dom.Element;
const css = @import("css.zig");

pub const Options = struct {
    /// Keep elements and attributes in other namespaces, such as Inkscape's.
    keep_foreign: bool = false,
    /// Keep `<a href>` links to `http:`, `https:` and `mailto:` addresses.
    keep_links: bool = false,
};

pub const Report = struct { elements: usize = 0, attributes: usize = 0 };

fn isForbidden(tag: @import("tables.zig").Tag) bool {
    return switch (tag) {
        .script, .foreignObject, .set, .animate, .animateMotion, .animateTransform, .animateColor => true,
        else => false,
    };
}

/// The elements of Inkscape's flowed text: not in SVG's indexes, but they only hold text and shapes.
fn isFlowedText(e: *const Element) bool {
    if (e.uri.len != 0 and !std.mem.eql(u8, e.uri, dom.ns.svg)) return false;
    for ([_][]const u8{ "flowRoot", "flowRegion", "flowRegionExclude", "flowPara", "flowDiv", "flowLine", "flowSpan" }) |name| {
        if (std.mem.eql(u8, e.local(), name)) return true;
    }
    return false;
}

/// A `data:` URI of a picture that cannot itself carry code.
fn isInertData(value: []const u8) bool {
    for ([_][]const u8{ "data:image/png", "data:image/jpeg", "data:image/jpg", "data:image/gif", "data:image/webp" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(value, prefix)) return true;
    }
    return false;
}

fn trimmed(value: []const u8) []const u8 {
    // Browsers skip leading control characters and spaces in an address.
    var v = value;
    while (v.len > 0 and v[0] <= ' ') v = v[1..];
    return v;
}

/// Whether a style value keeps to the document: every `url()` names a `#fragment`, and nothing else reaches out.
pub fn isLocalValue(value: []const u8) bool {
    // Escapes can spell anything; no honest drawing needs them.
    if (std.mem.indexOfScalar(u8, value, '\\') != null) return false;
    for ([_][]const u8{ "expression", "javascript:", "@import", "image(", "image-set(", "src(", "-moz-binding", "behavior:" }) |bad| {
        if (std.ascii.findIgnoreCasePos(value, 0, bad) != null) return false;
    }
    var at: usize = 0;
    while (std.ascii.findIgnoreCasePos(value, at, "url(")) |start| {
        var rest = trimmed(value[start + 4 ..]);
        if (rest.len > 0 and (rest[0] == '"' or rest[0] == '\'')) rest = trimmed(rest[1..]);
        if (rest.len == 0 or rest[0] != '#') return false;
        at = start + 4;
    }
    return true;
}

fn keepAttribute(e: *const Element, a: dom.Attribute, options: Options) bool {
    const prefix = a.prefix();
    const name = a.local();
    if (std.mem.eql(u8, a.name, "xmlns") or std.mem.eql(u8, prefix, "xmlns")) return true;
    if (std.ascii.startsWithIgnoreCase(name, "on")) return false;
    if (prefix.len > 0) {
        const uri = e.namespaceOf(prefix) orelse return false;
        const known = std.mem.eql(u8, uri, dom.ns.xlink) or std.mem.eql(u8, uri, dom.ns.xml_);
        if (!known) return options.keep_foreign;
        if (std.mem.eql(u8, uri, dom.ns.xml_)) return std.mem.eql(u8, name, "space") or std.mem.eql(u8, name, "lang") or std.mem.eql(u8, name, "id");
    }
    if (std.ascii.eqlIgnoreCase(name, "href")) {
        const v = trimmed(a.value);
        if (v.len > 0 and v[0] == '#') return true;
        const tag = e.tag() orelse return false;
        if ((tag == .image or tag == .feImage) and isInertData(v)) return true;
        if (tag == .a and options.keep_links) {
            for ([_][]const u8{ "http://", "https://", "mailto:" }) |scheme| if (std.ascii.startsWithIgnoreCase(v, scheme)) return true;
        }
        return false;
    }
    if (std.mem.eql(u8, name, "src")) return false;
    return isLocalValue(a.value);
}

/// A sheet rewritten from what was understood of it, without what reaches outside.
fn cleanSheet(arena: Allocator, source: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // Only rules whose selectors parse are written, so nothing passes that was not understood.
    var at: usize = 0;
    var sheet: css.Sheet = .{};
    while (at < source.len) {
        const open = std.mem.indexOfScalarPos(u8, source, at, '{') orelse break;
        const close = std.mem.indexOfScalarPos(u8, source, open, '}') orelse break;
        // A statement such as `@import ...;` before the selectors is left behind.
        var prelude = source[at..open];
        if (std.mem.lastIndexOfScalar(u8, prelude, ';')) |semi| prelude = prelude[semi + 1 ..];
        const selectors = std.mem.trim(u8, prelude, " \t\r\n");
        const body = source[open + 1 .. close];
        at = close + 1;
        sheet.rules.clearRetainingCapacity();
        var probe: std.ArrayList(u8) = .empty;
        try probe.print(arena, "{s}{{x:y}}", .{selectors});
        try sheet.add(arena, probe.items);
        if (sheet.rules.items.len == 0 or !isLocalValue(selectors) or std.mem.indexOfScalar(u8, selectors, '<') != null) continue;
        var any = false;
        for (try css.declarations(arena, body)) |d| {
            if (!isLocalValue(d.value) or !isLocalValue(d.name) or std.mem.indexOfScalar(u8, d.value, '<') != null) continue;
            if (!any) try out.print(arena, "{s} {{", .{selectors});
            any = true;
            try out.print(arena, " {s}: {s}{s};", .{ d.name, d.value, if (d.important) " !important" else "" });
        }
        if (any) try out.appendSlice(arena, " }\n");
    }
    return out.items;
}

pub fn sanitize(gpa: Allocator, document: *dom.Document, options: Options) Allocator.Error!Report {
    var report: Report = .{};
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Style sheet processing instructions and a DOCTYPE have no place in a cleaned file.
    document.prolog.clearRetainingCapacity();
    document.epilog.clearRetainingCapacity();

    var queue: std.ArrayList(*Element) = .empty;
    try queue.append(arena, document.root);
    while (queue.pop()) |e| {
        var i: usize = 0;
        while (i < e.attributes.items.len) {
            if (keepAttribute(e, e.attributes.items[i], options)) {
                i += 1;
            } else {
                _ = e.attributes.orderedRemove(i);
                report.attributes += 1;
            }
        }
        if (e.tag() == .style) {
            const clean = try cleanSheet(arena, try e.textContent(arena));
            e.children.clearRetainingCapacity();
            try e.appendText(clean);
            continue;
        }
        var k: usize = 0;
        while (k < e.children.items.len) {
            const node = e.children.items[k];
            const keep = switch (node) {
                .text, .cdata => true,
                .comment, .processing_instruction, .doctype => false,
                .element => |child| if (child.tag()) |t| !isForbidden(t) else isFlowedText(child) or options.keep_foreign and !std.mem.eql(u8, child.uri, dom.ns.svg) and !std.mem.eql(u8, child.uri, "http://www.w3.org/1999/xhtml"),
            };
            if (!keep) {
                if (node == .element) report.elements += 1;
                _ = e.children.orderedRemove(k);
                continue;
            }
            // Foreign subtrees are data for their own program; SVG elements are gone through.
            if (node == .element and (node.element.tag() != null or isFlowedText(node.element))) try queue.append(arena, node.element);
            k += 1;
        }
    }
    return report;
}

const testing = std.testing;

test "what runs or reaches out is removed, what draws stays" {
    const gpa = testing.allocator;
    const doc = try dom.Document.parse(gpa,
        \\<?xml-stylesheet href="http://e/x.css"?><svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" xmlns:i="urn:i" xmlns:h="http://www.w3.org/1999/xhtml" onload="a()" i:v="1">
        \\<script>alert(1)</script><h:script>x</h:script><foreignObject><h:iframe/></foreignObject><i:data/>
        \\<style>@import url(http://e/a.css); rect { fill: url(#g); stroke: url(http://e/b) } a::x { y: z }</style>
        \\<a href=" &#9;javascript:alert(1)"><rect OnClick="b()" fill="red" style="fill:url(http://e/p)"/></a>
        \\<a href="https://example.org/"><set attributeName="href" to="javascript:x"/></a>
        \\<use xlink:href="other.svg#a"/><use href="#ok"/>
        \\<flowRoot onload="a()"><flowPara href="http://e/x" style="fill:url(http://e/f)">kept words<script>x</script></flowPara></flowRoot>
        \\<image href="data:image/svg+xml,&lt;svg/>"/><image href="data:image/png;base64,AAAA"/><image href="http://e/track.png"/>
        \\</svg>
    , .{}, null);
    defer doc.destroy();
    const report = try sanitize(gpa, doc, .{});
    try testing.expect(report.elements >= 4 and report.attributes >= 7);
    const out = try doc.toString(gpa);
    defer gpa.free(out);
    for ([_][]const u8{ "script", "alert", "onload", "OnClick", "http://e", "example.org", "iframe", "foreignObject", "other.svg", "svg+xml,", "urn:i\"><", "<set", "i:data", "i:v=" }) |bad|
        try testing.expect(std.mem.indexOf(u8, out, bad) == null);
    for ([_][]const u8{ "fill=\"red\"", "href=\"#ok\"", "data:image/png", "rect { fill: url(#g); }", "<flowPara>kept words</flowPara>" }) |good|
        try testing.expect(std.mem.indexOf(u8, out, good) != null);
    try testing.expect(isLocalValue("url( '#a' ) none") and !isLocalValue("u\\72l(x)") and !isLocalValue("URL(//e/x)"));
}

test "links and other programs' data can be kept" {
    const gpa = testing.allocator;
    const doc = try dom.Document.parse(gpa, "<svg xmlns='http://www.w3.org/2000/svg' xmlns:i='urn:i' i:v='1'><i:data/><a href='https://example.org/'/></svg>", .{}, null);
    defer doc.destroy();
    const report = try sanitize(gpa, doc, .{ .keep_foreign = true, .keep_links = true });
    try testing.expectEqual(@as(usize, 0), report.elements + report.attributes);
}
