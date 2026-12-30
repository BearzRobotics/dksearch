// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Which way text runs, and the joining forms of Arabic letters.
//!
//! This is a reduced form of the Unicode Bidirectional Algorithm (UAX #9): strong letters, numbers and the neutrals
//! between them. Explicit embeddings and isolates are not honoured.

const std = @import("std");

pub const Class = enum { left, right, number, mark, neutral };

pub fn class(c: u21) Class {
    return switch (c) {
        0x0300...0x036F, 0x0483...0x0489, 0x0591...0x05BD, 0x05BF, 0x05C1, 0x05C2, 0x05C4, 0x05C5, 0x05C7 => .mark,
        0x0610...0x061A, 0x064B...0x065F, 0x0670, 0x06D6...0x06DC, 0x06DF...0x06E4, 0x06E7, 0x06E8, 0x06EA...0x06ED => .mark,
        0x0730...0x074A, 0x1AB0...0x1AFF, 0x1DC0...0x1DFF, 0x20D0...0x20FF, 0xFB1E, 0xFE20...0xFE2F => .mark,
        '0'...'9', 0x0660...0x0669, 0x06F0...0x06F9 => .number,
        0x05BE, 0x05C0, 0x05C3, 0x05C6, 0x05D0...0x05F4, 0x0608, 0x060B, 0x060D, 0x061B...0x064A, 0x066D...0x066F => .right,
        0x0671...0x06D5, 0x06E5, 0x06E6, 0x06EE, 0x06EF, 0x06FA...0x072F, 0x074D...0x08FF => .right,
        0xFB1D, 0xFB1F...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF => .right,
        0...0x2F, 0x3A...0x40, 0x5B...0x60, 0x7B...0xBF, 0x2000...0x206F, 0x2190...0x2BFF, 0x3000...0x303F => .neutral,
        else => .left,
    };
}

/// The character drawn for `c` in text running right to left.
pub fn mirrored(c: u21) u21 {
    return switch (c) {
        '(' => ')',
        ')' => '(',
        '[' => ']',
        ']' => '[',
        '{' => '}',
        '}' => '{',
        '<' => '>',
        '>' => '<',
        0xAB => 0xBB,
        0xBB => 0xAB,
        else => c,
    };
}

/// An embedding level for each character, from the direction of the paragraph. Odd levels run right to left.
pub fn levels(text: []const u21, rtl: bool, out: []u8) void {
    const base: u8 = @intFromBool(rtl);
    var i: usize = 0;
    var strong: Class = if (rtl) .right else .left;
    while (i < text.len) : (i += 1) {
        switch (class(text[i])) {
            .left => {
                out[i] = if (rtl) 2 else 0;
                strong = .left;
            },
            .right => {
                out[i] = 1;
                strong = .right;
            },
            .number => out[i] = if (strong == .right) 2 else if (rtl) 2 else 0,
            .mark => out[i] = if (i > 0) out[i - 1] else base,
            .neutral => out[i] = 255,
        }
    }
    // Neutrals between two runs of one direction join them; otherwise they follow the paragraph.
    i = 0;
    while (i < text.len) {
        if (out[i] != 255) {
            i += 1;
            continue;
        }
        var end = i;
        while (end < text.len and out[end] == 255) end += 1;
        const before = if (i == 0) base else directionAt(text, out, i - 1);
        const after = if (end == text.len) base else directionAt(text, out, end);
        const level: u8 = if (before == after) (if (after == 1) 1 else if (rtl) 2 else 0) else base;
        @memset(out[i..end], level);
        i = end;
    }
}

/// The way a resolved character counts to its neutral neighbours: a number raised above the paragraph counts as
/// right to left (UAX #9 rule N1).
fn directionAt(text: []const u21, level: []const u8, i: usize) u8 {
    if (class(text[i]) == .number and level[i] != 0) return 1;
    return level[i] & 1;
}

/// The order to draw in, left to right: rule L2.
pub fn reorder(level: []const u8, order: []u32) void {
    for (order, 0..) |*o, i| o.* = @intCast(i);
    var highest: u8 = 0;
    for (level) |l| highest = @max(highest, l);
    var at = highest;
    while (at > 0) : (at -= 1) {
        var i: usize = 0;
        while (i < order.len) {
            if (level[order[i]] < at) {
                i += 1;
                continue;
            }
            var end = i;
            while (end < order.len and level[order[end]] >= at) end += 1;
            std.mem.reverse(u32, order[i..end]);
            i = end;
        }
    }
}

const Joining = enum { none, right, dual, causing, transparent };

fn joining(c: u21) Joining {
    return switch (c) {
        0x0622...0x0625, 0x0627, 0x0629, 0x062F...0x0632, 0x0648, 0x0671...0x0673, 0x0675...0x0677, 0x0688...0x0699, 0x06C0, 0x06C3...0x06CB, 0x06CD, 0x06CF, 0x06D2, 0x06D3, 0x06D5 => .right,
        0x0626, 0x0628, 0x062A...0x062E, 0x0633...0x063F, 0x0641...0x0647, 0x0649, 0x064A, 0x066E, 0x066F, 0x0678...0x0687, 0x069A...0x06BF, 0x06C1, 0x06C2, 0x06CC, 0x06CE, 0x06D0, 0x06D1, 0x06FA...0x06FC => .dual,
        0x0640, 0x200D => .causing,
        0x064B...0x065F, 0x0670, 0x0610...0x061A, 0x06D6...0x06DC, 0x06DF...0x06E4 => .transparent,
        else => .none,
    };
}

/// The `GSUB` feature for the shape of the letter at `i`; null if it has none.
pub fn form(text: []const u21, i: usize) ?*const [4]u8 {
    const own = joining(text[i]);
    if (own != .right and own != .dual) return null;
    var before = false;
    var j = i;
    while (j > 0) {
        j -= 1;
        const k = joining(text[j]);
        if (k == .transparent) continue;
        before = k == .dual or k == .causing;
        break;
    }
    var after = false;
    if (own == .dual) {
        for (text[i + 1 ..]) |c| {
            const k = joining(c);
            if (k == .transparent) continue;
            after = k != .none;
            break;
        }
    }
    return if (before and after) "medi" else if (before) "fina" else if (after) "init" else "isol";
}

test "hebrew runs backwards, its numbers forwards" {
    const t = std.testing;
    const text = [_]u21{ 'a', ' ', 0x5D0, 0x5D1, ' ', '1', '2', ' ', 'b' };
    var level: [text.len]u8 = undefined;
    levels(&text, false, &level);
    var order: [text.len]u32 = undefined;
    reorder(&level, &order);
    try t.expectEqualSlices(u32, &.{ 0, 1, 5, 6, 4, 3, 2, 7, 8 }, &order);
    try t.expectEqualStrings("init", form(&.{ 0x628, 0x627 }, 0).?);
    try t.expectEqualStrings("fina", form(&.{ 0x628, 0x64E, 0x627 }, 2).?);
    try t.expectEqualStrings("isol", form(&.{0x628}, 0).?);
}
