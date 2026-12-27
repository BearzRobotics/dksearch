// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! BZip2 decompression, for 7z archives and `.tar.bz2` comics. The format has
//! no formal specification; this follows the structure of Julian Seward's
//! bzip2 1.0 as commonly described (Huffman coding with up to six tables,
//! move-to-front, run lengths and the Burrows-Wheeler transform). No code of
//! bzip2 is used.
//!
//! Not read: the "randomised" blocks that only bzip2 0.9.0 and before wrote.
//! Memory is one table of at most 3.6 MB, whatever the input says.

const std = @import("std");
const mem = std.mem;

pub const Error = error{ Corrupt, TooLarge, OutOfMemory };

const max_selectors = 18002;
const max_code = 20;
const block_magic = 0x314159265359;
const end_magic = 0x177245385090;

const Bits = struct {
    data: []const u8,
    at: usize = 0,
    held: u64 = 0,
    count: u7 = 0,

    fn read(b: *Bits, n: u6) Error!u64 {
        while (b.count < n) {
            if (b.at >= b.data.len) return error.Corrupt;
            b.held = (b.held << 8) | b.data[b.at];
            b.at += 1;
            b.count += 8;
        }
        b.count -= n;
        return (b.held >> @intCast(b.count)) & ((@as(u64, 1) << n) - 1);
    }

    fn bit(b: *Bits) Error!bool {
        return try b.read(1) != 0;
    }

    /// Skips to the next whole byte and says what is left.
    fn rest(b: *Bits) []const u8 {
        return b.data[b.at - b.count / 8 ..];
    }
};

/// A canonical Huffman code, decoded a bit at a time.
const Table = struct {
    count: [max_code + 1]u16,
    symbols: [258]u16,

    fn init(t: *Table, lengths: []const u8) void {
        t.count = @splat(0);
        for (lengths) |l| t.count[l] += 1;
        var n: usize = 0;
        for (1..max_code + 1) |l| for (lengths, 0..) |length, symbol| {
            if (length != l) continue;
            t.symbols[n] = @intCast(symbol);
            n += 1;
        };
    }

    fn decode(t: *const Table, b: *Bits) Error!u16 {
        var code: u32 = 0;
        var first: u32 = 0;
        var index: u32 = 0;
        for (1..max_code + 1) |l| {
            code |= @intFromBool(try b.bit());
            const n = t.count[l];
            if (code -% first < n) return t.symbols[index + code - first];
            index += n;
            first = (first + n) << 1;
            code <<= 1;
        }
        return error.Corrupt;
    }
};

const State = struct {
    selectors: [max_selectors]u8,
    tables: [6]Table,
    /// One block, being untransformed.
    block: [900_000]u32,
};

/// Decompresses the streams that begin `input` into `out`, which has
/// `write(bytes)`, returning `Error` or nothing, and `full()`: once that is
/// true the rest is left alone and unchecked. Bytes after the last stream are
/// ignored.
pub fn decompress(gpa: mem.Allocator, input: []const u8, out: anytype) Error!void {
    const state = try gpa.create(State);
    defer gpa.destroy(state);
    var rest = input;
    var streams: usize = 0;
    while (true) : (streams += 1) {
        if (rest.len < 4 or !mem.startsWith(u8, rest, "BZh") or rest[3] < '1' or rest[3] > '9') {
            if (streams == 0) return error.Corrupt;
            return;
        }
        var b: Bits = .{ .data = rest[4..] };
        const limit = @as(u32, rest[3] - '0') * 100_000;
        var combined: u32 = 0;
        while (true) {
            const magic = try b.read(48);
            if (magic == end_magic) {
                if (try b.read(32) != combined) return error.Corrupt;
                break;
            }
            if (magic != block_magic) return error.Corrupt;
            const crc: u32 = @intCast(try b.read(32));
            combined = std.math.rotl(u32, combined, 1) ^ crc;
            if (!try block(state, &b, limit, crc, out)) return;
        }
        rest = b.rest();
    }
}

/// One block, after its magic and CRC. False once `out` wants no more.
fn block(state: *State, b: *Bits, limit: u32, crc: u32, out: anytype) Error!bool {
    // Randomised.
    if (try b.bit()) return error.Corrupt;
    const origin: u32 = @intCast(try b.read(24));

    // The bytes that occur, as sixteen groups of sixteen.
    var used: [256]u8 = undefined;
    var n_used: u32 = 0;
    const groups_used = try b.read(16);
    for (0..16) |i| {
        if (groups_used & (@as(u64, 0x8000) >> @intCast(i)) == 0) continue;
        const bits = try b.read(16);
        for (0..16) |j| {
            if (bits & (@as(u64, 0x8000) >> @intCast(j)) == 0) continue;
            used[n_used] = @intCast(16 * i + j);
            n_used += 1;
        }
    }
    if (n_used == 0) return error.Corrupt;
    const alphabet = n_used + 2;
    const end_symbol = n_used + 1;

    const n_tables: u32 = @intCast(try b.read(3));
    if (n_tables < 2 or n_tables > 6) return error.Corrupt;
    const n_selectors: u32 = @intCast(try b.read(15));
    if (n_selectors == 0) return error.Corrupt;
    var order = [6]u8{ 0, 1, 2, 3, 4, 5 };
    for (0..n_selectors) |i| {
        var j: u32 = 0;
        while (try b.bit()) {
            j += 1;
            if (j >= n_tables) return error.Corrupt;
        }
        const table = order[j];
        while (j != 0) : (j -= 1) order[j] = order[j - 1];
        order[0] = table;
        // Some compressors write more than can ever be used.
        if (i < max_selectors) state.selectors[i] = table;
    }
    for (state.tables[0..n_tables]) |*table| {
        var lengths: [258]u8 = undefined;
        var length: i32 = @intCast(try b.read(5));
        for (lengths[0..alphabet]) |*l| {
            while (true) {
                if (length < 1 or length > max_code) return error.Corrupt;
                if (!try b.bit()) break;
                length += if (try b.bit()) -1 else 1;
            }
            l.* = @intCast(length);
        }
        table.init(lengths[0..alphabet]);
    }

    // Move-to-front values and the runs of the byte at the front.
    var front: [256]u8 = used;
    var counts: [256]u32 = @splat(0);
    var n: u32 = 0;
    var selector: u32 = 0;
    var left: u32 = 0;
    var table: *const Table = undefined;
    var run: u32 = 0;
    var weight: u32 = 1;
    while (true) {
        if (left == 0) {
            if (selector >= @min(n_selectors, max_selectors)) return error.Corrupt;
            table = &state.tables[state.selectors[selector]];
            selector += 1;
            left = 50;
        }
        left -= 1;
        const symbol = try table.decode(b);
        if (symbol <= 1) {
            if (weight > limit) return error.Corrupt;
            run += weight << @intCast(symbol);
            weight <<= 1;
            continue;
        }
        if (run != 0) {
            if (run > limit - n) return error.Corrupt;
            const byte = front[0];
            for (state.block[n..][0..run]) |*x| x.* = byte;
            counts[byte] += run;
            n += run;
            run = 0;
        }
        weight = 1;
        if (symbol == end_symbol) break;
        var j: u32 = symbol - 1;
        const byte = front[j];
        while (j != 0) : (j -= 1) front[j] = front[j - 1];
        front[0] = byte;
        if (n >= limit) return error.Corrupt;
        state.block[n] = byte;
        counts[byte] += 1;
        n += 1;
    }
    if (origin >= n) return error.Corrupt;

    // The inverse transform: each place gets, above its byte, the place that
    // follows it.
    var from: u32 = 0;
    for (&counts) |*c| {
        const here = c.*;
        c.* = from;
        from += here;
    }
    for (0..n) |i| {
        const byte = state.block[i] & 0xff;
        state.block[counts[byte]] |= @as(u32, @intCast(i)) << 8;
        counts[byte] += 1;
    }

    // And the run lengths that were taken out first: four of a byte are
    // followed by how many more there are.
    var sum = std.hash.crc.@"CRC-32/BZIP2".init();
    var buffer: [4096]u8 = undefined;
    var filled: usize = 0;
    var previous: u16 = 256;
    var same: u32 = 0;
    var at = state.block[origin] >> 8;
    for (0..n) |_| {
        const entry = state.block[at];
        const byte: u8 = @truncate(entry);
        at = entry >> 8;
        var repeat: u32 = 1;
        var value = byte;
        if (same == 4) {
            repeat = byte;
            value = @intCast(previous);
            same = 0;
        } else {
            same = if (byte == previous) same + 1 else 1;
            previous = byte;
        }
        while (repeat != 0) : (repeat -= 1) {
            buffer[filled] = value;
            filled += 1;
            if (filled < buffer.len) continue;
            sum.update(&buffer);
            try out.write(&buffer);
            filled = 0;
            if (out.full()) return false;
        }
    }
    sum.update(buffer[0..filled]);
    try out.write(buffer[0..filled]);
    if (out.full()) return false;
    if (sum.final() != crc) return error.Corrupt;
    return true;
}

const testing = std.testing;

const Collect = struct {
    list: std.ArrayList(u8) = .empty,

    pub fn write(c: *Collect, bytes: []const u8) Error!void {
        if (c.list.items.len + bytes.len > 1 << 20) return error.TooLarge;
        try c.list.appendSlice(testing.allocator, bytes);
    }

    pub fn full(_: *const Collect) bool {
        return false;
    }
};

/// `bzip2 -9` of "hello hello hello\n" and then of "aaaaaaaaaaaa".
const sample = @embedFile("testdata/two.bz2");

test "two streams, and damage anywhere" {
    const gpa = testing.allocator;
    var c: Collect = .{};
    defer c.list.deinit(gpa);
    try decompress(gpa, sample, &c);
    try testing.expectEqualStrings("hello hello hello\naaaaaaaaaaaa", c.list.items);

    var prng = std.Random.DefaultPrng.init(3);
    const random = prng.random();
    var bytes: [sample.len]u8 = undefined;
    for (0..20_000) |i| {
        bytes = sample.*;
        for (0..1 + random.uintAtMost(usize, 3)) |_| bytes[random.uintLessThan(usize, bytes.len)] ^= random.int(u8);
        const n = if (i % 7 == 0) random.uintAtMost(usize, bytes.len) else bytes.len;
        c.list.clearRetainingCapacity();
        decompress(gpa, bytes[0..n], &c) catch |err| switch (err) {
            error.Corrupt, error.TooLarge => continue,
            error.OutOfMemory => return err,
        };
        // Damage that is not noticed was in bytes that do not matter, or in
        // the second stream's first bytes: what does not look like a stream
        // after the first is left, as `bzip2` leaves it. Never other bytes.
        const expected = "hello hello hello\naaaaaaaaaaaa";
        try testing.expect(mem.startsWith(u8, expected, c.list.items));
    }
}

fn once(gpa: mem.Allocator) !void {
    var c: Collect = .{};
    defer c.list.deinit(testing.allocator);
    try decompress(gpa, sample, &c);
}

test "bzip2 survives allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, once, .{});
}

/// `bzip2 -1` of 206,687 bytes of text, runs of one byte of every length that
/// matters to the first run-length stage (3, 4, 5, 255 to 260, 1000) and a
/// block of all byte values: three blocks of at most 100,000 bytes.
const blocks = @embedFile("testdata/blocks.bz2");

test "several blocks, runs and tables: the bytes that bzip2 packed" {
    const gpa = testing.allocator;
    var c: Collect = .{};
    defer c.list.deinit(gpa);
    try decompress(gpa, blocks, &c);
    try testing.expectEqual(206687, c.list.items.len);
    try testing.expectEqual(0x756ace59, std.hash.Crc32.hash(c.list.items));
    // The same through the block and stream checksums: no change goes
    // unnoticed that changes the output.
    var copy: [blocks.len]u8 = blocks.*;
    var prng = std.Random.DefaultPrng.init(0xb2);
    const random = prng.random();
    for (0..200) |_| {
        const at = random.uintLessThan(usize, copy.len);
        const bit = @as(u8, 1) << @intCast(random.uintLessThan(u4, 8));
        copy[at] ^= bit;
        defer copy[at] ^= bit;
        c.list.clearRetainingCapacity();
        decompress(gpa, &copy, &c) catch |err| switch (err) {
            error.Corrupt, error.TooLarge => continue,
            error.OutOfMemory => return err,
        };
        try testing.expectEqual(0x756ace59, std.hash.Crc32.hash(c.list.items));
    }
    // A cut file, and the randomised mode that no current bzip2 writes.
    c.list.clearRetainingCapacity();
    try testing.expectError(error.Corrupt, decompress(gpa, blocks[0 .. blocks.len - 1], &c));
    copy = blocks.*;
    // After "BZh1", the 48-bit block magic and the 32-bit CRC, the next bit.
    copy[4 + 10] |= 0x80;
    try testing.expectError(error.Corrupt, decompress(gpa, &copy, &c));
}
