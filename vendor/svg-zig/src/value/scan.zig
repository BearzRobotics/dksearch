// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! A cursor over an attribute value, with the pieces the SVG grammars share (SVG 1.1 section 4.2, "Basic data
//! types"): white space, comma-or-white-space separators, numbers and names.

const std = @import("std");

pub const Scanner = struct {
    text: []const u8,
    at: usize = 0,

    pub fn done(self: *const Scanner) bool {
        return self.at >= self.text.len;
    }

    pub fn peek(self: *const Scanner) u8 {
        return if (self.at < self.text.len) self.text[self.at] else 0;
    }

    pub fn isSpace(c: u8) bool {
        return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0c;
    }

    pub fn space(self: *Scanner) void {
        while (self.at < self.text.len and isSpace(self.text[self.at])) self.at += 1;
    }

    /// White space, at most one comma, white space. Returns whether there was a comma.
    pub fn separator(self: *Scanner) bool {
        self.space();
        if (self.peek() != ',') return false;
        self.at += 1;
        self.space();
        return true;
    }

    pub fn eat(self: *Scanner, c: u8) bool {
        if (self.peek() != c or self.done()) return false;
        self.at += 1;
        return true;
    }

    /// A number as SVG writes one: `12`, `-1.5`, `.5`, `+3.`, `1e-3`. The cursor does not move when there is none.
    /// A result that does not fit an f64 is refused.
    pub fn number(self: *Scanner) ?f64 {
        const t = self.text;
        const start = self.at;
        var i = start;
        if (i < t.len and (t[i] == '+' or t[i] == '-')) i += 1;
        var digits: usize = 0;
        while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) digits += 1;
        if (i < t.len and t[i] == '.') {
            i += 1;
            while (i < t.len and std.ascii.isDigit(t[i])) : (i += 1) digits += 1;
        }
        if (digits == 0) return null;
        // An exponent only when digits follow: `1em` is one em.
        if (i < t.len and (t[i] == 'e' or t[i] == 'E')) {
            var j = i + 1;
            if (j < t.len and (t[j] == '+' or t[j] == '-')) j += 1;
            if (j < t.len and std.ascii.isDigit(t[j])) {
                while (j < t.len and std.ascii.isDigit(t[j])) j += 1;
                i = j;
            }
        }
        const value = std.fmt.parseFloat(f64, t[start..i]) catch return null;
        if (!std.math.isFinite(value)) return null;
        self.at = i;
        return value;
    }

    /// Letters and hyphens: a unit, a keyword or a function name.
    pub fn name(self: *Scanner) []const u8 {
        const start = self.at;
        while (self.at < self.text.len and (std.ascii.isAlphabetic(self.text[self.at]) or self.text[self.at] == '-')) self.at += 1;
        return self.text[start..self.at];
    }
};

/// The whole string as one number.
pub fn number(text: []const u8) ?f64 {
    var s: Scanner = .{ .text = text };
    s.space();
    const n = s.number() orelse return null;
    s.space();
    return if (s.done()) n else null;
}

/// A list of numbers separated by commas or white space (`points`, `viewBox`, `stdDeviation`). Reading stops at the
/// first thing that is not one; `clean` says whether all of it was read.
pub const Numbers = struct {
    s: Scanner,
    clean: bool = true,

    pub fn init(text: []const u8) Numbers {
        var s: Scanner = .{ .text = text };
        s.space();
        return .{ .s = s };
    }

    pub fn next(self: *Numbers) ?f64 {
        if (self.s.done()) return null;
        const n = self.s.number() orelse {
            self.clean = false;
            self.s.at = self.s.text.len;
            return null;
        };
        const comma = self.s.separator();
        if (comma and self.s.done()) self.clean = false;
        return n;
    }

    /// Fills `out`; the count of numbers there were, which may be more than fit.
    pub fn read(self: *Numbers, out: []f64) usize {
        var n: usize = 0;
        while (self.next()) |v| : (n += 1) if (n < out.len) {
            out[n] = v;
        };
        return n;
    }
};

test "numbers as the grammars write them" {
    const t = std.testing;
    try t.expectEqual(@as(?f64, -0.5), number(" -.5 "));
    try t.expectEqual(@as(?f64, 3), number("+3."));
    try t.expectEqual(@as(?f64, 0.001), number("1e-3"));
    try t.expectEqual(@as(?f64, null), number("1e999"));
    try t.expectEqual(@as(?f64, null), number("."));
    try t.expectEqual(@as(?f64, null), number("nan"));
    var s: Scanner = .{ .text = "1em" };
    try t.expectEqual(@as(?f64, 1), s.number());
    try t.expectEqualStrings("em", s.name());
    var n: Numbers = .init("1.5.5-2,3 ");
    var out: [3]f64 = undefined;
    try t.expectEqual(@as(usize, 4), n.read(&out));
    try t.expectEqualSlices(f64, &.{ 1.5, 0.5, -2 }, &out);
    try t.expect(n.clean);
    var bad: Numbers = .init("1,,2");
    _ = bad.read(&out);
    try t.expect(!bad.clean);
}
