// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! `calc()`, `min()`, `max()` and `clamp()` over lengths (CSS Values 4, chapter 10).

const std = @import("std");
const length = @import("length.zig");
const Length = length.Length;
const Scanner = @import("scan.zig").Scanner;

const max_depth = 16;

/// A length or a maths function, in user units; null when it is neither or is in error.
pub fn resolve(text: []const u8, context: length.Context) ?f64 {
    if (Length.parse(text)) |l| return finite(l.resolve(context));
    var p: Parser = .{ .s = .{ .text = std.mem.trim(u8, text, " \t\r\n") }, .context = context };
    if (p.s.done() or !std.ascii.isAlphabetic(p.s.text[0])) return null;
    const v = p.value(0) orelse return null;
    p.s.space();
    return if (p.s.done()) finite(v.v) else null;
}

fn finite(v: f64) ?f64 {
    return if (std.math.isFinite(v)) v else null;
}

/// A number, or a length already in user units.
const Value = struct { v: f64, is_length: bool };

const Parser = struct {
    s: Scanner,
    context: length.Context,

    fn sum(self: *Parser, depth: u8) ?Value {
        var total = self.product(depth) orelse return null;
        while (true) {
            self.s.space();
            const sign: f64 = if (self.s.eat('+')) 1 else if (self.s.eat('-')) -1 else return total;
            const next = self.product(depth) orelse return null;
            if (next.is_length != total.is_length) return null;
            total.v += sign * next.v;
        }
    }

    fn product(self: *Parser, depth: u8) ?Value {
        var total = self.value(depth) orelse return null;
        while (true) {
            self.s.space();
            if (self.s.eat('*')) {
                const next = self.value(depth) orelse return null;
                if (next.is_length and total.is_length) return null;
                total = .{ .v = total.v * next.v, .is_length = total.is_length or next.is_length };
            } else if (self.s.eat('/')) {
                const next = self.value(depth) orelse return null;
                if (next.is_length or next.v == 0) return null;
                total.v /= next.v;
            } else return total;
        }
    }

    fn value(self: *Parser, depth: u8) ?Value {
        if (depth >= max_depth) return null;
        self.s.space();
        if (self.s.eat('(')) return self.close(self.sum(depth + 1));
        const start = self.s.at;
        const word = self.s.name();
        if (word.len > 0 and self.s.eat('(')) {
            const eq = std.ascii.eqlIgnoreCase;
            if (eq(word, "calc")) return self.close(self.sum(depth + 1));
            const low = eq(word, "min");
            if (low or eq(word, "max")) {
                var best = self.sum(depth + 1) orelse return null;
                while (true) {
                    self.s.space();
                    if (!self.s.eat(',')) return self.close(best);
                    const next = self.sum(depth + 1) orelse return null;
                    if (next.is_length != best.is_length) return null;
                    best.v = if (low) @min(best.v, next.v) else @max(best.v, next.v);
                }
            }
            if (!eq(word, "clamp")) return null;
            var part: [3]Value = undefined;
            for (&part, 0..) |*v, i| {
                self.s.space();
                if (i > 0 and !self.s.eat(',')) return null;
                v.* = self.sum(depth + 1) orelse return null;
                if (v.is_length != part[0].is_length) return null;
            }
            return self.close(.{ .v = @max(part[0].v, @min(part[1].v, part[2].v)), .is_length = part[0].is_length });
        }
        self.s.at = start;
        const l = Length.scan(&self.s) orelse return null;
        if (l.unit == .none) return .{ .v = l.value, .is_length = false };
        return .{ .v = l.resolve(self.context), .is_length = true };
    }

    fn close(self: *Parser, v: ?Value) ?Value {
        self.s.space();
        return if (self.s.eat(')')) v else null;
    }
};

test "sums, products and the comparing functions" {
    const t = std.testing;
    const c: length.Context = .{ .percent_of = 200, .font_size = 10 };
    try t.expectEqual(@as(?f64, 90), resolve("calc(50% - 1em)", c));
    try t.expectEqual(@as(?f64, 30), resolve("calc((1em + 5px) * 2)", c));
    try t.expectEqual(@as(?f64, 5), resolve("min(10px, 5px, 50%)", c));
    try t.expectEqual(@as(?f64, 20), resolve("clamp(20px, 1em, 30px)", c));
    try t.expectEqual(@as(?f64, 4), resolve("4", c));
    for ([_][]const u8{ "calc(1px + 2)", "calc(1px * 2px)", "calc(1px / 0)", "calc(1px", "frob(1)", "", "(1px)" }) |bad| try t.expect(resolve(bad, c) == null);
}
