// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The area a stroke covers, as polygons to fill with the nonzero rule (SVG 1.1 section 11.4, SVG 2 chapter 13):
//! dashes, then a strip for each segment, a join at each corner and a cap at each end.

const std = @import("std");
const Allocator = std.mem.Allocator;
const path = @import("../value/path.zig");
const Point = path.Point;
const Matrix = path.Matrix;
const Polygons = @import("raster.zig").Polygons;

pub const Cap = enum { butt, round, square };
pub const Join = enum { miter, round, bevel, miter_clip, arcs };

pub const Style = struct {
    width: f64 = 1,
    cap: Cap = .butt,
    join: Join = .miter,
    miter_limit: f64 = 4,
    /// Lengths of dash and gap in turn; empty for a solid line.
    dashes: []const f64 = &.{},
    dash_offset: f64 = 0,
};

/// One subpath as straight pieces.
pub const Line = struct { points: []Point, closed: bool };

/// An outline as polylines, curves cut until within `tolerance`.
pub const Polylines = struct {
    points: std.ArrayList(Point) = .empty,
    lines: std.ArrayList(struct { start: u32, end: u32, closed: bool }) = .empty,
    gpa: Allocator,
    start: u32 = 0,

    pub fn deinit(self: *Polylines) void {
        self.points.deinit(self.gpa);
        self.lines.deinit(self.gpa);
    }

    fn finish(self: *Polylines, closed: bool) Allocator.Error!void {
        const end: u32 = @intCast(self.points.items.len);
        if (end > self.start) try self.lines.append(self.gpa, .{ .start = self.start, .end = end, .closed = closed });
        self.start = end;
    }

    fn move(self: *Polylines, p: Point) Allocator.Error!void {
        try self.finish(false);
        try self.points.append(self.gpa, p);
    }

    fn line(self: *Polylines, p: Point) Allocator.Error!void {
        try self.points.append(self.gpa, p);
    }

    fn close(self: *Polylines) Allocator.Error!void {
        try self.finish(true);
    }

    pub fn init(gpa: Allocator, outline: path.Outline, tolerance: f64) Allocator.Error!Polylines {
        var self: Polylines = .{ .gpa = gpa };
        errdefer self.deinit();
        try outline.flatten(tolerance, &self, move, line, close);
        try self.finish(false);
        return self;
    }
};

const Pen = struct {
    gpa: Allocator,
    out: *Polygons,
    matrix: Matrix,
    style: Style,
    half: f64,
    /// Steps round a whole circle of the pen's radius.
    round_steps: f64,

    /// Adds a polygon, turned so that all of them wind the same way and overlaps never cancel.
    fn polygon(self: *Pen, points: []const Point) Allocator.Error!void {
        var area: f64 = 0;
        for (points, 0..) |p, i| {
            const q = points[(i + 1) % points.len];
            area += p.x * q.y - q.x * p.y;
        }
        for (0..points.len) |i| try self.out.add(self.gpa, self.matrix.apply(points[if (area >= 0) i else points.len - 1 - i]));
        try self.out.end(self.gpa);
    }

    /// A pie slice from `from` turning by `turn` radians about `center`, both ends at the pen's radius.
    fn fan(self: *Pen, center: Point, from: f64, turn: f64) Allocator.Error!void {
        const steps: usize = @intFromFloat(@max(1, @ceil(@abs(turn) / std.math.tau * self.round_steps)));
        var points: [130]Point = undefined;
        const n = @min(steps, points.len - 2);
        points[0] = center;
        for (0..n + 1) |i| {
            const a = from + turn * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
            points[i + 1] = .{ .x = center.x + self.half * @cos(a), .y = center.y + self.half * @sin(a) };
        }
        try self.polygon(points[0 .. n + 2]);
    }

    fn normal(self: *const Pen, direction: Point) Point {
        return .{ .x = -direction.y * self.half, .y = direction.x * self.half };
    }

    fn join(self: *Pen, at: Point, in: Point, out_: Point) Allocator.Error!void {
        const cross = in.x * out_.y - in.y * out_.x;
        const dot = in.x * out_.x + in.y * out_.y;
        if (@abs(cross) < 1e-9 and dot > 0) return;
        // The corner to fill is on the side the path turns away from.
        const side: f64 = if (cross > 0) -1 else 1;
        const a = at.add(self.normal(in).scale(side));
        const b = at.add(self.normal(out_).scale(side));
        switch (self.style.join) {
            .round => {
                const from = std.math.atan2(a.y - at.y, a.x - at.x);
                var turn = std.math.atan2(b.y - at.y, b.x - at.x) - from;
                while (turn > std.math.pi) turn -= std.math.tau;
                while (turn < -std.math.pi) turn += std.math.tau;
                // A path doubling back turns half way round the end.
                if (@abs(cross) < 1e-9) turn = std.math.pi * side;
                return self.fan(at, from, turn);
            },
            .bevel => {},
            .miter, .miter_clip, .arcs => {
                // The miter ratio is 1 / sin(half the angle between the edges).
                const cosine = std.math.clamp(dot, -1, 1);
                const half_sine = @sqrt((1 + cosine) / 2);
                if (half_sine > 1e-6) {
                    const ratio = 1 / half_sine;
                    const bisector = a.sub(at).add(b.sub(at));
                    const length = bisector.length();
                    if (length > 1e-9) {
                        const unit = bisector.scale(1 / length);
                        if (ratio <= self.style.miter_limit) {
                            return self.polygon(&.{ at, a, at.add(unit.scale(self.half * ratio)), b });
                        }
                        if (self.style.join == .miter_clip) {
                            // Cut the spike square across at the limit.
                            const reach = self.half * self.style.miter_limit;
                            const tip = at.add(unit.scale(self.half * ratio));
                            const along_a = a.sub(at).x * unit.x + a.sub(at).y * unit.y;
                            const t = std.math.clamp((reach - along_a) / (self.half * ratio - along_a), 0, 1);
                            return self.polygon(&.{ at, a, a.lerp(tip, t), b.lerp(tip, t), b });
                        }
                    }
                }
            },
        }
        try self.polygon(&.{ at, a, b });
    }

    /// The cap at `at`, `direction` pointing out of the line.
    fn cap(self: *Pen, at: Point, direction: Point) Allocator.Error!void {
        const n = self.normal(direction);
        switch (self.style.cap) {
            .butt => {},
            .square => {
                const e = direction.scale(self.half);
                try self.polygon(&.{ at.add(n), at.add(n).add(e), at.sub(n).add(e), at.sub(n) });
            },
            .round => try self.fan(at, std.math.atan2(n.y, n.x), -std.math.pi),
        }
    }

    /// A solid polyline.
    fn run(self: *Pen, points: []const Point, closed: bool) Allocator.Error!void {
        var first: ?Point = null;
        var last: Point = undefined;
        var first_direction: Point = undefined;
        var previous_direction: Point = undefined;
        var at = points[0];
        const count = points.len + @intFromBool(closed);
        for (1..count) |i| {
            const to = points[i % points.len];
            const delta = to.sub(at);
            const length = delta.length();
            if (length < 1e-9) continue;
            const direction = delta.scale(1 / length);
            const n = self.normal(direction);
            try self.polygon(&.{ at.add(n), to.add(n), to.sub(n), at.sub(n) });
            if (first == null) {
                first = at;
                first_direction = direction;
            } else try self.join(at, previous_direction, direction);
            previous_direction = direction;
            last = to;
            at = to;
        }
        if (first == null) {
            // A subpath of no length shows as a dot when the caps would give it a shape.
            if (points.len < 2 and !closed) return;
            const p = points[0];
            switch (self.style.cap) {
                .butt => {},
                .round => try self.fan(p, 0, std.math.tau),
                .square => {
                    const h = self.half;
                    try self.polygon(&.{ .{ .x = p.x - h, .y = p.y - h }, .{ .x = p.x + h, .y = p.y - h }, .{ .x = p.x + h, .y = p.y + h }, .{ .x = p.x - h, .y = p.y + h } });
                },
            }
            return;
        }
        if (closed) {
            try self.join(first.?, previous_direction, first_direction);
        } else {
            try self.cap(first.?, first_direction.scale(-1));
            try self.cap(last, previous_direction);
        }
    }

    /// Cuts a polyline into its dashes and draws each.
    fn dashed(self: *Pen, points: []const Point, closed: bool) Allocator.Error!void {
        const dashes = self.style.dashes;
        var total: f64 = 0;
        for (dashes) |d| total += d;
        // An odd list is taken twice over.
        const cycle = if (dashes.len % 2 == 1) total * 2 else total;
        var length: f64 = 0;
        const count = points.len + @intFromBool(closed);
        for (1..count) |i| length += points[i % points.len].sub(points[i - 1]).length();
        // Too fine to see, and too many to draw.
        if (!(cycle > 0) or length / cycle > 100_000) return self.run(points, closed);

        var index: usize = 0;
        var on = true;
        var left = @mod(self.style.dash_offset, cycle);
        while (left >= dashes[index % dashes.len]) {
            left -= dashes[index % dashes.len];
            index += 1;
            on = !on;
            if (left <= 0) break;
        }
        var remaining = dashes[index % dashes.len] - left;
        var piece: std.ArrayList(Point) = .empty;
        defer piece.deinit(self.gpa);
        var at = points[0];
        if (on) try piece.append(self.gpa, at);
        for (1..count) |i| {
            const to = points[i % points.len];
            var distance = to.sub(at).length();
            while (distance > remaining) {
                const cut = at.lerp(to, remaining / distance);
                distance -= remaining;
                at = cut;
                if (on) {
                    try piece.append(self.gpa, cut);
                    try self.run(piece.items, false);
                    piece.clearRetainingCapacity();
                } else try piece.append(self.gpa, cut);
                on = !on;
                index += 1;
                remaining = dashes[index % dashes.len];
            }
            remaining -= distance;
            at = to;
            if (on) try piece.append(self.gpa, at);
        }
        if (on and piece.items.len > 0) try self.run(piece.items, false);
    }
};

/// Adds to `out` the outline of the stroked `outline`. `matrix` takes it to device space after the pen has drawn, so
/// a transform that stretches the shape stretches the line with it.
pub fn stroke(gpa: Allocator, out: *Polygons, outline: path.Outline, matrix: Matrix, style: Style) Allocator.Error!void {
    if (!(style.width > 0)) return;
    const scale = @max(matrix.maxScale(), 1e-9);
    var lines = try Polylines.init(gpa, outline, 0.1 / scale);
    defer lines.deinit();
    const radius = style.width / 2 * scale;
    var pen: Pen = .{
        .gpa = gpa,
        .out = out,
        .matrix = matrix,
        .style = style,
        .half = style.width / 2,
        .round_steps = std.math.clamp(std.math.pi * @sqrt(radius * 5), 8, 128),
    };
    for (lines.lines.items) |line| {
        const points = lines.points.items[line.start..line.end];
        if (style.dashes.len > 0) try pen.dashed(points, line.closed) else try pen.run(points, line.closed);
    }
}

const testing = std.testing;
const raster = @import("raster.zig");

fn cover(d: []const u8, style: Style) !raster.Mask {
    var outline = try path.Outline.fromText(testing.allocator, d);
    defer outline.deinit();
    var polygons: Polygons = .{};
    defer polygons.deinit(testing.allocator);
    try stroke(testing.allocator, &polygons, outline, .identity, style);
    return raster.coverage(testing.allocator, polygons, .nonzero, .{ .x0 = 0, .y0 = 0, .x1 = 40, .y1 = 40 });
}

test "width, caps and joins" {
    const gpa = testing.allocator;
    const butt = try cover("M10 20 H30", .{ .width = 10 });
    defer butt.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), butt.at(10, 15));
    try testing.expectEqual(@as(u8, 0), butt.at(9, 20));
    try testing.expectEqual(@as(u8, 0), butt.at(20, 25));
    const square = try cover("M10 20 H30", .{ .width = 10, .cap = .square });
    defer square.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), square.at(5, 15));
    const round = try cover("M10 20 H30", .{ .width = 10, .cap = .round });
    defer round.deinit(gpa);
    try testing.expect(round.at(6, 20) == 255 and round.at(5, 15) < 40);
    const miter = try cover("M5 30 L20 30 L20 5", .{ .width = 8 });
    defer miter.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), miter.at(23, 33));
    const bevel = try cover("M5 30 L20 30 L20 5", .{ .width = 8, .join = .bevel });
    defer bevel.deinit(gpa);
    try testing.expectEqual(@as(u8, 0), bevel.at(23, 33));
    // A closed square has no caps and a corner at its start.
    const closed = try cover("M10 10 H30 V30 H10 Z", .{ .width = 4 });
    defer closed.deinit(gpa);
    try testing.expect(closed.at(8, 8) == 255 and closed.at(20, 20) == 0);
    const dot = try cover("M20 20 Z", .{ .width = 10, .cap = .round });
    defer dot.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), dot.at(20, 20));
}

test "dashes follow the line round corners and take an offset" {
    const gpa = testing.allocator;
    const dashed = try cover("M0 10 H40", .{ .width = 2, .dashes = &.{ 5, 5 } });
    defer dashed.deinit(gpa);
    try testing.expect(dashed.at(2, 10) == 255 and dashed.at(7, 10) == 0 and dashed.at(12, 10) == 255);
    const shifted = try cover("M0 10 H40", .{ .width = 2, .dashes = &.{ 5, 5 }, .dash_offset = 5 });
    defer shifted.deinit(gpa);
    try testing.expect(shifted.at(2, 10) == 0 and shifted.at(7, 10) == 255);
    const odd = try cover("M0 10 H40", .{ .width = 2, .dashes = &.{5}, .dash_offset = -5 });
    defer odd.deinit(gpa);
    try testing.expect(odd.at(2, 10) == 0 and odd.at(7, 10) == 255);
    (try cover("M0 0 L40 40 Z", .{ .width = 3, .dashes = &.{ 1e-9, 0 } })).deinit(gpa);
}
