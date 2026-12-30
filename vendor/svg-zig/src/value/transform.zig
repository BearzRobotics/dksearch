// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Affine transforms: the `transform` attribute (SVG 1.1 section 7.6) and the two-dimensional functions CSS
//! Transforms 1 adds for SVG 2.

const std = @import("std");
const Scanner = @import("scan.zig").Scanner;

pub const Point = struct {
    x: f64,
    y: f64,

    pub fn add(a: Point, b: Point) Point {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }
    pub fn sub(a: Point, b: Point) Point {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }
    pub fn scale(a: Point, s: f64) Point {
        return .{ .x = a.x * s, .y = a.y * s };
    }
    pub fn length(a: Point) f64 {
        return std.math.hypot(a.x, a.y);
    }
    pub fn lerp(a: Point, b: Point, t: f64) Point {
        return .{ .x = a.x + (b.x - a.x) * t, .y = a.y + (b.y - a.y) * t };
    }
};

/// The matrix `[a c e; b d f; 0 0 1]`, in the order SVG's `matrix()` names them.
pub const Matrix = struct {
    a: f64 = 1,
    b: f64 = 0,
    c: f64 = 0,
    d: f64 = 1,
    e: f64 = 0,
    f: f64 = 0,

    pub const identity: Matrix = .{};

    pub fn translate(x: f64, y: f64) Matrix {
        return .{ .e = x, .f = y };
    }
    pub fn scaling(x: f64, y: f64) Matrix {
        return .{ .a = x, .d = y };
    }
    /// Angle in radians.
    pub fn rotation(angle: f64) Matrix {
        const s = @sin(angle);
        const c = @cos(angle);
        return .{ .a = c, .b = s, .c = -s, .d = c };
    }

    /// `self` applied after `inner`: a point goes through `inner` first. This is the order of a `transform` list and
    /// of nested elements.
    pub fn mul(self: Matrix, inner: Matrix) Matrix {
        return .{
            .a = self.a * inner.a + self.c * inner.b,
            .b = self.b * inner.a + self.d * inner.b,
            .c = self.a * inner.c + self.c * inner.d,
            .d = self.b * inner.c + self.d * inner.d,
            .e = self.a * inner.e + self.c * inner.f + self.e,
            .f = self.b * inner.e + self.d * inner.f + self.f,
        };
    }

    pub fn apply(self: Matrix, p: Point) Point {
        return .{ .x = self.a * p.x + self.c * p.y + self.e, .y = self.b * p.x + self.d * p.y + self.f };
    }

    pub fn determinant(self: Matrix) f64 {
        return self.a * self.d - self.b * self.c;
    }

    /// Null when the transform flattens the plane.
    pub fn invert(self: Matrix) ?Matrix {
        const det = self.determinant();
        if (det == 0 or !std.math.isFinite(det)) return null;
        return .{
            .a = self.d / det,
            .b = -self.b / det,
            .c = -self.c / det,
            .d = self.a / det,
            .e = (self.c * self.f - self.d * self.e) / det,
            .f = (self.b * self.e - self.a * self.f) / det,
        };
    }

    /// The most a length can be stretched: the larger singular value of the linear part.
    pub fn maxScale(self: Matrix) f64 {
        const p = self.a * self.a + self.b * self.b;
        const q = self.c * self.c + self.d * self.d;
        const r = self.a * self.c + self.b * self.d;
        return @sqrt((p + q) / 2 + std.math.hypot((p - q) / 2, r));
    }

    pub fn isIdentity(self: Matrix) bool {
        return std.meta.eql(self, identity);
    }

    /// The shortest of `translate()`, `scale()` and `matrix()` that says the same.
    pub fn format(self: Matrix, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.a == 1 and self.b == 0 and self.c == 0 and self.d == 1) {
            try w.print("translate({d} {d})", .{ self.e, self.f });
        } else if (self.b == 0 and self.c == 0 and self.e == 0 and self.f == 0) {
            try w.print("scale({d} {d})", .{ self.a, self.d });
        } else try w.print("matrix({d} {d} {d} {d} {d} {d})", .{ self.a, self.b, self.c, self.d, self.e, self.f });
    }

    /// A transform list; null when any of it is wrong (SVG says such an attribute is in error).
    pub fn parse(text: []const u8) ?Matrix {
        var s: Scanner = .{ .text = text };
        var result = identity;
        s.space();
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, text, " \t\r\n"), "none")) return identity;
        while (!s.done()) {
            const word = s.name();
            s.space();
            if (!s.eat('(')) return null;
            var v: [6]f64 = undefined;
            var n: usize = 0;
            s.space();
            while (!s.eat(')')) {
                if (n == v.len) return null;
                var value = s.number() orelse return null;
                // CSS units: angles become degrees; a length unit other than px is not meaningful here.
                const unit = s.name();
                if (unit.len > 0) {
                    if (std.mem.eql(u8, unit, "rad")) value = std.math.radiansToDegrees(value) else if (std.mem.eql(u8, unit, "grad")) value *= 0.9 else if (std.mem.eql(u8, unit, "turn")) value *= 360 else if (!std.mem.eql(u8, unit, "deg") and !std.mem.eql(u8, unit, "px")) return null;
                }
                v[n] = value;
                n += 1;
                _ = s.separator();
            }
            const eq = std.mem.eql;
            const radians = std.math.degreesToRadians(if (n > 0) v[0] else 0);
            const step: Matrix = if (eq(u8, word, "matrix") and n == 6)
                .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] }
            else if (eq(u8, word, "translate") and (n == 1 or n == 2))
                translate(v[0], if (n == 2) v[1] else 0)
            else if (eq(u8, word, "translateX") and n == 1)
                translate(v[0], 0)
            else if (eq(u8, word, "translateY") and n == 1)
                translate(0, v[0])
            else if (eq(u8, word, "scale") and (n == 1 or n == 2))
                scaling(v[0], if (n == 2) v[1] else v[0])
            else if (eq(u8, word, "scaleX") and n == 1)
                scaling(v[0], 1)
            else if (eq(u8, word, "scaleY") and n == 1)
                scaling(1, v[0])
            else if (eq(u8, word, "rotate") and n == 1)
                rotation(radians)
            else if (eq(u8, word, "rotate") and n == 3)
                translate(v[1], v[2]).mul(rotation(radians)).mul(translate(-v[1], -v[2]))
            else if (eq(u8, word, "skewX") and n == 1)
                .{ .c = @tan(radians) }
            else if (eq(u8, word, "skewY") and n == 1)
                .{ .b = @tan(radians) }
            else if (eq(u8, word, "skew") and (n == 1 or n == 2))
                .{ .c = @tan(radians), .b = @tan(std.math.degreesToRadians(if (n == 2) v[1] else 0)) }
            else
                return null;
            result = result.mul(step);
            _ = s.separator();
        }
        return result;
    }
};

test "transform lists apply right to left to a point" {
    const t = std.testing;
    const m = Matrix.parse("translate(10,20) scale(2)").?;
    try t.expectEqual(Point{ .x = 12, .y = 22 }, m.apply(.{ .x = 1, .y = 1 }));
    const r = Matrix.parse("rotate(90 10 10)").?.apply(.{ .x = 20, .y = 10 });
    try t.expectApproxEqAbs(@as(f64, 10), r.x, 1e-9);
    try t.expectApproxEqAbs(@as(f64, 20), r.y, 1e-9);
    const back = m.invert().?.apply(.{ .x = 12, .y = 22 });
    try t.expectApproxEqAbs(@as(f64, 1), back.x, 1e-12);
    try t.expect(Matrix.parse("scale(0)").?.invert() == null);
    try t.expect(Matrix.parse("translate(1) nonsense(2)") == null and Matrix.parse("matrix(1 2 3)") == null and Matrix.parse("scale(1,2,3)") == null);
    try t.expectApproxEqAbs(@as(f64, 3), Matrix.parse("rotate(30) scale(3,2)").?.maxScale(), 1e-9);
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("translate(1 2)", try std.fmt.bufPrint(&buf, "{f}", .{Matrix.translate(1, 2)}));
}
