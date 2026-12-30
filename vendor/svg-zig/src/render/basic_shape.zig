// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The basic shapes of CSS Shapes 1 (`inset`, `circle`, `ellipse`, `polygon`, `path`, `rect`, `xywh`), as
//! `clip-path` and `shape-inside` take them, laid in a reference box.

const std = @import("std");
const Allocator = std.mem.Allocator;
const path = @import("../value/path.zig");
const Outline = path.Outline;
const Box = path.Box;
const Point = path.Point;
const calc = @import("../value/calc.zig");
const geometry = @import("../geometry.zig");
const Viewport = geometry.Viewport;
const raster = @import("raster.zig");

/// Which box of an element the shape is measured in.
pub const Reference = enum { fill, stroke, view };

pub const Split = struct { shape: []const u8, reference: Reference };

const spaces = " \t\r\n";

/// Parts `value` into its function and the box named beside it; null when there is no function here.
pub fn split(value: []const u8) ?Split {
    const t = std.mem.trim(u8, value, spaces);
    const open = std.mem.indexOfScalar(u8, t, '(') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, t, ')') orelse return null;
    if (close < open) return null;
    var at = open;
    while (at > 0 and (std.ascii.isAlphabetic(t[at - 1]) or t[at - 1] == '-')) at -= 1;
    if (std.ascii.eqlIgnoreCase(t[at..open], "url")) return null;
    var reference: Reference = .stroke;
    for ([_][]const u8{ t[0..at], t[close + 1 ..] }) |side| {
        const word = std.mem.trim(u8, side, spaces);
        if (word.len == 0) continue;
        const eq = std.ascii.eqlIgnoreCase;
        reference = if (eq(word, "view-box")) .view else if (eq(word, "fill-box") or eq(word, "content-box") or eq(word, "padding-box")) .fill else if (eq(word, "stroke-box") or eq(word, "border-box") or eq(word, "margin-box")) .stroke else return null;
    }
    return .{ .shape = t[at .. close + 1], .reference = reference };
}

/// Lengths against one axis of the box.
const Measure = struct {
    view: Viewport,
    box: Box,

    fn length(self: Measure, text: []const u8, axis: Viewport.Axis) ?f64 {
        var v = self.view;
        v.width = self.box.width();
        v.height = self.box.height();
        return calc.resolve(text, v.context(axis));
    }

    /// A coordinate of `at`: a keyword or a length from the box's near side.
    fn place(self: Measure, text: []const u8, axis: Viewport.Axis) ?f64 {
        const size = if (axis == .x) self.box.width() else self.box.height();
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(text, "center")) return size / 2;
        if (eq(text, "left") or eq(text, "top")) return 0;
        if (eq(text, "right") or eq(text, "bottom")) return size;
        return self.length(text, axis);
    }
};

/// Words apart at white space, keeping what is in brackets or quotes together.
const Words = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *Words) ?[]const u8 {
        while (self.at < self.text.len and std.mem.indexOfScalar(u8, spaces, self.text[self.at]) != null) self.at += 1;
        if (self.at == self.text.len) return null;
        const start = self.at;
        var depth: usize = 0;
        while (self.at < self.text.len) : (self.at += 1) switch (self.text[self.at]) {
            '(' => depth += 1,
            ')' => depth -|= 1,
            ' ', '\t', '\r', '\n' => if (depth == 0) break,
            else => {},
        };
        return self.text[start..self.at];
    }
};

/// Adds the outline of `shape` (as `split` gives it) laid in `box`, and says how it fills. Null when the shape is
/// in error.
pub fn outline(gpa: Allocator, shape: []const u8, box: Box, view: Viewport, out: *Outline) Allocator.Error!?raster.Rule {
    const open = std.mem.indexOfScalar(u8, shape, '(') orelse return null;
    const name = shape[0..open];
    var inside = std.mem.trim(u8, shape[open + 1 .. shape.len - 1], spaces);
    const m: Measure = .{ .view = view, .box = box };
    const eq = std.ascii.eqlIgnoreCase;
    const origin: Point = .{ .x = box.x0, .y = box.y0 };

    if (eq(name, "polygon") or eq(name, "path")) {
        var rule: raster.Rule = .nonzero;
        if (std.ascii.startsWithIgnoreCase(inside, "evenodd") or std.ascii.startsWithIgnoreCase(inside, "nonzero")) {
            if (std.ascii.startsWithIgnoreCase(inside, "evenodd")) rule = .evenodd;
            const comma = std.mem.indexOfScalar(u8, inside, ',') orelse return null;
            inside = std.mem.trim(u8, inside[comma + 1 ..], spaces);
        }
        if (eq(name, "path")) {
            const data = try path.Data.parse(gpa, std.mem.trim(u8, inside, " \t\r\n\"'"));
            defer data.deinit(gpa);
            const before = out.points.items.len;
            try out.addData(data);
            for (out.points.items[before..]) |*p| p.* = p.add(origin);
            return rule;
        }
        var pairs = std.mem.splitScalar(u8, inside, ',');
        var first = true;
        while (pairs.next()) |pair| {
            var words: Words = .{ .text = pair };
            const x = m.length(words.next() orelse return null, .x) orelse return null;
            const y = m.length(words.next() orelse return null, .y) orelse return null;
            const p = origin.add(.{ .x = x, .y = y });
            if (first) try out.moveTo(p) else try out.lineTo(p);
            first = false;
        }
        try out.close();
        return rule;
    }

    var words: Words = .{ .text = inside };
    var list: [16][]const u8 = undefined;
    var n: usize = 0;
    while (words.next()) |w| : (n += 1) {
        if (n == list.len) return null;
        list[n] = w;
    }
    const args = list[0..n];

    if (eq(name, "circle") or eq(name, "ellipse")) {
        const circle = eq(name, "circle");
        var at: usize = 0;
        while (at < args.len and !eq(args[at], "at")) at += 1;
        var center: Point = .{ .x = box.width() / 2, .y = box.height() / 2 };
        if (at < args.len) {
            const position = args[at + 1 ..];
            if (position.len == 0 or position.len > 2) return null;
            var first = position[0];
            var second = if (position.len == 2) position[1] else "center";
            if (eq(first, "top") or eq(first, "bottom")) std.mem.swap([]const u8, &first, &second);
            center = .{ .x = m.place(first, .x) orelse return null, .y = m.place(second, .y) orelse return null };
        }
        const given = args[0..at];
        const near_x = @min(@abs(center.x), @abs(box.width() - center.x));
        const near_y = @min(@abs(center.y), @abs(box.height() - center.y));
        const far_x = @max(@abs(center.x), @abs(box.width() - center.x));
        const far_y = @max(@abs(center.y), @abs(box.height() - center.y));
        var r: [2]f64 = undefined;
        const wanted: usize = if (circle) 1 else 2;
        if (given.len != 0 and given.len != wanted) return null;
        for (0..wanted) |i| {
            const word = if (given.len == 0) "closest-side" else given[i];
            r[i] = if (eq(word, "closest-side"))
                if (circle) @min(near_x, near_y) else if (i == 0) near_x else near_y
            else if (eq(word, "farthest-side"))
                if (circle) @max(far_x, far_y) else if (i == 0) far_x else far_y
            else
                m.length(word, if (circle) .other else if (i == 0) .x else .y) orelse return null;
        }
        if (circle) r[1] = r[0];
        if (r[0] < 0 or r[1] < 0) return null;
        try geometry.ellipse(out, origin.x + center.x, origin.y + center.y, r[0], r[1]);
        return .nonzero;
    }

    // The rectangles, each perhaps with `round` and radii.
    var round: usize = 0;
    while (round < args.len and !eq(args[round], "round")) round += 1;
    const sides = args[0..round];
    var x0: f64 = 0;
    var y0: f64 = 0;
    var x1 = box.width();
    var y1 = box.height();
    if (eq(name, "inset")) {
        if (sides.len == 0 or sides.len > 4) return null;
        const top = m.length(sides[0], .y) orelse return null;
        const right = m.length(sides[if (sides.len > 1) 1 else 0], .x) orelse return null;
        const bottom = m.length(sides[if (sides.len > 2) 2 else 0], .y) orelse return null;
        const left = m.length(sides[if (sides.len > 3) 3 else if (sides.len > 1) 1 else 0], .x) orelse return null;
        x0 = left;
        y0 = top;
        x1 -= right;
        y1 -= bottom;
    } else if (eq(name, "xywh")) {
        if (sides.len != 4) return null;
        x0 = m.length(sides[0], .x) orelse return null;
        y0 = m.length(sides[1], .y) orelse return null;
        x1 = x0 + (m.length(sides[2], .x) orelse return null);
        y1 = y0 + (m.length(sides[3], .y) orelse return null);
    } else if (eq(name, "rect")) {
        if (sides.len != 4) return null;
        const value = struct {
            fn f(me: Measure, text: []const u8, axis: Viewport.Axis, auto: f64) ?f64 {
                return if (std.ascii.eqlIgnoreCase(text, "auto")) auto else me.length(text, axis);
            }
        }.f;
        y0 = value(m, sides[0], .y, 0) orelse return null;
        x1 = value(m, sides[1], .x, x1) orelse return null;
        y1 = value(m, sides[2], .y, y1) orelse return null;
        x0 = value(m, sides[3], .x, 0) orelse return null;
    } else return null;
    const w = @max(0, x1 - x0);
    const h = @max(0, y1 - y0);
    var radius: f64 = 0;
    // One radius for all corners; of a list, the first.
    if (round + 1 < args.len) radius = m.length(args[round + 1], .other) orelse return null;
    radius = std.math.clamp(radius, 0, @min(w, h) / 2);
    if (w > 0 and h > 0) try geometry.rect(out, origin.x + x0, origin.y + y0, w, h, radius, radius);
    return .nonzero;
}

test "functions and their boxes are told apart from references" {
    const t = std.testing;
    try t.expectEqual(Reference.view, split("view-box circle(4px)").?.reference);
    try t.expectEqualStrings("inset(1px)", split(" inset(1px) fill-box").?.shape);
    try t.expect(split("url(#a)") == null and split("none") == null);
    var o: Outline = .init(t.allocator);
    defer o.deinit();
    const box: Box = .{ .x0 = 10, .y0 = 20, .x1 = 30, .y1 = 60 };
    for ([_]struct { []const u8, Box }{
        .{ "inset(10% 2px)", .{ .x0 = 12, .y0 = 24, .x1 = 28, .y1 = 56 } },
        .{ "circle(at left top)", .{ .x0 = 10, .y0 = 20, .x1 = 10, .y1 = 20 } },
        .{ "ellipse(50% 25% at 50% 50%)", .{ .x0 = 10, .y0 = 30, .x1 = 30, .y1 = 50 } },
        .{ "polygon(0 0, 100% 0, 50% 100%)", box },
        .{ "xywh(1px 2px 3px 4px round 1px)", .{ .x0 = 11, .y0 = 22, .x1 = 14, .y1 = 26 } },
    }) |case| {
        o.verbs.clearRetainingCapacity();
        o.points.clearRetainingCapacity();
        _ = (try outline(t.allocator, case[0], box, .{ .width = 100, .height = 100 }, &o)).?;
        const got = o.bounds();
        inline for (.{ "x0", "y0", "x1", "y1" }) |f| try t.expectApproxEqAbs(@field(case[1], f), @field(got, f), 0.01);
    }
    for ([_][]const u8{ "circle(1px 2px)", "inset()", "polygon(1px)", "star(1)" }) |bad| try t.expect((try outline(t.allocator, bad, box, .{ .width = 1, .height = 1 }, &o)) == null);
}
