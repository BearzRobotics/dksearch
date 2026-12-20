// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Input encodings besides UTF-8 and UTF-16: what a declared `encoding="..."` means, and the
//! character tables of the WHATWG Encoding Standard (https://encoding.spec.whatwg.org/), which
//! `encoding_data.zig` holds. See docs/decisions/0003-more-input-encodings.md.
//!
//! The build option `-Dencodings=` (build.zig) chooses which tables exist in the build:
//! `core` has none (UTF-8, US-ASCII, UTF-16, ISO-8859-1 and windows-1252 only, the last from the
//! 32-entry table below), `single-byte` adds the WHATWG single-byte encodings, `japanese` adds
//! Shift_JIS and EUC-JP, `all` both. The default is `core`. `encoding_data.zig` is not even imported when
//! neither is on, so that its tables, and its BSD-3-Clause licence terms (NOTICE), are not part of
//! a `core` build. A label whose table is absent is not found: `lookup` returns null, which the
//! reader reports as `error.UnsupportedEncoding`; nothing is ever decoded with a table that is not
//! there.
//!
//! The byte-by-byte decoding itself is in `reader.zig`, because it takes its bytes from the
//! reader's counted input; this file is pure data and lookups.

const std = @import("std");
const options = @import("xml_options");

/// Whether the WHATWG single-byte tables are in this build.
pub const single_byte_enabled: bool = options.single_byte;
/// Whether Shift_JIS and EUC-JP are in this build.
pub const japanese_enabled: bool = options.japanese;

const data = if (options.single_byte or options.japanese) @import("encoding_data.zig") else struct {};

/// The names of the single-byte encodings of the standard (a placeholder when they are not in the
/// build, so that nothing can be named).
pub const Name = if (options.single_byte) data.Name else enum { none };

/// What a declared encoding name asks for.
pub const Declared = union(enum) {
    utf8,
    /// `us-ascii`: UTF-8 input in which every byte of 0x80 or more is an error.
    ascii,
    /// ISO-8859-1 proper: every byte is the code point of the same value (not windows-1252).
    latin1,
    /// `utf-16`: either byte order, found from the byte order mark or the first characters.
    utf16,
    utf16le,
    utf16be,
    /// windows-1252, which every build has (`windows1252`).
    windows1252,
    /// A WHATWG single-byte encoding (only with `single-byte`).
    single_byte: Name,
    shift_jis,
    euc_jp,
};

/// An index entry the standard leaves unmapped (no character has this code unit).
pub const undefined_unit: u16 = 0xFFFF;

/// The characters of bytes 0x80-0x9F in windows-1252. Table: the WHATWG Encoding Standard's
/// `windows-1252` index (https://encoding.spec.whatwg.org/#windows-1252), which maps the five bytes
/// Microsoft left unassigned (0x81, 0x8D, 0x8F, 0x90, 0x9D) to the C1 control of the same value, as
/// browsers do. (A test compares it with the generated table when that is in the build.)
const windows1252_high = [32]u16{
    0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
    0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
    0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
    0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
};

/// Bytes 0x80-0xFF of windows-1252 as UTF-16 code units: the table above, then Latin-1.
pub const windows1252: [128]u16 = blk: {
    var t: [128]u16 = undefined;
    for (&t, 0..) |*u, i| u.* = if (i < 32) windows1252_high[i] else 0x80 + i;
    break :blk t;
};

/// The labels that XML gives its own meaning, as it always had, where the WHATWG table folds them
/// into windows-1252 (a browser has to read mislabelled HTML; an XML processor is told the
/// truth): the standard's labels of US-ASCII and of ISO-8859-1, plus `latin-1` (not in the standard).
const xml_ascii = [_][]const u8{ "us-ascii", "ascii", "ansi_x3.4-1968" };
const xml_latin1 = [_][]const u8{
    "iso-8859-1",  "iso8859-1", "iso88591", "iso_8859-1", "iso_8859-1:1987", "iso-ir-100",
    "csisolatin1", "l1",        "latin1",   "latin-1",    "cp819",           "ibm819",
};
/// The standard's labels of UTF-8, UTF-16 and windows-1252, which every build knows (they are
/// names, listed here so that a `core` build does not need the generated label table).
const utf8_labels = [_][]const u8{ "utf-8", "utf8", "unicode-1-1-utf-8", "unicode11utf8", "unicode20utf8", "x-unicode20utf8" };
/// `utf-16` is the XML name for "either order"; the standard's label of the same name means
/// little-endian, but only when there is no byte order mark, which XML handles by detection.
/// The other labels of the standard's UTF-16LE and UTF-16BE are taken the same way: they are
/// accepted for a document detected as UTF-16 in either order, and only `utf-16le` and `utf-16be`
/// (handled in `lookup`) are strict.
const utf16_labels = [_][]const u8{ "utf-16", "ucs-2", "unicode", "csunicode", "iso-10646-ucs-2", "unicodefeff", "unicodefffe" };
const windows1252_labels = [_][]const u8{ "windows-1252", "cp1252", "x-cp1252" };

/// The meaning of a declared encoding name, compared without regard to ASCII case (XML 1.0 4.3.3:
/// encoding names are case-insensitive); null if the name is not read: not a label of the
/// standard, an encoding this library does not have, or one whose tables this build leaves out.
pub fn lookup(name: []const u8) ?Declared {
    const eql = std.ascii.eqlIgnoreCase;
    for (xml_ascii) |l| if (eql(name, l)) return .ascii;
    for (xml_latin1) |l| if (eql(name, l)) return .latin1;
    for (utf8_labels) |l| if (eql(name, l)) return .utf8;
    if (eql(name, "utf-16le")) return .utf16le;
    if (eql(name, "utf-16be")) return .utf16be;
    for (utf16_labels) |l| if (eql(name, l)) return .utf16;
    for (windows1252_labels) |l| if (eql(name, l)) return .windows1252;
    if (comptime options.single_byte or options.japanese) {
        for (data.labels) |l| {
            if (!eql(name, l.label)) continue;
            switch (l.name) {
                .shift_jis => return if (comptime options.japanese) .shift_jis else null,
                .euc_jp => return if (comptime options.japanese) .euc_jp else null,
                // Handled above, from the same labels.
                .utf_8, .utf_16le, .utf_16be, .windows_1252 => return null,
                else => {
                    if (comptime options.single_byte) return .{ .single_byte = l.name };
                    return null;
                },
            }
        }
    }
    return null;
}

/// Bytes 0x80-0xFF of a single-byte encoding as UTF-16 code units (`undefined_unit` for a byte
/// the encoding leaves undefined). Only with `single-byte`; a build without it never has a `Name`.
pub fn singleByteTable(name: Name) *const [128]u16 {
    if (comptime options.single_byte) {
        return &data.single_byte[@backingInt(name) - data.single_byte_first];
    } else unreachable;
}

/// The character of `index-jis0208` at a pointer, if any.
pub fn jis0208(pointer: usize) ?u16 {
    if (comptime options.japanese) {
        if (pointer >= data.jis0208.len) return null;
        const u = data.jis0208[pointer];
        return if (u == undefined_unit) null else u;
    } else return null;
}

/// The character of `index-jis0212` at a pointer, if any.
pub fn jis0212(pointer: usize) ?u16 {
    if (comptime options.japanese) {
        if (pointer >= data.jis0212.len) return null;
        const u = data.jis0212[pointer];
        return if (u == undefined_unit) null else u;
    } else return null;
}

/// Shift_JIS, two-byte form: the character for lead byte `lead` (0x81-0x9F, 0xE0-0xFC) and
/// trail byte `trail` (0x40-0x7E, 0x80-0xFC), following the standard's decoder
/// (section 13.3.1): the pointer is into `index-jis0208`, except that the 1880 pointers
/// 8836-10715 are the private use characters U+E000 on.
pub fn shiftJisPair(lead: u8, trail: u8) ?u16 {
    if (!((lead >= 0x81 and lead <= 0x9F) or (lead >= 0xE0 and lead <= 0xFC))) return null;
    if (!((trail >= 0x40 and trail <= 0x7E) or (trail >= 0x80 and trail <= 0xFC))) return null;
    const lead_offset: usize = if (lead < 0xA0) 0x81 else 0xC1;
    const offset: usize = if (trail < 0x7F) 0x40 else 0x41;
    const pointer = (@as(usize, lead) - lead_offset) * 188 + trail - offset;
    if (pointer >= 8836 and pointer <= 10715) return @intCast(0xE000 - 8836 + pointer);
    return jis0208(pointer);
}

/// EUC-JP, two-byte form: lead and trail bytes both 0xA1-0xFE (section 13.1.1); `jis0212` selects
/// the supplementary kanji (after a 0x8F byte).
pub fn eucJpPair(lead: u8, trail: u8, supplementary: bool) ?u16 {
    if (lead < 0xA1 or lead > 0xFE or trail < 0xA1 or trail > 0xFE) return null;
    const pointer = (@as(usize, lead) - 0xA1) * 94 + trail - 0xA1;
    return if (supplementary) jis0212(pointer) else jis0208(pointer);
}

const testing = std.testing;

test "labels every build understands, with the XML meaning of the ones the standard folds" {
    try testing.expectEqual(Declared.utf8, lookup("UTF8").?);
    try testing.expectEqual(Declared.utf8, lookup("Unicode-1-1-UTF-8").?);
    try testing.expectEqual(Declared.ascii, lookup("US-ASCII").?);
    try testing.expectEqual(Declared.latin1, lookup("ISO-8859-1").?);
    try testing.expectEqual(Declared.latin1, lookup("latin1").?);
    try testing.expectEqual(Declared.windows1252, lookup("cp1252").?);
    try testing.expectEqual(Declared.windows1252, lookup("Windows-1252").?);
    try testing.expectEqual(Declared.utf16, lookup("utf-16").?);
    try testing.expectEqual(Declared.utf16le, lookup("UTF-16LE").?);
    // Not read by any build: Chinese and Korean encodings, ISO-2022-JP, the standard's
    // `replacement` labels, x-user-defined, names that are not labels at all, and a label with
    // stray white space.
    for ([_][]const u8{ "gbk", "big5", "euc-kr", "iso-2022-jp", "hz-gb-2312", "x-user-defined", "ebcdic", "utf_8", "", " utf-8" }) |n|
        try testing.expectEqual(@as(?Declared, null), lookup(n));
}

test "windows-1252 has the 0x80-0x9F characters the reader always had" {
    try testing.expectEqual(@as(u16, 0x20AC), windows1252[0x80 - 0x80]);
    try testing.expectEqual(@as(u16, 0x0081), windows1252[0x81 - 0x80]);
    try testing.expectEqual(@as(u16, 0x0178), windows1252[0x9F - 0x80]);
    try testing.expectEqual(@as(u16, 0x00A0), windows1252[0xA0 - 0x80]);
    try testing.expectEqual(@as(u16, 0x00FF), windows1252[0xFF - 0x80]);
}
