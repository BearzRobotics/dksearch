// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Keeping control characters out of text that will be shown. A book chooses
//! its titles and file names, and a terminal obeys what it is sent: C0, DEL
//! and C1 (U+0080 to U+009F, which include the CSI and OSC introducers) are
//! removed, and bytes that are not UTF-8 become U+FFFD.

const std = @import("std");
const mem = std.mem;

pub const Lines = enum {
    /// Tabs and line breaks become spaces.
    one,
    /// Tabs and line feeds are kept.
    many,
};

pub fn isControl(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7f and cp < 0xa0);
}

fn isClean(s: []const u8, lines: Lines) bool {
    var view = std.unicode.Utf8View.init(s) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (isControl(cp) and !(lines == .many and (cp == '\t' or cp == '\n'))) return false;
    }
    return true;
}

/// The next character of `s` from `i`; U+FFFD for a byte that is not UTF-8.
pub fn decode(s: []const u8, i: *usize) u21 {
    const n = std.unicode.utf8ByteSequenceLength(s[i.*]) catch {
        i.* += 1;
        return 0xFFFD;
    };
    if (i.* + n <= s.len) {
        if (std.unicode.utf8Decode(s[i.*..][0..n])) |cp| {
            i.* += n;
            return cp;
        } else |_| {}
    }
    i.* += 1;
    return 0xFFFD;
}

/// `s` without control characters: `s` itself if it has none, else a copy.
pub fn clean(a: mem.Allocator, s: []const u8, lines: Lines) mem.Allocator.Error![]const u8 {
    if (isClean(s, lines)) return s;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        var cp = decode(s, &i);
        if (isControl(cp)) {
            if (cp == '\t' or cp == '\n' or cp == '\r') {
                if (lines == .one) cp = ' ' else if (cp == '\r') continue;
            } else continue;
        }
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        try out.appendSlice(a, buf[0..n]);
    }
    return out.toOwnedSlice(a);
}

const testing = std.testing;

test "control characters are removed" {
    const hostile = "a\x1b]0;x\x07b\r\n\tc\u{9b}d\x7f\x9be";
    const one = try clean(testing.allocator, hostile, .one);
    defer testing.allocator.free(one);
    try testing.expectEqualStrings("a]0;xb   cd\u{FFFD}e", one);
    const many = try clean(testing.allocator, hostile, .many);
    defer testing.allocator.free(many);
    try testing.expectEqualStrings("a]0;xb\n\tcd\u{FFFD}e", many);
    // Nothing to do: no copy.
    const plain = "plain \u{e9}";
    try testing.expectEqual(plain.ptr, (try clean(testing.allocator, plain, .one)).ptr);
}
