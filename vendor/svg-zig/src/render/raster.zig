// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! How much of each pixel a set of polygons covers, exactly: every edge leaves its signed area in the cells it
//! crosses, and a running sum along each row gives the coverage (the method of font-rs by Raph Levien).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Point = @import("../value/transform.zig").Point;
const Rect = @import("surface.zig").Rect;

pub const Rule = enum { nonzero, evenodd };

/// Closed polygons in device space: points back to back, with where each ends.
pub const Polygons = struct {
    points: std.ArrayList(Point) = .empty,
    ends: std.ArrayList(u32) = .empty,

    pub fn deinit(self: *Polygons, gpa: Allocator) void {
        self.points.deinit(gpa);
        self.ends.deinit(gpa);
    }

    pub fn clear(self: *Polygons) void {
        self.points.clearRetainingCapacity();
        self.ends.clearRetainingCapacity();
    }

    pub fn add(self: *Polygons, gpa: Allocator, p: Point) Allocator.Error!void {
        try self.points.append(gpa, p);
    }

    /// Ends the polygon being added to. The edge back to its first point is implied.
    pub fn end(self: *Polygons, gpa: Allocator) Allocator.Error!void {
        const last: u32 = if (self.ends.items.len > 0) self.ends.items[self.ends.items.len - 1] else 0;
        if (self.points.items.len == last) return;
        try self.ends.append(gpa, @intCast(self.points.items.len));
    }

    /// The pixels the polygons touch.
    pub fn bounds(self: Polygons) Rect {
        var x0: f64 = std.math.inf(f64);
        var y0 = x0;
        var x1: f64 = -x0;
        var y1 = x1;
        for (self.points.items) |p| {
            x0 = @min(x0, p.x);
            y0 = @min(y0, p.y);
            x1 = @max(x1, p.x);
            y1 = @max(y1, p.y);
        }
        if (!(x0 <= x1 and y0 <= y1)) return .empty;
        const clamp = struct {
            fn f(v: f64) i32 {
                return @intFromFloat(std.math.clamp(v, -(1 << 28), 1 << 28));
            }
        }.f;
        return .{ .x0 = clamp(@floor(x0)), .y0 = clamp(@floor(y0)), .x1 = clamp(@ceil(x1)), .y1 = clamp(@ceil(y1)) };
    }
};

/// Coverage from 0 to 255 for each pixel of `area`, row by row.
pub const Mask = struct {
    area: Rect,
    values: []u8,

    pub fn deinit(self: Mask, gpa: Allocator) void {
        gpa.free(self.values);
    }

    pub fn row(self: Mask, y: i32) []u8 {
        const w = self.area.width();
        return self.values[@as(usize, @intCast(y - self.area.y0)) * w ..][0..w];
    }

    pub fn at(self: Mask, x: i32, y: i32) u8 {
        if (x < self.area.x0 or y < self.area.y0 or x >= self.area.x1 or y >= self.area.y1) return 0;
        return self.row(y)[@intCast(x - self.area.x0)];
    }
};

const Accumulator = struct {
    cells: []f32,
    width: usize,
    height: usize,
    stride: usize,

    /// An edge already inside 0..width by 0..height.
    fn line(self: *Accumulator, p0: Point, p1: Point) void {
        if (@abs(p0.y - p1.y) <= 1e-9) return;
        const direction: f64 = if (p0.y < p1.y) 1 else -1;
        const top = if (p0.y < p1.y) p0 else p1;
        const bottom = if (p0.y < p1.y) p1 else p0;
        const dxdy = (bottom.x - top.x) / (bottom.y - top.y);
        var x = top.x;
        var y: usize = @intFromFloat(@max(0, @floor(top.y)));
        const limit: usize = @min(self.height, @as(usize, @intFromFloat(@ceil(bottom.y))));
        const w: f64 = @floatFromInt(self.width);
        while (y < limit) : (y += 1) {
            const row = self.cells[y * self.stride ..][0..self.stride];
            const dy = @min(@as(f64, @floatFromInt(y + 1)), bottom.y) - @max(@as(f64, @floatFromInt(y)), top.y);
            const next = x + dxdy * dy;
            const d = dy * direction;
            // Rounding may carry a crossing a hair outside.
            const x0 = std.math.clamp(@min(x, next), 0, w);
            const x1 = std.math.clamp(@max(x, next), 0, w);
            const x0_floor = @floor(x0);
            const first: usize = @intFromFloat(x0_floor);
            const x1_ceil = @ceil(x1);
            const last: usize = @intFromFloat(x1_ceil);
            if (last <= first + 1) {
                const middle = 0.5 * (x0 + x1) - x0_floor;
                row[first] += @floatCast(d - d * middle);
                row[first + 1] += @floatCast(d * middle);
            } else {
                const s = 1 / (x1 - x0);
                const f0 = x0 - x0_floor;
                const a0 = 0.5 * s * (1 - f0) * (1 - f0);
                const f1 = x1 - x1_ceil + 1;
                const am = 0.5 * s * f1 * f1;
                row[first] += @floatCast(d * a0);
                if (last == first + 2) {
                    row[first + 1] += @floatCast(d * (1 - a0 - am));
                } else {
                    const a1 = s * (1.5 - f0);
                    row[first + 1] += @floatCast(d * (a1 - a0));
                    for (first + 2..last - 1) |i| row[i] += @floatCast(d * s);
                    const a2 = a1 + @as(f64, @floatFromInt(last - first - 3)) * s;
                    row[last - 1] += @floatCast(d * (1 - a2 - am));
                }
                row[last] += @floatCast(d * am);
            }
            x = next;
        }
    }

    /// An edge anywhere: what is above or below is dropped, what is left or right is moved onto the side, which
    /// keeps its effect on the pixels between.
    fn edge(self: *Accumulator, a: Point, b: Point) void {
        const w: f64 = @floatFromInt(self.width);
        const h: f64 = @floatFromInt(self.height);
        var p = a;
        var q = b;
        if (!std.math.isFinite(p.x + p.y + q.x + q.y)) return;
        const swapped = p.y > q.y;
        if (swapped) std.mem.swap(Point, &p, &q);
        if (q.y <= 0 or p.y >= h or p.y == q.y) return;
        if (p.y < 0) p = .{ .x = p.x + (q.x - p.x) * (0 - p.y) / (q.y - p.y), .y = 0 };
        if (q.y > h) q = .{ .x = p.x + (q.x - p.x) * (h - p.y) / (q.y - p.y), .y = h };
        if (swapped) std.mem.swap(Point, &p, &q);
        // Cut where it crosses either side, then clamp each piece.
        var cuts: [4]f64 = .{ 0, 1, 1, 1 };
        var n: usize = 1;
        const dx = q.x - p.x;
        if (dx != 0) for ([_]f64{ 0, w }) |side| {
            const t = (side - p.x) / dx;
            if (t > 0 and t < 1) {
                cuts[n] = t;
                n += 1;
            }
        };
        if (n == 3 and cuts[1] > cuts[2]) std.mem.swap(f64, &cuts[1], &cuts[2]);
        cuts[n] = 1;
        for (0..n) |i| {
            var from = p.lerp(q, cuts[i]);
            var to = p.lerp(q, cuts[i + 1]);
            from.x = std.math.clamp(from.x, 0, w);
            to.x = std.math.clamp(to.x, 0, w);
            self.line(from, to);
        }
    }
};

/// The coverage of the polygons inside `clip`, under the fill rule.
pub fn coverage(gpa: Allocator, polygons: Polygons, rule: Rule, clip: Rect) Allocator.Error!Mask {
    const area = polygons.bounds().intersect(clip);
    const width = area.width();
    const height = area.height();
    const values = try gpa.alloc(u8, width * height);
    errdefer gpa.free(values);
    if (area.isEmpty()) return .{ .area = .empty, .values = values };

    var acc: Accumulator = .{ .cells = try gpa.alloc(f32, (width + 2) * height), .width = width, .height = height, .stride = width + 2 };
    defer gpa.free(acc.cells);
    @memset(acc.cells, 0);
    const origin: Point = .{ .x = @floatFromInt(area.x0), .y = @floatFromInt(area.y0) };
    var start: usize = 0;
    for (polygons.ends.items) |end| {
        const points = polygons.points.items[start..end];
        start = end;
        var previous = points[points.len - 1].sub(origin);
        for (points) |p| {
            const current = p.sub(origin);
            acc.edge(previous, current);
            previous = current;
        }
    }
    for (0..height) |y| {
        var sum: f32 = 0;
        for (values[y * width ..][0..width], acc.cells[y * acc.stride ..][0..width]) |*v, c| {
            sum += c;
            var k = @abs(sum);
            if (rule == .evenodd) {
                k = @mod(k, 2);
                if (k > 1) k = 2 - k;
            }
            v.* = @intFromFloat(@min(k, 1) * 255 + 0.5);
        }
    }
    return .{ .area = area, .values = values };
}

const testing = std.testing;

fn square(gpa: Allocator, polygons: *Polygons, x0: f64, y0: f64, x1: f64, y1: f64) !void {
    for ([_]Point{ .{ .x = x0, .y = y0 }, .{ .x = x1, .y = y0 }, .{ .x = x1, .y = y1 }, .{ .x = x0, .y = y1 } }) |p| try polygons.add(gpa, p);
    try polygons.end(gpa);
}

test "coverage is exact at the edges" {
    const gpa = testing.allocator;
    var p: Polygons = .{};
    defer p.deinit(gpa);
    try square(gpa, &p, 0.5, 0.25, 3, 2);
    const m = try coverage(gpa, p, .nonzero, .{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 10 });
    defer m.deinit(gpa);
    try testing.expectEqualSlices(u8, &.{ 96, 191, 191, 128, 255, 255 }, m.values);
}

test "the two fill rules, and shapes running off every side" {
    const gpa = testing.allocator;
    var p: Polygons = .{};
    defer p.deinit(gpa);
    try square(gpa, &p, 0, 0, 6, 6);
    try square(gpa, &p, 2, 2, 4, 4);
    const clip: Rect = .{ .x0 = 0, .y0 = 0, .x1 = 6, .y1 = 6 };
    const non = try coverage(gpa, p, .nonzero, clip);
    defer non.deinit(gpa);
    const odd = try coverage(gpa, p, .evenodd, clip);
    defer odd.deinit(gpa);
    try testing.expectEqual(@as(u8, 255), non.at(3, 3));
    try testing.expectEqual(@as(u8, 0), odd.at(3, 3));
    try testing.expectEqual(@as(u8, 255), odd.at(1, 1));
    // A big diamond over a small window covers all of it.
    p.clear();
    for ([_]Point{ .{ .x = 3, .y = -100 }, .{ .x = 103, .y = 3 }, .{ .x = 3, .y = 100 }, .{ .x = -100, .y = 3 } }) |q| try p.add(gpa, q);
    try p.end(gpa);
    const all = try coverage(gpa, p, .nonzero, clip);
    defer all.deinit(gpa);
    for (all.values) |v| try testing.expectEqual(@as(u8, 255), v);
    var prng = std.Random.DefaultPrng.init(11);
    for (0..300) |_| {
        p.clear();
        for (0..5) |_| try p.add(gpa, .{ .x = prng.random().float(f64) * 40 - 20, .y = prng.random().float(f64) * 40 - 20 });
        try p.end(gpa);
        (try coverage(gpa, p, .evenodd, clip)).deinit(gpa);
    }
}
