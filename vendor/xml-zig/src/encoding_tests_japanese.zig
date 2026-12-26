// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Tests of Shift_JIS and EUC-JP (compiled only when the build has them).

const std = @import("std");
const xml = @import("root.zig");
const encodings = @import("encodings.zig");
const t = @import("tests.zig");
const core = @import("encoding_tests.zig");
const testing = std.testing;
const Io = std.Io;
const declaration = core.declaration;
const failure = core.failure;
const sjis_doc = core.sjis_doc;
const eucjp_doc = core.eucjp_doc;
const japanese_utf8 = core.japanese_utf8;

// Generated with Python's shift_jis / euc_jp from the same text: names, attribute values, text,
// comments, CDATA, a processing instruction and an empty element, all in Japanese, with CR LF and
// a lone CR. The Shift_JIS one has trail bytes that are ASCII characters ('{', 'l', '\\', 'w', 'e').

fn expectJapanese(src: []const u8, label: []const u8) !void {
    const in_utf8 = try t.transcriptOf(japanese_utf8);
    defer testing.allocator.free(in_utf8);
    // Only the declaration's own text differs between the two.
    const bracketed = try std.fmt.allocPrint(testing.allocator, "[{s}]", .{label});
    defer testing.allocator.free(bracketed);
    const want = try std.mem.replaceOwned(u8, testing.allocator, in_utf8, "[UTF-8]", bracketed);
    defer testing.allocator.free(want);
    try testing.expect(std.mem.indexOf(u8, want, "[日本|") != null);
    // The whole document, in memory and through every buffer and chunk size.
    const got = try t.transcriptOf(src);
    defer testing.allocator.free(got);
    // The declaration is read as UTF-8 either way; its text is the same.
    try testing.expectEqualStrings(want, got);
    try t.expectSameHoweverRead(src, want);
}

test "Shift_JIS documents are read, with names, text and ASCII-valued trail bytes" {
    try expectJapanese(sjis_doc, "Shift_JIS");
}

test "EUC-JP documents are read" {
    try expectJapanese(eucjp_doc, "EUC-JP");
}

test "Shift_JIS and EUC-JP: katakana, JIS X 0212, 0x80, and bytes the standard maps specially" {
    const sj = try t.firstText("<?xml version='1.0' encoding='sjis'?><a>\xB1\xDF\x80\x81@\xF0\x40</a>", .{});
    defer testing.allocator.free(sj);
    // 0xB1 0xDF: half-width katakana; 0x80: U+0080; 0x81 0x40: ideographic space; 0xF0 0x40: private use U+E000.
    try testing.expectEqualStrings("\u{ff71}\u{ff9f}\u{80}\u{3000}\u{e000}", sj);
}

test "EUC-JP: JIS X 0212 after 0x8F, and half-width katakana after 0x8E" {
    const got = try t.firstText("<?xml version='1.0' encoding='euc-jp'?><a>\x8F\xB0\xA1\x8E\xB1\xA4\xA2</a>", .{});
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("\u{4e02}\u{ff71}\u{3042}", got);
}

test "malformed Shift_JIS and EUC-JP are errors, never replacement characters" {
    const decl_s = "<?xml version='1.0' encoding='Shift_JIS'?>";
    const decl_e = "<?xml version='1.0' encoding='EUC-JP'?>";
    const Case = struct { src: []const u8, err: xml.Error };
    const cases = [_]Case{
        .{ .src = decl_s ++ "<a>\x81", .err = error.UnexpectedEof }, // lead byte, then the end
        .{ .src = decl_s ++ "<a>\x81</a>", .err = error.InvalidCharacter }, // trail byte out of range
        .{ .src = decl_s ++ "<a>\x81\x7F</a>", .err = error.InvalidCharacter },
        .{ .src = decl_s ++ "<a>\xFD</a>", .err = error.InvalidCharacter },
        .{ .src = decl_s ++ "<a>\xFF</a>", .err = error.InvalidCharacter },
        .{ .src = decl_s ++ "<a>\xEF\xFC</a>", .err = error.InvalidCharacter }, // pointer with no character
        .{ .src = decl_s ++ "<a>\x81\x01</a>", .err = error.InvalidCharacter },
        .{ .src = decl_e ++ "<a>\xA4</a>", .err = error.InvalidCharacter }, // trail is ASCII
        .{ .src = decl_e ++ "<a>\xA4", .err = error.UnexpectedEof },
        .{ .src = decl_e ++ "<a>\x8E", .err = error.UnexpectedEof },
        .{ .src = decl_e ++ "<a>\x8F\xB0", .err = error.UnexpectedEof },
        .{ .src = decl_e ++ "<a>\x8E\xE0</a>", .err = error.InvalidCharacter },
        .{ .src = decl_e ++ "<a>\x80</a>", .err = error.InvalidCharacter },
        .{ .src = decl_e ++ "<a>\xFF\xA1</a>", .err = error.InvalidCharacter },
        .{ .src = decl_e ++ "<a>\x8F\x41\xA1</a>", .err = error.InvalidCharacter },
        .{ .src = decl_e ++ "<a>\xA1\xFF</a>", .err = error.InvalidCharacter },
        // A decoded character must still be an XML Char: U+0000 cannot be, nor can a control.
        .{ .src = decl_s ++ "<a>\x01</a>", .err = error.InvalidCharacter },
        .{ .src = decl_e ++ "<a>\x00</a>", .err = error.InvalidCharacter },
    };
    for (cases) |c| {
        const got = try failure(c.src, .{});
        const got_err: ?xml.Error = if (got) |g| g.err else null;
        testing.expectEqual(@as(?xml.Error, c.err), got_err) catch |e| {
            std.debug.print("case {any}\n", .{c.src});
            return e;
        };
    }
}

test "every two-byte sequence of Shift_JIS and EUC-JP is decoded or refused as the tables say" {
    var doc: [64]u8 = undefined;
    for ([_][]const u8{ "Shift_JIS", "EUC-JP" }) |label| {
        const sjis = label[0] == 'S';
        var decl_buf: [64]u8 = undefined;
        const decl = declaration(&decl_buf, label);
        @memcpy(doc[0..decl.len], decl);
        @memcpy(doc[decl.len..][0..3], "<a>");
        const at = decl.len + 3;
        @memcpy(doc[at + 2 ..][0..4], "</a>");
        var decoded: usize = 0;
        for (0..256) |lead| for (0..256) |trail| {
            doc[at] = @intCast(lead);
            doc[at + 1] = @intCast(trail);
            const src = doc[0 .. at + 6];
            const expected: ?u16 = if (sjis) blk: {
                // Two bytes may also be two characters: ASCII, 0x80 or katakana, then the next byte.
                break :blk encodings.shiftJisPair(@intCast(lead), @intCast(trail));
            } else encodings.eucJpPair(@intCast(lead), @intCast(trail), false);
            const single = if (sjis)
                (lead <= 0x80 or (lead >= 0xA1 and lead <= 0xDF))
            else
                lead < 0x80;
            if (single) continue; // covered by the single-byte checks; the second byte is a new character
            if (!sjis and lead == 0x8E) continue; // katakana pairs, below
            if (!sjis and lead == 0x8F) continue; // three bytes
            const result = try failure(src, .{});
            if (expected != null) {
                decoded += 1;
                try testing.expect(result == null);
                const text = try t.firstText(src, .{});
                defer testing.allocator.free(text);
                var want: [4]u8 = undefined;
                const n = try std.unicode.utf8Encode(expected.?, &want);
                // U+E000... and the rest are all valid XML Chars; so is every mapped character.
                try testing.expectEqualStrings(want[0..n], text);
            } else {
                try testing.expect(result != null);
                try testing.expectEqual(error.InvalidCharacter, result.?.err);
            }
        };
        // 7000 or so characters in each; a table that lost its content would show here.
        try testing.expect(decoded > 6000);
    }
}

test "positions and limits count the UTF-8 form, however the document is encoded" {
    // The declaration is 42 bytes; <a> three more; each kanji below is 3 bytes in UTF-8 and 2 in Shift_JIS.
    const decl = "<?xml version='1.0' encoding='Shift_JIS'?>";
    const src = decl ++ "<a>\x93\xFA\x96{\xFF</a>";
    const got = (try failure(src, .{})).?;
    try testing.expectEqual(error.InvalidCharacter, got.err);
    try testing.expectEqual(@as(u64, 1), got.line);
    try testing.expectEqual(@as(u64, decl.len + 3 + 6 + 1), got.column); // after two kanji of three bytes each
    // The name limit (here on a name of two kanji) counts UTF-8 bytes: the same limits give the same results as for the UTF-8 form.
    const ok = decl ++ "<\x93\xFA\x96{/>";
    const ok_utf8 = "<?xml version='1.0' encoding='UTF-8'?><\u{65e5}\u{672c}/>";
    var refused: usize = 0;
    for (1..13) |limit| {
        const a = try failure(ok, .{ .max_name_bytes = @intCast(limit) });
        const b = try failure(ok_utf8, .{ .max_name_bytes = @intCast(limit) });
        try testing.expectEqual(b == null, a == null);
        if (a != null) refused += 1;
    }
    try testing.expect(refused > 0 and refused < 12); // the limit mattered, and was not always exceeded
    // The input limit counts the bytes of the file (4 for the two kanji), not of the UTF-8 form.
    try testing.expect((try failure(ok, .{ .max_input_bytes = ok.len })) == null);
    try testing.expectEqual(error.LimitExceeded, (try failure(ok, .{ .max_input_bytes = ok.len - 1 })).?.err);
    // A second line: a column restarts after the line end, and counts UTF-8 bytes too.
    const eucjp = "<?xml version='1.0' encoding='EUC-JP'?><a>\r\n\xC6\xFC<b></a>";
    const second = (try failure(eucjp, .{})).?;
    try testing.expectEqual(error.MismatchedTag, second.err);
    try testing.expectEqual(@as(u64, 2), second.line);
}

test "the Shift_JIS and EUC-JP pairs of well-known characters" {
    // 日 U+65E5 is 0x93FA in Shift_JIS and 0xC6FC in EUC-JP; 亜 U+4E9C is the first kanji.
    try testing.expectEqual(@as(?u16, 0x65E5), encodings.shiftJisPair(0x93, 0xFA));
    try testing.expectEqual(@as(?u16, 0x65E5), encodings.eucJpPair(0xC6, 0xFC, false));
    try testing.expectEqual(@as(?u16, 0x4E9C), encodings.shiftJisPair(0x88, 0x9F));
    // The private use range of Shift_JIS: lead 0xF0 trail 0x40 is pointer 8836.
    try testing.expectEqual(@as(?u16, 0xE000), encodings.shiftJisPair(0xF0, 0x40));
    try testing.expectEqual(@as(?u16, null), encodings.shiftJisPair(0x81, 0x7F));
    try testing.expectEqual(@as(?u16, null), encodings.eucJpPair(0xA1, 0x20, false));
    try testing.expectEqual(encodings.Declared.shift_jis, encodings.lookup("sjis").?);
    try testing.expectEqual(encodings.Declared.euc_jp, encodings.lookup("EUC-JP").?);
}
