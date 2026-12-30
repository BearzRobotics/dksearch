// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! What a shape is painted with, asked one device pixel at a time: a colour, a gradient (SVG 1.1 chapter 13,
//! SVG 2 chapter 14), or a picture laid out as a tile or once.

const std = @import("std");
const transform = @import("../value/transform.zig");
const Point = transform.Point;
const Matrix = transform.Matrix;
const Color = @import("../value/color.zig").Color;
const surface = @import("surface.zig");
const Pixel = surface.Pixel;

pub const Spread = enum { pad, reflect, repeat };

/// Offsets in order, from 0 to 1.
pub const Stop = struct { offset: f64, color: Color };

pub fn premultiply(c: Color) Pixel {
    return .{ @intCast(surface.mul255(c.r, c.a)), @intCast(surface.mul255(c.g, c.a)), @intCast(surface.mul255(c.b, c.a)), c.a };
}

/// Colours and opacities are interpolated apart, then multiplied.
fn between(stops: []const Stop, t: f64) Pixel {
    if (t <= stops[0].offset) return premultiply(stops[0].color);
    var i: usize = 1;
    while (i < stops.len and stops[i].offset <= t) i += 1;
    if (i == stops.len) return premultiply(stops[stops.len - 1].color);
    const a = stops[i - 1];
    const b = stops[i];
    const k = if (b.offset > a.offset) (t - a.offset) / (b.offset - a.offset) else 1;
    const mix = struct {
        fn f(x: u8, y: u8, w: f64) u8 {
            return @intFromFloat(@round(@as(f64, @floatFromInt(x)) * (1 - w) + @as(f64, @floatFromInt(y)) * w));
        }
    }.f;
    return premultiply(.{ .r = mix(a.color.r, b.color.r, k), .g = mix(a.color.g, b.color.g, k), .b = mix(a.color.b, b.color.b, k), .a = mix(a.color.a, b.color.a, k) });
}

fn spread(t: f64, how: Spread) f64 {
    return switch (how) {
        .pad => std.math.clamp(t, 0, 1),
        .repeat => t - @floor(t),
        .reflect => 1 - @abs(@mod(t, 2) - 1),
    };
}

pub const Gradient = struct {
    /// From device pixels to the space the gradient is written in.
    inverse: Matrix,
    stops: []const Stop,
    spread: Spread,
    kind: union(enum) {
        linear: struct { from: Point, to: Point },
        /// The circle where the gradient ends and the one where it starts.
        radial: struct { center: Point, radius: f64, focus: Point, focus_radius: f64 },
    },

    fn at(self: Gradient, device: Point) Pixel {
        const p = self.inverse.apply(device);
        const t: f64 = switch (self.kind) {
            .linear => |g| blk: {
                const d = g.to.sub(g.from);
                const length = d.x * d.x + d.y * d.y;
                if (length == 0) return premultiply(self.stops[self.stops.len - 1].color);
                const q = p.sub(g.from);
                break :blk (q.x * d.x + q.y * d.y) / length;
            },
            .radial => |g| blk: {
                if (g.radius <= 0) return premultiply(self.stops[self.stops.len - 1].color);
                // The largest t for which p is on the circle that far from the focal one to the end one.
                const cd = g.center.sub(g.focus);
                const rd = g.radius - g.focus_radius;
                const q = p.sub(g.focus);
                const a = cd.x * cd.x + cd.y * cd.y - rd * rd;
                const b = -2 * (q.x * cd.x + q.y * cd.y + g.focus_radius * rd);
                const c = q.x * q.x + q.y * q.y - g.focus_radius * g.focus_radius;
                if (@abs(a) < 1e-9) {
                    if (b == 0) return .{ 0, 0, 0, 0 };
                    const t = -c / b;
                    break :blk if (g.focus_radius + t * rd >= 0) t else return .{ 0, 0, 0, 0 };
                }
                const disc = b * b - 4 * a * c;
                if (disc < 0) return .{ 0, 0, 0, 0 };
                const root = @sqrt(disc);
                const t0 = (-b + root) / (2 * a);
                const t1 = (-b - root) / (2 * a);
                const hi = @max(t0, t1);
                const lo = @min(t0, t1);
                if (g.focus_radius + hi * rd >= 0) break :blk hi;
                if (g.focus_radius + lo * rd >= 0) break :blk lo;
                return .{ 0, 0, 0, 0 };
            },
        };
        if (!std.math.isFinite(t)) return .{ 0, 0, 0, 0 };
        return between(self.stops, spread(t, self.spread));
    }
};

/// A rendered picture seen through a transform, smoothed between its pixels.
pub const Picture = struct {
    /// From device pixels to the picture's pixels.
    inverse: Matrix,
    pixels: []const Pixel,
    width: u32,
    height: u32,
    /// A pattern tile goes on for ever; an image ends at its edges, which are held.
    repeat: bool,
    smooth: bool = true,

    fn texel(self: Picture, x: i64, y: i64) Pixel {
        const w: i64 = self.width;
        const h: i64 = self.height;
        const tx: usize = @intCast(if (self.repeat) @mod(x, w) else std.math.clamp(x, 0, w - 1));
        const ty: usize = @intCast(if (self.repeat) @mod(y, h) else std.math.clamp(y, 0, h - 1));
        return self.pixels[ty * self.width + tx];
    }

    fn at(self: Picture, device: Point) Pixel {
        const p = self.inverse.apply(device);
        if (!(@abs(p.x) < 1e12 and @abs(p.y) < 1e12) or self.width == 0 or self.height == 0) return .{ 0, 0, 0, 0 };
        if (!self.smooth) return self.texel(@intFromFloat(@floor(p.x)), @intFromFloat(@floor(p.y)));
        const fx = p.x - 0.5;
        const fy = p.y - 0.5;
        const x: i64 = @intFromFloat(@floor(fx));
        const y: i64 = @intFromFloat(@floor(fy));
        const wx: f64 = fx - @floor(fx);
        const wy: f64 = fy - @floor(fy);
        const corners = [4]Pixel{ self.texel(x, y), self.texel(x + 1, y), self.texel(x, y + 1), self.texel(x + 1, y + 1) };
        const weights = [4]f64{ (1 - wx) * (1 - wy), wx * (1 - wy), (1 - wx) * wy, wx * wy };
        var out: Pixel = undefined;
        for (&out, 0..) |*o, i| {
            var sum: f64 = 0;
            for (corners, weights) |c, w| sum += @as(f64, @floatFromInt(c[i])) * w;
            o.* = @intFromFloat(@min(255, sum + 0.5));
        }
        return out;
    }
};

pub const Paint = union(enum) {
    solid: Pixel,
    gradient: Gradient,
    picture: Picture,

    /// The colour at the middle of device pixel `x, y`.
    pub fn at(self: Paint, x: i32, y: i32) Pixel {
        const center: Point = .{ .x = @as(f64, @floatFromInt(x)) + 0.5, .y = @as(f64, @floatFromInt(y)) + 0.5 };
        return switch (self) {
            .solid => |p| p,
            .gradient => |g| g.at(center),
            .picture => |p| p.at(center),
        };
    }
};

test "a linear and a radial gradient at their ends and between" {
    const t = std.testing;
    const stops = [_]Stop{ .{ .offset = 0, .color = .fromRgb(0) }, .{ .offset = 1, .color = .fromRgb(0xffffff) } };
    const line: Paint = .{ .gradient = .{ .inverse = .identity, .stops = &stops, .spread = .pad, .kind = .{ .linear = .{ .from = .{ .x = 0, .y = 0 }, .to = .{ .x = 10, .y = 0 } } } } };
    try t.expectEqual(@as(u8, 0), line.at(-5, 0)[0]);
    try t.expectEqual(@as(u8, 140), line.at(5, 3)[0]);
    try t.expectEqual(@as(u8, 255), line.at(50, 0)[0]);
    var round: Paint = .{ .gradient = .{ .inverse = .identity, .stops = &stops, .spread = .reflect, .kind = .{ .radial = .{ .center = .{ .x = 0.5, .y = 0.5 }, .radius = 10, .focus = .{ .x = 0.5, .y = 0.5 }, .focus_radius = 0 } } } };
    try t.expectEqual(@as(u8, 0), round.at(0, 0)[0]);
    try t.expectEqual(@as(u8, 128), round.at(5, 0)[0]);
    try t.expectEqual(@as(u8, 128), round.at(15, 0)[0]);
    // A focus outside the circle leaves part of the plane unpainted.
    round.gradient.kind.radial.focus = .{ .x = 100, .y = 0.5 };
    try t.expectEqual(@as(u8, 0), round.at(200, 0)[3]);
}
