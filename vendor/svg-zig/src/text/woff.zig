// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! WOFF 1.0 (https://www.w3.org/TR/WOFF/): a font with its tables compressed, made an ordinary font again.
//! WOFF 2.0 needs Brotli and is not read.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The largest font this will unpack to.
const max_font = 64 << 20;

/// The font inside `data`, allocated from `arena`; null when `data` is not a sound WOFF file.
pub fn unpack(arena: Allocator, data: []const u8) Allocator.Error!?[]const u8 {
    if (data.len < 44 or !std.mem.eql(u8, data[0..4], "wOFF")) return null;
    const read = struct {
        fn u32_(d: []const u8, at: usize) u32 {
            return std.mem.readInt(u32, d[at..][0..4], .big);
        }
    }.u32_;
    const count: usize = std.mem.readInt(u16, data[12..14], .big);
    if (count == 0 or count > 256 or data.len < 44 + count * 20) return null;
    var total: usize = 12 + count * 16;
    for (0..count) |i| {
        const length = read(data, 44 + i * 20 + 12);
        if (length > max_font) return null;
        total += std.mem.alignForward(usize, length, 4);
        if (total > max_font) return null;
    }
    const out = try arena.alloc(u8, total);
    @memset(out, 0);
    @memcpy(out[0..4], data[4..8]);
    std.mem.writeInt(u16, out[4..6], @intCast(count), .big);
    var at: usize = 12 + count * 16;
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    for (0..count) |i| {
        const entry = data[44 + i * 20 ..][0..20];
        const offset = read(entry, 4);
        const packed_length = read(entry, 8);
        const length = read(entry, 12);
        if (packed_length > length or offset > data.len or packed_length > data.len - offset) return null;
        const source = data[offset..][0..packed_length];
        const into = out[at..][0..length];
        if (packed_length == length) {
            @memcpy(into, source);
        } else {
            var reader: std.Io.Reader = .fixed(source);
            var inflate: std.compress.flate.Decompress = .init(&reader, .zlib, window);
            inflate.reader.readSliceAll(into) catch return null;
        }
        const record = out[12 + i * 16 ..][0..16];
        @memcpy(record[0..4], entry[0..4]);
        @memcpy(record[4..8], entry[16..20]);
        std.mem.writeInt(u32, record[8..12], @intCast(at), .big);
        std.mem.writeInt(u32, record[12..16], length, .big);
        at += std.mem.alignForward(usize, length, 4);
    }
    return out;
}

test "tables stored as they are come out in place, and short files are refused" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    var file: [44 + 20 + 4]u8 = @splat(0);
    @memcpy(file[0..8], "wOFF\x00\x01\x00\x00");
    file[13] = 1;
    @memcpy(file[44..48], "name");
    std.mem.writeInt(u32, file[48..52], 64, .big);
    std.mem.writeInt(u32, file[52..56], 3, .big);
    std.mem.writeInt(u32, file[56..60], 3, .big);
    @memcpy(file[64..67], "abc");
    const font = (try unpack(ar.allocator(), &file)).?;
    try std.testing.expectEqualStrings("abc", font[28..31]);
    try std.testing.expectEqual(@as(usize, 32), font.len);
    try std.testing.expect(try unpack(ar.allocator(), file[0..60]) == null);
    try std.testing.expect(try unpack(ar.allocator(), "wOF2") == null);
}
