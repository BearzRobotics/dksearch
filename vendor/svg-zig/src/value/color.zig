// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Colours: the forms of SVG 1.1 (keywords, `#rgb`, `#rrggbb`, `rgb()`) and those SVG 2 takes from CSS Color
//! (`#rgba`, `#rrggbbaa`, `rgba()`, `hsl()`, `hwb()`, `transparent`, the space-separated syntax). An `icc-color()`
//! after a colour is accepted and ignored, as SVG 1.1 allows for a program without colour management.

const std = @import("std");
const names = @import("../colornames.zig");
const Scanner = @import("scan.zig").Scanner;

pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    pub const black: Color = .{ .r = 0, .g = 0, .b = 0 };
    pub const transparent: Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };

    pub fn fromRgb(rgb: u24) Color {
        return .{ .r = @intCast(rgb >> 16), .g = @intCast((rgb >> 8) & 255), .b = @intCast(rgb & 255) };
    }

    pub fn eql(a: Color, b: Color) bool {
        return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
    }

    /// `#rrggbb`, with the alpha only when it says something.
    pub fn format(self: Color, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("#{x:0>2}{x:0>2}{x:0>2}", .{ self.r, self.g, self.b });
        if (self.a != 255) try w.print("{x:0>2}", .{self.a});
    }

    /// The CSS 2 system colours, which SVG 1.1 takes up, and those CSS Color 4 keeps, given fixed values here.
    const system = [_]struct { []const u8, u24 }{
        .{ "activeborder", 0x767676 },        .{ "activecaption", 0xffffff },  .{ "appworkspace", 0xffffff },
        .{ "background", 0xffffff },          .{ "buttonface", 0xefefef },     .{ "buttonhighlight", 0xefefef },
        .{ "buttonshadow", 0xefefef },        .{ "buttontext", 0x000000 },     .{ "buttonborder", 0x767676 },
        .{ "captiontext", 0x000000 },         .{ "graytext", 0x808080 },       .{ "highlight", 0xb4d5fe },
        .{ "highlighttext", 0x000000 },       .{ "inactiveborder", 0x767676 }, .{ "inactivecaption", 0xffffff },
        .{ "inactivecaptiontext", 0x808080 }, .{ "infobackground", 0xffffff }, .{ "infotext", 0x000000 },
        .{ "menu", 0xffffff },                .{ "menutext", 0x000000 },       .{ "scrollbar", 0xffffff },
        .{ "threeddarkshadow", 0x767676 },    .{ "threedface", 0xefefef },     .{ "threedhighlight", 0x767676 },
        .{ "threedlightshadow", 0x767676 },   .{ "threedshadow", 0x767676 },   .{ "window", 0xffffff },
        .{ "windowframe", 0x767676 },         .{ "windowtext", 0x000000 },     .{ "canvas", 0xffffff },
        .{ "canvastext", 0x000000 },          .{ "linktext", 0x0000ee },       .{ "field", 0xffffff },
        .{ "fieldtext", 0x000000 },           .{ "mark", 0xffff00 },           .{ "marktext", 0x000000 },
    };

    pub fn parse(text: []const u8) ?Color {
        var s: Scanner = .{ .text = text };
        s.space();
        const result = scan(&s) orelse return null;
        s.space();
        if (std.ascii.startsWithIgnoreCase(s.text[s.at..], "icc-color(")) {
            const close = std.mem.indexOfScalarPos(u8, s.text, s.at, ')') orelse return null;
            s.at = close + 1;
            s.space();
        }
        return if (s.done()) result else null;
    }

    pub fn scan(s: *Scanner) ?Color {
        if (s.eat('#')) {
            const start = s.at;
            while (std.ascii.isHex(s.peek())) s.at += 1;
            const hex = s.text[start..s.at];
            const v = std.fmt.parseInt(u32, hex, 16) catch return null;
            const short = struct {
                fn f(x: u32) u8 {
                    return @intCast((x & 15) * 17);
                }
            }.f;
            return switch (hex.len) {
                3 => .{ .r = short(v >> 8), .g = short(v >> 4), .b = short(v) },
                4 => .{ .r = short(v >> 12), .g = short(v >> 8), .b = short(v >> 4), .a = short(v) },
                6 => fromRgb(@intCast(v)),
                8 => blk: {
                    var c = fromRgb(@intCast(v >> 8));
                    c.a = @intCast(v & 255);
                    break :blk c;
                },
                else => null,
            };
        }
        const word = s.name();
        if (word.len == 0) return null;
        if (s.eat('(')) return function(s, word);
        if (std.ascii.eqlIgnoreCase(word, "transparent")) return transparent;
        var lower: [32]u8 = undefined;
        if (word.len > lower.len) return null;
        const key = std.ascii.lowerString(&lower, word);
        for (system) |c| if (std.mem.eql(u8, c[0], key)) return fromRgb(c[1]);
        const found = std.sort.binarySearch(names.Named, &names.all, key, struct {
            fn order(wanted: []const u8, item: names.Named) std.math.Order {
                return std.mem.order(u8, wanted, item.name);
            }
        }.order) orelse return null;
        return fromRgb(names.all[found].rgb);
    }

    fn byte(v: f64) u8 {
        return @intFromFloat(@round(std.math.clamp(v, 0, 255)));
    }

    /// The arguments of `rgb()`, `hsl()` or `hwb()`: three values and perhaps an alpha, separated by commas, or by
    /// white space with `/` before the alpha.
    fn function(s: *Scanner, word: []const u8) ?Color {
        const Value = struct { n: f64, percent: bool };
        var values: [4]Value = undefined;
        var count: usize = 0;
        s.space();
        while (count < 4) {
            const n = s.number() orelse return null;
            const percent = s.eat('%');
            // A hue may carry an angle unit.
            var value = n;
            if (!percent and std.ascii.isAlphabetic(s.peek())) {
                const unit = s.name();
                value = if (std.ascii.eqlIgnoreCase(unit, "deg")) n else if (std.ascii.eqlIgnoreCase(unit, "grad")) n * 0.9 else if (std.ascii.eqlIgnoreCase(unit, "rad")) std.math.radiansToDegrees(n) else if (std.ascii.eqlIgnoreCase(unit, "turn")) n * 360 else return null;
            }
            values[count] = .{ .n = value, .percent = percent };
            count += 1;
            s.space();
            if (s.eat(')')) break;
            _ = s.eat(',') or s.eat('/');
            s.space();
        } else return null;
        if (count < 3) return null;
        const alpha: u8 = if (count == 4) byte(if (values[3].percent) values[3].n * 2.55 else values[3].n * 255) else 255;

        if (std.ascii.eqlIgnoreCase(word, "rgb") or std.ascii.eqlIgnoreCase(word, "rgba")) {
            var out: [3]u8 = undefined;
            for (values[0..3], &out) |v, *o| o.* = byte(if (v.percent) v.n * 2.55 else v.n);
            return .{ .r = out[0], .g = out[1], .b = out[2], .a = alpha };
        }
        const hue = @mod(values[0].n, 360);
        const second = std.math.clamp(values[1].n / 100, 0, 1);
        const third = std.math.clamp(values[2].n / 100, 0, 1);
        var rgb: [3]f64 = undefined;
        if (std.ascii.eqlIgnoreCase(word, "hsl") or std.ascii.eqlIgnoreCase(word, "hsla")) {
            rgb = fromHsl(hue, second, third);
        } else if (std.ascii.eqlIgnoreCase(word, "hwb")) {
            if (second + third >= 1) {
                const grey = second / (second + third);
                rgb = .{ grey, grey, grey };
            } else {
                rgb = fromHsl(hue, 1, 0.5);
                for (&rgb) |*c| c.* = c.* * (1 - second - third) + second;
            }
        } else return null;
        return .{ .r = byte(rgb[0] * 255), .g = byte(rgb[1] * 255), .b = byte(rgb[2] * 255), .a = alpha };
    }

    /// CSS Color 4, section 7.1: hue in degrees, saturation and lightness from 0 to 1.
    fn fromHsl(hue: f64, saturation: f64, lightness: f64) [3]f64 {
        var out: [3]f64 = undefined;
        for (&out, [_]f64{ 0, 8, 4 }) |*c, n| {
            const k = @mod(n + hue / 30, 12);
            const a = saturation * @min(lightness, 1 - lightness);
            c.* = lightness - a * @max(-1, @min(k - 3, 9 - k, 1));
        }
        return out;
    }
};

test "every form of colour" {
    const t = std.testing;
    const red: Color = .{ .r = 255, .g = 0, .b = 0 };
    for ([_][]const u8{ "red", " RED ", "#f00", "#ff0000", "rgb(255,0,0)", "rgb(100%, 0%, 0%)", "rgb(255 0 0)", "hsl(0, 100%, 50%)", "hsl(1turn 100% 50%)", "hwb(0 0% 0%)", "red icc-color(p, 1, 0, 0)" }) |form|
        try t.expect(red.eql(Color.parse(form) orelse return error.TestUnexpectedResult));
    try t.expectEqual(@as(u8, 128), Color.parse("rgba(0,0,0,0.5)").?.a);
    try t.expectEqual(@as(u8, 0x80), Color.parse("#ff000080").?.a);
    try t.expectEqual(@as(u8, 64), Color.parse("rgb(0 0 0 / 25%)").?.a);
    for ([_][]const u8{ "", "#ff000", "#ff00000", "nope", "rgb(1,2)", "rgb(1,2,3,4,5)", "red blue", "url(#a)" }) |bad|
        try t.expect(Color.parse(bad) == null);
    var buf: [16]u8 = undefined;
    try t.expectEqualStrings("#ff0000", try std.fmt.bufPrint(&buf, "{f}", .{red}));
    for (names.all[0 .. names.all.len - 1], names.all[1..]) |a, b| try t.expect(std.mem.order(u8, a.name, b.name) == .lt);
}
