// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Tests of the style code that need a whole book: what `docs/bugs/css.md`
//! (CSS-*) found, and the limits of `src/style`, which must fail a test when
//! they are removed or loosened.
const std = @import("std");
const testing = std.testing;

const Publication = @import("../publication.zig").Publication;
const blocks = @import("../blocks.zig");
const zip = @import("../zip.zig");
const style = @import("style.zig");
const Limits = @import("../limits.zig").Limits;

const container = "<container xmlns='urn:oasis:names:tc:opendocument:xmlns:container'><rootfiles><rootfile full-path='p.opf' media-type='application/oebps-package+xml'/></rootfiles></container>";
const package = "<package xmlns='http://www.idpf.org/2007/opf' version='3.0'><metadata/><manifest>" ++
    "<item id='a' href='a.xhtml' media-type='application/xhtml+xml'/><item id='s' href='s.css' media-type='text/css'/>" ++
    "</manifest><spine><itemref idref='a'/></spine></package>";

/// Blocks of a one-chapter book with the style sheet `sheet`.
fn blocksUnder(limits: Limits, body: []const u8, sheet: []const u8) !blocks.Blocks {
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(testing.allocator);
    try doc.print(testing.allocator, "<html xmlns='http://www.w3.org/1999/xhtml'><head><title>T</title><link rel='stylesheet' href='s.css'/></head><body>{s}</body></html>", .{body});
    const file = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = "application/epub+zip" },
        .{ .name = "META-INF/container.xml", .data = container },
        .{ .name = "p.opf", .data = package },
        .{ .name = "a.xhtml", .data = doc.items },
        .{ .name = "s.css", .data = sheet },
    });
    defer testing.allocator.free(file);
    var p = try Publication.open(testing.allocator, file, limits, null);
    defer p.deinit();
    return p.blocks(testing.allocator, 0, null);
}

fn blocksOf(body: []const u8, sheet: []const u8) !blocks.Blocks {
    return blocksUnder(.{}, body, sheet);
}

/// The indent, in ems, of the first block, under `sheet`.
fn indentOf(body: []const u8, sheet: []const u8) !f32 {
    var b = try blocksOf(body, sheet);
    defer b.deinit();
    return b.blocks[0].style.text_indent.em;
}

fn repeat(out: *std.ArrayList(u8), text: []const u8, n: usize) !void {
    for (0..n) |_| try out.appendSlice(testing.allocator, text);
}

// ------------------------------------------------------------ CSS-1

test "custom properties that share their parts cannot grow like a tree (CSS-1)" {
    // Each property holds sixteen copies of the one before, declared
    // last-to-first: as a tree the last is 16^12 values.
    var sheet: std.ArrayList(u8) = .empty;
    defer sheet.deinit(testing.allocator);
    try sheet.appendSlice(testing.allocator, "p{");
    var i: usize = 12;
    while (i > 0) : (i -= 1) {
        try sheet.print(testing.allocator, "--a{d}:f(", .{i});
        try repeat(&sheet, "", 0);
        for (0..16) |_| try sheet.print(testing.allocator, "var(--a{d}) ", .{i - 1});
        try sheet.appendSlice(testing.allocator, ");");
    }
    try sheet.appendSlice(testing.allocator, "--a0:f(x);text-indent:var(--a12,3em)}");
    var b = try blocksOf("<p>a</p><p style='--b:var(--a12)'>b</p>", sheet.items);
    defer b.deinit();
    try testing.expectEqual(2, b.blocks.len);
    // Too large to fill in, so the fallback holds.
    try testing.expectEqual(3, b.blocks[0].style.text_indent.em);
}

test "a var() substitution is limited to max_substitution component values" {
    // `x ` is two component values: 2000 of them, twice, are 4000; 2100, 4200.
    var small: std.ArrayList(u8) = .empty;
    defer small.deinit(testing.allocator);
    try small.appendSlice(testing.allocator, "p{--w:");
    try repeat(&small, "x ", 1000);
    try small.appendSlice(testing.allocator, ";--v:var(--w) var(--w);text-indent:var(--v,3em)}");
    // The value fits, is no indent, and so `unset`.
    try testing.expectEqual(0, try indentOf("<p>a</p>", small.items));
    var large: std.ArrayList(u8) = .empty;
    defer large.deinit(testing.allocator);
    try large.appendSlice(testing.allocator, "p{--w:");
    try repeat(&large, "x ", 1100);
    try large.appendSlice(testing.allocator, ";--v:var(--w) var(--w);text-indent:var(--v,3em)}");
    try testing.expectEqual(3, try indentOf("<p>a</p>", large.items));
}

// ------------------------------------------------------------ CSS-3

test "`all` is charged to the memory of the sheets (CSS-3)" {
    // Each `all: unset` is some three hundred declarations. With 8 MiB to
    // spend the rule goes, and the important indent before it with it.
    var sheet: std.ArrayList(u8) = .empty;
    defer sheet.deinit(testing.allocator);
    try sheet.appendSlice(testing.allocator, "p{display:block!important;text-indent:5em!important;");
    try repeat(&sheet, "all:unset;", 5000);
    try sheet.appendSlice(testing.allocator, "}");
    var b = try blocksUnder(.{ .max_css_memory = 8 << 20 }, "<p>a</p>", sheet.items);
    defer b.deinit();
    try testing.expectEqual(0, b.blocks[0].style.text_indent.em);
    // A few of them are no trouble.
    var few: std.ArrayList(u8) = .empty;
    defer few.deinit(testing.allocator);
    try few.appendSlice(testing.allocator, "p{display:block!important;text-indent:5em!important;");
    try repeat(&few, "all:unset;", 5);
    try few.appendSlice(testing.allocator, "}");
    var c = try blocksUnder(.{ .max_css_memory = 8 << 20 }, "<p>a</p>", few.items);
    defer c.deinit();
    try testing.expectEqual(5, c.blocks[0].style.text_indent.em);
}

test "sheets stop being read once they have taken max_css_memory" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var s = try style.Sheets.init(arena.allocator(), .{ .max_css_memory = 1 << 20 });
    var sheet: std.ArrayList(u8) = .empty;
    defer sheet.deinit(testing.allocator);
    try repeat(&sheet, "p{}", 200);
    var reads: usize = 0;
    while (reads < 100) : (reads += 1) {
        const before = s.parsed_bytes;
        try s.addAuthor(sheet.items);
        if (s.parsed_bytes == before) break;
    }
    // Stopped, at a total no more than twice what one parse may take.
    try testing.expect(reads < 100);
    try testing.expect(s.parsed_bytes >= 1 << 20);
    try testing.expect(s.parsed_bytes <= 2 * (1 << 20));
}

// ------------------------------------------------------------ limits

/// The rules a sheet adds to the default ones.
fn rulesOf(sheet: []const u8) !usize {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var s = try style.Sheets.init(arena.allocator(), .{});
    const before = s.rules.items.len;
    try s.addAuthor(sheet);
    return s.rules.items.len - before;
}

test "nested style rules go no deeper than max_rule_nesting" {
    var found: usize = 0;
    for (1..20) |depth| {
        var sheet: std.ArrayList(u8) = .empty;
        defer sheet.deinit(testing.allocator);
        try sheet.appendSlice(testing.allocator, "p{");
        try repeat(&sheet, "&{", depth);
        try sheet.appendSlice(testing.allocator, "color:red");
        try repeat(&sheet, "}", depth + 1);
        // The innermost rule is the one with the declaration.
        if (try rulesOf(sheet.items) != 0) found = depth;
    }
    try testing.expectEqual(8, found);
}

test "rules beyond max_rules are not kept" {
    var sheet: std.ArrayList(u8) = .empty;
    defer sheet.deinit(testing.allocator);
    try repeat(&sheet, "a{color:red}", 21000);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var s = try style.Sheets.init(arena.allocator(), .{});
    try s.addAuthor(sheet.items);
    try testing.expectEqual(20_000, s.rules.items.len);
}

test "family names are limited to max_family bytes" {
    var sheet: std.ArrayList(u8) = .empty;
    defer sheet.deinit(testing.allocator);
    try sheet.appendSlice(testing.allocator, "p{font-family:\"");
    try repeat(&sheet, "a", 256);
    try sheet.appendSlice(testing.allocator, "\"} .b{font-family:\"");
    try repeat(&sheet, "a", 257);
    try sheet.appendSlice(testing.allocator, "\"}");
    var b = try blocksOf("<p>x</p><p class='b'>y</p>", sheet.items);
    defer b.deinit();
    try testing.expectEqual(256, b.blocks[0].runs[0].font_family.len);
    // The longer one is not used: the reader's own family is.
    try testing.expectEqual(0, b.blocks[1].runs[0].font_family.len);
}

test "layers beyond max_layers are not made" {
    var sheet: std.ArrayList(u8) = .empty;
    defer sheet.deinit(testing.allocator);
    try sheet.appendSlice(testing.allocator, "@layer l0");
    for (1..1100) |i| try sheet.print(testing.allocator, ",l{d}", .{i});
    try sheet.appendSlice(testing.allocator, ";");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var s = try style.Sheets.init(arena.allocator(), .{});
    try s.addAuthor(sheet.items);
    try testing.expectEqual(1024, s.layers.items.len);
}

test ":has() looks no deeper than max_has_depth" {
    // Marked spans at the bottom of two chains of spans, 200 and 300 deep.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    for ([_]usize{ 200, 300 }) |depth| {
        try body.appendSlice(testing.allocator, "<p>");
        try repeat(&body, "<span>", depth);
        try body.appendSlice(testing.allocator, "<b class='x'>s</b>");
        try repeat(&body, "</span>", depth);
        try body.appendSlice(testing.allocator, "</p>");
    }
    var limits: Limits = .{};
    limits.max_xml_depth = 1000;
    var b = try blocksUnder(limits, body.items, "p:has(.x){text-indent:1em}");
    defer b.deinit();
    try testing.expectEqual(2, b.blocks.len);
    try testing.expectEqual(1, b.blocks[0].style.text_indent.em);
    try testing.expectEqual(0, b.blocks[1].style.text_indent.em);
}

// ------------------------------------------------------------ CSS-6

test "a value inherited from a style attribute survives the child's own (CSS-6)" {
    var b = try blocksOf("<div style='--t: translate(12345px, 67890px)'><p style='color:red'>x</p></div>", "p{transform:var(--t)}");
    defer b.deinit();
    try testing.expectEqualStrings("translate(12345px, 67890px)", b.blocks[0].style.box.transform);
}

// ------------------------------------------------------------ work limits

test "a long @container prelude is charged to the matching steps (CSS-2)" {
    // Each paragraph reads the 20,000 tokens again; once the 20 million steps
    // are spent later rules no longer apply.
    var sheet: std.ArrayList(u8) = .empty;
    defer sheet.deinit(testing.allocator);
    try sheet.appendSlice(testing.allocator, "@container (a)");
    try repeat(&sheet, " x", 20000);
    try sheet.appendSlice(testing.allocator, "{p{color:red}} p{text-indent:1em}");
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try repeat(&body, "<p>a</p>", 3000);
    var b = try blocksOf(body.items, sheet.items);
    defer b.deinit();
    try testing.expectEqual(3000, b.blocks.len);
    try testing.expectEqual(1, b.blocks[0].style.text_indent.em);
    try testing.expectEqual(0, b.blocks[2999].style.text_indent.em);
}

test ":empty reads the comments it passes over as work (CSS-4)" {
    var sheet: std.ArrayList(u8) = .empty;
    defer sheet.deinit(testing.allocator);
    try sheet.appendSlice(testing.allocator, "p");
    try repeat(&sheet, ":empty", 3000);
    try sheet.appendSlice(testing.allocator, "{color:red} p{text-indent:1em}");
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try body.appendSlice(testing.allocator, "<p>");
    try repeat(&body, "<!--c-->", 10000);
    try body.appendSlice(testing.allocator, "</p><p>b</p>");
    var b = try blocksOf(body.items, sheet.items);
    defer b.deinit();
    // 3,000 times 10,000 is more than the steps there are.
    try testing.expectEqual(0, b.blocks[b.blocks.len - 1].style.text_indent.em);
    // A few comments are no trouble.
    try testing.expectEqual(1, try indentOf("<p><!--c-->a</p>", "p:not(:empty){text-indent:1em}"));
}

test "`&` many times in a selector is not quadratic (CSS-5)" {
    var sheet: std.ArrayList(u8) = .empty;
    defer sheet.deinit(testing.allocator);
    try sheet.appendSlice(testing.allocator, "a");
    try repeat(&sheet, ",a", 20000);
    try sheet.appendSlice(testing.allocator, "{");
    try repeat(&sheet, "&", 20000);
    try sheet.appendSlice(testing.allocator, "{color:red}}");
    _ = try rulesOf(sheet.items);
}

test "rules for other pseudo-elements are charged when looked at (CSS-16)" {
    // 10,000 `::marker` rules, none of them for a paragraph's style or any
    // pseudo-element it has: they cost steps for being looked at, and in the
    // end those are gone.
    var sheet: std.ArrayList(u8) = .empty;
    defer sheet.deinit(testing.allocator);
    try repeat(&sheet, "p::marker{color:red}", 10000);
    try sheet.appendSlice(testing.allocator, "p{text-indent:1em}");
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try repeat(&body, "<p>a</p>", 3000);
    var b = try blocksOf(body.items, sheet.items);
    defer b.deinit();
    try testing.expectEqual(0, b.blocks[2999].style.text_indent.em);
}

test "custom properties are charged for their text as well (CSS-14)" {
    var sheet: std.ArrayList(u8) = .empty;
    defer sheet.deinit(testing.allocator);
    try sheet.appendSlice(testing.allocator, "p{--big:'");
    try repeat(&sheet, "0123456789abcdef", 6000);
    try sheet.appendSlice(testing.allocator, "';--a:7em;text-indent:var(--a,2em)}");
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try repeat(&body, "<p>a</p>", 400);
    var b = try blocksOf(body.items, sheet.items);
    defer b.deinit();
    try testing.expectEqual(7, b.blocks[0].style.text_indent.em);
    // The budget for custom properties ran out, and `--a` is not there.
    try testing.expectEqual(2, b.blocks[399].style.text_indent.em);
}

// ------------------------------------------------------------ values

test "strings are cut at the edge of a code point (CSS-7)" {
    var b = try blocksOf("<p>a</p>", "p{hyphenate-character:'\u{2010}\u{2010}\u{2010}\u{2010}\u{2010}\u{2010}\u{2010}'}");
    defer b.deinit();
    const h = b.blocks[0].style.typography.hyphenate_character;
    try testing.expect(std.unicode.utf8ValidateSlice(h));
    try testing.expectEqualStrings("\u{2010}\u{2010}\u{2010}\u{2010}\u{2010}", h);

    var sheet: std.ArrayList(u8) = .empty;
    defer sheet.deinit(testing.allocator);
    try sheet.appendSlice(testing.allocator, "p{list-style-type:\"");
    try repeat(&sheet, "\u{4e00}", 100);
    try sheet.appendSlice(testing.allocator, "\"}");
    var c = try blocksOf("<p>a</p>", sheet.items);
    defer c.deinit();
    const l = c.blocks[0].style.typography.list_style_string;
    try testing.expect(std.unicode.utf8ValidateSlice(l));
    try testing.expect(l.len > 200 and l.len <= 256);

    // A text value kept (the name of an animation) stops at 8192 bytes, at a
    // code point.
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(testing.allocator);
    try long.appendSlice(testing.allocator, "p{animation-name:");
    try repeat(&long, "\u{e9}", 5000);
    try long.appendSlice(testing.allocator, "}");
    var d = try blocksOf("<p>a</p>", long.items);
    defer d.deinit();
    const name = d.blocks[0].style.box.animation_name;
    try testing.expect(std.unicode.utf8ValidateSlice(name));
    try testing.expectEqual(8192, name.len);
    var ascii: std.ArrayList(u8) = .empty;
    defer ascii.deinit(testing.allocator);
    try ascii.appendSlice(testing.allocator, "p{animation-name:");
    try repeat(&ascii, "a", 10000);
    try ascii.appendSlice(testing.allocator, "}");
    var e = try blocksOf("<p>a</p>", ascii.items);
    defer e.deinit();
    try testing.expectEqual(8192, e.blocks[0].style.box.animation_name.len);
}

fn weightOf(parent: []const u8, own: []const u8) !u16 {
    var sheet: std.ArrayList(u8) = .empty;
    defer sheet.deinit(testing.allocator);
    try sheet.print(testing.allocator, "div{{font-weight:{s}}} p{{font-weight:{s}}}", .{ parent, own });
    var b = try blocksOf("<div><p>a</p></div>", sheet.items);
    defer b.deinit();
    return b.blocks[0].style.font_weight;
}

test "font-weight: bolder and lighter (CSS-8)" {
    try testing.expectEqual(400, try weightOf("100", "bolder"));
    try testing.expectEqual(700, try weightOf("400", "bolder"));
    try testing.expectEqual(900, try weightOf("700", "bolder"));
    try testing.expectEqual(700, try weightOf("900", "lighter"));
    try testing.expectEqual(100, try weightOf("400", "lighter"));
    try testing.expectEqual(400, try weightOf("700", "lighter"));
}

const Space = struct { preformatted: bool, no_wrap: bool, keep_lines: bool };

fn spaceOf(sheet: []const u8) !Space {
    var b = try blocksOf("<p>a</p>", sheet);
    defer b.deinit();
    const c = b.blocks[0].style;
    return .{ .preformatted = c.preformatted, .no_wrap = c.no_wrap, .keep_lines = c.keep_lines };
}

test "white-space is a shorthand that the cascade orders (CSS-9)" {
    try testing.expectEqual(Space{ .preformatted = false, .no_wrap = false, .keep_lines = false }, try spaceOf("p{white-space-collapse:preserve} p{white-space:normal}"));
    try testing.expectEqual(Space{ .preformatted = true, .no_wrap = false, .keep_lines = false }, try spaceOf("p{white-space:normal} p{white-space-collapse:preserve}"));
    try testing.expectEqual(Space{ .preformatted = false, .no_wrap = true, .keep_lines = false }, try spaceOf("p{text-wrap:balance} p{white-space:nowrap}"));
    // The legacy keywords, each the collapse and wrap it stands for.
    try testing.expectEqual(Space{ .preformatted = true, .no_wrap = true, .keep_lines = false }, try spaceOf("p{white-space:pre}"));
    try testing.expectEqual(Space{ .preformatted = true, .no_wrap = false, .keep_lines = false }, try spaceOf("p{white-space:pre-wrap}"));
    try testing.expectEqual(Space{ .preformatted = false, .no_wrap = false, .keep_lines = true }, try spaceOf("p{white-space:pre-line}"));
    try testing.expectEqual(Space{ .preformatted = true, .no_wrap = false, .keep_lines = false }, try spaceOf("p{white-space:break-spaces}"));
    // Two values, and a keyword of the new ones alone.
    try testing.expectEqual(Space{ .preformatted = true, .no_wrap = true, .keep_lines = false }, try spaceOf("p{white-space:preserve nowrap}"));
    try testing.expectEqual(Space{ .preformatted = true, .no_wrap = false, .keep_lines = false }, try spaceOf("p{white-space:preserve}"));
    // `pre` of the default sheet, taken back by `inherit` and by `all`.
    var b = try blocksOf("<pre>a</pre><div style='white-space:pre'><p style='all:initial;display:block'>b</p></div>", "pre{white-space:inherit}");
    defer b.deinit();
    try testing.expect(!b.blocks[0].style.preformatted);
    try testing.expect(!b.blocks[1].style.preformatted);
}

test "pi, e and infinity are numbers only in a math function (CSS-10)" {
    var b = try blocksOf("<p>a</p><p class='c'>b</p><p class='d'>c</p><p class='e'>d</p>", "p{line-height:pi} .c{line-height:calc(pi * 2)} .d{line-height:infinity} .e{color:rgb(e pi 0)}");
    defer b.deinit();
    try testing.expectEqual(.normal, b.blocks[0].style.typography.line_height);
    try testing.expectApproxEqAbs(6.28318, b.blocks[1].style.typography.line_height.number, 0.001);
    try testing.expectEqual(.normal, b.blocks[2].style.typography.line_height);
    try testing.expectEqual(null, b.blocks[3].style.color);
}

test "an animation list keeps the count of each item (CSS-11)" {
    var b = try blocksOf("<p>a</p>", "p{animation:a 1s infinite, b 1s}");
    defer b.deinit();
    try testing.expectEqualStrings("infinite,1", b.blocks[0].style.box.animation_iteration_count);
}

test "@page takes declarations after a margin box (CSS-12)" {
    var b = try blocksOf("<p>a</p>", "@page{@top-center{content:'x'} margin:3em} @page :first{margin:2em;@top-center{content:'y'}}");
    defer b.deinit();
    try testing.expectEqual(2, b.pages.len);
    for (b.pages[0].margin) |m| try testing.expectEqual(3, m.?.em);
    for (b.pages[1].margin) |m| try testing.expectEqual(2, m.?.em);
}

test "revert in a shorthand reaches the default sheet (CSS-13)" {
    // The default sheet's margin is `margin-block: 1em`.
    var b = try blocksOf("<p>a</p><p style='margin:revert'>b</p><p style='margin:revert-layer'>c</p>", "p{margin:5em}");
    defer b.deinit();
    try testing.expectEqual(5, b.blocks[0].style.margin_top.em);
    try testing.expectEqual(1, b.blocks[1].style.margin_top.em);
    try testing.expectEqual(1, b.blocks[1].style.margin_bottom.em);
}

test "values a property accepts are applied (CSS-18)" {
    var b = try blocksOf("<p style='text-indent:3em'>a</p><p style='text-indent:3em;text-indent:hanging 2em'>b</p>" ++
        "<p style='text-decoration:underline;text-decoration:revert'>c</p>", "p{writing-mode:tb-rl}");
    defer b.deinit();
    try testing.expectEqual(3, b.blocks[0].style.text_indent.em);
    try testing.expectEqual(2, b.blocks[1].style.text_indent.em);
    try testing.expectEqual(.vertical_rl, b.blocks[0].style.typography.writing_mode);
    try testing.expect(!b.blocks[2].style.decoration_line.underline);
}
