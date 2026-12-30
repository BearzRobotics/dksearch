// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Small documents whose pixels are known.

const std = @import("std");
const testing = std.testing;
const dom = @import("../dom.zig");
const renderer = @import("render.zig");

fn draw(source: []const u8) !renderer.Picture {
    const doc = try dom.Document.parse(testing.allocator, source, .{}, null);
    defer doc.destroy();
    return renderer.render(testing.allocator, doc, .{});
}

/// Draws `body` on a 20 by 20 canvas and checks the colour at each place, as 0xRRGGBBAA.
fn expect(body: []const u8, points: []const struct { u32, u32, u32 }) !void {
    var buf: [4096]u8 = undefined;
    const picture = try draw(try std.fmt.bufPrint(&buf, "<svg xmlns='http://www.w3.org/2000/svg' width='20' height='20'>{s}</svg>", .{body}));
    defer picture.deinit(testing.allocator);
    for (points) |p| {
        const at = picture.pixels[(p[1] * picture.width + p[0]) * 4 ..][0..4];
        const got = std.mem.readInt(u32, at, .big);
        for (0..4) |i| {
            const a: i32 = @intCast((got >> @intCast(24 - 8 * i)) & 255);
            const b: i32 = @intCast((p[2] >> @intCast(24 - 8 * i)) & 255);
            if (@abs(a - b) > 3) {
                std.debug.print("at {d},{d} of {s}: {x:0>8}, wanted {x:0>8}\n", .{ p[0], p[1], body, got, p[2] });
                return error.TestExpectedEqual;
            }
        }
    }
}

test "shapes, transforms, fill, stroke and order" {
    try expect("<rect x='2' y='2' width='8' height='8' fill='red'/>", &.{ .{ 5, 5, 0xff0000ff }, .{ 12, 5, 0 } });
    try expect("<g transform='translate(10,10)'><rect width='5' height='5' style='fill:#00f'/></g>", &.{ .{ 12, 12, 0x0000ffff }, .{ 2, 2, 0 } });
    try expect("<rect x='4' y='4' width='12' height='12' fill='lime' stroke='blue' stroke-width='4'/>", &.{ .{ 4, 10, 0x0000ffff }, .{ 10, 10, 0x00ff00ff }, .{ 3, 10, 0x0000ffff } });
    try expect("<rect x='4' y='4' width='12' height='12' fill='lime' stroke='blue' stroke-width='4' style='paint-order:stroke'/>", &.{ .{ 5, 10, 0x00ff00ff }, .{ 3, 10, 0x0000ffff } });
    try expect("<rect width='20' height='20' fill='red' visibility='hidden'/><rect width='20' height='20' display='none'/>", &.{.{ 5, 5, 0 }});
}

test "viewBox, nested viewports and use" {
    try expect("<svg x='10' width='10' height='10' viewBox='0 0 1 1'><rect width='5' height='5' fill='red'/></svg>", &.{ .{ 15, 5, 0xff0000ff }, .{ 5, 5, 0 }, .{ 15, 15, 0 } });
    try expect("<defs><rect id='r' width='4' height='4'/></defs><use href='#r' x='10' y='10' fill='red'/>", &.{ .{ 12, 12, 0xff0000ff }, .{ 2, 2, 0 } });
    try expect("<symbol id='s' viewBox='0 0 2 2'><rect width='2' height='2' fill='red'/></symbol><use href='#s' width='10' height='10'/>", &.{ .{ 8, 8, 0xff0000ff }, .{ 12, 12, 0 } });
    // A use of itself draws nothing and ends.
    try expect("<g id='g'><use href='#g'/></g>", &.{.{ 5, 5, 0 }});
    try expect("<g id='a'><use href='#b'/></g><g id='b'><use href='#a'/><use href='#a'/></g>", &.{.{ 5, 5, 0 }});
}

test "gradients and patterns" {
    try expect("<linearGradient id='g'><stop stop-color='black'/><stop offset='1' stop-color='white'/></linearGradient><rect width='20' height='20' fill='url(#g)'/>", &.{ .{ 0, 5, 0x060606ff }, .{ 19, 5, 0xf9f9f9ff } });
    try expect("<radialGradient id='g'><stop stop-color='red'/><stop offset='100%' stop-color='blue'/></radialGradient><rect width='20' height='20' fill='url(#g)'/>", &.{ .{ 10, 10, 0xee0011ff }, .{ 0, 0, 0x0000ffff } });
    try expect("<pattern id='p' width='10' height='10' patternUnits='userSpaceOnUse'><rect width='5' height='5' fill='red'/></pattern><rect width='20' height='20' fill='url(#p)'/>", &.{ .{ 2, 2, 0xff0000ff }, .{ 12, 12, 0xff0000ff }, .{ 7, 7, 0 } });
    try expect("<rect width='20' height='20' fill='url(#nothing) lime'/>", &.{.{ 2, 2, 0x00ff00ff }});
}

test "opacity, blending, clipping and masking" {
    try expect("<g opacity='0.5'><rect width='20' height='20' fill='red'/><rect width='20' height='20' fill='blue'/></g>", &.{.{ 5, 5, 0x0000ff80 }});
    try expect("<rect width='20' height='20' fill='red'/><rect width='20' height='20' fill='blue' style='mix-blend-mode:screen'/>", &.{.{ 5, 5, 0xff00ffff }});
    try expect("<clipPath id='c'><circle cx='10' cy='10' r='5'/></clipPath><rect width='20' height='20' clip-path='url(#c)'/>", &.{ .{ 10, 10, 0x000000ff }, .{ 2, 2, 0 } });
    try expect("<clipPath id='c' clipPathUnits='objectBoundingBox'><rect width='0.5' height='1'/></clipPath><rect x='4' width='12' height='20' clip-path='url(#c)'/>", &.{ .{ 6, 10, 0x000000ff }, .{ 13, 10, 0 } });
    try expect("<mask id='m'><rect width='10' height='20' fill='white'/><rect x='10' width='10' height='20' fill='#808080'/></mask><rect width='20' height='20' fill='red' mask='url(#m)'/>", &.{ .{ 5, 5, 0xff0000ff }, .{ 15, 5, 0xff000080 } });
}

test "markers and images" {
    try expect("<marker id='m' markerWidth='4' markerHeight='4' refX='2' refY='2' markerUnits='userSpaceOnUse'><rect width='4' height='4' fill='red'/></marker><path d='M4 10 L16 10' marker-start='url(#m)' marker-end='url(#m)'/>", &.{ .{ 4, 10, 0xff0000ff }, .{ 16, 10, 0xff0000ff }, .{ 10, 10, 0 } });
    // A two by two PNG, red and blue over green and white, made with this library.
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try @import("../image/png.zig").encode(testing.allocator, &aw.writer, 2, 2, &.{ 255, 0, 0, 255, 0, 0, 255, 255, 0, 255, 0, 255, 255, 255, 255, 255 });
    var b64: [512]u8 = undefined;
    var body: [1024]u8 = undefined;
    const data = std.base64.standard.Encoder.encode(&b64, aw.written());
    try expect(try std.fmt.bufPrint(&body, "<image width='20' height='20' style='image-rendering:pixelated' href='data:image/png;base64,{s}'/>", .{data}), &.{ .{ 5, 5, 0xff0000ff }, .{ 15, 5, 0x0000ffff }, .{ 5, 15, 0x00ff00ff }, .{ 15, 15, 0xffffffff } });
    try expect("<image width='20' height='20' href='data:image/svg+xml,&lt;svg xmlns=%22http://www.w3.org/2000/svg%22 width=%221%22 height=%221%22>&lt;rect width=%221%22 height=%221%22 fill=%22red%22/>&lt;/svg>'/>", &.{.{ 10, 10, 0xff0000ff }});
    try expect("<image width='20' height='20' href='file:///etc/passwd'/>", &.{.{ 5, 5, 0 }});
}

test "filter primitives" {
    const open = "<filter id='f' x='0' y='0' width='1' height='1' color-interpolation-filters='sRGB'>";
    const rect = "<rect width='20' height='20' fill='red' filter='url(#f)'/>";
    try expect(open ++ "<feFlood flood-color='blue' flood-opacity='0.5'/></filter>" ++ rect, &.{.{ 5, 5, 0x0000ff80 }});
    try expect(open ++ "<feOffset dx='10'/></filter>" ++ rect, &.{ .{ 15, 5, 0xff0000ff }, .{ 5, 5, 0 } });
    try expect(open ++ "<feColorMatrix values='0 0 0 0 0  1 0 0 0 0  0 0 0 0 0  0 0 0 1 0'/></filter>" ++ rect, &.{.{ 5, 5, 0x00ff00ff }});
    try expect(open ++ "<feFlood flood-color='blue' result='b'/><feComposite in='SourceGraphic' in2='b' operator='arithmetic' k2='1' k3='1'/></filter>" ++ rect, &.{.{ 5, 5, 0xff00ffff }});
    try expect(open ++ "<feComponentTransfer><feFuncR type='linear' slope='0.5'/></feComponentTransfer></filter>" ++ rect, &.{.{ 5, 5, 0x800000ff }});
    try expect(open ++ "<feFlood flood-color='lime' result='g'/><feMerge><feMergeNode in='g'/><feMergeNode in='SourceGraphic'/></feMerge></filter>" ++ rect, &.{.{ 5, 5, 0xff0000ff }});
    try expect(open ++ "<feGaussianBlur stdDeviation='2'/></filter>" ++ rect, &.{ .{ 10, 10, 0xff0000ff }, .{ 0, 10, 0xff000098 } });
    try expect(open ++ "<feMorphology operator='erode' radius='2'/></filter>" ++ rect, &.{ .{ 10, 10, 0xff0000ff }, .{ 0, 10, 0 } });
    try expect("<rect width='20' height='20' fill='red' style='filter:invert(1)'/>", &.{.{ 5, 5, 0x00ffffff }});
    try expect("<rect width='20' height='20' fill='red' filter='url(#none)'/>", &.{.{ 5, 5, 0 }});
    // Every primitive, with little or nothing given, must run.
    for ([_][]const u8{ "feBlend", "feColorMatrix", "feComponentTransfer", "feComposite", "feConvolveMatrix", "feDiffuseLighting", "feDisplacementMap", "feDropShadow", "feFlood", "feGaussianBlur", "feImage", "feMerge", "feMorphology", "feOffset", "feSpecularLighting", "feTile", "feTurbulence" }) |name| {
        var buf: [512]u8 = undefined;
        try expect(try std.fmt.bufPrint(&buf, "<filter id='f'><{s}/></filter><rect width='20' height='20' filter='url(#f)'/>", .{name}), &.{});
    }
    try expect("<filter id='f'><feTurbulence baseFrequency='0.1' numOctaves='99' stitchTiles='stitch' seed='1e99'/><feConvolveMatrix order='3' kernelMatrix='1 1 1 1 1 1 1 1 1' edgeMode='wrap'/><feSpecularLighting><feSpotLight z='1e300' limitingConeAngle='10'/></feSpecularLighting><feGaussianBlur stdDeviation='1e300'/><feMorphology radius='1e300'/><feDisplacementMap scale='1e300' in2='SourceGraphic'/></filter><rect width='20' height='20' filter='url(#f)'/>", &.{});
    try expect("<filter id='f'><feImage href='#r'/></filter><rect id='r' width='20' height='20' filter='url(#f)'/>", &.{});
}

test "text in a font the document defines" {
    const font = "<font horiz-adv-x='10'><font-face font-family='box' units-per-em='10' ascent='10' descent='0'/><glyph unicode='a' d='M0 0H8V10H0Z'/><glyph unicode='ab' d='M0 0H4V4H0Z'/></font>";
    try expect(font ++ "<text x='0' y='10' font-family='box' font-size='10' fill='red'>aa</text>", &.{ .{ 4, 5, 0xff0000ff }, .{ 14, 5, 0xff0000ff }, .{ 9, 5, 0 } });
    try expect(font ++ "<text x='0' y='10' font-family='box' font-size='10' fill='red'>ab</text>", &.{ .{ 2, 8, 0xff0000ff }, .{ 2, 3, 0 } });
    try expect(font ++ "<text x='20' y='10' font-family='box' font-size='10' text-anchor='end' fill='red'>a</text>", &.{ .{ 14, 5, 0xff0000ff }, .{ 4, 5, 0 } });
}

test "hostile documents end" {
    const gpa = testing.allocator;
    var doc_text: std.ArrayList(u8) = .empty;
    defer doc_text.deinit(gpa);
    // A use bomb: each level shows the one below ten times.
    try doc_text.appendSlice(gpa, "<svg xmlns='http://www.w3.org/2000/svg' width='4' height='4'><defs><rect id='l0' width='1' height='1'/>");
    for (1..12) |i| {
        try doc_text.print(gpa, "<g id='l{d}'>", .{i});
        for (0..10) |_| try doc_text.print(gpa, "<use href='#l{d}'/>", .{i - 1});
        try doc_text.appendSlice(gpa, "</g>");
    }
    try doc_text.appendSlice(gpa, "</defs><use href='#l11'/></svg>");
    const doc = try dom.Document.parse(gpa, doc_text.items, .{}, null);
    defer doc.destroy();
    (try renderer.render(gpa, doc, .{ .max_elements = 20000 })).deinit(gpa);
    for ([_][]const u8{
        "<pattern id='p' width='1' height='1'><rect width='1' height='1' fill='url(#p)'/></pattern><rect width='4' height='4' fill='url(#p)'/>",
        "<mask id='m'><rect width='4' height='4' mask='url(#m)'/></mask><rect width='4' height='4' mask='url(#m)'/>",
        "<clipPath id='c' clip-path='url(#c)'><rect width='4' height='4' clip-path='url(#c)'/></clipPath><rect width='4' height='4' clip-path='url(#c)'/>",
        "<marker id='m'><path d='M0 0L1 1' marker-end='url(#m)'/></marker><path d='M0 0L2 2' marker-end='url(#m)'/>",
        "<linearGradient id='a' href='#b'/><linearGradient id='b' href='#a'/><rect width='4' height='4' fill='url(#a)'/>",
        "<rect width='1e300' height='1e300' transform='scale(1e300)' stroke='red' stroke-width='1e300' stroke-dasharray='1'/>",
    }) |body| try expect(body, &.{});
    const huge = try dom.Document.parse(gpa, "<svg xmlns='http://www.w3.org/2000/svg' width='1e9' height='1e9'/>", .{}, null);
    defer huge.destroy();
    try testing.expectError(error.TooLarge, renderer.render(gpa, huge, .{}));
}

test "allocation failures leave nothing behind" {
    const doc = try dom.Document.parse(testing.allocator,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8">
        \\  <linearGradient id="g"><stop stop-color="red"/><stop offset="1"/></linearGradient>
        \\  <clipPath id="c"><rect width="6" height="6"/></clipPath>
        \\  <marker id="m"><circle cx="1" cy="1" r="1"/></marker>
        \\  <g opacity="0.5" clip-path="url(#c)"><path d="M1 1 L6 6 L1 6" fill="url(#g)" stroke="blue" marker-mid="url(#m)"/></g>
        \\</svg>
    , .{}, null);
    defer doc.destroy();
    const run = struct {
        fn f(gpa: std.mem.Allocator, d: *dom.Document) !void {
            (try renderer.render(gpa, d, .{})).deinit(gpa);
        }
    }.f;
    try testing.checkAllAllocationFailures(testing.allocator, run, .{doc});
}

const Files = struct {
    names: []const []const u8,
    sources: []const []const u8,

    fn fetch(context: ?*anyopaque, gpa: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!?[]u8 {
        const self: *const Files = @ptrCast(@alignCast(context.?));
        for (self.names, self.sources) |n, source| if (std.mem.eql(u8, n, name)) return try gpa.dupe(u8, source);
        return null;
    }
};

test "elements of another file are used with that file's styles and ids" {
    const open = "<svg xmlns='http://www.w3.org/2000/svg' width='20' height='10'>";
    var files: Files = .{
        .names = &.{ "lib/shapes.svg", "lib/paints.svg" },
        .sources = &.{
            open ++ "<style>rect{fill:url(#own)}</style><linearGradient id='own' href='paints.svg#red'/><rect id='square' width='10' height='10'/></svg>",
            open ++ "<linearGradient id='red'><stop stop-color='red'/></linearGradient></svg>",
        },
    };
    const doc = try dom.Document.parse(testing.allocator, open ++
        "<style>rect{fill:blue}</style><use href='lib/shapes.svg#square'/><use href='lib/missing.svg#square' x='10'/></svg>", .{}, null);
    defer doc.destroy();
    const picture = try renderer.render(testing.allocator, doc, .{ .resolver = .{ .context = &files, .fetch = Files.fetch } });
    defer picture.deinit(testing.allocator);
    // The used file's sheet paints it, through a gradient of a third file named from where the second one is.
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, picture.pixels[(5 * 20 + 5) * 4 ..][0..4]);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, picture.pixels[(5 * 20 + 15) * 4 ..][0..4]);
}

test "CSS sets geometry, custom properties and sums" {
    try expect(
        \\<style>
        \\  svg { --side: 8px; --paint: #00ff00 }
        \\  rect { width: var(--side); height: calc(var(--side) + 2px); x: 2px; fill: var(--paint) }
        \\  .b { x: calc(50% + 2px); fill: var(--missing, rgb(0, 0, 255)); --side: 4px }
        \\  path { d: path("M0 16h20v4h-20z"); fill: var(--paint) }
        \\</style>
        \\<rect/><rect class="b"/><path d="M0 0"/>
    , &.{ .{ 5, 5, 0x00ff00ff }, .{ 1, 5, 0 }, .{ 13, 2, 0x0000ffff }, .{ 17, 2, 0 }, .{ 13, 7, 0 }, .{ 10, 18, 0x00ff00ff } });
}

test "a basic shape clips" {
    try expect("<rect width='20' height='20' clip-path='inset(5px)'/>", &.{ .{ 10, 10, 0x000000ff }, .{ 2, 10, 0 } });
    try expect("<g style='clip-path: view-box polygon(0 0, 100% 0, 0 100%)'><rect width='20' height='20'/></g>", &.{ .{ 3, 3, 0x000000ff }, .{ 16, 16, 0 } });
}
