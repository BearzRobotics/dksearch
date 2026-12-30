// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Filter effects (Filter Effects Module Level 1, https://www.w3.org/TR/filter-effects-1/; SVG 1.1 chapter 15):
//! every `fe*` primitive and the CSS filter functions.
//!
//! Primitives work in device pixels, in premultiplied floating point, in linear light unless
//! `color-interpolation-filters` says otherwise. `BackgroundImage` and `BackgroundAlpha`, which later versions
//! dropped, are treated as empty.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Element = dom.Element;
const Style = @import("../style.zig").Style;
const geometry = @import("../geometry.zig");
const Viewport = geometry.Viewport;
const transform = @import("../value/transform.zig");
const Point = transform.Point;
const Matrix = transform.Matrix;
const Box = @import("../value/path.zig").Box;
const Color = @import("../value/color.zig").Color;
const scan = @import("../value/scan.zig");
const surface = @import("surface.zig");
const Surface = surface.Surface;
const Rect = surface.Rect;
const Blend = surface.Blend;

pub const Value = [4]f32;

/// What the renderer provides.
pub const Host = struct {
    context: *anyopaque,
    style: *const fn (context: *anyopaque, element: *const Element) Allocator.Error!*const Style,
    /// Draws what an `feImage` names into `into`; `region` is the primitive's rectangle in user space.
    image: *const fn (context: *anyopaque, element: *Element, into: Surface, matrix: Matrix, region: Box) error{ OutOfMemory, TooLarge, NotSvg }!void,
};

pub const Error = error{ OutOfMemory, TooLarge, NotSvg };

/// The primitives one filter may have, and the work one may cost.
const max_primitives = 64;

const Image = struct {
    pixels: []Value,
    linear: bool,
    /// Outside this the result is transparent.
    region: Rect,
};

const Env = struct {
    arena: Allocator,
    area: Rect,
    width: usize,
    height: usize,
    matrix: Matrix,
    /// Device pixels for a unit of user space along each axis.
    sx: f64,
    sy: f64,

    fn blank(self: Env, linear: bool, region: Rect) Allocator.Error!Image {
        const pixels = try self.arena.alloc(Value, self.width * self.height);
        @memset(pixels, @splat(0));
        return .{ .pixels = pixels, .linear = linear, .region = region };
    }

    fn get(self: Env, im: Image, x: i64, y: i64) Value {
        if (x < 0 or y < 0 or x >= self.width or y >= self.height) return @splat(0);
        return im.pixels[@as(usize, @intCast(y)) * self.width + @as(usize, @intCast(x))];
    }

    /// Between four pixels.
    fn sample(self: Env, im: Image, x: f64, y: f64) Value {
        const x0 = @floor(x);
        const y0 = @floor(y);
        const wx: f32 = @floatCast(x - x0);
        const wy: f32 = @floatCast(y - y0);
        const ix: i64 = @intFromFloat(std.math.clamp(x0, -1e9, 1e9));
        const iy: i64 = @intFromFloat(std.math.clamp(y0, -1e9, 1e9));
        var out: Value = @splat(0);
        for ([_]Value{ self.get(im, ix, iy), self.get(im, ix + 1, iy), self.get(im, ix, iy + 1), self.get(im, ix + 1, iy + 1) }, [_]f32{ (1 - wx) * (1 - wy), wx * (1 - wy), (1 - wx) * wy, wx * wy }) |p, w| {
            for (&out, p) |*o, v| o.* += v * w;
        }
        return out;
    }

    /// Makes transparent what is outside the region.
    fn crop(self: Env, im: Image) void {
        for (0..self.height) |y| {
            const dy = self.area.y0 + @as(i32, @intCast(y));
            const row = im.pixels[y * self.width ..][0..self.width];
            if (dy < im.region.y0 or dy >= im.region.y1) {
                @memset(row, @splat(0));
                continue;
            }
            for (row, 0..) |*p, x| {
                const dx = self.area.x0 + @as(i32, @intCast(x));
                if (dx < im.region.x0 or dx >= im.region.x1) p.* = @splat(0);
            }
        }
    }
};

fn toLinear(v: f32) f32 {
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

fn toSrgb(v: f32) f32 {
    return if (v <= 0.0031308) v * 12.92 else 1.055 * std.math.pow(f32, v, 1.0 / 2.4) - 0.055;
}

fn clamp01(v: f32) f32 {
    return if (v > 0) @min(v, 1) else 0;
}

/// The image in the colour space asked for, converted if need be.
fn inSpace(env: Env, im: Image, linear: bool) Allocator.Error!Image {
    if (im.linear == linear) return im;
    const out = try env.blank(linear, im.region);
    for (out.pixels, im.pixels) |*o, p| {
        if (p[3] <= 0) continue;
        for (0..3) |k| {
            const c = clamp01(p[k] / p[3]);
            o[k] = (if (linear) toLinear(c) else toSrgb(c)) * p[3];
        }
        o[3] = p[3];
    }
    return out;
}

fn fromSurface(env: Env, s: Surface, region: Rect) Allocator.Error!Image {
    const out = try env.blank(false, region);
    for (out.pixels, s.pixels) |*o, p| {
        for (o, p) |*v, b| v.* = @as(f32, @floatFromInt(b)) / 255;
    }
    return out;
}

fn number(e: *const Element, name: []const u8, default: f64) f64 {
    const v = scan.number(e.get(name) orelse return default) orelse return default;
    return v;
}

fn pair(e: *const Element, name: []const u8, default: f64) [2]f64 {
    var v: [2]f64 = .{ default, default };
    var n: scan.Numbers = .init(e.get(name) orelse return v);
    v[0] = n.next() orelse return v;
    v[1] = n.next() orelse v[0];
    return v;
}

fn floodColor(style: *const Style, linear: bool) Value {
    const text = style.get("flood-color");
    const c = if (std.ascii.eqlIgnoreCase(text, "currentColor")) Color.parse(style.get("color")) orelse Color{ .r = 0, .g = 0, .b = 0 } else Color.parse(text) orelse Color{ .r = 0, .g = 0, .b = 0 };
    const a: f32 = @as(f32, @floatFromInt(c.a)) / 255 * clamp01(@floatCast(scan.number(style.get("flood-opacity")) orelse 1));
    return premultiplied(c, a, linear);
}

fn premultiplied(c: Color, a: f32, linear: bool) Value {
    var out: Value = .{ 0, 0, 0, a };
    for ([_]u8{ c.r, c.g, c.b }, 0..) |byte, k| {
        const v = @as(f32, @floatFromInt(byte)) / 255;
        out[k] = (if (linear) toLinear(v) else v) * a;
    }
    return out;
}

// ----- the operations -----

/// One pass of a box average over a line; `before + after + 1` pixels.
fn boxBlur(src: []const Value, dst: []Value, before: usize, after: usize) void {
    const size: f32 = @floatFromInt(before + after + 1);
    var sum: Value = @splat(0);
    for (0..@min(after + 1, src.len)) |i| for (0..4) |k| {
        sum[k] += src[i][k];
    };
    for (dst, 0..) |*out, i| {
        for (0..4) |k| out[k] = @max(0, sum[k] / size);
        if (i + after + 1 < src.len) for (0..4) |k| {
            sum[k] += src[i + after + 1][k];
        };
        if (i >= before) for (0..4) |k| {
            sum[k] -= src[i - before][k];
        };
    }
}

/// A Gaussian along one axis: a true kernel when small, three box averages when large, as the specification allows.
fn blurAxis(env: Env, pixels: []Value, horizontal: bool, deviation: f64) Allocator.Error!void {
    if (!(deviation > 0.01) or env.width == 0 or env.height == 0) return;
    const length = if (horizontal) env.width else env.height;
    const count = if (horizontal) env.height else env.width;
    const step = if (horizontal) 1 else env.width;
    const line_step = if (horizontal) env.width else 1;
    if (deviation < 2) {
        const tmp = try env.arena.alloc(Value, pixels.len);
        const radius: usize = @intFromFloat(@ceil(deviation * 3));
        var kernel: [16]f32 = undefined;
        var total: f32 = 0;
        for (0..radius + 1) |i| {
            const d: f64 = @floatFromInt(i);
            kernel[i] = @floatCast(@exp(-d * d / (2 * deviation * deviation)));
            total += if (i == 0) kernel[i] else 2 * kernel[i];
        }
        @memcpy(tmp, pixels);
        for (0..count) |line| {
            for (0..length) |i| {
                var sum: Value = @splat(0);
                var j: usize = i -| radius;
                while (j <= i + radius and j < length) : (j += 1) {
                    const w = kernel[if (j > i) j - i else i - j] / total;
                    for (0..4) |k| sum[k] += tmp[line * line_step + j * step][k] * w;
                }
                pixels[line * line_step + i * step] = sum;
            }
        }
        return;
    }
    const d: usize = @intFromFloat(@min(@floor(deviation * 3 * @sqrt(std.math.tau) / 4 + 0.5), 1000));
    const half = d / 2;
    const passes: [3][2]usize = if (d % 2 == 1) .{ .{ half, half }, .{ half, half }, .{ half, half } } else .{ .{ half, half -| 1 }, .{ half -| 1, half }, .{ half, half } };
    // Room beyond both ends: what one pass spreads out, the next brings back.
    const pad = 2 * d;
    var a = try env.arena.alloc(Value, length + 2 * pad);
    var b = try env.arena.alloc(Value, length + 2 * pad);
    for (0..count) |line| {
        @memset(a, @splat(0));
        for (0..length) |i| a[pad + i] = pixels[line * line_step + i * step];
        for (passes) |pass| {
            boxBlur(a, b, pass[0], pass[1]);
            std.mem.swap([]Value, &a, &b);
        }
        for (0..length) |i| pixels[line * line_step + i * step] = a[pad + i];
    }
}

fn blur(env: Env, in: Image, dx: f64, dy: f64, region: Rect) Allocator.Error!Image {
    const out = try env.blank(in.linear, region);
    @memcpy(out.pixels, in.pixels);
    try blurAxis(env, out.pixels, true, dx * env.sx);
    try blurAxis(env, out.pixels, false, dy * env.sy);
    return out;
}

fn offset(env: Env, in: Image, dx: f64, dy: f64, region: Rect) Allocator.Error!Image {
    const out = try env.blank(in.linear, region);
    const x = env.matrix.a * dx + env.matrix.c * dy;
    const y = env.matrix.b * dx + env.matrix.d * dy;
    for (0..env.height) |row| for (0..env.width) |col| {
        out.pixels[row * env.width + col] = env.sample(in, @as(f64, @floatFromInt(col)) - x, @as(f64, @floatFromInt(row)) - y);
    };
    return out;
}

fn over(bottom: Value, top: Value) Value {
    var out: Value = undefined;
    for (&out, bottom, top) |*o, b, t| o.* = t + b * (1 - top[3]);
    return out;
}

fn colorMatrix(env: Env, in: Image, m: [20]f32, region: Rect) Allocator.Error!Image {
    const out = try env.blank(in.linear, region);
    for (out.pixels, in.pixels) |*o, p| {
        var c: Value = .{ 0, 0, 0, p[3] };
        if (p[3] > 0) for (0..3) |k| {
            c[k] = p[k] / p[3];
        };
        var r: Value = undefined;
        for (&r, 0..) |*v, row| v.* = clamp01(m[row * 5] * c[0] + m[row * 5 + 1] * c[1] + m[row * 5 + 2] * c[2] + m[row * 5 + 3] * c[3] + m[row * 5 + 4]);
        o.* = .{ r[0] * r[3], r[1] * r[3], r[2] * r[3], r[3] };
    }
    return out;
}

const identity_matrix = [20]f32{ 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0 };

fn saturateMatrix(s: f32) [20]f32 {
    return .{
        0.213 + 0.787 * s, 0.715 - 0.715 * s, 0.072 - 0.072 * s, 0, 0,
        0.213 - 0.213 * s, 0.715 + 0.285 * s, 0.072 - 0.072 * s, 0, 0,
        0.213 - 0.213 * s, 0.715 - 0.715 * s, 0.072 + 0.928 * s, 0, 0,
        0,                 0,                 0,                 1, 0,
    };
}

fn hueMatrix(degrees: f64) [20]f32 {
    const a = degrees * std.math.pi / 180.0;
    const c: f32 = @floatCast(@cos(a));
    const s: f32 = @floatCast(@sin(a));
    return .{
        0.213 + c * 0.787 - s * 0.213, 0.715 - c * 0.715 - s * 0.715, 0.072 - c * 0.072 + s * 0.928, 0, 0,
        0.213 - c * 0.213 + s * 0.143, 0.715 + c * 0.285 + s * 0.140, 0.072 - c * 0.072 - s * 0.283, 0, 0,
        0.213 - c * 0.213 - s * 0.787, 0.715 - c * 0.715 + s * 0.715, 0.072 + c * 0.928 + s * 0.072, 0, 0,
        0,                             0,                             0,                             1, 0,
    };
}

fn colorMatrixOf(e: *const Element) [20]f32 {
    const kind = e.get("type") orelse "matrix";
    if (std.mem.eql(u8, kind, "saturate")) return saturateMatrix(@floatCast(number(e, "values", 1)));
    if (std.mem.eql(u8, kind, "hueRotate")) return hueMatrix(number(e, "values", 0));
    if (std.mem.eql(u8, kind, "luminanceToAlpha")) return .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0.2125, 0.7154, 0.0721, 0, 0 };
    var out = identity_matrix;
    var v: [20]f64 = undefined;
    var n: scan.Numbers = .init(e.get("values") orelse return out);
    if (n.read(&v) == 20 and n.next() == null) for (&out, v) |*o, x| {
        o.* = @floatCast(x);
    };
    return out;
}

const Transfer = struct {
    kind: enum { identity, table, discrete, linear, gamma } = .identity,
    values: []const f64 = &.{},
    slope: f64 = 1,
    intercept: f64 = 0,
    amplitude: f64 = 1,
    exponent: f64 = 1,
    offset: f64 = 0,

    fn apply(self: Transfer, c: f32) f32 {
        const x: f64 = c;
        const n = self.values.len;
        const out: f64 = switch (self.kind) {
            .identity => x,
            .linear => self.slope * x + self.intercept,
            .gamma => self.amplitude * std.math.pow(f64, x, self.exponent) + self.offset,
            .table => blk: {
                if (n == 0) break :blk x;
                if (n == 1) break :blk self.values[0];
                const at = x * @as(f64, @floatFromInt(n - 1));
                const k: usize = @min(n - 2, @as(usize, @intFromFloat(@floor(at))));
                break :blk self.values[k] + (at - @as(f64, @floatFromInt(k))) * (self.values[k + 1] - self.values[k]);
            },
            .discrete => if (n == 0) x else self.values[@min(n - 1, @as(usize, @intFromFloat(@floor(x * @as(f64, @floatFromInt(n))))))],
        };
        return clamp01(@floatCast(out));
    }

    fn parse(arena: Allocator, e: *const Element) Allocator.Error!Transfer {
        var t: Transfer = .{
            .slope = number(e, "slope", 1),
            .intercept = number(e, "intercept", 0),
            .amplitude = number(e, "amplitude", 1),
            .exponent = number(e, "exponent", 1),
            .offset = number(e, "offset", 0),
        };
        var values: std.ArrayList(f64) = .empty;
        var n: scan.Numbers = .init(e.get("tableValues") orelse "");
        while (n.next()) |v| {
            if (values.items.len == 1024) break;
            try values.append(arena, v);
        }
        t.values = values.items;
        const kind = e.get("type") orelse "identity";
        t.kind = std.meta.stringToEnum(@TypeOf(t.kind), kind) orelse .identity;
        return t;
    }
};

fn componentTransfer(env: Env, in: Image, functions: [4]Transfer, region: Rect) Allocator.Error!Image {
    const out = try env.blank(in.linear, region);
    for (out.pixels, in.pixels) |*o, p| {
        var c: Value = .{ 0, 0, 0, clamp01(p[3]) };
        if (p[3] > 0) for (0..3) |k| {
            c[k] = clamp01(p[k] / p[3]);
        };
        for (&c, functions) |*v, f| v.* = f.apply(v.*);
        o.* = .{ c[0] * c[3], c[1] * c[3], c[2] * c[3], c[3] };
    }
    return out;
}

fn blendValue(mode: Blend, b: Value, s: Value) Value {
    var bytes_b: surface.Pixel = undefined;
    var bytes_s: surface.Pixel = undefined;
    for (0..4) |k| {
        bytes_b[k] = @intFromFloat(clamp01(b[k]) * 255 + 0.5);
        bytes_s[k] = @intFromFloat(clamp01(s[k]) * 255 + 0.5);
    }
    const r = mode.apply(bytes_b, bytes_s);
    var out: Value = undefined;
    for (&out, r) |*o, v| o.* = @as(f32, @floatFromInt(v)) / 255;
    return out;
}

fn composite(env: Env, a: Image, b: Image, operator: []const u8, k: [4]f32, region: Rect) Allocator.Error!Image {
    const out = try env.blank(a.linear, region);
    const eq = std.mem.eql;
    const Op = enum { over, in, out_, atop, xor, lighter, arithmetic };
    const op: Op = if (eq(u8, operator, "in")) .in else if (eq(u8, operator, "out")) .out_ else if (eq(u8, operator, "atop")) .atop else if (eq(u8, operator, "xor")) .xor else if (eq(u8, operator, "lighter")) .lighter else if (eq(u8, operator, "arithmetic")) .arithmetic else .over;
    for (out.pixels, a.pixels, b.pixels) |*o, p, q| {
        switch (op) {
            .over => o.* = over(q, p),
            .in => for (o, p) |*v, x| {
                v.* = x * q[3];
            },
            .out_ => for (o, p) |*v, x| {
                v.* = x * (1 - q[3]);
            },
            .atop => for (o, p, q) |*v, x, y| {
                v.* = x * q[3] + y * (1 - p[3]);
            },
            .xor => for (o, p, q) |*v, x, y| {
                v.* = x * (1 - q[3]) + y * (1 - p[3]);
            },
            .lighter => for (o, p, q) |*v, x, y| {
                v.* = @min(1, x + y);
            },
            .arithmetic => {
                for (o, p, q) |*v, x, y| v.* = clamp01(k[0] * x * y + k[1] * x + k[2] * y + k[3]);
                for (0..3) |c| o[c] = @min(o[c], o[3]);
            },
        }
    }
    return out;
}

/// The smallest or largest of each channel within a rectangle, an axis at a time.
fn morphology(env: Env, in: Image, rx: usize, ry: usize, dilate: bool, region: Rect) Allocator.Error!Image {
    const tmp = try env.blank(in.linear, region);
    const out = try env.blank(in.linear, region);
    for ([_]struct { []const Value, []Value, usize, bool }{ .{ in.pixels, tmp.pixels, rx, true }, .{ tmp.pixels, out.pixels, ry, false } }) |pass| {
        const src, const dst, const radius, const horizontal = pass;
        for (0..env.height) |y| for (0..env.width) |x| {
            const at = if (horizontal) x else y;
            const length = if (horizontal) env.width else env.height;
            var best: Value = @splat(if (dilate) 0 else 1);
            // A window that runs off the picture takes in transparent pixels.
            if (!dilate and (at < radius or at + radius >= length)) best = @splat(0);
            var i = at -| radius;
            while (i <= at + radius and i < length) : (i += 1) {
                const p = src[if (horizontal) y * env.width + i else i * env.width + x];
                for (&best, p) |*b, v| b.* = if (dilate) @max(b.*, v) else @min(b.*, v);
            }
            dst[y * env.width + x] = best;
        };
    }
    return out;
}

fn convolve(env: Env, e: *const Element, in: Image, region: Rect) Allocator.Error!Image {
    const order = pair(e, "order", 3);
    const blank = try env.blank(in.linear, region);
    if (!(order[0] >= 1 and order[1] >= 1 and order[0] <= 25 and order[1] <= 25)) return blank;
    const ox: usize = @intFromFloat(order[0]);
    const oy: usize = @intFromFloat(order[1]);
    const kernel = try env.arena.alloc(f64, ox * oy);
    var n: scan.Numbers = .init(e.get("kernelMatrix") orelse return blank);
    if (n.read(kernel) != kernel.len or n.next() != null) return blank;
    var sum: f64 = 0;
    for (kernel) |k| sum += k;
    var divisor = number(e, "divisor", sum);
    if (divisor == 0) divisor = if (sum != 0) sum else 1;
    const bias: f32 = @floatCast(number(e, "bias", 0));
    const tx: i64 = @intFromFloat(std.math.clamp(number(e, "targetX", @floor(order[0] / 2)), 0, order[0] - 1));
    const ty: i64 = @intFromFloat(std.math.clamp(number(e, "targetY", @floor(order[1] / 2)), 0, order[1] - 1));
    const edge = e.get("edgeMode") orelse "duplicate";
    const keep_alpha = std.mem.eql(u8, e.get("preserveAlpha") orelse "false", "true");

    // Edges are those of the primitive's region, which is where the picture ends.
    const x0: i64 = @max(0, region.x0 - env.area.x0);
    const y0: i64 = @max(0, region.y0 - env.area.y0);
    const x1: i64 = @min(@as(i64, @intCast(env.width)), region.x1 - env.area.x0);
    const y1: i64 = @min(@as(i64, @intCast(env.height)), region.y1 - env.area.y0);
    if (x1 <= x0 or y1 <= y0) return blank;
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            var total: [4]f64 = @splat(0);
            for (0..oy) |j| for (0..ox) |i| {
                var sx = x - tx + @as(i64, @intCast(i));
                var sy = y - ty + @as(i64, @intCast(j));
                if (std.mem.eql(u8, edge, "wrap")) {
                    sx = x0 + @mod(sx - x0, x1 - x0);
                    sy = y0 + @mod(sy - y0, y1 - y0);
                } else if (!std.mem.eql(u8, edge, "none")) {
                    sx = std.math.clamp(sx, x0, x1 - 1);
                    sy = std.math.clamp(sy, y0, y1 - 1);
                }
                var p = env.get(in, sx, sy);
                if (keep_alpha and p[3] > 0) for (0..3) |k| {
                    p[k] /= p[3];
                };
                const w = kernel[(oy - 1 - j) * ox + (ox - 1 - i)];
                for (0..4) |k| total[k] += p[k] * w;
            };
            const at = @as(usize, @intCast(y)) * env.width + @as(usize, @intCast(x));
            // The bias counts for as much as the input pixel is there (Filter Effects section 9.9).
            const own = in.pixels[at][3];
            const alpha: f32 = if (keep_alpha) own else clamp01(@as(f32, @floatCast(total[3] / divisor)) + bias * own);
            var out: Value = .{ 0, 0, 0, alpha };
            for (0..3) |k| {
                const v: f32 = @floatCast(total[k] / divisor);
                out[k] = if (keep_alpha) clamp01(v + bias) * alpha else @min(clamp01(v + bias * own), alpha);
            }
            blank.pixels[at] = out;
        }
    }
    return blank;
}

fn displacement(env: Env, e: *const Element, in: Image, map: Image, region: Rect) Allocator.Error!Image {
    const out = try env.blank(in.linear, region);
    const scale = number(e, "scale", 0);
    const channel = struct {
        fn f(name: ?[]const u8) usize {
            const t = name orelse return 3;
            if (std.mem.eql(u8, t, "R")) return 0;
            if (std.mem.eql(u8, t, "G")) return 1;
            if (std.mem.eql(u8, t, "B")) return 2;
            return 3;
        }
    }.f;
    const cx = channel(e.get("xChannelSelector"));
    const cy = channel(e.get("yChannelSelector"));
    for (0..env.height) |y| for (0..env.width) |x| {
        const m = map.pixels[y * env.width + x];
        const value = struct {
            fn f(p: Value, k: usize) f64 {
                if (k == 3) return p[3];
                return if (p[3] > 0) p[k] / p[3] else 0;
            }
        }.f;
        const dx = scale * (value(m, cx) - 0.5) * env.sx;
        const dy = scale * (value(m, cy) - 0.5) * env.sy;
        out.pixels[y * env.width + x] = env.sample(in, @as(f64, @floatFromInt(x)) + dx, @as(f64, @floatFromInt(y)) + dy);
    };
    return out;
}

// feTurbulence, following the reference code in Filter Effects section 9.21.

const Noise = struct {
    lattice: [514]u16,
    gradient: [4][514][2]f64,

    const m = 2147483647;
    fn random(seed: i64) i64 {
        const a = 16807;
        const q = 127773;
        const r = 2836;
        var result = a * @rem(seed, q) - r * @divTrunc(seed, q);
        if (result <= 0) result += m;
        return result;
    }

    fn init(self: *Noise, seed_value: f64) void {
        var seed: i64 = @intFromFloat(std.math.clamp(@trunc(seed_value), -2147483646, 2147483646));
        if (seed <= 0) seed = @rem(-seed, m - 1) + 1;
        if (seed > m - 1) seed = m - 1;
        for (0..4) |k| for (0..256) |i| {
            self.lattice[i] = @intCast(i);
            var v: [2]f64 = undefined;
            for (&v) |*c| {
                seed = random(seed);
                c.* = @as(f64, @floatFromInt(@rem(seed, 512) - 256)) / 256;
            }
            const s = @sqrt(v[0] * v[0] + v[1] * v[1]);
            self.gradient[k][i] = if (s > 0) .{ v[0] / s, v[1] / s } else .{ 0, 0 };
        };
        var i: usize = 255;
        while (i > 0) : (i -= 1) {
            seed = random(seed);
            const j: usize = @intCast(@rem(seed, 256));
            std.mem.swap(u16, &self.lattice[i], &self.lattice[j]);
        }
        for (0..258) |n| {
            self.lattice[256 + n] = self.lattice[n];
            for (0..4) |k| self.gradient[k][256 + n] = self.gradient[k][n];
        }
    }

    const Stitch = struct { width: i64, height: i64, wrap_x: i64, wrap_y: i64 };

    fn noise(self: *const Noise, channel: usize, x: f64, y: f64, stitch: ?Stitch) f64 {
        const Part = struct { b0: i64, b1: i64, r0: f64 };
        const part = struct {
            fn f(v: f64) Part {
                const t = v + 4096;
                const whole = @floor(t);
                const b: i64 = @intFromFloat(std.math.clamp(whole, -1e15, 1e15));
                return .{ .b0 = b, .b1 = b + 1, .r0 = t - whole };
            }
        }.f;
        var px = part(x);
        var py = part(y);
        if (stitch) |s| {
            if (px.b0 >= s.wrap_x) px.b0 -= s.width;
            if (px.b1 >= s.wrap_x) px.b1 -= s.width;
            if (py.b0 >= s.wrap_y) py.b0 -= s.height;
            if (py.b1 >= s.wrap_y) py.b1 -= s.height;
        }
        const bx0: usize = @intCast(px.b0 & 255);
        const bx1: usize = @intCast(px.b1 & 255);
        const by0: usize = @intCast(py.b0 & 255);
        const by1: usize = @intCast(py.b1 & 255);
        const i = self.lattice[bx0];
        const j = self.lattice[bx1];
        const g = &self.gradient[channel];
        const curve = struct {
            fn f(t: f64) f64 {
                return t * t * (3 - 2 * t);
            }
        }.f;
        const sx = curve(px.r0);
        const sy = curve(py.r0);
        const rx0 = px.r0;
        const rx1 = px.r0 - 1;
        const ry0 = py.r0;
        const ry1 = py.r0 - 1;
        var q = g[self.lattice[i + by0]];
        var u = rx0 * q[0] + ry0 * q[1];
        q = g[self.lattice[j + by0]];
        var v = rx1 * q[0] + ry0 * q[1];
        const a = u + sx * (v - u);
        q = g[self.lattice[i + by1]];
        u = rx0 * q[0] + ry1 * q[1];
        q = g[self.lattice[j + by1]];
        v = rx1 * q[0] + ry1 * q[1];
        const b = u + sx * (v - u);
        return a + sy * (b - a);
    }
};

fn turbulence(env: Env, e: *const Element, linear: bool, region: Rect, tile: Box) Allocator.Error!Image {
    const out = try env.blank(linear, region);
    const inverse = env.matrix.invert() orelse return out;
    var frequency = pair(e, "baseFrequency", 0);
    if (frequency[0] < 0 or frequency[1] < 0) return out;
    const octaves: usize = @intFromFloat(std.math.clamp(number(e, "numOctaves", 1), 0, 9));
    const fractal = std.mem.eql(u8, e.get("type") orelse "turbulence", "fractalNoise");
    const stitched = std.mem.eql(u8, e.get("stitchTiles") orelse "noStitch", "stitch");
    var base: ?Noise.Stitch = null;
    if (stitched and !tile.isEmpty() and tile.width() > 0 and tile.height() > 0) {
        for (&frequency, [_]f64{ tile.width(), tile.height() }) |*f, size| {
            if (f.* == 0) continue;
            const lo = @floor(size * f.*) / size;
            const hi = @ceil(size * f.*) / size;
            f.* = if (f.* / lo < hi / f.*) lo else hi;
        }
        const w: i64 = @intFromFloat(std.math.clamp(@floor(tile.width() * frequency[0] + 0.5), 0, 1e9));
        const h: i64 = @intFromFloat(std.math.clamp(@floor(tile.height() * frequency[1] + 0.5), 0, 1e9));
        base = .{
            .width = w,
            .height = h,
            .wrap_x = @as(i64, @intFromFloat(std.math.clamp(tile.x0 * frequency[0] + 4096, -1e12, 1e12))) + w,
            .wrap_y = @as(i64, @intFromFloat(std.math.clamp(tile.y0 * frequency[1] + 4096, -1e12, 1e12))) + h,
        };
    }
    const noise = try env.arena.create(Noise);
    noise.init(number(e, "seed", 0));
    for (0..env.height) |row| for (0..env.width) |col| {
        const dx = env.area.x0 + @as(i32, @intCast(col));
        const dy = env.area.y0 + @as(i32, @intCast(row));
        if (dx < region.x0 or dx >= region.x1 or dy < region.y0 or dy >= region.y1) continue;
        const p = inverse.apply(.{ .x = @as(f64, @floatFromInt(dx)) + 0.5, .y = @as(f64, @floatFromInt(dy)) + 0.5 });
        var c: Value = undefined;
        for (&c, 0..) |*v, channel| {
            var x = p.x * frequency[0];
            var y = p.y * frequency[1];
            var ratio: f64 = 1;
            var sum: f64 = 0;
            var stitch = base;
            for (0..octaves) |_| {
                const n = noise.noise(channel, x, y, stitch);
                sum += (if (fractal) n else @abs(n)) / ratio;
                x *= 2;
                y *= 2;
                ratio *= 2;
                if (stitch) |*s| {
                    s.width *= 2;
                    s.height *= 2;
                    s.wrap_x = 2 * s.wrap_x - 4096;
                    s.wrap_y = 2 * s.wrap_y - 4096;
                }
            }
            v.* = clamp01(@floatCast(if (fractal) (sum + 1) / 2 else sum));
        }
        out.pixels[row * env.width + col] = .{ c[0] * c[3], c[1] * c[3], c[2] * c[3], c[3] };
    };
    return out;
}

const Vec = [3]f64;

fn normalize(v: Vec) Vec {
    const l = @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
    return if (l > 0) .{ v[0] / l, v[1] / l, v[2] / l } else .{ 0, 0, 0 };
}

fn dot(a: Vec, b: Vec) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

/// `feDiffuseLighting` and `feSpecularLighting`: the input's alpha is a height field lit by one source.
fn lighting(env: Env, e: *const Element, style: *const Style, in: Image, specular: bool, linear: bool, region: Rect) Allocator.Error!Image {
    const out = try env.blank(linear, region);
    var light: ?*Element = null;
    var children = e.childElements();
    while (children.next()) |c| if (c.tag()) |t| switch (t) {
        .feDistantLight, .fePointLight, .feSpotLight => {
            light = c;
            break;
        },
        else => {},
    };
    const source = light orelse return out;
    const surface_scale = number(e, "surfaceScale", 1);
    const constant = @max(0, number(e, if (specular) "specularConstant" else "diffuseConstant", 1));
    const exponent = std.math.clamp(number(e, "specularExponent", 1), 1, 128);
    const color_text = style.get("lighting-color");
    const color = (if (std.ascii.eqlIgnoreCase(color_text, "currentColor")) Color.parse(style.get("color")) else Color.parse(color_text)) orelse Color{ .r = 255, .g = 255, .b = 255 };
    const lit = premultiplied(color, 1, linear);
    const scale_z = (env.sx + env.sy) / 2;

    const to_device = struct {
        fn f(en: Env, x: f64, y: f64, z: f64, k: f64) Vec {
            const p = en.matrix.apply(.{ .x = x, .y = y });
            return .{ p.x - @as(f64, @floatFromInt(en.area.x0)), p.y - @as(f64, @floatFromInt(en.area.y0)), z * k };
        }
    }.f;
    var direction: Vec = .{ 0, 0, 1 };
    var position: Vec = .{ 0, 0, 0 };
    var points_at: Vec = .{ 0, 0, 0 };
    const tag = source.tag().?;
    if (tag == .feDistantLight) {
        const azimuth = number(source, "azimuth", 0) * std.math.pi / 180.0;
        const elevation = number(source, "elevation", 0) * std.math.pi / 180.0;
        direction = .{ @cos(azimuth) * @cos(elevation), @sin(azimuth) * @cos(elevation), @sin(elevation) };
    } else {
        position = to_device(env, number(source, "x", 0), number(source, "y", 0), number(source, "z", 0), scale_z);
        points_at = to_device(env, number(source, "pointsAtX", 0), number(source, "pointsAtY", 0), number(source, "pointsAtZ", 0), scale_z);
    }
    const spot_exponent = number(source, "specularExponent", 1);
    const cone = if (source.get("limitingConeAngle")) |t| @cos(@abs(scan.number(t) orelse 90) * std.math.pi / 180.0) else 0;

    const w: i64 = @intCast(env.width);
    const h: i64 = @intCast(env.height);
    var y: i64 = 0;
    while (y < h) : (y += 1) {
        var x: i64 = 0;
        while (x < w) : (x += 1) {
            const alpha = struct {
                fn f(en: Env, im: Image, ax: i64, ay: i64) f64 {
                    return en.get(im, std.math.clamp(ax, 0, @as(i64, @intCast(en.width)) - 1), std.math.clamp(ay, 0, @as(i64, @intCast(en.height)) - 1))[3];
                }
            }.f;
            // Sobel's gradient of the height.
            const gx = (alpha(env, in, x + 1, y - 1) + 2 * alpha(env, in, x + 1, y) + alpha(env, in, x + 1, y + 1)) - (alpha(env, in, x - 1, y - 1) + 2 * alpha(env, in, x - 1, y) + alpha(env, in, x - 1, y + 1));
            const gy = (alpha(env, in, x - 1, y + 1) + 2 * alpha(env, in, x, y + 1) + alpha(env, in, x + 1, y + 1)) - (alpha(env, in, x - 1, y - 1) + 2 * alpha(env, in, x, y - 1) + alpha(env, in, x + 1, y - 1));
            const normal = normalize(.{ -surface_scale * gx / 4, -surface_scale * gy / 4, 1 });
            var l = direction;
            var intensity: f64 = 1;
            if (tag != .feDistantLight) {
                const z = surface_scale * scale_z * alpha(env, in, x, y);
                l = normalize(.{ position[0] - @as(f64, @floatFromInt(x)) - 0.5, position[1] - @as(f64, @floatFromInt(y)) - 0.5, position[2] - z });
                if (tag == .feSpotLight) {
                    const s = normalize(.{ points_at[0] - position[0], points_at[1] - position[1], points_at[2] - position[2] });
                    const facing = -dot(l, s);
                    intensity = if (facing <= 0 or facing < cone) 0 else std.math.pow(f64, facing, spot_exponent);
                }
            }
            const amount = if (specular) blk: {
                const halfway = normalize(.{ l[0], l[1], l[2] + 1 });
                break :blk constant * std.math.pow(f64, @max(0, dot(normal, halfway)), exponent);
            } else constant * @max(0, dot(normal, l));
            var p: Value = .{ 0, 0, 0, 1 };
            for (0..3) |k| p[k] = clamp01(@floatCast(amount * intensity * lit[k]));
            if (specular) p[3] = @max(p[0], p[1], p[2]);
            out.pixels[@as(usize, @intCast(y)) * env.width + @as(usize, @intCast(x))] = p;
        }
    }
    return out;
}

// ----- the whole filter -----

pub const Job = struct {
    gpa: Allocator,
    host: Host,
    /// What the element drew, over the filter region.
    source: Surface,
    matrix: Matrix,
    view: Viewport,
    /// The element's bounding box in user space.
    box: Box,
};

/// The filter's region in user space (section 8): by default the box grown by a tenth on each side. Null when the
/// filter draws nothing.
pub fn filterRegion(filter: *const Element, box: Box, view: Viewport) ?Box {
    const user = if (filter.get("filterUnits")) |u| std.mem.eql(u8, u, "userSpaceOnUse") else false;
    var v = view;
    if (!user) {
        if (box.isEmpty()) return null;
        v.width = 1;
        v.height = 1;
    }
    var x = v.resolve(filter.get("x") orelse "-10%", .x) orelse return null;
    var y = v.resolve(filter.get("y") orelse "-10%", .y) orelse return null;
    var w = v.resolve(filter.get("width") orelse "120%", .x) orelse return null;
    var h = v.resolve(filter.get("height") orelse "120%", .y) orelse return null;
    if (!user) {
        x = box.x0 + x * box.width();
        y = box.y0 + y * box.height();
        w *= box.width();
        h *= box.height();
    }
    if (!(w > 0 and h > 0)) return null;
    return .{ .x0 = x, .y0 = y, .x1 = x + w, .y1 = y + h };
}

pub fn deviceRect(matrix: Matrix, b: Box) Rect {
    var d: Box = .none;
    for ([_]Point{ .{ .x = b.x0, .y = b.y0 }, .{ .x = b.x1, .y = b.y0 }, .{ .x = b.x1, .y = b.y1 }, .{ .x = b.x0, .y = b.y1 } }) |p| d.add(matrix.apply(p));
    if (d.isEmpty()) return .empty;
    const c = struct {
        fn f(v: f64) i32 {
            return @intFromFloat(std.math.clamp(v, -(1 << 28), 1 << 28));
        }
    }.f;
    return .{ .x0 = c(@floor(d.x0 + 1e-6)), .y0 = c(@floor(d.y0 + 1e-6)), .x1 = c(@ceil(d.x1 - 1e-6)), .y1 = c(@ceil(d.y1 - 1e-6)) };
}

fn writeBack(env: Env, result: Image, into: Surface) Allocator.Error!void {
    const srgb = try inSpace(env, result, false);
    env.crop(srgb);
    for (into.pixels, srgb.pixels) |*o, p| {
        const a = clamp01(p[3]);
        for (0..3) |k| o[k] = @intFromFloat(@min(clamp01(p[k]), a) * 255 + 0.5);
        o[3] = @intFromFloat(a * 255 + 0.5);
    }
}

fn envOf(arena: Allocator, job: Job) Env {
    const m = job.matrix;
    return .{
        .arena = arena,
        .area = job.source.area,
        .width = job.source.area.width(),
        .height = job.source.area.height(),
        .matrix = m,
        .sx = @sqrt(m.a * m.a + m.b * m.b),
        .sy = @sqrt(m.c * m.c + m.d * m.d),
    };
}

/// Runs a `<filter>` element, replacing what is in `job.source` with its result.
pub fn apply(job: Job, filter: *Element, holder: *Element) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(job.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const env = envOf(arena, job);
    const full = job.source.area;

    const by_box = if (filter.get("primitiveUnits")) |u| std.mem.eql(u8, u, "objectBoundingBox") else false;
    // In box units, lengths are fractions of the box.
    const unit_x = if (by_box) job.box.width() else 1;
    const unit_y = if (by_box) job.box.height() else 1;
    var view = job.view;
    if (by_box) {
        view.width = 1;
        view.height = 1;
    }
    const filter_user = regionUser(filter, job);

    const source = try fromSurface(env, job.source, full);
    var alpha_source: ?Image = null;
    var last = source;
    var first = true;
    var results: std.StringHashMapUnmanaged(Image) = .empty;

    var it = holder.childElements();
    var count: usize = 0;
    while (it.next()) |e| {
        const tag = e.tag() orelse continue;
        if (!std.mem.startsWith(u8, @tagName(tag), "fe")) continue;
        count += 1;
        if (count > max_primitives) break;
        const style = try job.host.style(job.host.context, e);
        const linear = !std.mem.eql(u8, style.get("color-interpolation-filters"), "sRGB");

        const input = struct {
            fn f(en: Env, map: *std.StringHashMapUnmanaged(Image), src: Image, alpha: *?Image, previous: Image, name: ?[]const u8) Allocator.Error!Image {
                const n = name orelse return previous;
                if (std.mem.eql(u8, n, "SourceGraphic")) return src;
                if (std.mem.eql(u8, n, "SourceAlpha")) {
                    if (alpha.* == null) {
                        const a = try en.blank(true, src.region);
                        for (a.pixels, src.pixels) |*o, p| o[3] = p[3];
                        alpha.* = a;
                    }
                    return alpha.*.?;
                }
                if (std.mem.eql(u8, n, "BackgroundImage") or std.mem.eql(u8, n, "BackgroundAlpha") or std.mem.eql(u8, n, "FillPaint") or std.mem.eql(u8, n, "StrokePaint")) return en.blank(false, src.region);
                return map.get(n) orelse previous;
            }
        }.f;
        const previous = if (first) source else last;
        const one = try input(env, &results, source, &alpha_source, previous, e.get("in"));

        // The subregion: what the attributes say, else what the inputs cover, else the whole region.
        var user = filter_user;
        const has_input = switch (tag) {
            .feFlood, .feTurbulence, .feImage, .feMerge, .feTile => false,
            else => true,
        };
        var sub_rect = if (has_input) one.region else full;
        if (tag == .feBlend or tag == .feComposite or tag == .feDisplacementMap) {
            const two = try input(env, &results, source, &alpha_source, previous, e.get("in2"));
            sub_rect = union_(sub_rect, two.region);
        }
        if (e.get("x") != null or e.get("y") != null or e.get("width") != null or e.get("height") != null) {
            const base = deviceBoxInverse(env, sub_rect) orelse user;
            const get = struct {
                fn f(el: *const Element, v: Viewport, name: []const u8, axis: Viewport.Axis) ?f64 {
                    return v.resolve(el.get(name), axis);
                }
            }.f;
            const x = if (get(e, view, "x", .x)) |v| (if (by_box) job.box.x0 + v * unit_x else v) else base.x0;
            const y = if (get(e, view, "y", .y)) |v| (if (by_box) job.box.y0 + v * unit_y else v) else base.y0;
            const w = if (get(e, view, "width", .x)) |v| v * unit_x else base.x1 - base.x0;
            const h = if (get(e, view, "height", .y)) |v| v * unit_y else base.y1 - base.y0;
            user = .{ .x0 = x, .y0 = y, .x1 = x + @max(0, w), .y1 = y + @max(0, h) };
            sub_rect = deviceRect(job.matrix, user).intersect(full);
        } else user = deviceBoxInverse(env, sub_rect) orelse user;

        var out: Image = switch (tag) {
            .feGaussianBlur => blk: {
                const d = pair(e, "stdDeviation", 0);
                break :blk try blur(env, try inSpace(env, one, linear), @max(0, d[0]) * unit_x, @max(0, d[1]) * unit_y, sub_rect);
            },
            .feOffset => try offset(env, try inSpace(env, one, linear), number(e, "dx", 0) * unit_x, number(e, "dy", 0) * unit_y, sub_rect),
            .feFlood => blk: {
                const im = try env.blank(linear, sub_rect);
                @memset(im.pixels, floodColor(style, linear));
                break :blk im;
            },
            .feDropShadow => blk: {
                const src = try inSpace(env, one, linear);
                const alpha = try env.blank(linear, full);
                const flood = floodColor(style, linear);
                for (alpha.pixels, src.pixels) |*o, p| {
                    for (o, flood) |*v, f| v.* = f * p[3];
                }
                const d = pair(e, "stdDeviation", 2);
                const soft = try blur(env, alpha, @max(0, d[0]) * unit_x, @max(0, d[1]) * unit_y, full);
                const moved = try offset(env, soft, number(e, "dx", 2) * unit_x, number(e, "dy", 2) * unit_y, sub_rect);
                for (moved.pixels, src.pixels) |*o, p| o.* = over(o.*, p);
                break :blk moved;
            },
            .feMerge => blk: {
                const im = try env.blank(linear, sub_rect);
                var nodes = e.childElements();
                var n: usize = 0;
                while (nodes.next()) |node| {
                    if (node.tag() != .feMergeNode or n == max_primitives) continue;
                    n += 1;
                    const src = try inSpace(env, try input(env, &results, source, &alpha_source, previous, node.get("in")), linear);
                    for (im.pixels, src.pixels) |*o, p| o.* = over(o.*, p);
                }
                break :blk im;
            },
            .feBlend => blk: {
                const a = try inSpace(env, one, linear);
                const b = try inSpace(env, try input(env, &results, source, &alpha_source, previous, e.get("in2")), linear);
                const im = try env.blank(linear, sub_rect);
                const mode: Blend = .parse(e.get("mode") orelse "normal");
                for (im.pixels, a.pixels, b.pixels) |*o, p, q| o.* = if (mode == .normal) over(q, p) else blendValue(mode, q, p);
                break :blk im;
            },
            .feComposite => blk: {
                const a = try inSpace(env, one, linear);
                const b = try inSpace(env, try input(env, &results, source, &alpha_source, previous, e.get("in2")), linear);
                const k = [4]f32{ @floatCast(number(e, "k1", 0)), @floatCast(number(e, "k2", 0)), @floatCast(number(e, "k3", 0)), @floatCast(number(e, "k4", 0)) };
                break :blk try composite(env, a, b, e.get("operator") orelse "over", k, sub_rect);
            },
            .feColorMatrix => try colorMatrix(env, try inSpace(env, one, linear), colorMatrixOf(e), sub_rect),
            .feComponentTransfer => blk: {
                var functions: [4]Transfer = @splat(.{});
                var nodes = e.childElements();
                while (nodes.next()) |node| {
                    const k: usize = switch (node.tag() orelse continue) {
                        .feFuncR => 0,
                        .feFuncG => 1,
                        .feFuncB => 2,
                        .feFuncA => 3,
                        else => continue,
                    };
                    functions[k] = try .parse(arena, node);
                }
                break :blk try componentTransfer(env, try inSpace(env, one, linear), functions, sub_rect);
            },
            .feMorphology => blk: {
                const radius = pair(e, "radius", 0);
                const src = try inSpace(env, one, linear);
                if (!(radius[0] > 0 and radius[1] > 0)) break :blk try env.blank(linear, sub_rect);
                const rx: usize = @intFromFloat(std.math.clamp(@round(radius[0] * unit_x * env.sx), 0, 100));
                const ry: usize = @intFromFloat(std.math.clamp(@round(radius[1] * unit_y * env.sy), 0, 100));
                break :blk try morphology(env, src, rx, ry, std.mem.eql(u8, e.get("operator") orelse "erode", "dilate"), sub_rect);
            },
            .feConvolveMatrix => try convolve(env, e, try inSpace(env, one, linear), sub_rect),
            .feDisplacementMap => blk: {
                const src = try inSpace(env, one, linear);
                const map = try inSpace(env, try input(env, &results, source, &alpha_source, previous, e.get("in2")), linear);
                break :blk try displacement(env, e, src, map, sub_rect);
            },
            .feTurbulence => try turbulence(env, e, linear, sub_rect, user),
            .feDiffuseLighting => try lighting(env, e, style, one, false, linear, sub_rect),
            .feSpecularLighting => try lighting(env, e, style, one, true, linear, sub_rect),
            .feTile => blk: {
                const src = try inSpace(env, one, linear);
                const im = try env.blank(linear, sub_rect);
                const tile = src.region.intersect(full);
                if (tile.isEmpty()) break :blk im;
                for (0..env.height) |y| for (0..env.width) |x| {
                    const sx = tile.x0 - full.x0 + @mod(@as(i64, @intCast(x)) - (tile.x0 - full.x0), @as(i64, @intCast(tile.width())));
                    const sy = tile.y0 - full.y0 + @mod(@as(i64, @intCast(y)) - (tile.y0 - full.y0), @as(i64, @intCast(tile.height())));
                    im.pixels[y * env.width + x] = env.get(src, sx, sy);
                };
                break :blk im;
            },
            .feImage => blk: {
                const s = try Surface.init(arena, full);
                try job.host.image(job.host.context, e, s, job.matrix, user);
                break :blk try fromSurface(env, s, sub_rect);
            },
            else => continue,
        };
        out.region = sub_rect.intersect(full);
        env.crop(out);
        last = out;
        first = false;
        if (e.get("result")) |name| try results.put(arena, name, out);
    }
    // A filter with no primitives draws nothing.
    if (first) return @memset(job.source.pixels, .{ 0, 0, 0, 0 });
    try writeBack(env, last, job.source);
}

fn regionUser(filter: *const Element, job: Job) Box {
    return filterRegion(filter, job.box, job.view) orelse .none;
}

fn union_(a: Rect, b: Rect) Rect {
    if (a.isEmpty()) return b;
    if (b.isEmpty()) return a;
    return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1) };
}

fn deviceBoxInverse(env: Env, r: Rect) ?Box {
    const inverse = env.matrix.invert() orelse return null;
    var out: Box = .none;
    for ([_][2]i32{ .{ r.x0, r.y0 }, .{ r.x1, r.y0 }, .{ r.x1, r.y1 }, .{ r.x0, r.y1 } }) |p| out.add(inverse.apply(.{ .x = @floatFromInt(p[0]), .y = @floatFromInt(p[1]) }));
    return out;
}

/// The CSS filter functions of a `filter` value, one after another: `blur(2px) saturate(0.5)`.
pub fn applyFunctions(job: Job, value: []const u8, current_color: Color) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(job.gpa);
    defer arena_state.deinit();
    const env = envOf(arena_state.allocator(), job);
    const full = job.source.area;
    var image = try fromSurface(env, job.source, full);
    var rest = value;
    var count: usize = 0;
    while (std.mem.indexOfScalar(u8, rest, '(')) |open| {
        const name = std.mem.trim(u8, rest[0..open], " \t\r\n");
        var depth: usize = 0;
        var close = open;
        while (close < rest.len) : (close += 1) {
            if (rest[close] == '(') depth += 1;
            if (rest[close] == ')') {
                depth -= 1;
                if (depth == 0) break;
            }
        }
        if (close >= rest.len or count == 16) break;
        count += 1;
        const arg = std.mem.trim(u8, rest[open + 1 .. close], " \t\r\n");
        rest = rest[close + 1 ..];
        const eq = std.mem.eql;
        const amount = struct {
            fn f(t: []const u8, default: f64) f64 {
                if (t.len == 0) return default;
                const percent = std.mem.endsWith(u8, t, "%");
                const v = scan.number(if (percent) t[0 .. t.len - 1] else t) orelse return default;
                return @max(0, if (percent) v / 100 else v);
            }
        }.f;
        if (eq(u8, name, "blur")) {
            const d = job.view.resolve(arg, .other) orelse 0;
            image = try blur(env, image, d, d, full);
        } else if (eq(u8, name, "drop-shadow")) {
            var lengths: [3]f64 = .{ 0, 0, 0 };
            var n: usize = 0;
            var color = current_color;
            var words = std.mem.tokenizeAny(u8, arg, " \t\r\n");
            while (words.next()) |w| {
                if (job.view.resolve(w, .other)) |v| {
                    if (n < 3) lengths[n] = v;
                    n += 1;
                } else color = Color.parse(w) orelse color;
            }
            const alpha = try env.blank(false, full);
            const flood = premultiplied(color, @as(f32, @floatFromInt(color.a)) / 255, false);
            for (alpha.pixels, image.pixels) |*o, p| {
                for (o, flood) |*v, f| v.* = f * p[3];
            }
            const soft = try blur(env, alpha, lengths[2] / 2, lengths[2] / 2, full);
            const moved = try offset(env, soft, lengths[0], lengths[1], full);
            for (moved.pixels, image.pixels) |*o, p| o.* = over(o.*, p);
            image = moved;
        } else if (eq(u8, name, "brightness") or eq(u8, name, "contrast")) {
            const k = amount(arg, 1);
            const f: Transfer = .{ .kind = .linear, .slope = k, .intercept = if (name[0] == 'c') 0.5 - 0.5 * k else 0 };
            image = try componentTransfer(env, image, .{ f, f, f, .{} }, full);
        } else if (eq(u8, name, "invert")) {
            const k = @min(1, amount(arg, 1));
            const values = try env.arena.dupe(f64, &.{ k, 1 - k });
            const f: Transfer = .{ .kind = .table, .values = values };
            image = try componentTransfer(env, image, .{ f, f, f, .{} }, full);
        } else if (eq(u8, name, "opacity")) {
            const f: Transfer = .{ .kind = .linear, .slope = @min(1, amount(arg, 1)) };
            image = try componentTransfer(env, image, .{ .{}, .{}, .{}, f }, full);
        } else if (eq(u8, name, "grayscale")) {
            image = try colorMatrix(env, image, saturateMatrix(@floatCast(1 - @min(1, amount(arg, 1)))), full);
        } else if (eq(u8, name, "saturate")) {
            image = try colorMatrix(env, image, saturateMatrix(@floatCast(amount(arg, 1))), full);
        } else if (eq(u8, name, "sepia")) {
            const k: f32 = @floatCast(1 - @min(1, amount(arg, 1)));
            image = try colorMatrix(env, image, .{
                0.393 + 0.607 * k, 0.769 - 0.769 * k, 0.189 - 0.189 * k, 0, 0,
                0.349 - 0.349 * k, 0.686 + 0.314 * k, 0.168 - 0.168 * k, 0, 0,
                0.272 - 0.272 * k, 0.534 - 0.534 * k, 0.131 + 0.869 * k, 0, 0,
                0,                 0,                 0,                 1, 0,
            }, full);
        } else if (eq(u8, name, "hue-rotate")) {
            image = try colorMatrix(env, image, hueMatrix((@import("../value/length.zig").angle(arg) orelse 0) * 180 / std.math.pi), full);
        }
    }
    try writeBack(env, image, job.source);
}
