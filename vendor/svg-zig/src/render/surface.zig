// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! A picture being drawn: premultiplied 8-bit RGBA covering a rectangle of device pixels, and the ways one is put
//! onto another (Compositing and Blending 1, https://www.w3.org/TR/compositing-1/).

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Premultiplied: each colour is at most the alpha.
pub const Pixel = [4]u8;

pub const Rect = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,

    pub const empty: Rect = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };

    pub fn isEmpty(self: Rect) bool {
        return self.x1 <= self.x0 or self.y1 <= self.y0;
    }
    pub fn width(self: Rect) usize {
        return if (self.isEmpty()) 0 else @intCast(self.x1 - self.x0);
    }
    pub fn height(self: Rect) usize {
        return if (self.isEmpty()) 0 else @intCast(self.y1 - self.y0);
    }
    pub fn intersect(a: Rect, b: Rect) Rect {
        const r: Rect = .{ .x0 = @max(a.x0, b.x0), .y0 = @max(a.y0, b.y0), .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1) };
        return if (r.isEmpty()) empty else r;
    }
};

pub fn mul255(a: u32, b: u32) u32 {
    const t = a * b + 128;
    return (t + (t >> 8)) >> 8;
}

/// `src` over `dst`.
pub fn over(dst: Pixel, src: Pixel) Pixel {
    const rest = 255 - @as(u32, src[3]);
    var out: Pixel = undefined;
    for (&out, src, dst) |*o, s, d| o.* = @intCast(@min(255, s + mul255(d, rest)));
    return out;
}

pub fn scale(p: Pixel, k: u8) Pixel {
    var out: Pixel = undefined;
    for (&out, p) |*o, v| o.* = @intCast(mul255(v, k));
    return out;
}

/// The separable blend modes and the four that are not.
pub const Blend = enum {
    normal,
    multiply,
    screen,
    overlay,
    darken,
    lighten,
    color_dodge,
    color_burn,
    hard_light,
    soft_light,
    difference,
    exclusion,
    hue,
    saturation,
    color,
    luminosity,

    pub fn parse(name: []const u8) Blend {
        inline for (@typeInfo(Blend).@"enum".field_names) |field| {
            var css: [field.len]u8 = field[0..field.len].*;
            for (&css) |*c| if (c.* == '_') {
                c.* = '-';
            };
            if (std.mem.eql(u8, name, &css)) return @field(Blend, field);
        }
        return .normal;
    }

    fn separable(mode: Blend, b: f32, s: f32) f32 {
        return switch (mode) {
            .normal => s,
            .multiply => b * s,
            .screen => b + s - b * s,
            .overlay => separable(.hard_light, s, b),
            .darken => @min(b, s),
            .lighten => @max(b, s),
            .color_dodge => if (b == 0) 0 else if (s >= 1) 1 else @min(1, b / (1 - s)),
            .color_burn => if (b >= 1) 1 else if (s <= 0) 0 else 1 - @min(1, (1 - b) / s),
            .hard_light => if (s <= 0.5) b * 2 * s else b + (2 * s - 1) - b * (2 * s - 1),
            .soft_light => if (s <= 0.5) b - (1 - 2 * s) * b * (1 - b) else b + (2 * s - 1) * ((if (b <= 0.25) ((16 * b - 12) * b + 4) * b else @sqrt(b)) - b),
            .difference => @abs(b - s),
            .exclusion => b + s - 2 * b * s,
            else => s,
        };
    }

    fn lum(c: [3]f32) f32 {
        return 0.3 * c[0] + 0.59 * c[1] + 0.11 * c[2];
    }

    fn setLum(c: [3]f32, l: f32) [3]f32 {
        const d = l - lum(c);
        var out: [3]f32 = .{ c[0] + d, c[1] + d, c[2] + d };
        const n = @min(out[0], out[1], out[2]);
        const x = @max(out[0], out[1], out[2]);
        const m = lum(out);
        for (&out) |*v| {
            if (n < 0) v.* = m + (v.* - m) * m / (m - n);
            if (x > 1) v.* = m + (v.* - m) * (1 - m) / (x - m);
        }
        return out;
    }

    fn sat(c: [3]f32) f32 {
        return @max(c[0], c[1], c[2]) - @min(c[0], c[1], c[2]);
    }

    fn setSat(c: [3]f32, s: f32) [3]f32 {
        const n = @min(c[0], c[1], c[2]);
        const x = @max(c[0], c[1], c[2]);
        var out: [3]f32 = .{ 0, 0, 0 };
        if (x > n) for (&out, c) |*o, v| {
            o.* = (v - n) * s / (x - n);
        };
        return out;
    }

    /// `src` onto `dst`, both premultiplied.
    pub fn apply(mode: Blend, dst: Pixel, src: Pixel) Pixel {
        if (mode == .normal) return over(dst, src);
        const sa = @as(f32, @floatFromInt(src[3])) / 255;
        const da = @as(f32, @floatFromInt(dst[3])) / 255;
        if (sa == 0) return dst;
        if (da == 0) return src;
        var s: [3]f32 = undefined;
        var b: [3]f32 = undefined;
        for (0..3) |i| {
            s[i] = @min(1, @as(f32, @floatFromInt(src[i])) / 255 / sa);
            b[i] = @min(1, @as(f32, @floatFromInt(dst[i])) / 255 / da);
        }
        var mixed: [3]f32 = undefined;
        switch (mode) {
            .hue => mixed = setLum(setSat(s, sat(b)), lum(b)),
            .saturation => mixed = setLum(setSat(b, sat(s)), lum(b)),
            .color => mixed = setLum(s, lum(b)),
            .luminosity => mixed = setLum(b, lum(s)),
            else => for (&mixed, b, s) |*m, bv, sv| {
                m.* = separable(mode, bv, sv);
            },
        }
        var out: Pixel = undefined;
        for (0..3) |i| {
            const v = sa * (1 - da) * s[i] + sa * da * mixed[i] + (1 - sa) * da * b[i];
            out[i] = @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
        }
        out[3] = @intFromFloat(@round((sa + da * (1 - sa)) * 255));
        return out;
    }
};

pub const Surface = struct {
    /// The device pixels this holds.
    area: Rect,
    pixels: []Pixel,

    pub fn init(gpa: Allocator, area: Rect) Allocator.Error!Surface {
        const pixels = try gpa.alloc(Pixel, area.width() * area.height());
        @memset(pixels, .{ 0, 0, 0, 0 });
        return .{ .area = area, .pixels = pixels };
    }

    pub fn deinit(self: Surface, gpa: Allocator) void {
        gpa.free(self.pixels);
    }

    /// The pixels of row `y` from `x0` up to `x1`, device coordinates inside the area.
    pub fn row(self: Surface, y: i32, x0: i32, x1: i32) []Pixel {
        const start = @as(usize, @intCast(y - self.area.y0)) * self.area.width() + @as(usize, @intCast(x0 - self.area.x0));
        return self.pixels[start..][0..@intCast(x1 - x0)];
    }

    pub fn at(self: Surface, x: i32, y: i32) Pixel {
        if (x < self.area.x0 or y < self.area.y0 or x >= self.area.x1 or y >= self.area.y1) return .{ 0, 0, 0, 0 };
        return self.row(y, x, x + 1)[0];
    }

    /// Puts `layer` on this, all of it multiplied by `opacity`.
    pub fn composite(self: Surface, layer: Surface, opacity: u8, mode: Blend) void {
        const r = self.area.intersect(layer.area);
        if (r.isEmpty()) return;
        var y = r.y0;
        while (y < r.y1) : (y += 1) {
            for (self.row(y, r.x0, r.x1), layer.row(y, r.x0, r.x1)) |*d, s| {
                if (s[3] == 0 and mode == .normal) continue;
                d.* = mode.apply(d.*, if (opacity == 255) s else scale(s, opacity));
            }
        }
    }

    /// Straight alpha, as image files want it. The caller frees it.
    pub fn straight(self: Surface, gpa: Allocator) Allocator.Error![]u8 {
        const out = try gpa.alloc(u8, self.pixels.len * 4);
        for (self.pixels, 0..) |p, i| {
            const o = out[i * 4 ..][0..4];
            const a: u32 = p[3];
            if (a == 0) {
                o.* = .{ 0, 0, 0, 0 };
                continue;
            }
            for (0..3) |k| o[k] = @intCast(@min(255, (@as(u32, p[k]) * 255 + a / 2) / a));
            o[3] = p[3];
        }
        return out;
    }
};

test "over, and a blend mode or two" {
    const t = std.testing;
    try t.expectEqual(Pixel{ 255, 0, 0, 255 }, over(.{ 0, 0, 255, 255 }, .{ 255, 0, 0, 255 }));
    try t.expectEqual(Pixel{ 128, 0, 127, 255 }, over(.{ 0, 0, 255, 255 }, .{ 128, 0, 0, 128 }));
    try t.expectEqual(Pixel{ 0, 0, 0, 255 }, Blend.multiply.apply(.{ 0, 0, 255, 255 }, .{ 255, 0, 0, 255 }));
    try t.expectEqual(Pixel{ 255, 0, 255, 255 }, Blend.screen.apply(.{ 0, 0, 255, 255 }, .{ 255, 0, 0, 255 }));
    try t.expectEqual(Blend.color_dodge, Blend.parse("color-dodge"));
    try t.expectEqual(Blend.normal, Blend.parse("nonsense"));
    for (std.enums.values(Blend)) |mode| _ = mode.apply(.{ 10, 20, 30, 40 }, .{ 200, 100, 50, 220 });
}
