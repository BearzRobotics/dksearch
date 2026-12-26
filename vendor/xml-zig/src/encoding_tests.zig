// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Tests of the input encodings of docs/decisions/0003-more-input-encodings.md that hold in every
//! build of `-Dencodings=`: what each level reads and refuses, and the rules that do not depend on
//! a table. The tests that need the WHATWG tables are in `encoding_tests_single_byte.zig`,
//! `encoding_tests_japanese.zig` and `encoding_tests_mixed.zig`, which are compiled only when the
//! build has the tables. The tables themselves are checked against Python's codecs and the WHATWG
//! index files by scripts/compare-codecs.py (not part of `zig build test`, which must not need
//! Python or a download).

const std = @import("std");
const xml = @import("root.zig");
const encodings = @import("encodings.zig");
const t = @import("tests.zig");
const testing = std.testing;
const Io = std.Io;

test {
    if (encodings.single_byte_enabled) _ = @import("encoding_tests_single_byte.zig");
    if (encodings.japanese_enabled) _ = @import("encoding_tests_japanese.zig");
    if (encodings.single_byte_enabled or encodings.japanese_enabled) _ = @import("encoding_tests_mixed.zig");
}

pub fn declaration(buf: []u8, label: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "<?xml version='1.0' encoding='{s}'?>", .{label}) catch unreachable;
}

/// The error of reading `src`, with where it was found, or null if it is accepted.
pub fn failure(src: []const u8, options: xml.Options) !?struct { err: xml.Error, line: u64, column: u64 } {
    var diag: xml.Diagnostic = .{};
    var r: Io.Reader = .fixed(src);
    var rd = xml.Reader.init(testing.allocator, &r, options, &diag);
    defer rd.deinit();
    while (true) {
        const ev = rd.next() catch |e| return .{ .err = e, .line = diag.line, .column = diag.column };
        if (ev == .end_of_document) return null;
    }
}

pub const sjis_doc = "<?xml version='1.0' encoding='Shift_JIS'?><\x93\xFA\x96{ \x91\xAE='\x92l\xB1&amp;\x95\\'>\x95\xB6\x8E\x9A\r\n\x95\\<!--\x92\x8D\x8E\xDF-->\x83e\x83X\x83g<![CDATA[\x82\xA0<]]><?\x8Ew\x8E\xA6 \x8C\xEA?><\x8B\xF3/>\r</\x93\xFA\x96{>";
pub const eucjp_doc = "<?xml version='1.0' encoding='EUC-JP'?><\xC6\xFC\xCB\xDC \xC2\xB0='\xC3\xCD\x8E\xB1&amp;\xC9\xBD'>\xCA\xB8\xBB\xFA\r\n\xC9\xBD<!--\xC3\xED\xBC\xE1-->\xA5\xC6\xA5\xB9\xA5\xC8<![CDATA[\xA4\xA2<]]><?\xBB\xD8\xBC\xA8 \xB8\xEC?><\xB6\xF5/>\r</\xC6\xFC\xCB\xDC>";
pub const japanese_utf8 = "<?xml version='1.0' encoding='UTF-8'?><日本 属='値ｱ&amp;表'>文字\r\n表<!--注釈-->テスト<![CDATA[あ<]]><?指示 語?><空/>\r</日本>";

test "a declared encoding is applied only by the XML declaration, and not against a mark or UTF-16" {
    // No declaration, no switch: bytes are UTF-8, so 0x93 is invalid.
    try testing.expectError(error.InvalidCharacter, t.drain("<a>\x93\xFA</a>", .{}));
    // A processing instruction that looks like a declaration is not one.
    try testing.expectError(error.InvalidCharacter, t.drain("<a><?pi encoding='Shift_JIS'?>\x93</a>", .{}));
    // A byte order mark of another encoding contradicts the declaration.
    for ([_][]const u8{ "Shift_JIS", "EUC-JP", "koi8-r", "ISO-8859-2" }) |label| {
        var buf: [64]u8 = undefined;
        var doc: [128]u8 = undefined;
        const bom = try std.fmt.bufPrint(&doc, "\xEF\xBB\xBF{s}<a/>", .{declaration(&buf, label)});
        try testing.expectError(error.UnsupportedEncoding, t.drain(bom, .{}));
    }
    // UTF-16 with a single-byte declaration, and UTF-8 declared as UTF-16.
    try testing.expectError(error.UnsupportedEncoding, t.drain("\xFF\xFE<\x00?\x00x\x00m\x00l\x00 \x00v\x00e\x00r\x00s\x00i\x00o\x00n\x00=\x00'\x001\x00.\x000\x00'\x00 \x00e\x00n\x00c\x00o\x00d\x00i\x00n\x00g\x00=\x00'\x00k\x00o\x00i\x008\x00-\x00r\x00'\x00?\x00>\x00<\x00a\x00/\x00>\x00", .{}));
    // Labels that mean something else in XML than in the standard keep the XML meaning.
    try testing.expectError(error.InvalidCharacter, t.drain("<?xml version='1.0' encoding='us-ascii'?><a>\xE9</a>", .{}));
    try testing.expectError(error.InvalidCharacter, t.drain("<?xml version='1.0' encoding='ascii'?><a>\xE9</a>", .{}));
    const latin1 = try t.firstText("<?xml version='1.0' encoding='ISO-8859-1'?><a>\x80\x81\xE9</a>", .{});
    defer testing.allocator.free(latin1);
    try testing.expectEqualStrings("\u{80}\u{81}\u{e9}", latin1); // not windows-1252's euro sign
    // UTF8 in any case, and nothing else is accepted for a name the standard does not list.
    for ([_][]const u8{ "UTF8", "utf8", "Utf-8", "x-unicode20utf8" }) |label| {
        var buf: [64]u8 = undefined;
        var doc: [128]u8 = undefined;
        try t.drain(try std.fmt.bufPrint(&doc, "{s}<a>\u{e9}</a>", .{declaration(&buf, label)}), .{});
    }
    for ([_][]const u8{ "utf_8", "GBK", "Big5", "EUC-KR", "ISO-2022-JP", "x-user-defined", "replacement" }) |label| {
        var buf: [64]u8 = undefined;
        var doc: [128]u8 = undefined;
        try testing.expectError(error.UnsupportedEncoding, t.drain(try std.fmt.bufPrint(&doc, "{s}<a/>", .{declaration(&buf, label)}), .{}));
    }
}

// Each level reads exactly what it says and refuses the rest with `UnsupportedEncoding` (never
// decoding with a table that is not in the build).
test "what the build's encoding level reads, and refuses" {
    const Case = struct { label: []const u8, bytes: []const u8, needs: enum { core, single_byte, japanese } };
    const cases = [_]Case{
        .{ .label = "windows-1252", .bytes = "\x93", .needs = .core },
        .{ .label = "CP1252", .bytes = "\x93", .needs = .core },
        .{ .label = "ISO-8859-1", .bytes = "\xE9", .needs = .core },
        .{ .label = "UTF8", .bytes = "\xC3\xA9", .needs = .core },
        .{ .label = "koi8-r", .bytes = "\xC1", .needs = .single_byte },
        .{ .label = "windows-1251", .bytes = "\xC0", .needs = .single_byte },
        .{ .label = "ISO-8859-2", .bytes = "\xB1", .needs = .single_byte },
        .{ .label = "iso-8859-9", .bytes = "\xFD", .needs = .single_byte },
        .{ .label = "Shift_JIS", .bytes = "\x93\xFA", .needs = .japanese },
        .{ .label = "EUC-JP", .bytes = "\xC6\xFC", .needs = .japanese },
        .{ .label = "sjis", .bytes = "\xB1", .needs = .japanese },
    };
    for (cases) |c| {
        var buf: [64]u8 = undefined;
        var doc: [128]u8 = undefined;
        const src = try std.fmt.bufPrint(&doc, "{s}<a>{s}</a>", .{ declaration(&buf, c.label), c.bytes });
        const read = switch (c.needs) {
            .core => true,
            .single_byte => encodings.single_byte_enabled,
            .japanese => encodings.japanese_enabled,
        };
        if (read) {
            t.drain(src, .{}) catch |e| {
                std.debug.print("{s} should be read\n", .{c.label});
                return e;
            };
        } else {
            testing.expectError(error.UnsupportedEncoding, t.drain(src, .{})) catch |e| {
                std.debug.print("{s} should be refused\n", .{c.label});
                return e;
            };
            // Where: the declaration's encoding name.
            const got = (try failure(src, .{})).?;
            try testing.expectEqual(@as(u64, 31), got.column);
        }
    }
}

test "core: Shift_JIS and the single-byte encodings are refused without a table" {
    if (encodings.japanese_enabled and encodings.single_byte_enabled) return error.SkipZigTest;
    // The shape of the case the maintainer asked for: a Shift_JIS declaration with Shift_JIS bytes.
    const sjis = "<?xml version='1.0' encoding='Shift_JIS'?><a>\x93\xFA\x96{</a>";
    const r = t.drain(sjis, .{});
    if (encodings.japanese_enabled) try r else try testing.expectError(error.UnsupportedEncoding, r);
    const koi = "<?xml version='1.0' encoding='koi8-r'?><a>\xC1</a>";
    const r2 = t.drain(koi, .{});
    if (encodings.single_byte_enabled) try r2 else try testing.expectError(error.UnsupportedEncoding, r2);
}

test "windows-1252 is the same in every build, and cannot be refused for a byte" {
    var all: [128]u8 = undefined;
    for (&all, 0..) |*b, i| b.* = @intCast(0x80 + i);
    var doc: [256]u8 = undefined;
    const src = try std.fmt.bufPrint(&doc, "<?xml version='1.0' encoding='windows-1252'?><a>{s}</a>", .{&all});
    const got = try t.firstText(src, .{});
    defer testing.allocator.free(got);
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(testing.allocator);
    for (encodings.windows1252) |u| {
        var b: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(u, &b);
        try want.appendSlice(testing.allocator, b[0..n]);
    }
    try testing.expectEqualStrings(want.items, got);
}
