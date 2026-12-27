// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Generated documents and style sheets through `Publication.blocks`.
//!
//! The documents are well formed, so the input reaches the block builder and
//! the cascade instead of stopping at the XML parser. `zig build test` tries a
//! fixed set; `zig build test --fuzz` searches, guided by coverage.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

const Publication = @import("publication.zig").Publication;
const Blocks = @import("blocks.zig").Blocks;
const blocks_test = @import("blocks_test.zig");
const zip = @import("zip.zig");

const container = "<container xmlns='urn:oasis:names:tc:opendocument:xmlns:container'><rootfiles><rootfile full-path='p.opf' media-type='application/oebps-package+xml'/></rootfiles></container>";
const package = "<package xmlns='http://www.idpf.org/2007/opf' version='3.0'><metadata/><manifest>" ++
    "<item id='a' href='a.xhtml' media-type='application/xhtml+xml'/><item id='s' href='s.css' media-type='text/css'/>" ++
    "<item id='i' href='i.png' media-type='image/png'/></manifest><spine><itemref idref='a'/></spine></package>";

const elements = [_][]const u8{
    "p",   "div",        "span",   "a",     "em",   "b",       "code",    "h1",     "h6",
    "ul",  "ol",         "li",     "table", "tr",   "td",      "th",      "thead",  "caption",
    "pre", "blockquote", "hr",     "br",    "img",  "svg",     "image",   "text",   "aside",
    "dl",  "dt",         "dd",     "ruby",  "rt",   "font",    "section", "figure", "nav",
    "q",   "sup",        "wbr",    "style", "head", "details", "summary", "bdo",    "math",
    "mi",  "tspan",      "switch", "g",
};

/// Nestings that random single elements would rarely build.
const chains = [_][]const []const u8{
    &.{ "table", "tr", "td" },
    &.{ "tr", "th" },
    &.{ "ol", "li" },
    &.{ "aside", "p" },
    &.{ "p", "a" },
    &.{ "svg", "text" },
    &.{ "ol", "li", "h3" },
    &.{ "ul", "li", "hr" },
    &.{ "li", "img" },
    &.{ "li", "pre" },
    &.{ "li", "table", "tr", "td" },
    &.{ "table", "tr", "td", "aside" },
    &.{ "tr", "td", "p" },
    &.{ "svg", "switch", "text" },
    &.{ "math", "mi" },
};

/// One group per attribute name, so that no element gets a name twice.
const attributes = [_][]const []const u8{
    &.{ "id='a'", "id='b'", "id=''", "id='n1'", "id='caf\u{e9}'" },
    &.{ "xml:id='xi'", "name='nm'" },
    &.{ "xmlns='http://www.w3.org/1998/Math/MathML'", "xmlns='http://www.w3.org/2000/svg'" },
    &.{ "alttext='E=m'", "alttext=''" },
    &.{ "systemLanguage='fr'", "requiredExtensions='x'", "display='none'" },
    &.{ "class='c'", "class='c d'" },
    &.{ "href='#a'", "href='#caf%C3%A9'", "href='a.xhtml#n1'", "href='https://example.org/'", "href=''", "href='%zz'" },
    &.{ "src='i.png'", "src='gone.png'", "src=''", "src='data:,x'" },
    &.{ "alt='pic'", "alt=''", "alt='&#9;&#10;'" },
    &.{ "epub:type='footnote'", "epub:type='noteref'", "epub:type='endnote x'" },
    &.{ "role='doc-footnote'", "role='doc-noteref'" },
    &.{"hidden=''"},
    &.{ "dir='rtl'", "dir='auto'", "dir='x'" },
    &.{ "lang='en'", "xml:lang='he'", "lang=''" },
    &.{ "colspan='2'", "colspan='0'", "colspan='4294967296'" },
    &.{ "rowspan='3'", "rowspan='0'", "rowspan='-1'" },
    &.{ "start='4294967295'", "start='-5'" },
    &.{"reversed=''"},
    &.{ "value='0'", "value='99999999999'" },
    &.{ "style='display:none'", "style='visibility:hidden'", "style='visibility:visible'", "style='white-space:pre'", "style='display:table-row'", "style='display:table-cell'", "style='display:list-item'", "style='display:block'", "style='display:inline'", "style='page-break-after:always'", "style='display:block;page-break-after:always'", "style='display:block;break-before:page'" },
    &.{ "align='center'", "width='3em'", "height='-1'" },
};

const texts = [_][]const u8{
    "word",  " ",          "  \n\t ", "a b ",  "&#xA0;", "&#xAD;", "&#x2028;", "&#x85;",
    "é",
    "שלום",
    "ǅ",
    "&amp;", "&#x10FFFF;", "&#x7F;",  "&#13;", "x\r\ny",
};

const selectors = [_][]const u8{
    "hr",
    "li",
    "math",
    "li::marker",
    "p::first-line",
    "p::first-letter",
    "li::first-letter",
    "q",
    "td p",
    "li::before",
    "p::after",
    "p",
    "*",
    ".c",
    "#a",
    "td",
    "p > span",
    "div p",
    "li + li",
    "h1 ~ p",
    "[id]",
    "[class~=d]",
    "p:first-child",
    "aside",
    "tr",
    "svg",
    "body",
    "a, em",
    "p::before",
    "> p",
    "",
    "a:link",
    ":root p",
    "p:first-of-type",
    "p:not(.c, [id])",
    ":not(:not(p))",
    "[class^=c]",
    "[id|=a]",
    "[class*='']",
    ":not()",
    "div:not(p > a)",
    "p:nth-child(2n+1 of .c)",
    ":nth-last-of-type(-n+9999999999)",
    ":is(:is(:is(:is(:is(p)))))",
    ":where()",
    ":not(div p, li + li)",
    "p:lang(en, '*')",
    ":dir(ltr) :empty",
    "x|p",
    "[*|id i]",
    "|*",
    "p:only-child",
    "p::before",
    "div::after",
    "::marker",
    "p:first-letter",
    "li::first-line",
    "::before::after",
    "p::before span",
    ":has(> p)",
    "p:has(+ p ~ a)",
    "div:has(div:has(div))",
    ":has(:has(a))",
    "div:has(*)",
    "p:hover",
    "p::part(x)",
    "p::-webkit-x:hover",
    ":checked, :disabled, :read-write",
    "a:has(~ b c)",
    ":not(:has(a, b > c))",
};

/// More than the budget for generated text, and about as long as the sheets may be.
const long_content = blk: {
    const x: [20_000]u8 = @splat('x');
    break :blk "content:'" ++ x ++ "'";
};

const declarations = [_][]const u8{
    long_content,
    "page-break-after:always",
    "box-shadow:1px 2px 3px red",
    "text-shadow:4px 5px blue",
    "font-feature-settings:'liga' 0",
    "transform:rotate(3deg)",
    "hyphenate-character:'~'",
    "list-style-type:none",
    "content:counters(list-item,'.') ' '",
    "display:none",
    "display:block",
    "display:inline",
    "display:table-row",
    "display:table-cell",
    "display:list-item",
    "visibility:hidden",
    "visibility:visible",
    "white-space:pre",
    "white-space:normal",
    "font-size:0",
    "font-size:1e40em",
    "font-size:-1%",
    "font-weight:900",
    "margin:1em -2em",
    "margin-left:9e99%",
    "text-indent:1e308px",
    "text-align:justify",
    "color:#abc",
    "color:rgb(999,-1,50%)",
    "font-family:'a',b",
    "text-transform:capitalize",
    "direction:rtl",
    "break-before:page",
    "page-break-after:always !important",
    "font:bold 2em/3 serif",
    "font-style:oblique",
    "color:inherit",
    "display:",
    "font-family:A",
    "font-family:b  c d",
    "font:1em b c d",
    "font-family:b , c",
    "text-decoration:underline overline red wavy 2px",
    "text-decoration:none",
    "text-decoration:bogus",
    "text-decoration-line:line-through",
    "text-decoration-color:currentcolor",
    "text-decoration-thickness:9e99em",
    "vertical-align:super",
    "vertical-align:sub",
    "vertical-align:-1e40%",
    "display:inline-block",
    "vertical-align:inherit",
    "--a:1em",
    "--a:var(--b)",
    "--b:var(--a) var(--a)",
    "--c:var(--c, red)",
    "--b:",
    "--a:inherit",
    "margin:var(--a)",
    "color:var(--c,var(--d,blue))",
    "font:var(--b) serif",
    "text-decoration:var(--a)",
    "margin-left:calc(var(--a)*9e99)",
    "color:hsl(1turn 200% -1%/9)",
    "color:oklch(9e99 9e99 9e99)",
    "list-style:symbols(cyclic 'a' 'b') inside",
    "list-style-type:symbols(numeric 'x' 'y')",
    "font:italic small-caps 700 condensed 9e9px/9e9 'a',b,c",
    "font:normal normal normal normal normal 1px a",
    "page:a",
    "transform:matrix(1,2,3,4,5,6) rotate3d(1 2 3 4deg) perspective(none)",
    "filter:drop-shadow(1px 2px red) blur(calc(1px + 2px)) url(#x)",
    "transition:a 1s ease 2s, b cubic-bezier(.1,.2,.3,.4), c steps(3,jump-end) linear(0 .5, 1)",
    "animation:x 1s 2s infinite alternate both paused, y",
    "container:a b / inline-size",
    "clip-path:polygon(0 0) border-box",
    "will-change:a,b,c",
    "font-variant-alternates:styleset(a,b) swash(c) historical-forms",
    "cursor:url(a) 1 2, url(b), pointer",
    "contain:size layout style paint",
    "margin-trim:block-start inline-end",
    "animation-timeline:scroll(), view(), auto,",
    "size:1em 2em",
    "color:color-mix(in hsl longer hue, color-mix(in oklch, red 9e99%, rgb(from red r g b)), color(display-p3 9e9 -1 none))",
    "color:rgb(from rgb(from rgb(from red r g b) r g b) calc(r*r*r) g b/alpha)",
    "color:alpha(from contrast-color(canvas) / calc(alpha*9e9))",
    "margin-top:min(1%,calc(1em + 1%))",
    "width:var(",
    "color:var(1,2)",
    "padding:1em -1em 2%",
    "border:thick solid red",
    "border-width:9e99em",
    "border-top:bogus",
    "background:url(x) #abc fixed",
    "background-color:red",
    "list-style:none inside",
    "list-style-type:'>>'",
    "line-height:1.5",
    "line-height:-1",
    "font:1em/calc(2*3) a",
    "letter-spacing:-1e99em",
    "text-emphasis:open dot red",
    "font-variant:small-caps lining-nums",
    "width:calc(100% - 1em)",
    "float:left",
    "white-space:pre-line",
    "widows:1e9",
    "tab-size:0",
    "content:'x'",
    "content:counter(a,lower-roman) counters(b,'.')",
    "content:attr(id) open-quote",
    "content:close-quote close-quote",
    "content:var(--a)",
    "content:none",
    "counter-reset:a -9 b",
    "counter-increment:a 999999999",
    "counter-set:b 1e30",
    "quotes:'<' '>' '['",
    "quotes:none",
    "text-emphasis:red",
    "text-emphasis:",
    "font:12px",
    "border:red red",
    "text-decoration:underline red red",
    "display:flow list-item",
    "display:block ruby",
    "color:revert",
    "width:revert-layer",
    "margin:1px 2px 3px 4px 5px",
    "font-family:'a' b",
};

/// Choices from the fuzzer or from a seeded generator.
const Source = union(enum) {
    smith: *testing.Smith,
    random: std.Random,

    fn below(s: Source, n: usize) usize {
        return switch (s) {
            .smith => |x| x.index(n),
            .random => |r| r.uintLessThan(usize, n),
        };
    }

    fn one(s: Source, list: []const []const u8) []const u8 {
        return list[s.below(list.len)];
    }
};

fn someAttributes(gpa: mem.Allocator, s: Source, out: *std.ArrayList(u8)) !void {
    var used: std.StaticBitSet(attributes.len) = .empty;
    // Mostly none: attributes that hide things would keep most text unread.
    if (s.below(2) == 0) return;
    for (0..s.below(4)) |_| {
        const group = s.below(attributes.len);
        if (used.isSet(group)) continue;
        used.set(group);
        try out.print(gpa, " {s}", .{s.one(attributes[group])});
    }
}

fn document(gpa: mem.Allocator, s: Source, out: *std.ArrayList(u8)) !void {
    try out.appendSlice(gpa, "<html xmlns='http://www.w3.org/1999/xhtml' xmlns:epub='http://www.idpf.org/2007/ops'>" ++
        "<head><title>T</title><link rel='stylesheet' href='s.css'/></head><body>");
    var open: [48][]const u8 = undefined;
    var depth: usize = 0;
    for (0..s.below(120)) |_| {
        switch (s.below(6)) {
            5 => for (chains[s.below(chains.len)]) |name| {
                if (depth == open.len) break;
                try out.print(gpa, "<{s}", .{name});
                try someAttributes(gpa, s, out);
                try out.append(gpa, '>');
                open[depth] = name;
                depth += 1;
            },
            0, 1 => {
                const name = s.one(&elements);
                try out.print(gpa, "<{s}", .{name});
                try someAttributes(gpa, s, out);
                if (depth == open.len or s.below(5) == 0) {
                    try out.appendSlice(gpa, "/>");
                } else {
                    try out.append(gpa, '>');
                    open[depth] = name;
                    depth += 1;
                }
            },
            2, 3 => try out.appendSlice(gpa, s.one(&texts)),
            else => if (depth != 0) {
                depth -= 1;
                try out.print(gpa, "</{s}>", .{open[depth]});
            },
        }
    }
    while (depth != 0) {
        depth -= 1;
        try out.print(gpa, "</{s}>", .{open[depth]});
    }
    try out.appendSlice(gpa, "</body></html>");
}

const descriptors = [_][]const u8{
    "font-family:a",    "font-family:'A'",      "font-family:b c d",                      "font-family:1",
    "src:url(s.css)",   "src:url('a.xhtml')",   "src:url(gone),url(s.css) format(woff2)", "src:local(a),",
    "src:format(",      "src:url(#),,url()",    "font-weight:bold",                       "font-weight:900 1",
    "font-weight:0",    "font-weight:1e99",     "font-style:italic",                      "font-style:oblique 9deg",
    "src:url(data:,x)", "unicode-range:U+0-FF",
};

const queries = [_][]const u8{
    "screen",                               "print",      "not amzn-kf8", "(min-width:1px)", "screen and (max-width: 9em)", "not (width)", "((", "a,,b", "",
    "(orientation:portrait) or (height:0)", "screen and",
};

/// Rules that hold rules.
const wrappers = [_][]const u8{
    "@layer a",                                      "@layer a.b",            "@layer",                                          "@layer a, b; @layer b",                                              "@supports (color: red)",
    "@supports not ((display:grid) or selector(p))", "@supports ((",          "p",                                               "div, .c",                                                            "& > p",
    "> a, + em",                                     "@namespace x 'y'; x|p", "@container style(--a)",                           "@container n style((--a: 1) and (not (--b: var(--a))))",             "@container n, (width > 1px)",
    "@container not style(--a: initial)",            "@container style(",     "p { container-name: n m; --a: 1 }\n@container n", "* { --b: var(--a); --a: var(--b) } @container style(--b: var(--b))",
};

const masks = [_][]const u8{
    "mask: url(a#b) center / contain no-repeat content-box", "mask: none, linear-gradient(red) no-clip padding-box subtract luminance",
    "mask: left top 1px 2px / 1px 2px 3px",                  "mask: /",
    "mask: no-clip no-clip",                                 "mask: ,",
    "mask: var(--a)",                                        "mask-image: url(), none",
    "mask-clip: ,",
};

const counter_names = [_][]const u8{ "x", "decimal", "none", "y z", "lower-roman", "" };
const counter_descriptors = [_][]const u8{
    "system: cyclic",     "system: numeric",                       "system: additive",           "system: fixed 9e99", "system: extends x", "system: extends decimal",                                                                  "symbols: 'a' 'b'",
    "symbols: a",         "additive-symbols: 9 'i', 5 'v', 1 'x'", "additive-symbols: 1 a, 9 b", "negative: '(' ')'",  "prefix: '<'",       "suffix: ')'",                                                                              "range: 1 infinite",
    "range: infinite -3", "pad: 4 '0'",                            "pad: -1 x",                  "fallback: x",        "fallback: decimal", "symbols: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'",
};
const page_selectors = [_][]const u8{ "", ":first", "a:left, :right", ":blank", "x:y", ",", "a b" };
const page_descriptors = [_][]const u8{ "@top-center{content:'x\\1b y';box-shadow:1px 2px red;text-shadow:2px 2px blue}", "@bottom-left{content:counter(page)}", "margin: 1em 2em", "size: A4 landscape", "size: 9e99px", "size: auto", "size: 1 2 3", "margin-top: 50%", "background: #fff", "padding: 1px" };

fn stylesheet(gpa: mem.Allocator, s: Source, out: *std.ArrayList(u8)) !void {
    for (0..s.below(12)) |_| {
        if (s.below(8) == 0) try out.print(gpa, "@media {s}{{", .{s.one(&queries)});
        if (s.below(6) == 0) try out.print(gpa, "{s}{{", .{s.one(&wrappers)});
        if (s.below(16) == 0) try out.print(gpa, "@import 's.css' {s};", .{s.one(&queries)});
        try out.print(gpa, "{s} {{", .{s.one(&selectors)});
        for (0..s.below(4)) |_| try out.print(gpa, "{s};", .{s.one(&declarations)});
        if (s.below(8) == 0) try out.print(gpa, "{s};", .{s.one(&masks)});
        // Now and then a rule is left open.
        if (s.below(16) != 0) try out.append(gpa, '}');
        if (s.below(4) == 0) {
            try out.print(gpa, "@counter-style {s}{{{s};{s};{s}}}", .{ s.one(&counter_names), s.one(&counter_descriptors), s.one(&counter_descriptors), s.one(&counter_descriptors) });
            try out.print(gpa, "@page {s}{{{s};{s}}}", .{ s.one(&page_selectors), s.one(&page_descriptors), s.one(&page_descriptors) });
        }
        if (s.below(4) == 0) {
            try out.appendSlice(gpa, "@font-face{");
            for (0..s.below(5)) |_| try out.print(gpa, "{s};", .{s.one(&descriptors)});
            if (s.below(16) != 0) try out.append(gpa, '}');
        }
    }
}

fn onBoundary(text: []const u8, at: usize) bool {
    return at >= text.len or text[at] & 0xc0 != 0x80;
}

/// Text that is shown as it is: valid UTF-8 and no control characters.
fn plain(text: []const u8) !void {
    try testing.expect(std.unicode.utf8ValidateSlice(text));
    for (text) |c| try testing.expect(c >= 0x20 and c != 0x7f);
}

fn check(b: *const Blocks) !void {
    const text = b.text;
    try testing.expect(std.unicode.utf8ValidateSlice(text));
    for (text) |c| try testing.expect(c == '\n' or c == '\t' or (c >= 0x20 and c != 0x7f));
    var last_end: ?u32 = null;
    for (b.blocks) |block| {
        try testing.expect(block.end >= block.start and block.end <= text.len);
        try testing.expect(onBoundary(text, block.start) and onBoundary(text, block.end));
        if (last_end) |end| {
            // One line feed, which is no block's, between two blocks.
            try testing.expectEqual(end + 1, block.start);
            try testing.expectEqual('\n', text[end]);
        } else try testing.expectEqual(0, block.start);
        last_end = block.end;
        switch (block.kind) {
            .rule => try testing.expectEqual(block.start, block.end),
            .image => {
                try testing.expectEqualStrings(text[block.start..block.end], block.image.?.alt);
                try plain(block.image.?.alt);
            },
            else => try testing.expect(block.image == null),
        }
        // Nothing the block holds is to end a line or be taken for one.
        try testing.expect(block.start == block.end or text[block.end - 1] != '\n');
        try plain(block.marker);
        var from = block.start;
        for (block.runs) |r| {
            try testing.expect(r.start == from and r.end >= r.start and r.end <= block.end);
            try testing.expect(onBoundary(text, r.start) and onBoundary(text, r.end));
            from = r.end;
        }
        if (block.runs.len != 0) try testing.expectEqual(block.end, from);
        var cell_at = block.start;
        for (block.cells) |c| {
            try testing.expect(c.start >= cell_at and c.end >= c.start and c.end <= block.end);
            try testing.expect(onBoundary(text, c.start) and onBoundary(text, c.end));
            try testing.expect(c.columns >= 1);
            cell_at = c.end;
        }
        if (block.first_letter) |l| {
            try testing.expect(l.end >= block.start and l.end <= block.end and onBoundary(text, l.end));
        }
        if (block.note) |n| try testing.expect(n < b.notes.len);
        for (block.runs) |r| if (r.font) |f| try testing.expect(f < b.fonts.len);
    }
    // Nothing is left in the text that no block has, and no blocks, no text.
    try testing.expectEqual(text.len, last_end orelse 0);
    for (b.notes) |n| try testing.expect(n.first <= n.end and n.end <= b.blocks.len);
    var offset: u32 = 0;
    for (b.anchors) |a| {
        try testing.expect(a.offset >= offset and a.offset <= text.len and onBoundary(text, a.offset));
        offset = a.offset;
        try testing.expect(b.anchor(a.id) != null);
    }
    var first: u32 = 0;
    for (b.containers) |c| {
        try testing.expect(c.first >= first and c.first <= c.end and c.end <= b.blocks.len);
        first = c.first;
    }
    for (b.fonts) |f| {
        try plain(f.family);
        for (f.locals) |l| try plain(l);
    }
    for (b.pages) |page| try plain(page.name);
    for (b.page_boxes) |box| {
        try testing.expect(box.page < b.pages.len);
        try plain(box.content);
    }
}

fn run(s: Source) !void {
    const gpa = testing.allocator;
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(gpa);
    var sheet: std.ArrayList(u8) = .empty;
    defer sheet.deinit(gpa);
    try document(gpa, s, &doc);
    try stylesheet(gpa, s, &sheet);
    errdefer std.debug.print("document: {s}\nsheet: {s}\n", .{ doc.items, sheet.items });

    const file = try zip.testArchive(&.{
        .{ .name = "mimetype", .data = "application/epub+zip" },
        .{ .name = "META-INF/container.xml", .data = container },
        .{ .name = "p.opf", .data = package },
        .{ .name = "a.xhtml", .data = doc.items },
        .{ .name = "s.css", .data = sheet.items },
        .{ .name = "i.png", .data = "x" },
    });
    defer gpa.free(file);
    var p = try Publication.open(gpa, file, .{}, null);
    defer p.deinit();
    // What the arena of the build held and gave back is overwritten, so that
    // a style that points into it shows.
    var poison: blocks_test.Poisoning = .{ .parent = gpa };
    defer poison.deinit();
    var b = try p.blocks(poison.allocator(), 0, null);
    defer b.deinit();
    try check(&b);
    try blocks_test.touchAll(&b);
}

test "generated documents" {
    var prng = std.Random.DefaultPrng.init(0x65626f6f6b);
    for (0..400) |_| try run(.{ .random = prng.random() });
}

fn fuzzOne(_: void, smith: *testing.Smith) !void {
    try run(.{ .smith = smith });
}

test "fuzz blocks" {
    try testing.fuzz({}, fuzzOne, .{});
}
