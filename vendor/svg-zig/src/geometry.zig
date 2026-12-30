// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! From elements to shapes: the basic shapes as outlines (SVG 1.1 chapter 9, SVG 2 chapter 10), `viewBox` with
//! `preserveAspectRatio` (section 7.8), and the lengths they are written in.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("dom.zig");
const scan = @import("value/scan.zig");
const length = @import("value/length.zig");
const path = @import("value/path.zig");
const transform = @import("value/transform.zig");

pub const calc = @import("value/calc.zig");
const Geometry = @import("style.zig").Geometry;
const Length = length.Length;
pub const Matrix = transform.Matrix;
pub const Point = transform.Point;
pub const Outline = path.Outline;
pub const Box = path.Box;

/// The viewport and font size that relative lengths are measured against.
pub const Viewport = struct {
    width: f64 = 300,
    height: f64 = 150,
    font_size: f64 = 16,
    root_font_size: f64 = 16,
    dpi: f64 = 96,

    pub const Axis = enum { x, y, other };

    pub fn context(self: Viewport, axis: Axis) length.Context {
        return .{
            .percent_of = switch (axis) {
                .x => self.width,
                .y => self.height,
                .other => length.diagonal(self.width, self.height),
            },
            .font_size = self.font_size,
            .root_font_size = self.root_font_size,
            .viewport_width = self.width,
            .viewport_height = self.height,
            .dpi = self.dpi,
        };
    }

    /// The value of a length written in an attribute or property, or null if there is none to read.
    pub fn resolve(self: Viewport, text: ?[]const u8, axis: Axis) ?f64 {
        return calc.resolve(text orelse return null, self.context(axis));
    }

    pub fn attr(self: Viewport, e: *const dom.Element, name: []const u8, axis: Axis, default: f64) f64 {
        return self.resolve(e.get(name), axis) orelse default;
    }
};

pub const ViewBox = struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,

    pub fn parse(text: []const u8) ?ViewBox {
        var v: [4]f64 = undefined;
        var n: scan.Numbers = .init(text);
        if (n.read(&v) != 4 or !n.clean or v[2] < 0 or v[3] < 0) return null;
        return .{ .x = v[0], .y = v[1], .width = v[2], .height = v[3] };
    }
};

pub const AspectRatio = struct {
    /// Null stretches to fill: `none`. Otherwise how the slack is shared: 0 min, 0.5 mid, 1 max.
    align_x: ?f64 = 0.5,
    align_y: ?f64 = 0.5,
    slice: bool = false,

    pub fn parse(text: ?[]const u8) AspectRatio {
        var it = std.mem.tokenizeAny(u8, text orelse return .{}, " \t\r\n");
        var word = it.next() orelse return .{};
        if (std.mem.eql(u8, word, "defer")) word = it.next() orelse return .{};
        var out: AspectRatio = .{};
        if (std.mem.eql(u8, word, "none")) {
            out.align_x = null;
            out.align_y = null;
        } else if (word.len == 8 and word[0] == 'x' and word[4] == 'Y') {
            const part = struct {
                fn f(s: []const u8) ?f64 {
                    if (std.mem.eql(u8, s, "Min")) return 0;
                    if (std.mem.eql(u8, s, "Mid")) return 0.5;
                    if (std.mem.eql(u8, s, "Max")) return 1;
                    return null;
                }
            }.f;
            out.align_x = part(word[1..4]) orelse return .{};
            out.align_y = part(word[5..8]) orelse return .{};
        } else return .{};
        if (it.next()) |mode| out.slice = std.mem.eql(u8, mode, "slice");
        return out;
    }
};

/// The transform that puts `box` into the rectangle `x, y, width, height`. Null when either is empty, which SVG
/// says draws nothing.
pub fn viewBoxTransform(box: ViewBox, ratio: AspectRatio, x: f64, y: f64, width: f64, height: f64) ?Matrix {
    if (box.width <= 0 or box.height <= 0 or width <= 0 or height <= 0) return null;
    var sx = width / box.width;
    var sy = height / box.height;
    if (ratio.align_x != null) {
        const s = if (ratio.slice) @max(sx, sy) else @min(sx, sy);
        sx = s;
        sy = s;
    }
    const tx = x - box.x * sx + (width - box.width * sx) * (ratio.align_x orelse 0);
    const ty = y - box.y * sy + (height - box.height * sy) * (ratio.align_y orelse 0);
    return .{ .a = sx, .d = sy, .e = tx, .f = ty };
}

/// The distance of a cubic's handles from the ends of a quarter circle of radius one.
const circle_handle = 0.5522847498307936;

/// An ellipse, drawn from three o'clock the way SVG 2 defines it.
pub fn ellipse(o: *Outline, cx: f64, cy: f64, rx: f64, ry: f64) Allocator.Error!void {
    const k = circle_handle;
    const p = struct {
        fn f(x: f64, y: f64) Point {
            return .{ .x = x, .y = y };
        }
    }.f;
    try o.moveTo(p(cx + rx, cy));
    try o.cubicTo(p(cx + rx, cy + ry * k), p(cx + rx * k, cy + ry), p(cx, cy + ry));
    try o.cubicTo(p(cx - rx * k, cy + ry), p(cx - rx, cy + ry * k), p(cx - rx, cy));
    try o.cubicTo(p(cx - rx, cy - ry * k), p(cx - rx * k, cy - ry), p(cx, cy - ry));
    try o.cubicTo(p(cx + rx * k, cy - ry), p(cx + rx, cy - ry * k), p(cx + rx, cy));
    try o.close();
}

pub fn rect(o: *Outline, x: f64, y: f64, w: f64, h: f64, rx: f64, ry: f64) Allocator.Error!void {
    const p = struct {
        fn f(a: f64, b: f64) Point {
            return .{ .x = a, .y = b };
        }
    }.f;
    if (rx <= 0 or ry <= 0) {
        try o.moveTo(p(x, y));
        try o.lineTo(p(x + w, y));
        try o.lineTo(p(x + w, y + h));
        try o.lineTo(p(x, y + h));
        return o.close();
    }
    const kx = rx * circle_handle;
    const ky = ry * circle_handle;
    try o.moveTo(p(x + rx, y));
    try o.lineTo(p(x + w - rx, y));
    try o.cubicTo(p(x + w - rx + kx, y), p(x + w, y + ry - ky), p(x + w, y + ry));
    try o.lineTo(p(x + w, y + h - ry));
    try o.cubicTo(p(x + w, y + h - ry + ky), p(x + w - rx + kx, y + h), p(x + w - rx, y + h));
    try o.lineTo(p(x + rx, y + h));
    try o.cubicTo(p(x + rx - kx, y + h), p(x, y + h - ry + ky), p(x, y + h - ry));
    try o.lineTo(p(x, y + ry));
    try o.cubicTo(p(x, y + ry - ky), p(x + rx - kx, y), p(x + rx, y));
    try o.close();
}

/// The outline of a shape or path element; null for any other element. A shape that draws nothing (a zero radius,
/// an empty path) gives an empty outline. The caller frees it.
pub fn shape(gpa: Allocator, e: *const dom.Element, css: *const Geometry, v: Viewport) Allocator.Error!?Outline {
    const tag = e.tag() orelse return null;
    var o: Outline = .init(gpa);
    errdefer o.deinit();
    switch (tag) {
        .path => {
            const data = try path.Data.parse(gpa, pathData(css, e));
            defer data.deinit(gpa);
            try o.addData(data);
        },
        .rect => {
            const w = v.resolve(css.of(e, "width"), .x) orelse 0;
            const h = v.resolve(css.of(e, "height"), .y) orelse 0;
            if (w > 0 and h > 0) {
                // A missing or bad radius takes the other one's value; neither passes half the side.
                const given_x = v.resolve(css.of(e, "rx"), .x);
                const given_y = v.resolve(css.of(e, "ry"), .y);
                const rx = if (given_x != null and given_x.? >= 0) given_x.? else if (given_y != null and given_y.? >= 0) given_y.? else 0;
                const ry = if (given_y != null and given_y.? >= 0) given_y.? else rx;
                try rect(&o, v.resolve(css.of(e, "x"), .x) orelse 0, v.resolve(css.of(e, "y"), .y) orelse 0, w, h, @min(rx, w / 2), @min(ry, h / 2));
            }
        },
        .circle => {
            const r = v.resolve(css.of(e, "r"), .other) orelse 0;
            if (r > 0) try ellipse(&o, v.resolve(css.of(e, "cx"), .x) orelse 0, v.resolve(css.of(e, "cy"), .y) orelse 0, r, r);
        },
        .ellipse => {
            const given_x = v.resolve(css.of(e, "rx"), .x);
            const given_y = v.resolve(css.of(e, "ry"), .y);
            const rx = given_x orelse given_y orelse 0;
            const ry = given_y orelse rx;
            if (rx > 0 and ry > 0) try ellipse(&o, v.resolve(css.of(e, "cx"), .x) orelse 0, v.resolve(css.of(e, "cy"), .y) orelse 0, rx, ry);
        },
        .line => {
            try o.moveTo(.{ .x = v.resolve(e.get("x1"), .x) orelse 0, .y = v.resolve(e.get("y1"), .y) orelse 0 });
            try o.lineTo(.{ .x = v.resolve(e.get("x2"), .x) orelse 0, .y = v.resolve(e.get("y2"), .y) orelse 0 });
        },
        .polyline, .polygon => {
            var n: scan.Numbers = .init(e.get("points") orelse "");
            var first = true;
            // An odd number at the end is left out.
            while (n.next()) |x| {
                const y = n.next() orelse break;
                if (first) try o.moveTo(.{ .x = x, .y = y }) else try o.lineTo(.{ .x = x, .y = y });
                first = false;
            }
            if (tag == .polygon and !first) try o.close();
        },
        else => return null,
    }
    return o;
}

/// The path data: the `d` property, written `path("..")`, or the attribute.
fn pathData(css: *const Geometry, e: *const dom.Element) []const u8 {
    const value = css.d orelse return e.get("d") orelse "";
    const t = std.mem.trim(u8, value, " \t\r\n");
    if (!std.ascii.startsWithIgnoreCase(t, "path(") or !std.mem.endsWith(u8, t, ")")) return "";
    return std.mem.trim(u8, t[5 .. t.len - 1], " \t\r\n\"'");
}

/// The value of an element's `transform` (identity when it has none or it is in error).
pub fn elementTransform(e: *const dom.Element, attribute: []const u8) Matrix {
    return Matrix.parse(e.get(attribute) orelse return .identity) orelse .identity;
}

const testing = std.testing;

fn boundsOf(source: []const u8) !Box {
    const doc = try dom.Document.parse(testing.allocator, source, .{}, null);
    defer doc.destroy();
    var it = doc.root.childElements();
    var o = (try shape(testing.allocator, it.next().?, &.{}, .{ .width = 200, .height = 100 })).?;
    defer o.deinit();
    return o.bounds();
}

test "the basic shapes cover what they should" {
    const open = "<svg xmlns='http://www.w3.org/2000/svg'>";
    const cases = [_]struct { []const u8, Box }{
        .{ "<rect x='10' y='20' width='30' height='40' rx='100'/>", .{ .x0 = 10, .y0 = 20, .x1 = 40, .y1 = 60 } },
        .{ "<rect width='50%' height='1in'/>", .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 96 } },
        .{ "<circle cx='50' cy='50' r='10'/>", .{ .x0 = 40, .y0 = 40, .x1 = 60, .y1 = 60 } },
        .{ "<ellipse rx='10' ry='5'/>", .{ .x0 = -10, .y0 = -5, .x1 = 10, .y1 = 5 } },
        .{ "<line x1='5' y1='6' x2='7' y2='8'/>", .{ .x0 = 5, .y0 = 6, .x1 = 7, .y1 = 8 } },
        .{ "<polygon points='0,0 10,0 5,8 9'/>", .{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 8 } },
    };
    for (cases) |c| {
        var buf: [256]u8 = undefined;
        const box = try boundsOf(try std.fmt.bufPrint(&buf, "{s}{s}</svg>", .{ open, c[0] }));
        inline for (.{ "x0", "y0", "x1", "y1" }) |f| try testing.expectApproxEqAbs(@field(c[1], f), @field(box, f), 0.01);
    }
    try testing.expect((try boundsOf(open ++ "<circle r='0'/></svg>")).isEmpty());
}

test "viewBox fits as preserveAspectRatio says" {
    const box = ViewBox.parse("0 0 100 100").?;
    const meet = viewBoxTransform(box, .parse(null), 0, 0, 200, 100).?;
    try testing.expectEqual(Point{ .x = 50, .y = 0 }, meet.apply(.{ .x = 0, .y = 0 }));
    const slice = viewBoxTransform(box, .parse("xMinYMax slice"), 0, 0, 200, 100).?;
    try testing.expectEqual(Point{ .x = 0, .y = -100 }, slice.apply(.{ .x = 0, .y = 0 }));
    const stretched = viewBoxTransform(box, .parse("none"), 10, 0, 200, 50).?;
    try testing.expectEqual(Point{ .x = 210, .y = 50 }, stretched.apply(.{ .x = 100, .y = 100 }));
    try testing.expect(ViewBox.parse("0 0 -1 1") == null and ViewBox.parse("1 2 3") == null);
    try testing.expect(viewBoxTransform(.{ .x = 0, .y = 0, .width = 0, .height = 1 }, .{}, 0, 0, 1, 1) == null);
}
