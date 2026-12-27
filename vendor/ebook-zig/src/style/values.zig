// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Lengths, numbers and colours: CSS Values and Units Level 4, including
//! `calc()`, `min()`, `max()`, `clamp()` and `abs()`, and CSS Color Level 4.
//!
//! Lengths come out in ems of the reader's base size (16px = 1em). Units that
//! depend on a font's own measurements are estimated: `ex` and `ch` as half an
//! em, `cap` as 0.7, `ic` as 1.

const std = @import("std");

const css = @import("../css/parser.zig");
const named = @import("colors.zig").table;
const Viewport = @import("media.zig").Viewport;

pub const Length = union(enum) {
    em: f32,
    percent: f32,
    /// From `calc()`: a percentage of the width laid out into, plus ems.
    mixed: struct { percent: f32, em: f32 },

    pub fn isZero(l: Length) bool {
        return switch (l) {
            .em, .percent => |n| n == 0,
            .mixed => |m| m.percent == 0 and m.em == 0,
        };
    }
};

pub const Color = struct { r: u8, g: u8, b: u8, a: u8 = 255 };

/// What relative units are worth.
pub const Units = struct {
    /// The font size `em` refers to, and the root's for `rem`.
    em: f32 = 1,
    rem: f32 = 1,
    /// For `vw` and the like, which mean nothing without it.
    viewport: ?Viewport = null,
};

/// Math functions nested deeper than this are not read.
const max_depth = 16;

fn ems(unit: []const u8, units: Units) ?f64 {
    const absolute = [_]struct { []const u8, f64 }{
        .{ "px", 1.0 / 16.0 }, .{ "pt", 1.0 / 12.0 }, .{ "pc", 1 },          .{ "in", 6 },
        .{ "cm", 6.0 / 2.54 }, .{ "mm", 0.6 / 2.54 }, .{ "q", 0.15 / 2.54 },
    };
    for (absolute) |u| if (std.ascii.eqlIgnoreCase(unit, u[0])) return u[1];
    const relative = [_]struct { []const u8, f64 }{
        .{ "em", 1 }, .{ "ex", 0.5 }, .{ "ch", 0.5 }, .{ "cap", 0.7 }, .{ "ic", 1 },
    };
    for (relative) |u| {
        if (std.ascii.eqlIgnoreCase(unit, u[0])) return u[1] * units.em;
        if (unit.len == u[0].len + 1 and std.ascii.toLower(unit[0]) == 'r' and std.ascii.eqlIgnoreCase(unit[1..], u[0])) return u[1] * units.rem;
    }
    const view = units.viewport orelse return null;
    // The small, large and dynamic viewports are all the one there is.
    var name = unit;
    if (name.len > 2 and std.mem.indexOfScalar(u8, "sld", std.ascii.toLower(name[0])) != null and std.ascii.toLower(name[1]) == 'v') name = name[1..];
    const parts = [_]struct { []const u8, f32 }{
        .{ "vw", view.width },                      .{ "vh", view.height },                     .{ "vi", view.width }, .{ "vb", view.height },
        .{ "vmin", @min(view.width, view.height) }, .{ "vmax", @max(view.width, view.height) },
    };
    for (parts) |p| if (std.ascii.eqlIgnoreCase(name, p[0])) return @as(f64, p[1]) / 100 / 16;
    return null;
}

/// What a math expression comes to: a plain number, or ems and a percentage.
const Quantity = struct {
    number: ?f64 = null,
    /// `number` is degrees.
    angle: bool = false,
    em: f64 = 0,
    percent: f64 = 0,
    has_em: bool = false,
    has_percent: bool = false,

    fn add(a: Quantity, b: Quantity, sign: f64) ?Quantity {
        if ((a.number == null) != (b.number == null) or a.angle != b.angle) return null;
        if (a.number) |n| return .{ .number = n + sign * b.number.?, .angle = a.angle };
        return .{
            .em = a.em + sign * b.em,
            .percent = a.percent + sign * b.percent,
            .has_em = a.has_em or b.has_em,
            .has_percent = a.has_percent or b.has_percent,
        };
    }

    fn scale(a: Quantity, by: f64) Quantity {
        var out = a;
        if (out.number) |*n| n.* *= by else {
            out.em *= by;
            out.percent *= by;
        }
        return out;
    }

    /// The one measure of a quantity that has only one, so that two can be
    /// compared.
    fn single(a: Quantity) ?f64 {
        if (a.number) |n| return n;
        if (a.has_em and a.has_percent) return null;
        return if (a.has_percent) a.percent else a.em;
    }

    /// `a` with its one measure `v`.
    fn with(a: Quantity, v: f64) Quantity {
        var out = a;
        if (out.number != null) out.number = v else if (out.has_percent) out.percent = v else out.em = v;
        return out;
    }

    fn comparable(a: Quantity, b: Quantity) bool {
        return (a.number == null) == (b.number == null) and a.angle == b.angle and a.has_em == b.has_em and a.has_percent == b.has_percent and a.single() != null;
    }
};

const Math = struct {
    values: []const css.Value,
    at: usize = 0,
    units: Units,
    depth: u32,

    /// The next value that is not white space.
    fn peek(m: *Math) ?css.Value {
        while (m.at < m.values.len) : (m.at += 1) {
            const v = m.values[m.at];
            if (v != .token or v.token.type != .whitespace) return v;
        }
        return null;
    }

    fn operator(m: *Math, marks: []const u8) ?u8 {
        const v = m.peek() orelse return null;
        if (v != .token or v.token.type != .delim or v.token.value.len != 1) return null;
        const c = v.token.value[0];
        if (std.mem.indexOfScalar(u8, marks, c) == null) return null;
        m.at += 1;
        return c;
    }

    fn sum(m: *Math) ?Quantity {
        var total = m.product() orelse return null;
        while (m.operator("+-")) |c| {
            const next = m.product() orelse return null;
            total = total.add(next, if (c == '+') 1 else -1) orelse return null;
        }
        return total;
    }

    fn product(m: *Math) ?Quantity {
        var total = m.term() orelse return null;
        while (m.operator("*/")) |c| {
            const next = m.term() orelse return null;
            if (c == '/') {
                const by = next.number orelse return null;
                if (next.angle) return null;
                total = total.scale(1 / by);
            } else if (next.number) |by| {
                // Only a plain number scales an angle.
                if (next.angle and (total.number == null or total.angle)) return null;
                total = total.scale(by);
                total.angle = total.angle or next.angle;
            } else {
                const by = total.number orelse return null;
                if (total.angle) return null;
                total = next.scale(by);
            }
        }
        return total;
    }

    fn term(m: *Math) ?Quantity {
        const v = m.peek() orelse return null;
        m.at += 1;
        return quantity(v, m.units, m.depth);
    }

    /// All of `values` as one expression.
    fn whole(values: []const css.Value, units: Units, depth: u32) ?Quantity {
        var m: Math = .{ .values = values, .units = units, .depth = depth };
        const out = m.sum() orelse return null;
        return if (m.peek() == null) out else null;
    }
};

fn quantity(v: css.Value, units: Units, depth: u32) ?Quantity {
    switch (v) {
        .token => |t| switch (t.type) {
            .number => return .{ .number = t.number },
            .percentage => return .{ .percent = t.number, .has_percent = true },
            .dimension => {
                const turns = [_]struct { []const u8, f64 }{ .{ "deg", 1 }, .{ "grad", 0.9 }, .{ "rad", 180.0 / std.math.pi }, .{ "turn", 360 } };
                for (turns) |u| {
                    if (std.ascii.eqlIgnoreCase(t.value, u[0])) return .{ .number = t.number * u[1], .angle = true };
                }
                const each = ems(t.value, units) orelse return null;
                return .{ .em = t.number * each, .has_em = true };
            },
            .ident => {
                // `pi`, `e`, `infinity` and the rest are numbers only inside a
                // math function (CSS Values 4 §10.7); the callers ask at depth 0.
                if (depth == 0) return null;
                if (std.ascii.eqlIgnoreCase(t.value, "pi")) return .{ .number = std.math.pi };
                if (std.ascii.eqlIgnoreCase(t.value, "e")) return .{ .number = std.math.e };
                if (std.ascii.eqlIgnoreCase(t.value, "nan")) return .{ .number = std.math.nan(f64) };
                if (std.ascii.eqlIgnoreCase(t.value, "infinity")) return .{ .number = std.math.inf(f64) };
                if (std.ascii.eqlIgnoreCase(t.value, "-infinity")) return .{ .number = -std.math.inf(f64) };
                return null;
            },
            else => return null,
        },
        .group => |g| {
            if (depth >= max_depth) return null;
            if (g.open == .open_paren or std.ascii.eqlIgnoreCase(g.name, "calc")) return Math.whole(g.values, units, depth + 1);
            return function(g, units, depth + 1);
        },
    }
}

const max_arguments = 8;

fn rounded(strategy: []const u8, a: f64, b: f64) f64 {
    if (b == 0 or std.math.isNan(a) or std.math.isNan(b) or std.math.isInf(a)) return std.math.nan(f64);
    if (std.math.isInf(b)) {
        // Which side of zero it falls on.
        if (std.ascii.eqlIgnoreCase(strategy, "up")) return if (a > 0) std.math.inf(f64) else if (a == 0) a else 0;
        if (std.ascii.eqlIgnoreCase(strategy, "down")) return if (a < 0) -std.math.inf(f64) else if (a == 0) a else 0;
        return 0;
    }
    const q = a / @abs(b);
    const n: f64 = if (std.ascii.eqlIgnoreCase(strategy, "up")) @ceil(q) else if (std.ascii.eqlIgnoreCase(strategy, "down")) @floor(q) else if (std.ascii.eqlIgnoreCase(strategy, "to-zero")) @trunc(q) else @floor(q + 0.5);
    return n * @abs(b);
}

fn function(g: *const css.Group, units: Units, depth: u32) ?Quantity {
    if (g.open != .function) return null;
    const names = [_][]const u8{ "min", "max", "clamp", "abs", "sign", "round", "mod", "rem", "sin", "cos", "tan", "asin", "acos", "atan", "atan2", "pow", "sqrt", "hypot", "log", "exp" };
    const which = for (names, 0..) |n, i| {
        if (std.ascii.eqlIgnoreCase(g.name, n)) break i;
    } else return null;
    const name = names[which];
    const is = struct {
        fn f(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.f;

    var strategy: []const u8 = "nearest";
    var strategy_set = false;
    var args: [max_arguments]Quantity = undefined;
    var count: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= g.values.len) : (i += 1) {
        if (i < g.values.len and !(g.values[i] == .token and g.values[i].token.type == .comma)) continue;
        const slice = g.values[start..i];
        start = i + 1;
        // `round()` may begin with how to round.
        if (is(name, "round") and count == 0 and !strategy_set) {
            var only: ?css.Value = null;
            var several = false;
            for (slice) |v| if (!(v == .token and v.token.type == .whitespace)) {
                several = several or only != null;
                only = v;
            };
            if (!several) if (only) |v| if (v == .token and v.token.type == .ident) {
                const options = [_][]const u8{ "nearest", "up", "down", "to-zero" };
                for (options) |o| if (std.ascii.eqlIgnoreCase(v.token.value, o)) {
                    strategy = o;
                    strategy_set = true;
                };
                if (strategy_set) continue;
            };
        }
        if (count == max_arguments) return null;
        args[count] = Math.whole(slice, units, depth) orelse return null;
        count += 1;
    }
    const a = args[0..count];
    if (count == 0) return null;
    const plain = struct {
        fn f(q: Quantity) ?f64 {
            return if (q.number != null and !q.angle) q.number else null;
        }
    }.f;
    // A number, or an angle taken as the radians it is.
    const radians = struct {
        fn f(q: Quantity) ?f64 {
            const n = q.number orelse return null;
            return if (q.angle) n * std.math.pi / 180.0 else n;
        }
    }.f;
    const plain_number: Quantity = .{ .number = 0 };

    if (is(name, "min") or is(name, "max") or is(name, "hypot")) {
        var best = a[0];
        var sum: f64 = 0;
        for (a) |q| {
            if (!a[0].comparable(q)) return null;
            const v = q.single().?;
            sum += v * v;
            if (is(name, "min") and v < best.single().?) best = q;
            if (is(name, "max") and v > best.single().?) best = q;
        }
        return if (is(name, "hypot")) a[0].with(@sqrt(sum)) else best;
    }
    if (is(name, "clamp")) {
        if (count != 3 or !a[0].comparable(a[1]) or !a[0].comparable(a[2])) return null;
        const capped = if (a[2].single().? < a[1].single().?) a[2] else a[1];
        return if (a[0].single().? > capped.single().?) a[0] else capped;
    }
    if (is(name, "abs") or is(name, "sign")) {
        if (count != 1) return null;
        const v = a[0].single() orelse return null;
        if (is(name, "abs")) return if (v < 0) a[0].scale(-1) else a[0];
        return .{ .number = if (std.math.isNan(v)) v else if (v > 0) 1 else if (v < 0) -1 else v };
    }
    if (is(name, "round") or is(name, "mod") or is(name, "rem")) {
        // `round(1.5)` rounds to a whole number; the others need two.
        if (count == 1 and is(name, "round") and plain(a[0]) != null) return plain_number.with(rounded(strategy, a[0].number.?, 1));
        if (count != 2 or !a[0].comparable(a[1])) return null;
        const x = a[0].single().?;
        const y = a[1].single().?;
        if (is(name, "round")) return a[0].with(rounded(strategy, x, y));
        if (y == 0 or std.math.isInf(x)) return a[0].with(std.math.nan(f64));
        if (std.math.isInf(y)) return a[0].with(if ((x < 0) == (y < 0) or is(name, "rem")) x else y);
        return a[0].with(if (is(name, "mod")) x - y * @floor(x / y) else x - y * @trunc(x / y));
    }
    if (is(name, "sin") or is(name, "cos") or is(name, "tan")) {
        if (count != 1) return null;
        const r = radians(a[0]) orelse return null;
        return .{ .number = if (is(name, "sin")) @sin(r) else if (is(name, "cos")) @cos(r) else @tan(r) };
    }
    if (is(name, "asin") or is(name, "acos") or is(name, "atan")) {
        if (count != 1) return null;
        const v = plain(a[0]) orelse return null;
        const r = if (is(name, "asin")) std.math.asin(v) else if (is(name, "acos")) std.math.acos(v) else std.math.atan(v);
        return .{ .number = r * 180.0 / std.math.pi, .angle = true };
    }
    if (is(name, "atan2")) {
        if (count != 2 or !a[0].comparable(a[1])) return null;
        return .{ .number = std.math.atan2(a[0].single().?, a[1].single().?) * 180.0 / std.math.pi, .angle = true };
    }
    // The rest take plain numbers.
    for (a) |q| if (plain(q) == null) return null;
    const x = a[0].number.?;
    if (is(name, "sqrt") or is(name, "exp")) {
        if (count != 1) return null;
        return .{ .number = if (is(name, "sqrt")) @sqrt(x) else @exp(x) };
    }
    if (is(name, "pow")) {
        if (count != 2) return null;
        return .{ .number = std.math.pow(f64, x, a[1].number.?) };
    }
    if (is(name, "log")) {
        if (count > 2) return null;
        return .{ .number = if (count == 2) @log(x) / @log(a[1].number.?) else @log(x) };
    }
    return null;
}

pub fn clamp(v: f64) f32 {
    if (std.math.isNan(v)) return 0;
    return @floatCast(std.math.clamp(v, -1000, 1000));
}

/// A length or percentage.
pub fn length(v: css.Value, units: Units) ?Length {
    const q = quantity(v, units, 0) orelse return null;
    if (q.number) |n| {
        // Only zero needs no unit, and only when written plainly.
        return if (n == 0 and v == .token and !q.angle) .{ .em = 0 } else null;
    }
    if (q.has_em and q.has_percent) return .{ .mixed = .{ .percent = clamp(q.percent), .em = clamp(q.em) } };
    return if (q.has_percent) .{ .percent = clamp(q.percent) } else .{ .em = clamp(q.em) };
}

/// A plain number, written out or calculated.
pub fn number(v: css.Value, units: Units) ?f64 {
    const q = quantity(v, units, 0) orelse return null;
    return if (q.angle) null else q.number;
}

/// An angle in degrees, or a plain number taken as degrees.
pub fn angle(v: css.Value) ?f64 {
    return (quantity(v, .{}, 0) orelse return null).number;
}

// ---------------------------------------------------------------- colour

/// A colour; null for what is not one. `currentcolor` is left to the caller.
pub fn color(v: css.Value) ?Color {
    return colorAt(v, 0);
}

/// Colours inside colours (mixes, relative colours) go this deep.
const color_depth = 8;

fn colorAt(v: css.Value, depth: u32) ?Color {
    if (depth > color_depth) return null;
    switch (v) {
        .group => |g| return colorFunctionAt(g, depth, false),
        .token => |t| {
            if (t.type == .hash) return hex(t.value);
            if (t.type != .ident or t.value.len > 32) return null;
            if (std.ascii.eqlIgnoreCase(t.value, "transparent")) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
            if (systemColor(t.value)) |sys| return sys;
            var buffer: [32]u8 = undefined;
            const name = std.ascii.lowerString(&buffer, t.value);
            const found = std.sort.binarySearch(@TypeOf(named[0]), &named, name, struct {
                fn order(key: []const u8, entry: @TypeOf(named[0])) std.math.Order {
                    return std.mem.order(u8, key, entry[0]);
                }
            }.order) orelse return null;
            const rgb = named[found][1];
            return .{ .r = @intCast(rgb >> 16), .g = @intCast(rgb >> 8 & 0xff), .b = @intCast(rgb & 0xff) };
        },
    }
}

fn hex(h: []const u8) ?Color {
    if (h.len != 3 and h.len != 4 and h.len != 6 and h.len != 8) return null;
    var out = [4]u8{ 0, 0, 0, 255 };
    const wide = h.len > 4;
    const count = if (wide) h.len / 2 else h.len;
    for (0..count) |i| {
        const digits = if (wide) h[i * 2 ..][0..2] else h[i..][0..1];
        var x: u8 = 0;
        for (digits) |c| x = x * 16 + (std.fmt.charToDigit(c, 16) catch return null);
        out[i] = if (wide) x else x * 17;
    }
    return .{ .r = out[0], .g = out[1], .b = out[2], .a = out[3] };
}

const Channel = struct {
    value: f64,
    percent: bool,

    /// The number it is, with 100% standing for `whole`.
    fn of(c: Channel, whole: f64) f64 {
        return if (c.percent) c.value / 100 * whole else c.value;
    }
};

/// Three channels and an optional alpha. `hue` says which one is an angle.
/// The old syntax has commas, no `none`, and for `hsl` percentages; the new has
/// spaces and a slash before the alpha. The two do not mix (Color 4 §4).
fn channels(g: *const css.Group, hue: ?usize, legacy_allowed: bool) ?[4]Channel {
    var out = [4]Channel{ .{ .value = 0, .percent = false }, .{ .value = 0, .percent = false }, .{ .value = 0, .percent = false }, .{ .value = 100, .percent = true } };
    var legacy = false;
    for (g.values) |v| if (v == .token and v.token.type == .comma) {
        legacy = true;
    };
    if (legacy and !legacy_allowed) return null;
    var n: usize = 0;
    var slash = false;
    // After a value, what may come next.
    var expect_value = true;
    var percents: u8 = 0;
    var numbers: u8 = 0;
    for (g.values) |v| {
        if (v == .token) {
            const t = v.token;
            if (t.type == .whitespace) continue;
            if (t.type == .comma) {
                if (expect_value or n == 4) return null;
                expect_value = true;
                continue;
            }
            if (t.type == .delim and std.mem.eql(u8, t.value, "/")) {
                if (legacy or n != 3 or expect_value or slash) return null;
                slash = true;
                expect_value = true;
                continue;
            }
        }
        // In the old syntax every value follows a comma.
        if (legacy and !expect_value) return null;
        if (n == 4 or (n == 3 and !legacy and !slash)) return null;
        if (v == .token and v.token.type == .ident and std.ascii.eqlIgnoreCase(v.token.value, "none")) {
            if (legacy) return null;
            if (n == 3) out[3] = .{ .value = 0, .percent = false };
        } else {
            const q = quantity(v, .{}, 0) orelse return null;
            // Only a hue is an angle.
            if (q.angle and (hue == null or hue.? != n)) return null;
            if (q.number) |value| {
                out[n] = .{ .value = value, .percent = false };
                if (n < 3) numbers += 1;
            } else if (q.has_percent and !q.has_em) {
                out[n] = .{ .value = q.percent, .percent = true };
                if (n < 3) percents += 1;
            } else return null;
        }
        if (hue != null and hue.? == n and out[n].percent) return null;
        n += 1;
        expect_value = false;
    }
    if (n < 3 or expect_value) return null;
    if (legacy) {
        // `rgb()` takes three numbers or three percentages; `hsl()` two percentages.
        if (hue == null and numbers != 0 and percents != 0) return null;
        if (hue != null and (out[1].percent == false or out[2].percent == false)) return null;
    }
    return out;
}

fn byte(x: f64) u8 {
    if (std.math.isNan(x)) return 0;
    return @intFromFloat(std.math.clamp(@round(x), 0, 255));
}

fn fromUnit(rgb: [3]f64, alpha: f64) Color {
    return .{ .r = byte(rgb[0] * 255), .g = byte(rgb[1] * 255), .b = byte(rgb[2] * 255), .a = byte(alpha * 255) };
}

fn finite(x: f64) f64 {
    return if (std.math.isFinite(x)) x else 0;
}

/// CSS Color 4 §7.1.
fn hslToRgb(hue: f64, saturation: f64, lightness: f64) [3]f64 {
    var out: [3]f64 = undefined;
    for (&out, [_]f64{ 0, 8, 4 }) |*c, n| {
        const k = @mod(n + hue / 30, 12);
        const a = saturation * @min(lightness, 1 - lightness);
        c.* = lightness - a * @max(-1, @min(k - 3, 9 - k, 1));
    }
    return out;
}

const Matrix = [3][3]f64;

fn multiply(m: Matrix, v: [3]f64) [3]f64 {
    var out: [3]f64 = undefined;
    for (&out, m) |*x, row| x.* = row[0] * v[0] + row[1] * v[1] + row[2] * v[2];
    return out;
}

// The matrices of the sample code in CSS Color 4 §18.
const d50 = [3]f64{ 0.3457 / 0.3585, 1.0, (1.0 - 0.3457 - 0.3585) / 0.3585 };
const d50_to_d65: Matrix = .{
    .{ 0.955473421488075, -0.02309845494876471, 0.06325924320057072 },
    .{ -0.0283697093338637, 1.0099953980813041, 0.021041441191917323 },
    .{ 0.012314014864481998, -0.020507649298898964, 1.330365926242124 },
};
const xyz_to_linear: Matrix = .{
    .{ 12831.0 / 3959.0, -329.0 / 214.0, -1974.0 / 3959.0 },
    .{ -851781.0 / 878810.0, 1648619.0 / 878810.0, 36519.0 / 878810.0 },
    .{ 705.0 / 12673.0, -2585.0 / 12673.0, 705.0 / 667.0 },
};
const lms_to_xyz: Matrix = .{
    .{ 1.2268798758459243, -0.5578149944602171, 0.2813910456659647 },
    .{ -0.0405757452148008, 1.1122868032803170, -0.0717110580655164 },
    .{ -0.0763729366746601, -0.4214933324022432, 1.5869240198367816 },
};
const oklab_to_lms: Matrix = .{
    .{ 1.0, 0.3963377773761749, 0.2158037573099136 },
    .{ 1.0, -0.1055613458156586, -0.0638541728258133 },
    .{ 1.0, -0.0894841775298119, -1.2914855480194092 },
};

/// Gamma encoded sRGB. Colours outside its gamut are clipped, not mapped.
fn fromXyz(xyz: [3]f64, alpha: f64) Color {
    var rgb = multiply(xyz_to_linear, xyz);
    for (&rgb) |*c| {
        const magnitude = @abs(finite(c.*));
        const encoded = if (magnitude > 0.0031308) 1.055 * std.math.pow(f64, magnitude, 1.0 / 2.4) - 0.055 else 12.92 * magnitude;
        c.* = if (c.* < 0) -encoded else encoded;
    }
    return fromUnit(rgb, alpha);
}

fn fromLab(lab: [3]f64, alpha: f64) Color {
    const kappa = 24389.0 / 27.0;
    const epsilon = 216.0 / 24389.0;
    const f1 = lab[0] / 116 + 16.0 / 116.0;
    const f0 = f1 + lab[1] / 500;
    const f2 = f1 - lab[2] / 200;
    const x = if (f0 * f0 * f0 > epsilon) f0 * f0 * f0 else (lab[0] / 116 + lab[1] / 500) * (116.0 / kappa);
    const y = if (lab[0] > kappa * epsilon) std.math.pow(f64, (lab[0] + 16) / 116, 3) else lab[0] / kappa;
    const z = if (f2 * f2 * f2 > epsilon) f2 * f2 * f2 else (lab[0] / 116 - lab[2] / 200) * (116.0 / kappa);
    return fromXyz(multiply(d50_to_d65, .{ x * d50[0], y * d50[1], z * d50[2] }), alpha);
}

fn fromOklab(lab: [3]f64, alpha: f64) Color {
    var lms = multiply(oklab_to_lms, lab);
    for (&lms) |*c| c.* = c.* * c.* * c.*;
    return fromXyz(multiply(lms_to_xyz, lms), alpha);
}

fn colorFunctionAt(g: *const css.Group, depth: u32, from_origin: bool) ?Color {
    if (g.open != .function) return null;
    var first: usize = 0;
    while (first < g.values.len and g.values[first] == .token and g.values[first].token.type == .whitespace) first += 1;
    const relative_form = !from_origin and first < g.values.len and isIdent(g.values[first], "from");
    if (std.ascii.eqlIgnoreCase(g.name, "color-mix")) return colorMix(g, depth);
    if (std.ascii.eqlIgnoreCase(g.name, "light-dark")) return lightDark(g, depth);
    if (std.ascii.eqlIgnoreCase(g.name, "alpha")) return alphaOf(g, depth);
    if (std.ascii.eqlIgnoreCase(g.name, "contrast-color")) return contrastColor(g, depth);
    if (std.ascii.eqlIgnoreCase(g.name, "color")) return if (relative_form) relativeColor(g, .srgb, true, depth) else colorSpaceFunction(g);
    const Kind = enum { rgb, rgba, hsl, hsla, hwb, lab, lch, oklab, oklch };
    const kind: Kind = for (std.enums.values(Kind)) |k| {
        if (std.ascii.eqlIgnoreCase(g.name, @tagName(k))) break k;
    } else return null;
    if (relative_form) return relativeColor(g, switch (kind) {
        .rgb, .rgba => .srgb,
        .hsl, .hsla => .hsl,
        .hwb => .hwb,
        .lab => .lab,
        .lch => .lch,
        .oklab => .oklab,
        .oklch => .oklch,
    }, false, depth);
    const c = channels(g, switch (kind) {
        .hsl, .hsla, .hwb => 0,
        .lch, .oklch => 2,
        else => null,
    }, kind == .rgb or kind == .rgba or kind == .hsl or kind == .hsla) orelse return null;
    const alpha = std.math.clamp(finite(c[3].of(1)), 0, 1);
    switch (kind) {
        .rgb, .rgba => return fromUnit(.{ c[0].of(255) / 255, c[1].of(255) / 255, c[2].of(255) / 255 }, alpha),
        .hsl, .hsla => return fromUnit(hslToRgb(finite(c[0].value), std.math.clamp(finite(c[1].value) / 100, 0, 1), std.math.clamp(finite(c[2].value) / 100, 0, 1)), alpha),
        .hwb => {
            const white = std.math.clamp(finite(c[1].value) / 100, 0, 1);
            const black = std.math.clamp(finite(c[2].value) / 100, 0, 1);
            if (white + black >= 1) {
                const grey = white / (white + black);
                return fromUnit(.{ grey, grey, grey }, alpha);
            }
            var rgb = hslToRgb(finite(c[0].value), 1, 0.5);
            for (&rgb) |*x| x.* = x.* * (1 - white - black) + white;
            return fromUnit(rgb, alpha);
        },
        .lab => return fromLab(.{ std.math.clamp(finite(c[0].of(100)), 0, 100), finite(c[1].of(125)), finite(c[2].of(125)) }, alpha),
        .oklab => return fromOklab(.{ std.math.clamp(finite(c[0].of(1)), 0, 1), finite(c[1].of(0.4)), finite(c[2].of(0.4)) }, alpha),
        .lch, .oklch => {
            const ok = kind == .oklch;
            const whole: f64 = if (ok) 1 else 100;
            const light = std.math.clamp(finite(c[0].of(whole)), 0, whole);
            const chroma = @max(0, finite(c[1].of(if (ok) 0.4 else 150)));
            const turn = finite(c[2].value) * std.math.pi / 180.0;
            const lab = [3]f64{ light, chroma * @cos(turn), chroma * @sin(turn) };
            return if (ok) fromOklab(lab, alpha) else fromLab(lab, alpha);
        },
    }
}

// ------------------------------------------------- colour spaces and mixing

const Space = enum { srgb, srgb_linear, display_p3, a98_rgb, prophoto_rgb, rec2020, xyz, xyz_d50, xyz_d65, lab, lch, oklab, oklch, hsl, hwb };

const space_names = [_]struct { []const u8, Space }{
    .{ "srgb", .srgb },                 .{ "srgb-linear", .srgb_linear }, .{ "display-p3", .display_p3 }, .{ "a98-rgb", .a98_rgb },
    .{ "prophoto-rgb", .prophoto_rgb }, .{ "rec2020", .rec2020 },         .{ "xyz", .xyz },               .{ "xyz-d50", .xyz_d50 },
    .{ "xyz-d65", .xyz_d65 },           .{ "lab", .lab },                 .{ "lch", .lch },               .{ "oklab", .oklab },
    .{ "oklch", .oklch },               .{ "hsl", .hsl },                 .{ "hwb", .hwb },
};

fn spaceNamed(name: []const u8) ?Space {
    for (space_names) |s| if (std.ascii.eqlIgnoreCase(name, s[0])) return s[1];
    return null;
}

fn inverse(m: Matrix) Matrix {
    const a = m[0][0];
    const b = m[0][1];
    const c = m[0][2];
    const d = m[1][0];
    const e = m[1][1];
    const f = m[1][2];
    const g = m[2][0];
    const h = m[2][1];
    const i = m[2][2];
    const det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g);
    return .{
        .{ (e * i - f * h) / det, (c * h - b * i) / det, (b * f - c * e) / det },
        .{ (f * g - d * i) / det, (a * i - c * g) / det, (c * d - a * f) / det },
        .{ (d * h - e * g) / det, (b * g - a * h) / det, (a * e - b * d) / det },
    };
}

fn product(a: Matrix, b: Matrix) Matrix {
    var out: Matrix = undefined;
    for (0..3) |i| for (0..3) |j| {
        out[i][j] = a[i][0] * b[0][j] + a[i][1] * b[1][j] + a[i][2] * b[2][j];
    };
    return out;
}

// Linear light to XYZ with a D65 white, from CSS Color 4 §10.
const srgb_to_xyz: Matrix = .{
    .{ 0.41239079926595934, 0.357584339383878, 0.1804807884018343 },
    .{ 0.21263900587151027, 0.715168678767756, 0.07219231536073371 },
    .{ 0.01933081871559182, 0.11919477979462598, 0.9505321522496607 },
};
const p3_to_xyz: Matrix = .{
    .{ 0.4865709486482162, 0.26566769316909306, 0.1982172852343625 },
    .{ 0.2289745640697488, 0.6917385218365064, 0.079286914093745 },
    .{ 0.0, 0.04511338185890264, 1.043944368900976 },
};
const a98_to_xyz: Matrix = .{
    .{ 0.5766690429101305, 0.1855582379065463, 0.1882286462349947 },
    .{ 0.29734497525053605, 0.6273635662554661, 0.0752914584939978 },
    .{ 0.02703136138641234, 0.07068885253582723, 0.9913375368376388 },
};
const rec2020_to_xyz: Matrix = .{
    .{ 0.6369580483012914, 0.14461690358620832, 0.1688809751641721 },
    .{ 0.2627002120112671, 0.6779980715188708, 0.05930171646986196 },
    .{ 0.0, 0.028072693049087428, 1.0609850577107909 },
};
// With a D50 white, to be adapted.
const prophoto_to_xyz_d50: Matrix = .{
    .{ 0.7977604896723027, 0.13518583717574031, 0.0313493495815248 },
    .{ 0.2880711282292934, 0.7118432178101014, 0.00008565396060525902 },
    .{ 0.0, 0.0, 0.8251046025104601 },
};
const d65_to_d50: Matrix = inverse(d50_to_d65);
const xyz_to_oklms: Matrix = .{
    .{ 0.8190224379967030, 0.3619062600528904, -0.1288737815209879 },
    .{ 0.0329836539323885, 0.9292868615863434, 0.0361446663506424 },
    .{ 0.0481771893596242, 0.2642395317527308, 0.6335478284694309 },
};
const lms_to_oklab: Matrix = .{
    .{ 0.2104542683093140, 0.7936177747023054, -0.0040720430116193 },
    .{ 1.9779985324311684, -2.4285922420485799, 0.4505937096174110 },
    .{ 0.0259040424655478, 0.7827717124575296, -0.8086757549230774 },
};

fn rgbMatrix(space: Space) Matrix {
    return switch (space) {
        .display_p3 => p3_to_xyz,
        .a98_rgb => a98_to_xyz,
        .rec2020 => rec2020_to_xyz,
        .prophoto_rgb => product(d50_to_d65, prophoto_to_xyz_d50),
        else => srgb_to_xyz,
    };
}

fn decode(space: Space, v: f64) f64 {
    const m = @abs(v);
    const out: f64 = switch (space) {
        .srgb, .display_p3 => if (m <= 0.04045) m / 12.92 else std.math.pow(f64, (m + 0.055) / 1.055, 2.4),
        .a98_rgb => std.math.pow(f64, m, 563.0 / 256.0),
        .prophoto_rgb => if (m <= 16.0 / 512.0) m / 16 else std.math.pow(f64, m, 1.8),
        .rec2020 => if (m < 0.018053968510807 * 4.5) m / 4.5 else std.math.pow(f64, (m + 0.09929682680944) / 1.09929682680944, 1.0 / 0.45),
        else => m,
    };
    return if (v < 0) -out else out;
}

fn encode(space: Space, v: f64) f64 {
    const m = @abs(v);
    const out: f64 = switch (space) {
        .srgb, .display_p3 => if (m > 0.0031308) 1.055 * std.math.pow(f64, m, 1.0 / 2.4) - 0.055 else 12.92 * m,
        .a98_rgb => std.math.pow(f64, m, 256.0 / 563.0),
        .prophoto_rgb => if (m >= 1.0 / 512.0) std.math.pow(f64, m, 1.0 / 1.8) else 16 * m,
        .rec2020 => if (m >= 0.018053968510807) 1.09929682680944 * std.math.pow(f64, m, 0.45) - 0.09929682680944 else 4.5 * m,
        else => m,
    };
    return if (v < 0) -out else out;
}

fn isRgb(space: Space) bool {
    return switch (space) {
        .srgb, .srgb_linear, .display_p3, .a98_rgb, .prophoto_rgb, .rec2020 => true,
        else => false,
    };
}

fn labToXyz(lab: [3]f64) [3]f64 {
    const kappa = 24389.0 / 27.0;
    const epsilon = 216.0 / 24389.0;
    const f1 = (lab[0] + 16) / 116;
    const f0 = f1 + lab[1] / 500;
    const f2 = f1 - lab[2] / 200;
    const x = if (f0 * f0 * f0 > epsilon) f0 * f0 * f0 else (116 * f0 - 16) / kappa;
    const y = if (lab[0] > kappa * epsilon) f1 * f1 * f1 else lab[0] / kappa;
    const z = if (f2 * f2 * f2 > epsilon) f2 * f2 * f2 else (116 * f2 - 16) / kappa;
    return multiply(d50_to_d65, .{ x * d50[0], y * d50[1], z * d50[2] });
}

fn xyzToLab(xyz: [3]f64) [3]f64 {
    const kappa = 24389.0 / 27.0;
    const epsilon = 216.0 / 24389.0;
    const d = multiply(d65_to_d50, xyz);
    var f: [3]f64 = undefined;
    for (&f, d, d50) |*o, v, white| {
        const t = v / white;
        o.* = if (t > epsilon) std.math.cbrt(t) else (kappa * t + 16) / 116;
    }
    return .{ 116 * f[1] - 16, 500 * (f[0] - f[1]), 200 * (f[1] - f[2]) };
}

fn oklabToXyz(lab: [3]f64) [3]f64 {
    var lms = multiply(oklab_to_lms, lab);
    for (&lms) |*c| c.* = c.* * c.* * c.*;
    return multiply(lms_to_xyz, lms);
}

fn xyzToOklab(xyz: [3]f64) [3]f64 {
    var lms = multiply(xyz_to_oklms, xyz);
    for (&lms) |*c| c.* = std.math.cbrt(c.*);
    return multiply(lms_to_oklab, lms);
}

fn polar(lab: [3]f64, powerless: f64) [3]f64 {
    const chroma = @sqrt(lab[1] * lab[1] + lab[2] * lab[2]);
    const hue = if (chroma < powerless) std.math.nan(f64) else @mod(std.math.atan2(lab[2], lab[1]) * 180.0 / std.math.pi, 360);
    return .{ lab[0], chroma, hue };
}

fn cartesian(lch: [3]f64) [3]f64 {
    const h = (if (std.math.isNan(lch[2])) 0 else lch[2]) * std.math.pi / 180.0;
    return .{ lch[0], lch[1] * @cos(h), lch[1] * @sin(h) };
}

fn hslOf(rgb: [3]f64) [3]f64 {
    const hi = @max(rgb[0], rgb[1], rgb[2]);
    const lo = @min(rgb[0], rgb[1], rgb[2]);
    const l = (hi + lo) / 2;
    const d = hi - lo;
    var h: f64 = std.math.nan(f64);
    var s: f64 = 0;
    if (d > 1e-9) {
        const denominator = 1 - @abs(2 * l - 1);
        s = if (denominator < 1e-12) 0 else d / denominator;
        h = if (hi == rgb[0]) (rgb[1] - rgb[2]) / d + (if (rgb[1] < rgb[2]) @as(f64, 6) else 0) else if (hi == rgb[1]) (rgb[2] - rgb[0]) / d + 2 else (rgb[0] - rgb[1]) / d + 4;
        h *= 60;
    }
    return .{ h, s * 100, l * 100 };
}

/// The coordinates of `xyz` (D65) in `space`; a hue that means nothing is NaN.
fn fromXyzIn(space: Space, xyz: [3]f64) [3]f64 {
    switch (space) {
        .xyz, .xyz_d65 => return xyz,
        .xyz_d50 => return multiply(d65_to_d50, xyz),
        .lab => return xyzToLab(xyz),
        .lch => return polar(xyzToLab(xyz), 0.0015 * 150),
        .oklab => return xyzToOklab(xyz),
        .oklch => return polar(xyzToOklab(xyz), 4e-6),
        .hsl, .hwb => {
            var rgb = multiply(inverse(srgb_to_xyz), xyz);
            for (&rgb) |*c| c.* = encode(.srgb, c.*);
            const hsl = hslOf(rgb);
            if (space == .hsl) return hsl;
            const white = @min(rgb[0], rgb[1], rgb[2]) * 100;
            const black = (1 - @max(rgb[0], rgb[1], rgb[2])) * 100;
            return .{ if (white + black >= 100 - 1e-6) std.math.nan(f64) else hsl[0], white, black };
        },
        else => {
            var rgb = multiply(inverse(rgbMatrix(space)), xyz);
            for (&rgb) |*c| c.* = encode(space, c.*);
            return rgb;
        },
    }
}

/// The XYZ (D65) of coordinates in `space`.
fn toXyzFrom(space: Space, c: [3]f64) [3]f64 {
    const clean = [3]f64{ finite(c[0]), finite(c[1]), finite(c[2]) };
    switch (space) {
        .xyz, .xyz_d65 => return clean,
        .xyz_d50 => return multiply(d50_to_d65, clean),
        .lab => return labToXyz(clean),
        .lch => return labToXyz(cartesian(clean)),
        .oklab => return oklabToXyz(clean),
        .oklch => return oklabToXyz(cartesian(clean)),
        .hsl => return multiply(srgb_to_xyz, linearOf(hslToRgb(clean[0], clean[1] / 100, clean[2] / 100))),
        .hwb => {
            const white = clean[1] / 100;
            const black = clean[2] / 100;
            var rgb: [3]f64 = undefined;
            if (white + black >= 1) {
                rgb = @splat(white / (white + black));
            } else {
                rgb = hslToRgb(clean[0], 1, 0.5);
                for (&rgb) |*x| x.* = x.* * (1 - white - black) + white;
            }
            return multiply(srgb_to_xyz, linearOf(rgb));
        },
        else => {
            var rgb = clean;
            for (&rgb) |*x| x.* = decode(space, x.*);
            return multiply(rgbMatrix(space), rgb);
        },
    }
}

fn linearOf(rgb: [3]f64) [3]f64 {
    var out = rgb;
    for (&out) |*c| c.* = decode(.srgb, c.*);
    return out;
}

fn coordinates(c: Color, space: Space) [3]f64 {
    const rgb = [3]f64{ @as(f64, @floatFromInt(c.r)) / 255, @as(f64, @floatFromInt(c.g)) / 255, @as(f64, @floatFromInt(c.b)) / 255 };
    if (space == .srgb) return rgb;
    if (space == .hsl) return hslOf(rgb);
    return fromXyzIn(space, multiply(srgb_to_xyz, linearOf(rgb)));
}

fn colorIn(space: Space, c: [3]f64, alpha: f64) Color {
    if (space == .srgb) return fromUnit(.{ finite(c[0]), finite(c[1]), finite(c[2]) }, alpha);
    return fromXyz(toXyzFrom(space, c), alpha);
}

const HueMethod = enum { shorter, longer, increasing, decreasing };

fn hueIndex(space: Space) ?usize {
    return switch (space) {
        .hsl, .hwb => 0,
        .lch, .oklch => 2,
        else => null,
    };
}

/// Premultiplied interpolation of two colours, `pa` and `pb` of the way.
fn interpolate(space: Space, method: HueMethod, a: Color, pa: f64, b: Color, pb: f64, alpha_scale: f64) Color {
    var ca = coordinates(a, space);
    var cb = coordinates(b, space);
    const aa = @as(f64, @floatFromInt(a.a)) / 255;
    const ab = @as(f64, @floatFromInt(b.a)) / 255;
    // A missing channel takes the other colour's.
    for (&ca, &cb) |*x, *y| {
        if (std.math.isNan(x.*) and !std.math.isNan(y.*)) x.* = y.*;
        if (std.math.isNan(y.*) and !std.math.isNan(x.*)) y.* = x.*;
    }
    const alpha = aa * pa + ab * pb;
    const hue = hueIndex(space);
    if (hue) |h| if (!std.math.isNan(ca[h])) {
        var x = @mod(ca[h], 360);
        var y = @mod(cb[h], 360);
        const d = y - x;
        switch (method) {
            .shorter => if (d > 180) {
                x += 360;
            } else if (d < -180) {
                y += 360;
            },
            .longer => if (d > 0 and d < 180) {
                x += 360;
            } else if (d > -180 and d <= 0) {
                y += 360;
            },
            .increasing => if (y < x) {
                y += 360;
            },
            .decreasing => if (x < y) {
                x += 360;
            },
        }
        ca[h] = x;
        cb[h] = y;
    };
    var out: [3]f64 = undefined;
    for (0..3) |i| {
        if (hue != null and hue.? == i) {
            out[i] = ca[i] * pa + cb[i] * pb;
        } else {
            const sum = finite(ca[i]) * aa * pa + finite(cb[i]) * ab * pb;
            out[i] = if (alpha == 0) 0 else sum / alpha;
        }
    }
    return colorIn(space, out, alpha * alpha_scale);
}

/// The values of a function's argument list with white space dropped, up to
/// `buffer.len` of them.
fn nonBlank(values_: []const css.Value, buffer: []css.Value) ?[]const css.Value {
    var n: usize = 0;
    for (values_) |v| {
        if (v == .token and v.token.type == .whitespace) continue;
        if (n == buffer.len) return null;
        buffer[n] = v;
        n += 1;
    }
    return buffer[0..n];
}

fn isIdent(v: css.Value, name: []const u8) bool {
    return v == .token and v.token.type == .ident and std.ascii.eqlIgnoreCase(v.token.value, name);
}

fn isComma(v: css.Value) bool {
    return v == .token and v.token.type == .comma;
}

/// `color-mix(in <space> [<hue> hue], <colour> [<%>], <colour> [<%>])`.
fn colorMix(g: *const css.Group, depth: u32) ?Color {
    var starts: [3]usize = undefined;
    var ends: [3]usize = undefined;
    var n: usize = 0;
    var from: usize = 0;
    for (g.values, 0..) |v, i| {
        if (!isComma(v)) continue;
        if (n == 2) return null;
        starts[n] = from;
        ends[n] = i;
        n += 1;
        from = i + 1;
    }
    if (n != 2) return null;
    starts[2] = from;
    ends[2] = g.values.len;

    var buffer: [4]css.Value = undefined;
    const head = nonBlank(g.values[starts[0]..ends[0]], &buffer) orelse return null;
    if (head.len != 2 and head.len != 4) return null;
    if (!isIdent(head[0], "in") or head[1] != .token or head[1].token.type != .ident) return null;
    const space = spaceNamed(head[1].token.value) orelse return null;
    var method: HueMethod = .shorter;
    if (head.len == 4) {
        if (hueIndex(space) == null or !isIdent(head[3], "hue") or head[2] != .token or head[2].token.type != .ident) return null;
        method = std.meta.stringToEnum(HueMethod, head[2].token.value) orelse return null;
    }

    var colors: [2]Color = undefined;
    var percents: [2]?f64 = .{ null, null };
    for (0..2) |k| {
        var item: [3]css.Value = undefined;
        const parts = nonBlank(g.values[starts[k + 1]..ends[k + 1]], &item) orelse return null;
        if (parts.len == 0 or parts.len > 2) return null;
        var found = false;
        for (parts) |p| {
            if (p == .token and p.token.type == .percentage) {
                if (percents[k] != null or p.token.number < 0 or p.token.number > 100) return null;
                percents[k] = p.token.number;
            } else {
                if (found) return null;
                found = true;
                colors[k] = colorAt(p, depth + 1) orelse return null;
            }
        }
        if (!found) return null;
    }
    var p1: f64 = undefined;
    var p2: f64 = undefined;
    if (percents[0] == null and percents[1] == null) {
        p1 = 50;
        p2 = 50;
    } else if (percents[0] == null) {
        p2 = percents[1].?;
        p1 = 100 - p2;
    } else if (percents[1] == null) {
        p1 = percents[0].?;
        p2 = 100 - p1;
    } else {
        p1 = percents[0].?;
        p2 = percents[1].?;
    }
    const sum = p1 + p2;
    if (sum <= 0) return null;
    return interpolate(space, method, colors[0], p1 / sum, colors[1], p2 / sum, if (sum < 100) sum / 100 else 1);
}

/// A colour component of `color()`: a number, or a percentage of 1.
fn component(v: css.Value) ?f64 {
    if (isIdent(v, "none")) return 0;
    const q = quantity(v, .{}, 0) orelse return null;
    if (q.angle) return null;
    if (q.number) |x| return x;
    if (q.has_percent and !q.has_em) return q.percent / 100;
    return null;
}

/// `color(<space> c1 c2 c3 [/ alpha])`.
fn colorSpaceFunction(g: *const css.Group) ?Color {
    var buffer: [6]css.Value = undefined;
    const parts = nonBlank(g.values, &buffer) orelse return null;
    if (parts.len != 4 and parts.len != 6) return null;
    if (parts[0] != .token or parts[0].token.type != .ident) return null;
    const space = spaceNamed(parts[0].token.value) orelse return null;
    if (!isRgb(space) and space != .xyz and space != .xyz_d50 and space != .xyz_d65) return null;
    var c: [3]f64 = undefined;
    for (&c, parts[1..4]) |*o, p| o.* = component(p) orelse return null;
    var alpha: f64 = 1;
    if (parts.len == 6) {
        const slash = parts[4] == .token and parts[4].token.type == .delim and std.mem.eql(u8, parts[4].token.value, "/");
        if (!slash) return null;
        alpha = std.math.clamp(finite(component(parts[5]) orelse return null), 0, 1);
    }
    return fromXyz(toXyzFrom(space, c), alpha);
}

fn numberToken(x: f64) css.Value {
    return .{ .token = .{ .type = .number, .start = 0, .end = 0, .number = x, .integer = @floor(x) == x and @abs(x) < 1e9 } };
}

/// `v` with the names of channels written as numbers, even inside functions.
fn substitute(a: std.mem.Allocator, v: css.Value, names: []const []const u8, numbers: []const f64) ?css.Value {
    switch (v) {
        .token => |t| {
            if (t.type == .ident) for (names, numbers) |name, x| {
                if (std.ascii.eqlIgnoreCase(t.value, name)) return numberToken(x);
            };
            return v;
        },
        .group => |g| {
            const out = a.alloc(css.Value, g.values.len) catch return null;
            for (g.values, out) |item, *o| o.* = substitute(a, item, names, numbers) orelse return null;
            const copy = a.create(css.Group) catch return null;
            copy.* = .{ .open = g.open, .name = g.name, .values = out };
            return .{ .group = copy };
        },
    }
}

/// `rgb(from <colour> r g b / alpha)` and the others: the origin colour's
/// channels stand for their names (Color 5 §4).
fn relativeColor(g: *const css.Group, space: Space, is_color: bool, depth: u32) ?Color {
    var at: usize = 0;
    while (at < g.values.len and g.values[at] == .token and g.values[at].token.type == .whitespace) at += 1;
    at += 1; // `from`
    while (at < g.values.len and g.values[at] == .token and g.values[at].token.type == .whitespace) at += 1;
    if (at >= g.values.len) return null;
    const origin = colorAt(g.values[at], depth + 1) orelse return null;
    at += 1;
    var target = space;
    var kept: ?css.Value = null;
    if (is_color) {
        while (at < g.values.len and g.values[at] == .token and g.values[at].token.type == .whitespace) at += 1;
        if (at >= g.values.len or g.values[at] != .token or g.values[at].token.type != .ident) return null;
        target = spaceNamed(g.values[at].token.value) orelse return null;
        if (!isRgb(target) and target != .xyz and target != .xyz_d50 and target != .xyz_d65) return null;
        kept = g.values[at];
        at += 1;
    }
    var names: [4][]const u8 = undefined;
    var numbers: [4]f64 = undefined;
    var c = coordinates(origin, target);
    for (&c) |*x| x.* = finite(x.*);
    if (!is_color and target == .srgb) for (&c) |*x| {
        x.* *= 255;
    };
    names = switch (target) {
        .hsl => .{ "h", "s", "l", "alpha" },
        .hwb => .{ "h", "w", "b", "alpha" },
        .lab, .oklab => .{ "l", "a", "b", "alpha" },
        .lch, .oklch => .{ "l", "c", "h", "alpha" },
        .xyz, .xyz_d50, .xyz_d65 => .{ "x", "y", "z", "alpha" },
        else => .{ "r", "g", "b", "alpha" },
    };
    numbers = .{ c[0], c[1], c[2], @as(f64, @floatFromInt(origin.a)) / 255 };

    var storage: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const a = fixed.allocator();
    var list: std.ArrayList(css.Value) = .empty;
    if (kept) |k| list.append(a, k) catch return null;
    for (g.values[at..]) |v| list.append(a, substitute(a, v, &names, &numbers) orelse return null) catch return null;
    const group: css.Group = .{ .open = .function, .name = g.name, .values = list.items };
    return colorFunctionAt(&group, depth + 1, true);
}

/// `alpha(from <colour> [/ <alpha>])`: the colour with another opacity.
fn alphaOf(g: *const css.Group, depth: u32) ?Color {
    var buffer: [64]css.Value = undefined;
    const parts = nonBlank(g.values, &buffer) orelse return null;
    if (parts.len < 2 or !isIdent(parts[0], "from")) return null;
    var out = colorAt(parts[1], depth + 1) orelse return null;
    if (parts.len == 2) return out;
    const slash = parts[2] == .token and parts[2].token.type == .delim and std.mem.eql(u8, parts[2].token.value, "/");
    if (!slash or parts.len != 4) return null;
    var storage: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const names = [_][]const u8{"alpha"};
    const numbers = [_]f64{@as(f64, @floatFromInt(out.a)) / 255};
    const given = substitute(fixed.allocator(), parts[3], &names, &numbers) orelse return null;
    out.a = byte(std.math.clamp(finite(component(given) orelse return null), 0, 1) * 255);
    return out;
}

fn luminance(c: Color) f64 {
    const rgb = [3]f64{ @as(f64, @floatFromInt(c.r)) / 255, @as(f64, @floatFromInt(c.g)) / 255, @as(f64, @floatFromInt(c.b)) / 255 };
    const lin = linearOf(rgb);
    return 0.2126 * lin[0] + 0.7152 * lin[1] + 0.0722 * lin[2];
}

/// `contrast-color(<colour>)`: white or black, whichever reads better on it.
fn contrastColor(g: *const css.Group, depth: u32) ?Color {
    var buffer: [2]css.Value = undefined;
    const parts = nonBlank(g.values, &buffer) orelse return null;
    if (parts.len != 1) return null;
    const c = colorAt(parts[0], depth + 1) orelse return null;
    const l = luminance(c);
    const white = 1.05 / (l + 0.05);
    const black = (l + 0.05) / 0.05;
    return if (white > black) .{ .r = 255, .g = 255, .b = 255 } else .{ .r = 0, .g = 0, .b = 0 };
}

/// `light-dark(<light>, <dark>)`: pages are shown in the light scheme.
fn lightDark(g: *const css.Group, depth: u32) ?Color {
    var comma: ?usize = null;
    for (g.values, 0..) |v, i| if (isComma(v)) {
        if (comma != null) return null;
        comma = i;
    };
    const at = comma orelse return null;
    var left: [2]css.Value = undefined;
    var right: [2]css.Value = undefined;
    const l = nonBlank(g.values[0..at], &left) orelse return null;
    const r = nonBlank(g.values[at + 1 ..], &right) orelse return null;
    if (l.len != 1 or r.len != 1) return null;
    const light = colorAt(l[0], depth + 1) orelse return null;
    _ = colorAt(r[0], depth + 1) orelse return null;
    return light;
}

/// The system colours, as a light page in a typical browser has them.
const system_colors = [_]struct { []const u8, u24 }{
    .{ "accentcolor", 0x0075ff },     .{ "accentcolortext", 0xffffff },     .{ "activetext", 0xff0000 },
    .{ "buttonborder", 0x767676 },    .{ "buttonface", 0xefefef },          .{ "buttontext", 0x000000 },
    .{ "canvas", 0xffffff },          .{ "canvastext", 0x000000 },          .{ "field", 0xffffff },
    .{ "fieldtext", 0x000000 },       .{ "graytext", 0x808080 },            .{ "highlight", 0x3584e4 },
    .{ "highlighttext", 0xffffff },   .{ "linktext", 0x0000ee },            .{ "mark", 0xffff00 },
    .{ "marktext", 0x000000 },        .{ "selecteditem", 0x3584e4 },        .{ "selecteditemtext", 0xffffff },
    .{ "visitedtext", 0x551a8b },
    // Deprecated names, kept for old sheets.
        .{ "activeborder", 0xb4b4b4 },        .{ "activecaption", 0x99b4d1 },
    .{ "appworkspace", 0xababab },    .{ "background", 0x000000 },          .{ "buttonhighlight", 0xffffff },
    .{ "buttonshadow", 0xa0a0a0 },    .{ "captiontext", 0x000000 },         .{ "inactiveborder", 0xf4f7fc },
    .{ "inactivecaption", 0xbfcddb }, .{ "inactivecaptiontext", 0x434e54 }, .{ "infobackground", 0xffffe1 },
    .{ "infotext", 0x000000 },        .{ "menu", 0xf0f0f0 },                .{ "menutext", 0x000000 },
    .{ "scrollbar", 0xc8c8c8 },       .{ "threeddarkshadow", 0x696969 },    .{ "threedface", 0xf0f0f0 },
    .{ "threedhighlight", 0xffffff }, .{ "threedlightshadow", 0xe3e3e3 },   .{ "threedshadow", 0xa0a0a0 },
    .{ "window", 0xffffff },          .{ "windowframe", 0x646464 },         .{ "windowtext", 0x000000 },
};

fn systemColor(name: []const u8) ?Color {
    var buffer: [24]u8 = undefined;
    if (name.len > buffer.len) return null;
    const lower = std.ascii.lowerString(&buffer, name);
    for (system_colors) |s| if (std.mem.eql(u8, lower, s[0])) {
        return .{ .r = @intCast(s[1] >> 16), .g = @intCast(s[1] >> 8 & 0xff), .b = @intCast(s[1] & 0xff) };
    };
    return null;
}

const testing = std.testing;

/// The first value of `text`, as a declaration's.
fn testValue(arena: *std.heap.ArenaAllocator, text: []const u8) !css.Value {
    const wrapped = try std.fmt.allocPrint(arena.allocator(), "a:{s}", .{text});
    const parsed = try css.parse(.block_contents, arena.allocator(), wrapped, "", .{}, null);
    return parsed.value[0].declaration.value[0];
}

test "lengths and math functions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const units: Units = .{ .em = 2, .rem = 1.5, .viewport = .{ .width = 320, .height = 480 } };
    const cases = [_]struct { []const u8, ?Length }{
        .{ "0", .{ .em = 0 } },
        .{ "5", null },
        .{ "32px", .{ .em = 2 } },
        .{ "2em", .{ .em = 4 } },
        .{ "2rem", .{ .em = 3 } },
        .{ "10vw", .{ .em = 2 } },
        .{ "10dvh", .{ .em = 3 } },
        .{ "10vmin", .{ .em = 2 } },
        .{ "50%", .{ .percent = 50 } },
        .{ "calc(1em + 16px * 2)", .{ .em = 4 } },
        .{ "calc((1em + 1em) / 4)", .{ .em = 1 } },
        .{ "calc(100% - 1em)", .{ .mixed = .{ .percent = 100, .em = -2 } } },
        .{ "calc(1em + 2)", null },
        .{ "calc(1em / 0)", .{ .em = 1000 } },
        .{ "round(up, 1.2em, 1em)", .{ .em = 2 * 2 } },
        .{ "round(1.5px, 1px)", .{ .em = 2.0 / 16.0 } },
        .{ "mod(-7px, 3px)", .{ .em = 2.0 / 16.0 } },
        .{ "rem(-7px, 3px)", .{ .em = -1.0 / 16.0 } },
        .{ "calc(10px * sin(90deg))", .{ .em = 10.0 / 16.0 } },
        .{ "calc(1px * pow(2, 3) + sqrt(16) * 1px + hypot(3px, 4px))", .{ .em = 17.0 / 16.0 } },
        .{ "calc(1px * sign(-3em))", .{ .em = -1.0 / 16.0 } },
        .{ "calc(NaN * 1px)", .{ .em = 0 } },
        .{ "round(1px, 2s)", null },
        .{ "calc(1px * 1deg)", null },
        .{ "calc(1em * 1em)", null },
        .{ "calc(1em -1em)", null },
        .{ "calc()", null },
        .{ "calc(0)", null },
        .{ "min(3em, 16px, 2em)", .{ .em = 1 } },
        .{ "max(10%, 20%)", .{ .percent = 20 } },
        .{ "max(10%, 1em)", null },
        .{ "clamp(1em, 3em, 2em)", .{ .em = 4 } },
        .{ "clamp(1em, 0.1em, 2em)", .{ .em = 2 } },
        .{ "clamp(1em, 1.5em, 2em)", .{ .em = 3 } },
        .{ "clamp(3em, 1em, 2em)", .{ .em = 6 } },
        .{ "abs(0em - 1em)", .{ .em = 2 } },
        .{ "calc(((((((((((((((((((1em)))))))))))))))))))", null },
        .{ "3parsec", null },
    };
    for (cases) |case| {
        testing.expectEqualDeep(case[1], length(try testValue(&arena, case[0]), units)) catch |err| {
            std.debug.print("length: {s}\n", .{case[0]});
            return err;
        };
    }
    try testing.expectEqual(null, length(try testValue(&arena, "10vw"), .{}));
}

test "colours" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { []const u8, ?Color }{
        .{ "RebeccaPurple", .{ .r = 102, .g = 51, .b = 153 } },
        .{ "aliceblue", .{ .r = 240, .g = 248, .b = 255 } },
        .{ "yellowgreen", .{ .r = 154, .g = 205, .b = 50 } },
        .{ "transparent", .{ .r = 0, .g = 0, .b = 0, .a = 0 } },
        .{ "rgb(255 0 0 / 50%)", .{ .r = 255, .g = 0, .b = 0, .a = 128 } },
        .{ "rgba(100%, 0%, calc(2 * 50 * 100% / 255), 1)", .{ .r = 255, .g = 0, .b = 100 } },
        .{ "hsl(120 100% 25%)", .{ .r = 0, .g = 128, .b = 0 } },
        .{ "hsla(0.5turn, 100%, 50%, 1)", .{ .r = 0, .g = 255, .b = 255 } },
        .{ "hwb(0 0% 0%)", .{ .r = 255, .g = 0, .b = 0 } },
        .{ "hwb(90 60% 60%)", .{ .r = 128, .g = 128, .b = 128 } },
        .{ "lab(100 0 0)", .{ .r = 255, .g = 255, .b = 255 } },
        .{ "lab(54.29 80.8 69.89)", .{ .r = 255, .g = 0, .b = 0 } },
        .{ "lch(54.29 106.84 40.85)", .{ .r = 255, .g = 0, .b = 0 } },
        .{ "oklab(1 0 0)", .{ .r = 255, .g = 255, .b = 255 } },
        .{ "oklch(62.8% 0.25768 29.23)", .{ .r = 255, .g = 0, .b = 0 } },
        .{ "currentcolor", null },
        .{ "bogus", null },
        .{ "rgb(1 2)", null },
        .{ "rgb(1 2 3 4 5)", null },
        .{ "hsl(1em 2% 3%)", null },
    };
    for (cases) |case| {
        testing.expectEqual(case[1], color(try testValue(&arena, case[0]))) catch |err| {
            std.debug.print("colour: {s}\n", .{case[0]});
            return err;
        };
    }
}

test "colour functions: color(), color-mix(), relative colours and system colours" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { []const u8, ?Color }{
        .{ "color(srgb 1 0 0)", .{ .r = 255, .g = 0, .b = 0 } },
        .{ "color(srgb 50% 0 0 / 50%)", .{ .r = 128, .g = 0, .b = 0, .a = 128 } },
        .{ "color(srgb-linear 1 1 1)", .{ .r = 255, .g = 255, .b = 255 } },
        .{ "color(display-p3 1 1 1)", .{ .r = 255, .g = 255, .b = 255 } },
        .{ "color(xyz-d65 0.9505 1 1.089)", .{ .r = 255, .g = 255, .b = 255 } },
        .{ "color(foo 1 0 0)", null },
        .{ "color(srgb 1 0)", null },
        .{ "color-mix(in srgb, red, blue)", .{ .r = 128, .g = 0, .b = 128 } },
        .{ "color-mix(in srgb, red 30%, blue)", .{ .r = 77, .g = 0, .b = 179 } },
        .{ "color-mix(in srgb, red 0%, blue)", .{ .r = 0, .g = 0, .b = 255 } },
        .{ "color-mix(in srgb, red 20%, blue 20%)", .{ .r = 128, .g = 0, .b = 128, .a = 102 } },
        .{ "color-mix(in oklab, white, black)", .{ .r = 99, .g = 99, .b = 99 } },
        .{ "color-mix(in hsl longer hue, red, blue)", .{ .r = 0, .g = 255, .b = 0 } },
        .{ "color-mix(in srgb longer hue, red, blue)", null },
        .{ "color-mix(in srgb, red 120%, blue)", null },
        .{ "color-mix(in srgb, red)", null },
        .{ "rgb(from rgb(10 20 30) b g r)", .{ .r = 30, .g = 20, .b = 10 } },
        .{ "rgb(from rgb(10 20 30) calc(r + 5) g b / 50%)", .{ .r = 15, .g = 20, .b = 30, .a = 128 } },
        .{ "hsl(from red h s calc(l + 25))", .{ .r = 255, .g = 128, .b = 128 } },
        .{ "color(from red srgb g r b)", .{ .r = 0, .g = 255, .b = 0 } },
        .{ "rgb(from foo r g b)", null },
        .{ "canvas", .{ .r = 255, .g = 255, .b = 255 } },
        .{ "LinkText", .{ .r = 0, .g = 0, .b = 238 } },
        .{ "light-dark(red, blue)", .{ .r = 255, .g = 0, .b = 0 } },
        .{ "light-dark(red)", null },
    };
    for (cases) |case| {
        const v = try testValue(&arena, case[0]);
        const got = color(v);
        if (case[1]) |want| {
            errdefer std.debug.print("{s}: {any}\n", .{ case[0], got });
            const c = got orelse return error.TestExpectedColor;
            try testing.expectApproxEqAbs(@as(f64, @floatFromInt(want.r)), @as(f64, @floatFromInt(c.r)), 1);
            try testing.expectApproxEqAbs(@as(f64, @floatFromInt(want.g)), @as(f64, @floatFromInt(c.g)), 1);
            try testing.expectApproxEqAbs(@as(f64, @floatFromInt(want.b)), @as(f64, @floatFromInt(c.b)), 1);
            try testing.expectApproxEqAbs(@as(f64, @floatFromInt(want.a)), @as(f64, @floatFromInt(c.a)), 1);
        } else {
            errdefer std.debug.print("{s}: {any}\n", .{ case[0], got });
            try testing.expect(got == null);
        }
    }
}
