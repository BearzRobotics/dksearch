// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Context checks shared by the matching engines: empty-width assertions and
//! UTF-8 decoding around a position. They look at the whole haystack, so
//! they behave the same in every engine.

const std = @import("std");
const ast = @import("ast.zig");
const ByteSet = @import("byteset.zig").ByteSet;
const unicode = @import("unicode.zig");

/// True if the assertion holds at `pos`. `search_start` is where this
/// search began (for \\G).
pub fn check(a: ast.Assertion, hay: []const u8, pos: usize, search_start: usize, unicode_mode: bool) bool {
    return switch (a) {
        .line_start => pos == 0 or hay[pos - 1] == '\n',
        .line_end => pos == hay.len or hay[pos] == '\n',
        .text_start => pos == 0,
        .text_end => pos == hay.len,
        .text_end_or_final_newline => pos == hay.len or (pos + 1 == hay.len and hay[pos] == '\n'),
        .word_boundary => wordBefore(hay, pos, unicode_mode) != wordAfter(hay, pos, unicode_mode),
        .not_word_boundary => wordBefore(hay, pos, unicode_mode) == wordAfter(hay, pos, unicode_mode),
        .word_start => !wordBefore(hay, pos, unicode_mode) and wordAfter(hay, pos, unicode_mode),
        .word_end => wordBefore(hay, pos, unicode_mode) and !wordAfter(hay, pos, unicode_mode),
        .search_start => pos == search_start,
        .ucp_boundary => ucpWordBefore(hay, pos) != ucpWordAfter(hay, pos),
        .ucp_not_boundary => ucpWordBefore(hay, pos) == ucpWordAfter(hay, pos),
        .ascii_boundary => wordBefore(hay, pos, false) != wordAfter(hay, pos, false),
        .ascii_not_boundary => wordBefore(hay, pos, false) == wordAfter(hay, pos, false),
        .latin1_boundary => latin1Word(hay, pos, 1) != latin1Word(hay, pos, 0),
        .latin1_not_boundary => latin1Word(hay, pos, 1) == latin1Word(hay, pos, 0),
        .inner_line_start => pos == 0 or (pos < hay.len and hay[pos - 1] == '\n'),
    };
}

pub const Decoded = struct { cp: u21, len: u3 };

/// The well-formed UTF-8 character starting at `pos`, or null (end of input,
/// or an invalid or truncated sequence).
pub fn decodeAt(hay: []const u8, pos: usize) ?Decoded {
    if (pos >= hay.len) return null;
    const b = hay[pos];
    if (b < 0x80) return .{ .cp = b, .len = 1 };
    const len = std.unicode.utf8ByteSequenceLength(b) catch return null;
    if (hay.len - pos < len) return null;
    const cp = std.unicode.utf8Decode(hay[pos..][0..len]) catch return null;
    return .{ .cp = cp, .len = len };
}

/// The well-formed character that ends exactly at `pos`, if there is one.
pub fn decodeBefore(hay: []const u8, pos: usize) ?Decoded {
    if (pos == 0) return null;
    var start = pos - 1;
    // A character is at most 4 bytes: step back over continuation bytes.
    while (start > 0 and pos - start < 4 and hay[start] & 0xC0 == 0x80) start -= 1;
    const d = decodeAt(hay, start) orelse return null;
    return if (start + d.len == pos) d else null;
}

fn wordBefore(hay: []const u8, pos: usize, unicode_mode: bool) bool {
    if (pos == 0) return false;
    if (!unicode_mode or hay[pos - 1] < 0x80) return ByteSet.isWordByte(hay[pos - 1]);
    const d = decodeBefore(hay, pos) orelse return false;
    return unicode.isWord(d.cp);
}

fn wordAfter(hay: []const u8, pos: usize, unicode_mode: bool) bool {
    if (pos >= hay.len) return false;
    if (!unicode_mode or hay[pos] < 0x80) return ByteSet.isWordByte(hay[pos]);
    const d = decodeAt(hay, pos) orelse return false;
    return unicode.isWord(d.cp);
}

/// The character before `pos`; invalid UTF-8 is not a word character.
fn ucpWordBefore(hay: []const u8, pos: usize) bool {
    const d = decodeBefore(hay, pos) orelse return false;
    return unicode.isUcpWord(d.cp);
}

fn ucpWordAfter(hay: []const u8, pos: usize) bool {
    const d = decodeAt(hay, pos) orelse return false;
    return unicode.isUcpWord(d.cp);
}

/// Whether the byte `back` before `pos` is a word character as a code point.
fn latin1Word(hay: []const u8, pos: usize, back: usize) bool {
    if (pos < back or pos - back >= hay.len) return false;
    return unicode.isUcpWord(hay[pos - back]);
}
