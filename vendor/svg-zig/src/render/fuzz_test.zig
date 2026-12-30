// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Damaged and hostile documents: whatever is read must draw or be refused, never crash. The values of a document
//! that uses most of what there is are replaced with awkward ones at random.

const std = @import("std");
const testing = std.testing;
const dom = @import("../dom.zig");
const renderer = @import("render.zig");

const seed_document =
    \\<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24">
    \\<style>.a{fill:url(#g);stroke:url(#p);stroke-width:2;stroke-dasharray:3 1} g rect:nth-child(2n+1){opacity:.5}</style>
    \\<linearGradient id="g" x1="0" x2="1" spreadMethod="reflect" gradientTransform="rotate(10)"><stop offset="0" stop-color="red"/><stop offset="1" stop-opacity=".2"/></linearGradient>
    \\<radialGradient id="r" cx=".5" cy=".5" r=".5" fx=".2" fr=".1" href="#g"/>
    \\<pattern id="p" width="4" height="4" patternUnits="userSpaceOnUse" viewBox="0 0 2 2" patternTransform="skewX(10)"><circle cx="1" cy="1" r="1" fill="url(#r)"/></pattern>
    \\<marker id="m" markerWidth="4" markerHeight="4" refX="2" refY="2" orient="auto" viewBox="0 0 4 4"><path d="M0 0L4 2L0 4z"/></marker>
    \\<clipPath id="c" clipPathUnits="objectBoundingBox"><circle cx=".5" cy=".5" r=".6"/></clipPath>
    \\<mask id="k" maskContentUnits="objectBoundingBox"><rect width="1" height="1" fill="url(#g)"/></mask>
    \\<filter id="f" x="-.2" y="-.2" width="1.4" height="1.4"><feTurbulence baseFrequency=".3" numOctaves="2" result="n"/><feDisplacementMap in="SourceGraphic" in2="n" scale="2" xChannelSelector="R"/><feGaussianBlur stdDeviation="1.5"/><feMorphology radius="1" operator="dilate"/><feColorMatrix type="hueRotate" values="90"/><feConvolveMatrix order="3" kernelMatrix="0 1 0 1 -3 1 0 1 0"/><feDiffuseLighting surfaceScale="2"><fePointLight x="3" y="3" z="5"/></feDiffuseLighting><feComposite in2="SourceGraphic" operator="arithmetic" k1="1" k2="1"/><feTile/><feDropShadow dx="1"/></filter>
    \\<font horiz-adv-x="500"><font-face font-family="box" units-per-em="1000"/><glyph unicode="a" d="M0 0H400V700H0Z"/><hkern u1="a" u2="a" k="10"/></font>
    \\<symbol id="s" viewBox="0 0 10 10"><rect class="a" width="10" height="10" rx="2"/></symbol>
    \\<g transform="translate(2,2) scale(.9)" filter="url(#f)"><use href="#s" width="10" height="10"/><path class="a" d="M1 1C5 0 8 9 12 12S3 9 2 8A4 3 30 1 1 9 9Z" marker-start="url(#m)" marker-mid="url(#m)" marker-end="url(#m)"/></g>
    \\<g clip-path="url(#c)" mask="url(#k)" style="mix-blend-mode:multiply;paint-order:stroke"><ellipse cx="12" cy="12" rx="8" ry="6" class="a"/><polygon points="1,1 20,3 10,20" stroke="blue" stroke-linejoin="round"/></g>
    \\<text x="1 3" y="20" font-family="box" font-size="8" rotate="10" textLength="10">aaa<tspan dy="1" baseline-shift="super">a</tspan><textPath href="#t">aa</textPath></text>
    \\<path id="t" d="M0 10Q12 0 24 10" fill="none" style="filter:blur(1px) invert(.5) drop-shadow(1px 1px red)"/>
    \\<image x="1" y="1" width="6" height="6" href="data:image/svg+xml,&lt;svg xmlns='http://www.w3.org/2000/svg' width='2' height='2'>&lt;rect width='1' height='1'/>&lt;/svg>"/>
    \\<style>@font-face{font-family:w;src:url("data:font/woff;base64,d09GRgABAAAAAABA")} :root{--c:red;--n:calc(2px * 2)} circle{r:var(--n);cx:calc(50% - 1px);fill:var(--c, blue)}</style>
    \\<circle clip-path="inset(1px round 2px) view-box"/><rect width="9" height="9" style="clip-path:polygon(evenodd, 0 0, 100% 0, 50% 100%);width:min(10px, 2em)"/>
    \\<text font-size="4" style="shape-inside:url(#t) circle(10px at 12px 12px);shape-subtract:url(#s);shape-padding:1px;text-align:justify;white-space:pre;line-height:1.1">aa a-a
    \\aaaa aa</text><text x="2" y="5" font-size="4" font-family="w, box" style="inline-size:12px;text-indent:2px">aa aa aa aa</text>
    \\<flowRoot style="font-size:4px;font-family:box"><flowRegion><rect width="12" height="12"/></flowRegion><flowPara>aa aa <flowSpan fill="red">aaa</flowSpan></flowPara><flowPara/></flowRoot>
    \\<text x="12" y="1" style="writing-mode:tb" font-size="5">aaa 有道</text><text x="1" y="9" font-size="5">क्षि ஸ் స్కా ಕೋ പ്രാ</text>
    \\</svg>
;

const awkward = [_][]const u8{
    "0",          "-1",        "1e300", "-1e300",         "1e-300",             "nan",          "inf",                 "999999999",      "",                  " ",
    "%",          "50%",       "-50%",  "100000%",        "url(#g)",            "url(#p)",      "url(#f)",             "url(#c)",        "url(#k)",           "url(#m)",
    "#g",         "#s",        "#t",    "#",              "none",               "inherit",      "auto",                "1,2,3",          "0 0 0 0",           "0 0 1e300 1e-300",
    "M",          "M0 0",      "Z",     "A0 0 0 0 0 0 0", "scale(0)",           "scale(1e200)", "matrix(1,1,1,1,1,1)", "userSpaceOnUse", "objectBoundingBox", "evenodd",
    "round",      "gamma",     "table", "saturate",       "wrap",               "(",            ")",                   "'",              "&#x10FFFF;",        "-0",
    "2147483648", "0.0000001", "calc(", "var(--c)",       "var(--c, var(--c))", "circle(at)",   "inset(1e300 -1e300)", "polygon(0 0)",   "url(#f) url(#t)",   "path(\\'M0\\')",
    "tb",         "1000000px",
};

test "damaged documents draw or are refused" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x51f6);
    const random = prng.random();
    var drawn: usize = 0;
    for (0..700) |round| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        try text.appendSlice(gpa, seed_document);
        // Replace a few attribute values, then sometimes a few bytes.
        for (0..1 + random.uintLessThan(usize, 6)) |_| {
            var at = random.uintLessThan(usize, text.items.len);
            at = std.mem.indexOfPos(u8, text.items, at, "=\"") orelse continue;
            const end = std.mem.indexOfScalarPos(u8, text.items, at + 2, '"') orelse continue;
            const value = awkward[random.uintLessThan(usize, awkward.len)];
            try text.replaceRange(gpa, at + 2, end - at - 2, value);
        }
        if (round % 5 == 0) for (0..1 + random.uintLessThan(usize, 4)) |_| {
            text.items[random.uintLessThan(usize, text.items.len)] = "<>\"'=/# 0;:"[random.uintLessThan(usize, 11)];
        };
        const doc = dom.Document.parse(gpa, text.items, .{}, null) catch continue;
        defer doc.destroy();
        errdefer std.debug.print("round {d}: {s}\n", .{ round, text.items });
        const picture = renderer.render(gpa, doc, .{ .max_pixels = 1 << 18, .max_elements = 2000 }) catch |e| switch (e) {
            error.TooLarge, error.NotSvg => continue,
            else => return e,
        };
        picture.deinit(gpa);
        drawn += 1;
    }
    try testing.expect(drawn > 200);
}
