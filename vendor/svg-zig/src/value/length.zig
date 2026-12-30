// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Lengths, percentages and angles (SVG 1.1 section 4.2; SVG 2 takes CSS Values units).

const std = @import("std");
const Scanner = @import("scan.zig").Scanner;

pub const Unit = enum {
    none,
    px,
    pt,
    pc,
    mm,
    cm,
    in,
    q,
    em,
    ex,
    ch,
    rem,
    vw,
    vh,
    vmin,
    vmax,
    percent,

    pub fn text(self: Unit) []const u8 {
        return switch (self) {
            .none => "",
            .percent => "%",
            .q => "Q",
            else => @tagName(self),
        };
    }
};

/// What relative units are measured against.
pub const Context = struct {
    /// What 100% stands for here: a viewport's width, height or diagonal (see `diagonal`).
    percent_of: f64 = 0,
    font_size: f64 = 16,
    root_font_size: f64 = 16,
    /// Height of the lower-case x; CSS allows half the font size when it is not known.
    x_height: ?f64 = null,
    viewport_width: f64 = 0,
    viewport_height: f64 = 0,
    /// Pixels to the inch. CSS fixes it at 96; SVG 1.1 left it to the program.
    dpi: f64 = 96,
};

/// What a percentage is of for a length that is neither horizontal nor vertical (SVG 1.1 section 7.10).
pub fn diagonal(width: f64, height: f64) f64 {
    return @sqrt((width * width + height * height) / 2);
}

pub const Length = struct {
    value: f64,
    unit: Unit = .none,

    pub fn parse(text: []const u8) ?Length {
        var s: Scanner = .{ .text = text };
        s.space();
        const result = scan(&s) orelse return null;
        s.space();
        return if (s.done()) result else null;
    }

    pub fn scan(s: *Scanner) ?Length {
        const value = s.number() orelse return null;
        if (s.eat('%')) return .{ .value = value, .unit = .percent };
        const start = s.at;
        const word = s.name();
        if (word.len == 0) return .{ .value = value };
        inline for (@typeInfo(Unit).@"enum".field_names) |name| {
            const unit = @field(Unit, name);
            if (unit != .none and unit != .percent and std.ascii.eqlIgnoreCase(word, name)) return .{ .value = value, .unit = unit };
        }
        s.at = start;
        return null;
    }

    /// In user units (CSS pixels).
    pub fn resolve(self: Length, c: Context) f64 {
        const v = self.value;
        return switch (self.unit) {
            .none, .px => v,
            .in => v * c.dpi,
            .cm => v * c.dpi / 2.54,
            .mm => v * c.dpi / 25.4,
            .q => v * c.dpi / 101.6,
            .pt => v * c.dpi / 72,
            .pc => v * c.dpi / 6,
            .em => v * c.font_size,
            .rem => v * c.root_font_size,
            .ex => v * (c.x_height orelse c.font_size / 2),
            .ch => v * c.font_size / 2,
            .percent => v / 100 * c.percent_of,
            .vw => v / 100 * c.viewport_width,
            .vh => v / 100 * c.viewport_height,
            .vmin => v / 100 * @min(c.viewport_width, c.viewport_height),
            .vmax => v / 100 * @max(c.viewport_width, c.viewport_height),
        };
    }

    pub fn format(self: Length, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}{s}", .{ self.value, self.unit.text() });
    }
};

/// An angle in radians; a bare number is in degrees.
pub fn angle(text: []const u8) ?f64 {
    var s: Scanner = .{ .text = text };
    s.space();
    const value = s.number() orelse return null;
    const unit = s.name();
    s.space();
    if (!s.done()) return null;
    if (unit.len == 0 or std.ascii.eqlIgnoreCase(unit, "deg")) return std.math.degreesToRadians(value);
    if (std.ascii.eqlIgnoreCase(unit, "grad")) return value * std.math.pi / 200.0;
    if (std.ascii.eqlIgnoreCase(unit, "rad")) return value;
    if (std.ascii.eqlIgnoreCase(unit, "turn")) return value * std.math.tau;
    return null;
}

test "lengths and their units" {
    const t = std.testing;
    try t.expectEqual(Unit.mm, Length.parse("210mm").?.unit);
    try t.expectApproxEqAbs(@as(f64, 96), Length.parse("25.4mm").?.resolve(.{}), 1e-9);
    try t.expectApproxEqAbs(@as(f64, 50), Length.parse(" 25% ").?.resolve(.{ .percent_of = 200 }), 1e-9);
    try t.expectApproxEqAbs(@as(f64, 32), Length.parse("2em").?.resolve(.{}), 1e-9);
    try t.expect(Length.parse("2 em") == null and Length.parse("2furlong") == null and Length.parse("") == null);
    try t.expectApproxEqAbs(std.math.pi, angle("0.5turn").?, 1e-12);
    try t.expectApproxEqAbs(std.math.pi / 2.0, angle("90").?, 1e-12);
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("1.5%", try std.fmt.bufPrint(&buf, "{f}", .{Length{ .value = 1.5, .unit = .percent }}));
}
