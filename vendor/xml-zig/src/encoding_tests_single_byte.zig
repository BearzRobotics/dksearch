// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Tests of the WHATWG single-byte tables (compiled only when the build has them).

const std = @import("std");
const xml = @import("root.zig");
const encodings = @import("encodings.zig");
const t = @import("tests.zig");
const core = @import("encoding_tests.zig");
const testing = std.testing;
const Io = std.Io;
const declaration = core.declaration;
const failure = core.failure;
const data = @import("encoding_data.zig");

test "every label of a single-byte encoding decodes all its defined bytes as the table says" {
    var buf: [64]u8 = undefined;
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(testing.allocator);
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(testing.allocator);
    for (data.labels) |l| {
        const name = switch (encodings.lookup(l.label) orelse continue) {
            .single_byte => |n| n,
            else => continue,
        };
        const table = encodings.singleByteTable(name);
        doc.clearRetainingCapacity();
        want.clearRetainingCapacity();
        try doc.appendSlice(testing.allocator, declaration(&buf, l.label));
        try doc.appendSlice(testing.allocator, "<a>");
        for (table, 0..) |unit, i| {
            if (unit == encodings.undefined_unit) continue;
            try doc.append(testing.allocator, @intCast(0x80 + i));
            var u8buf: [4]u8 = undefined;
            const n = try std.unicode.utf8Encode(unit, &u8buf);
            try want.appendSlice(testing.allocator, u8buf[0..n]);
        }
        try doc.appendSlice(testing.allocator, "</a>");
        const got = try t.firstText(doc.items, .{});
        defer testing.allocator.free(got);
        testing.expectEqualStrings(want.items, got) catch |e| {
            std.debug.print("label {s}\n", .{l.label});
            return e;
        };
    }
}

test "single-byte encodings: ASCII below 0x80, and well-known characters above" {
    const cases = [_]struct { label: []const u8, bytes: []const u8, text: []const u8 }{
        .{ .label = "ISO-8859-2", .bytes = "\xB1\xE8\xF8", .text = "\u{105}\u{10d}\u{159}" },
        .{ .label = "iso8859-15", .bytes = "\xA4\xBD", .text = "\u{20ac}\u{153}" },
        .{ .label = "windows-1251", .bytes = "\xCF\xF0\xE8\xE2\xE5\xF2", .text = "\u{41f}\u{440}\u{438}\u{432}\u{435}\u{442}" },
        .{ .label = "koi8-r", .bytes = "\xF0\xD2\xC9\xD7\xC5\xD4", .text = "\u{41f}\u{440}\u{438}\u{432}\u{435}\u{442}" },
        .{ .label = "KOI8-U", .bytes = "\xA4\xA6", .text = "\u{454}\u{456}" },
        .{ .label = "ibm866", .bytes = "\x80\xA0", .text = "\u{410}\u{430}" },
        .{ .label = "macintosh", .bytes = "\x80\x8E", .text = "\u{c4}\u{e9}" },
        .{ .label = "x-mac-cyrillic", .bytes = "\x80\xDF", .text = "\u{410}\u{44f}" },
        .{ .label = "windows-874", .bytes = "\xA1\xE0", .text = "\u{e01}\u{e40}" },
        .{ .label = "windows-1253", .bytes = "\xE1\xE2", .text = "\u{3b1}\u{3b2}" },
        .{ .label = "windows-1254", .bytes = "\xD0\xFD", .text = "\u{11e}\u{131}" },
        .{ .label = "ISO-8859-9", .bytes = "\xD0\xFD", .text = "\u{11e}\u{131}" }, // folded into windows-1254, as the standard says
        .{ .label = "windows-1255", .bytes = "\xE0", .text = "\u{5d0}" },
        .{ .label = "windows-1256", .bytes = "\xC7", .text = "\u{627}" },
        .{ .label = "windows-1257", .bytes = "\xE0", .text = "\u{105}" },
        .{ .label = "windows-1258", .bytes = "\xD0", .text = "\u{110}" },
        .{ .label = "windows-1250", .bytes = "\x8A", .text = "\u{160}" },
        .{ .label = "iso-8859-7", .bytes = "\xE1", .text = "\u{3b1}" },
        .{ .label = "iso-8859-16", .bytes = "\xA4", .text = "\u{20ac}" },
        .{ .label = "UTF8", .bytes = "\xC3\xA9", .text = "\u{e9}" },
    };
    for (cases) |c| {
        var buf: [64]u8 = undefined;
        var doc: [128]u8 = undefined;
        const src = try std.fmt.bufPrint(&doc, "{s}<a>x{s}y</a>", .{ declaration(&buf, c.label), c.bytes });
        const got = try t.firstText(src, .{});
        defer testing.allocator.free(got);
        var want: [32]u8 = undefined;
        const w = try std.fmt.bufPrint(&want, "x{s}y", .{c.text});
        testing.expectEqualStrings(w, got) catch |e| {
            std.debug.print("label {s}\n", .{c.label});
            return e;
        };
    }
}

test "a byte a single-byte encoding leaves undefined is an error at its position" {
    var undefined_bytes: usize = 0;
    var buf: [64]u8 = undefined;
    var doc: [128]u8 = undefined;
    for (std.enums.values(encodings.Name)[data.single_byte_first..]) |name| {
        const table = encodings.singleByteTable(name);
        for (table, 0..) |unit, i| {
            if (unit != encodings.undefined_unit) continue;
            undefined_bytes += 1;
            var label_buf: [32]u8 = undefined;
            const label = std.ascii.upperString(&label_buf, @tagName(name));
            // `iso_8859_2` is the Zig name; the label has hyphens.
            for (label) |*c| if (c.* == '_') {
                c.* = '-';
            };
            const decl = declaration(&buf, label);
            const src2 = try std.fmt.bufPrint(&doc, "{s}<a>{c}</a>", .{ decl, @as(u8, @intCast(0x80 + i)) });
            // The first byte of the text is the undefined one, at column decl.len + 4.
            const got = (try failure(src2, .{})) orelse return error.TestExpectedError;
            testing.expectEqual(error.InvalidCharacter, got.err) catch |e| {
                std.debug.print("{s} byte {x}\n", .{ label, 0x80 + i });
                return e;
            };
            try testing.expectEqual(@as(u64, decl.len + 4), got.column);
        }
    }
    // ISO-8859-3 alone leaves seven bytes undefined; the count is the standard's.
    try testing.expect(undefined_bytes > 20);
}

test "the same document in every single-byte encoding gives the same events however it is read" {
    var buf: [64]u8 = undefined;
    for (data.labels) |l| {
        switch (encodings.lookup(l.label) orelse continue) {
            .single_byte => {},
            else => continue,
        }
        // One label per encoding is enough: the first of each name.
        const first = for (data.labels) |m| {
            if (m.name == l.name) break m.label;
        } else unreachable;
        if (!std.mem.eql(u8, first, l.label)) continue;
        var doc: [256]u8 = undefined;
        const src = try std.fmt.bufPrint(&doc, "{s}<r a='x\r\n\x80\xA0'>\r\n\xA1 \xFE<!--\xC0\xC1--><?p \xE0?><![CDATA[\xD0\r]]>&amp;</r>", .{declaration(&buf, l.label)});
        // Replace what the encoding leaves undefined, so that the document is valid in each.
        var fixed: [256]u8 = undefined;
        @memcpy(fixed[0..src.len], src);
        const table = encodings.singleByteTable(l.name);
        const decl_len = declaration(&buf, l.label).len;
        for (fixed[decl_len..src.len]) |*b| {
            if (b.* >= 0x80 and table[b.* - 0x80] == encodings.undefined_unit) b.* = 0xA0;
        }
        const want = try t.transcriptOf(fixed[0..src.len]);
        defer testing.allocator.free(want);
        t.expectSameHoweverRead(fixed[0..src.len], want) catch |e| {
            std.debug.print("encoding {s}\n", .{l.label});
            return e;
        };
    }
}

test "the generated windows-1252 table is the one every build has" {
    const generated = encodings.singleByteTable(.windows_1252);
    try testing.expectEqualSlices(u16, generated, &encodings.windows1252);
}

test "every label of the table resolves to its own encoding unless XML overrides it" {
    for (data.labels) |l| {
        const got = encodings.lookup(l.label) orelse {
            // Only what this build leaves out may be missing: Shift_JIS and EUC-JP.
            try testing.expect(!encodings.japanese_enabled and (l.name == .shift_jis or l.name == .euc_jp));
            continue;
        };
        switch (got) {
            .ascii, .latin1, .windows1252 => try testing.expectEqual(data.Name.windows_1252, l.name),
            .utf8 => try testing.expectEqual(data.Name.utf_8, l.name),
            .utf16, .utf16le, .utf16be => try testing.expect(l.name == .utf_16le or l.name == .utf_16be),
            .single_byte => |n| try testing.expectEqual(l.name, n),
            .shift_jis => try testing.expectEqual(data.Name.shift_jis, l.name),
            .euc_jp => try testing.expectEqual(data.Name.euc_jp, l.name),
        }
    }
}

test "labels of the standard's single-byte encodings" {
    try testing.expectEqual(data.Name.iso_8859_2, encodings.lookup("ISO-8859-2").?.single_byte);
    try testing.expectEqual(data.Name.windows_1254, encodings.lookup("iso-8859-9").?.single_byte);
    try testing.expectEqual(data.Name.windows_874, encodings.lookup("iso-8859-11").?.single_byte);
    try testing.expectEqual(data.Name.koi8_r, encodings.lookup("koi8-r").?.single_byte);
}
