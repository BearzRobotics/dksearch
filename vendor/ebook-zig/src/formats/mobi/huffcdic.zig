// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! HUFF/CDIC decompression (MOBI compression type 17480).
//!
//! No specification was published; this follows the MobileRead wiki's
//! description (https://wiki.mobileread.com/wiki/MOBI#HUFF.2FCDIC_Compression)
//! and the well-known decoder structure. It is verified only against a
//! hand-built encoder in the tests below: none of the books available to this
//! project use this compression, so it has NOT been checked on real data.
//!
//! One HUFF record holds a 256-entry table indexed by the first 8 bits of a
//! code (code length, whether the code ends there, and a limit) and 32 pairs
//! of (min, max) code values for longer codes. The CDIC records hold the
//! dictionary: a table of offsets, then length-prefixed phrases. A phrase is
//! either literal bytes or (flag clear) itself HUFF-coded text that refers to
//! other phrases, to a bounded depth.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("../../diagnostics.zig");
const Error = diagnostics.Error;

const max_depth = 16;
/// Codes decoded in one call, counting phrases inside phrases. Bounds the
/// work a crafted dictionary can ask for.
const max_steps = 1 << 24;
/// Most phrases in all the dictionary records of a book (a record holds at most 65,536).
const max_phrases = 1 << 20;

const Phrase = struct { bytes: []const u8, literal: bool };

pub const Decoder = struct {
    gpa: mem.Allocator,
    /// Per first byte of a code: length, ends-here flag, limit.
    first: [256]struct { len: u8, terminal: bool, limit: u64 },
    mincode: [33]u32,
    maxcode: [33]u64,
    phrases: []Phrase,
    /// Steps left for the whole book.
    budget: u64 = 1 << 28,

    pub fn init(gpa: mem.Allocator, huff: []const u8, cdics: []const []const u8) Error!Decoder {
        if (huff.len < 16 or !mem.eql(u8, huff[0..8], "HUFF\x00\x00\x00\x18")) return error.CorruptEntry;
        const off1 = be32(huff[8..]);
        const off2 = be32(huff[12..]);
        if (@as(u64, off1) + 256 * 4 > huff.len or @as(u64, off2) + 64 * 4 > huff.len) return error.CorruptEntry;
        var d: Decoder = .{ .gpa = gpa, .first = undefined, .mincode = @splat(0), .maxcode = @splat(0), .phrases = &.{} };
        for (&d.first, 0..) |*e, i| {
            const v = be32(huff[off1 + i * 4 ..]);
            const len: u8 = @intCast(v & 0x1f);
            const terminal = v & 0x80 != 0;
            if (len == 0) return error.CorruptEntry;
            if (len <= 8 and !terminal) return error.CorruptEntry;
            e.* = .{ .len = len, .terminal = terminal, .limit = limitFor(v >> 8, len) };
        }
        for (1..33) |len| {
            const lo = be32(huff[off2 + (len - 1) * 8 ..]);
            const hi = be32(huff[off2 + (len - 1) * 8 + 4 ..]);
            const sh: u6 = @intCast(32 - len);
            d.mincode[len] = @truncate(@as(u64, lo) << sh);
            d.maxcode[len] = limitFor(hi, @intCast(len));
        }

        var list: std.ArrayList(Phrase) = .empty;
        errdefer list.deinit(gpa);
        for (cdics) |c| {
            if (c.len < 16 or !mem.eql(u8, c[0..8], "CDIC\x00\x00\x00\x10")) return error.CorruptEntry;
            const total = be32(c[8..]);
            const bits = be32(c[12..]);
            if (bits > 16) return error.CorruptEntry;
            // A phrase costs 24 bytes here and 2 in the file.
            if (total > max_phrases) return error.CorruptEntry;
            const room = @as(u64, total) -| list.items.len;
            const n: usize = @intCast(@min(@as(u64, 1) << @intCast(bits), room));
            if (16 + n * 2 > c.len) return error.CorruptEntry;
            for (0..n) |i| {
                const off = 16 + @as(usize, be16(c[16 + i * 2 ..]));
                if (off + 2 > c.len) return error.CorruptEntry;
                const head = be16(c[off..]);
                const len = head & 0x7fff;
                if (off + 2 + len > c.len) return error.CorruptEntry;
                try list.append(gpa, .{ .bytes = c[off + 2 ..][0..len], .literal = head & 0x8000 != 0 });
            }
        }
        d.phrases = try list.toOwnedSlice(gpa);
        return d;
    }

    pub fn deinit(d: *Decoder) void {
        d.gpa.free(d.phrases);
        d.* = undefined;
    }

    /// Decompresses one text record into `out`, returning the length.
    pub fn unpack(d: *Decoder, data: []const u8, out: []u8) Error!usize {
        var steps: u32 = 0;
        const n = try d.unpackInto(data, out, 0, 0, &steps);
        // The limit per record alone would still allow a book of many records
        // to take hours.
        if (steps > d.budget) return error.CorruptEntry;
        d.budget -= steps;
        return n;
    }

    fn unpackInto(d: *const Decoder, data: []const u8, out: []u8, start: usize, depth: u32, steps: *u32) Error!usize {
        if (depth > max_depth) return error.CorruptEntry;
        var n = start;
        const total_bits: u64 = @as(u64, data.len) * 8;
        var pos: u64 = 0;
        while (true) {
            steps.* += 1;
            if (steps.* > max_steps) return error.CorruptEntry;
            const code = peek32(data, pos);
            const e = d.first[code >> 24];
            var len: u32 = e.len;
            var maxcode = e.limit;
            if (!e.terminal) {
                while (len <= 32 and code < d.mincode[len]) len += 1;
                if (len > 32) return error.CorruptEntry;
                maxcode = d.maxcode[len];
            }
            pos += len;
            if (pos > total_bits) break; // padding at the end of the record
            if (maxcode < code) return error.CorruptEntry;
            const index = (maxcode - code) >> @intCast(32 - len);
            if (index >= d.phrases.len) return error.CorruptEntry;
            const p = d.phrases[index];
            if (p.literal) {
                if (out.len - n < p.bytes.len) return error.CorruptEntry;
                @memcpy(out[n..][0..p.bytes.len], p.bytes);
                n += p.bytes.len;
            } else {
                n = try d.unpackInto(p.bytes, out, n, depth + 1, steps);
            }
        }
        return n;
    }
};

/// The largest code value (left-aligned in 32 bits) of length `len`.
fn limitFor(raw: u32, len: u32) u64 {
    const sh: u6 = @intCast(32 - len);
    return ((@as(u64, raw) + 1) << sh) - 1;
}

fn peek32(data: []const u8, bitpos: u64) u32 {
    const byte: usize = @intCast(bitpos / 8);
    const shift: u6 = @intCast(bitpos % 8);
    var v: u64 = 0;
    for (0..5) |i| v = (v << 8) | (if (byte + i < data.len) data[byte + i] else 0);
    return @truncate(v >> (8 - shift));
}

fn be16(b: []const u8) u16 {
    return mem.readInt(u16, b[0..2], .big);
}

fn be32(b: []const u8) u32 {
    return mem.readInt(u32, b[0..4], .big);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// A HUFF record: codes whose first byte is 0x00-0xFD are 8 bits long and
/// name phrase `257 - byte`; first bytes 0xFE and 0xFF start 9-bit codes
/// naming phrase `0x1FF - code`.
pub fn testHuff(gpa: mem.Allocator) ![]u8 {
    var r: std.ArrayList(u8) = .empty;
    errdefer r.deinit(gpa);
    try r.appendSlice(gpa, "HUFF\x00\x00\x00\x18");
    try r.appendSlice(gpa, &.{ 0, 0, 0, 0x18, 0, 0, 0x04, 0x18, 0, 0, 0, 0, 0, 0, 0, 0 });
    for (0..256) |b| {
        var v: u32 = undefined;
        if (b < 0xFE) v = (257 << 8) | 0x80 | 8 else v = 9; // not terminal
        var w: [4]u8 = undefined;
        mem.writeInt(u32, &w, v, .big);
        try r.appendSlice(gpa, &w);
    }
    for (1..33) |len| {
        var pair: [8]u8 = @splat(0);
        if (len == 9) {
            mem.writeInt(u32, pair[0..4], 0x1FC, .big);
            mem.writeInt(u32, pair[4..8], 0x1FF, .big);
        }
        try r.appendSlice(gpa, &pair);
    }
    return r.toOwnedSlice(gpa);
}

pub fn testCdic(gpa: mem.Allocator, phrases: []const struct { []const u8, bool }) ![]u8 {
    var r: std.ArrayList(u8) = .empty;
    errdefer r.deinit(gpa);
    try r.appendSlice(gpa, "CDIC\x00\x00\x00\x10");
    var w: [4]u8 = undefined;
    mem.writeInt(u32, &w, @intCast(phrases.len), .big);
    try r.appendSlice(gpa, &w);
    mem.writeInt(u32, &w, 3, .big); // 8 slots
    try r.appendSlice(gpa, &w);
    var off: u16 = 16 + 2 * @as(u16, @intCast(phrases.len)) - 16;
    for (phrases) |p| {
        var o: [2]u8 = undefined;
        mem.writeInt(u16, &o, off, .big);
        try r.appendSlice(gpa, &o);
        off += @intCast(2 + p[0].len);
    }
    for (phrases) |p| {
        var h: [2]u8 = undefined;
        mem.writeInt(u16, &h, @as(u16, @intCast(p[0].len)) | (if (p[1]) @as(u16, 0x8000) else 0), .big);
        try r.appendSlice(gpa, &h);
        try r.appendSlice(gpa, p[0]);
    }
    return r.toOwnedSlice(gpa);
}

pub const BitWriter = struct {
    list: std.ArrayList(u8) = .empty,
    nbits: u32 = 0,

    pub fn put(b: *BitWriter, gpa: mem.Allocator, value: u32, bits: u5) !void {
        var i: u5 = bits;
        while (i > 0) {
            i -= 1;
            if (b.nbits % 8 == 0) try b.list.append(gpa, 0);
            const bit: u8 = @intCast((value >> i) & 1);
            b.list.items[b.list.items.len - 1] |= bit << @intCast(7 - b.nbits % 8);
            b.nbits += 1;
        }
    }
};

test "HUFF/CDIC: literal, nested and long codes" {
    const gpa = testing.allocator;
    const huff = try testHuff(gpa);
    defer gpa.free(huff);
    // Phrases: 0-3 are named by 9-bit codes, 4 and 5 by 8-bit codes.
    // Phrase 2 is compressed text: phrase 0 then phrase 1 (9-bit codes).
    var inner: BitWriter = .{};
    defer inner.list.deinit(gpa);
    try inner.put(gpa, 0x1FF - 0, 9);
    try inner.put(gpa, 0x1FF - 1, 9);
    const cdic = try testCdic(gpa, &.{ .{ "ab", true }, .{ "cd", true }, .{ inner.list.items, false }, .{ "!", true }, .{ "x", true }, .{ "yz", true } });
    defer gpa.free(cdic);
    var d = try Decoder.init(gpa, huff, &.{cdic});
    defer d.deinit();

    var bw: BitWriter = .{};
    defer bw.list.deinit(gpa);
    try bw.put(gpa, 257 - 4, 8); // x
    try bw.put(gpa, 0x1FF - 2, 9); // abcd
    try bw.put(gpa, 257 - 5, 8); // yz
    try bw.put(gpa, 0x1FF - 3, 9); // !
    var out: [32]u8 = undefined;
    const n = try d.unpack(bw.list.items, &out);
    try testing.expectEqualStrings("xabcdyz!", out[0..n]);

    // Output too small, and an index outside the dictionary, are errors, not overruns.
    try testing.expectError(error.CorruptEntry, d.unpack(bw.list.items, out[0..4]));
    try testing.expectError(error.CorruptEntry, d.unpack(&.{0x00}, &out)); // phrase 257
}

test "HUFF/CDIC: self-referencing phrase stops" {
    const gpa = testing.allocator;
    const huff = try testHuff(gpa);
    defer gpa.free(huff);
    var inner: BitWriter = .{};
    defer inner.list.deinit(gpa);
    try inner.put(gpa, 0x1FF - 0, 9); // phrase 0 refers to itself
    const cdic = try testCdic(gpa, &.{.{ inner.list.items, false }});
    defer gpa.free(cdic);
    var d = try Decoder.init(gpa, huff, &.{cdic});
    defer d.deinit();
    var bw: BitWriter = .{};
    defer bw.list.deinit(gpa);
    try bw.put(gpa, 0x1FF - 0, 9);
    var out: [8]u8 = undefined;
    try testing.expectError(error.CorruptEntry, d.unpack(bw.list.items, &out));
}

test "HUFF/CDIC: bad tables are rejected" {
    const gpa = testing.allocator;
    try testing.expectError(error.CorruptEntry, Decoder.init(gpa, "HUFF", &.{}));
    const huff = try testHuff(gpa);
    defer gpa.free(huff);
    try testing.expectError(error.CorruptEntry, Decoder.init(gpa, huff, &.{"CDIC"}));
    try testing.expectError(error.CorruptEntry, Decoder.init(gpa, huff[0 .. huff.len - 1], &.{}));
}

test "HUFF/CDIC: random data never crashes" {
    const gpa = testing.allocator;
    const huff = try testHuff(gpa);
    defer gpa.free(huff);
    const cdic = try testCdic(gpa, &.{ .{ "ab", true }, .{ &.{ 0xFF, 0x80 }, false }, .{ "q", true } });
    defer gpa.free(cdic);
    var d = try Decoder.init(gpa, huff, &.{cdic});
    defer d.deinit();
    var prng = std.Random.DefaultPrng.init(7);
    var buf: [64]u8 = undefined;
    var out: [256]u8 = undefined;
    for (0..2000) |_| {
        const len = prng.random().uintLessThan(usize, buf.len);
        prng.random().bytes(buf[0..len]);
        _ = d.unpack(buf[0..len], &out) catch {};
    }
}
