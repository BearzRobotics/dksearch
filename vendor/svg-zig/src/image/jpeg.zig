// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! JPEG reading (ITU-T T.81, https://www.w3.org/Graphics/JPEG/itu-t81.pdf; JFIF colour): baseline, extended and
//! progressive Huffman coding, 8 bits, grey, YCbCr, RGB, CMYK and YCCK. Arithmetic coding, lossless and 12-bit
//! files are refused.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Image = @import("png.zig").Image;

pub const Error = error{ NotJpeg, Damaged, Unsupported, TooLarge, OutOfMemory };

/// The position in the block of each coefficient in the order they are stored.
const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

const Huffman = struct {
    present: bool = false,
    /// For each length: the first code, one past the last, and where its symbols start.
    first: [17]u32 = @splat(0),
    limit: [17]u32 = @splat(0),
    offset: [17]u32 = @splat(0),
    symbols: [256]u8 = @splat(0),

    fn build(counts: []const u8, symbols: []const u8) Error!Huffman {
        var h: Huffman = .{ .present = true };
        var code: u32 = 0;
        var at: u32 = 0;
        for (1..17) |len| {
            h.first[len] = code;
            h.offset[len] = at;
            code += counts[len - 1];
            at += counts[len - 1];
            h.limit[len] = code;
            if (code > @as(u32, 1) << @intCast(len)) return error.Damaged;
            code <<= 1;
        }
        @memcpy(h.symbols[0..symbols.len], symbols);
        return h;
    }
};

/// The entropy-coded bits, with stuffed bytes removed. At a marker it gives zeros.
const Bits = struct {
    data: []const u8,
    at: usize,
    buffer: u32 = 0,
    count: u5 = 0,
    ended: bool = false,

    fn bit(self: *Bits) u32 {
        if (self.count == 0) {
            var byte: u8 = 0;
            if (!self.ended and self.at < self.data.len) {
                byte = self.data[self.at];
                if (byte != 0xff) {
                    self.at += 1;
                } else if (self.at + 1 < self.data.len and self.data[self.at + 1] == 0) {
                    self.at += 2;
                } else {
                    self.ended = true;
                    byte = 0;
                }
            }
            self.buffer = byte;
            self.count = 8;
        }
        self.count -= 1;
        return (self.buffer >> self.count) & 1;
    }

    fn receive(self: *Bits, n: u8) u32 {
        var v: u32 = 0;
        for (0..n) |_| v = v << 1 | self.bit();
        return v;
    }

    /// A value of `n` bits with its sign as JPEG writes it (table F.1).
    fn signed(self: *Bits, n: u8) i32 {
        if (n == 0) return 0;
        const v: i32 = @intCast(self.receive(n));
        return if (v < @as(i32, 1) << @intCast(n - 1)) v - (@as(i32, 1) << @intCast(n)) + 1 else v;
    }

    fn symbol(self: *Bits, h: *const Huffman) Error!u8 {
        var code: u32 = 0;
        for (1..17) |len| {
            code = code << 1 | self.bit();
            if (code < h.limit[len]) return h.symbols[(h.offset[len] + code - h.first[len]) & 255];
        }
        return error.Damaged;
    }

    /// Skips to just after the next restart marker.
    fn restart(self: *Bits) void {
        self.count = 0;
        while (self.at + 1 < self.data.len) : (self.at += 1) {
            if (self.data[self.at] == 0xff and self.data[self.at + 1] >= 0xd0 and self.data[self.at + 1] <= 0xd7) {
                self.at += 2;
                self.ended = false;
                return;
            }
        }
    }
};

const Component = struct {
    id: u8,
    h: u8,
    v: u8,
    table: u8,
    /// Blocks across and down, counting those that pad out whole units.
    across: usize = 0,
    down: usize = 0,
    /// The blocks a scan of this component alone covers.
    own_across: usize = 0,
    own_down: usize = 0,
    coefficients: []i16 = &.{},
    dc: i32 = 0,
    dc_table: u8 = 0,
    ac_table: u8 = 0,
};

const Decoder = struct {
    gpa: Allocator,
    quant: [4][64]u16 = @splat(@splat(1)),
    dc: [4]Huffman = @splat(.{}),
    ac: [4]Huffman = @splat(.{}),
    components: [4]Component = undefined,
    count: usize = 0,
    width: u32 = 0,
    height: u32 = 0,
    progressive: bool = false,
    restart_interval: u32 = 0,
    hmax: u8 = 1,
    vmax: u8 = 1,
    mcus_across: usize = 0,
    mcus_down: usize = 0,
    adobe_transform: ?u8 = null,

    fn deinit(self: *Decoder) void {
        for (self.components[0..self.count]) |c| self.gpa.free(c.coefficients);
    }

    fn frame(self: *Decoder, body: []const u8, max_pixels: u64) Error!void {
        if (self.count != 0 or body.len < 6) return error.Damaged;
        if (body[0] != 8) return error.Unsupported;
        self.height = std.mem.readInt(u16, body[1..3], .big);
        self.width = std.mem.readInt(u16, body[3..5], .big);
        const n = body[5];
        if (self.width == 0 or self.height == 0 or !(n == 1 or n == 3 or n == 4) or body.len < 6 + @as(usize, n) * 3) return error.Unsupported;
        if (@as(u64, self.width) * self.height > max_pixels) return error.TooLarge;
        for (0..n) |i| {
            const c = body[6 + i * 3 ..][0..3];
            const h = c[1] >> 4;
            const v = c[1] & 15;
            if (h < 1 or h > 4 or v < 1 or v > 4 or c[2] > 3) return error.Damaged;
            self.components[i] = .{ .id = c[0], .h = h, .v = v, .table = c[2] };
            self.hmax = @max(self.hmax, h);
            self.vmax = @max(self.vmax, v);
        }
        self.mcus_across = std.math.divCeil(usize, self.width, @as(usize, 8) * self.hmax) catch unreachable;
        self.mcus_down = std.math.divCeil(usize, self.height, @as(usize, 8) * self.vmax) catch unreachable;
        for (self.components[0..n]) |*c| {
            c.across = self.mcus_across * c.h;
            c.down = self.mcus_down * c.v;
            c.own_across = std.math.divCeil(usize, std.math.divCeil(usize, @as(usize, self.width) * c.h, self.hmax) catch unreachable, 8) catch unreachable;
            c.own_down = std.math.divCeil(usize, std.math.divCeil(usize, @as(usize, self.height) * c.v, self.vmax) catch unreachable, 8) catch unreachable;
            c.coefficients = try self.gpa.alloc(i16, c.across * c.down * 64);
            @memset(c.coefficients, 0);
            self.count += 1;
        }
    }

    const Spectrum = struct { start: u8, end: u8, high: u4, low: u4 };

    /// One scan; returns where its data ends.
    fn scanData(self: *Decoder, body: []const u8, data: []const u8, at: usize) Error!usize {
        if (body.len < 1) return error.Damaged;
        const n = body[0];
        if (n < 1 or n > 4 or body.len < 1 + @as(usize, n) * 2 + 3) return error.Damaged;
        var chosen: [4]*Component = undefined;
        for (0..n) |i| {
            const id = body[1 + i * 2];
            const tables = body[2 + i * 2];
            chosen[i] = for (self.components[0..self.count]) |*c| {
                if (c.id == id) break c;
            } else return error.Damaged;
            chosen[i].dc_table = tables >> 4;
            chosen[i].ac_table = tables & 15;
            if (chosen[i].dc_table > 3 or chosen[i].ac_table > 3) return error.Damaged;
            chosen[i].dc = 0;
        }
        const tail = body[1 + @as(usize, n) * 2 ..];
        var s: Spectrum = .{ .start = tail[0], .end = tail[1], .high = @intCast(tail[2] >> 4), .low = @intCast(tail[2] & 15) };
        if (!self.progressive) s = .{ .start = 0, .end = 63, .high = 0, .low = 0 };
        if (s.start > s.end or s.end > 63 or s.low > 13) return error.Damaged;
        if (self.progressive and ((s.start == 0) != (s.end == 0) or (s.start > 0 and n != 1))) return error.Damaged;

        var bits: Bits = .{ .data = data, .at = at };
        var run: u32 = 0;
        var done: u32 = 0;
        const single = n == 1;
        const across = if (single) chosen[0].own_across else self.mcus_across;
        const down = if (single) chosen[0].own_down else self.mcus_down;
        for (0..down) |y| for (0..across) |x| {
            if (self.restart_interval > 0 and done == self.restart_interval) {
                bits.restart();
                for (chosen[0..n]) |c| c.dc = 0;
                run = 0;
                done = 0;
            }
            done += 1;
            for (chosen[0..n]) |c| {
                const h: usize = if (single) 1 else c.h;
                const v: usize = if (single) 1 else c.v;
                for (0..v) |j| for (0..h) |i| {
                    const bx = if (single) x else x * c.h + i;
                    const by = if (single) y else y * c.v + j;
                    const block = c.coefficients[(by * c.across + bx) * 64 ..][0..64];
                    try self.block_(&bits, c, block, s, &run);
                };
            }
        };
        // Whatever is left of the data goes unread.
        var end = bits.at;
        while (end + 1 < data.len and !(data[end] == 0xff and data[end + 1] != 0 and !(data[end + 1] >= 0xd0 and data[end + 1] <= 0xd7))) end += 1;
        return end;
    }

    fn put(block: *[64]i16, k: usize, v: i32) void {
        block[zigzag[k]] = @intCast(std.math.clamp(v, std.math.minInt(i16), std.math.maxInt(i16)));
    }

    fn block_(self: *Decoder, bits: *Bits, c: *Component, block: *[64]i16, s: Spectrum, run: *u32) Error!void {
        if (s.start == 0) {
            if (s.high == 0) {
                const table = &self.dc[c.dc_table];
                if (!table.present) return error.Damaged;
                const size = try bits.symbol(table);
                if (size > 15) return error.Damaged;
                c.dc = std.math.clamp(c.dc + bits.signed(size), -(1 << 20), 1 << 20);
                put(block, 0, c.dc << s.low);
            } else if (bits.bit() != 0) block[0] |= @as(i16, 1) << s.low;
            if (s.end == 0) return;
        }
        const table = &self.ac[c.ac_table];
        if (!table.present) return error.Damaged;
        const first: usize = @max(1, s.start);
        if (s.high == 0) {
            if (run.* > 0) {
                run.* -= 1;
                return;
            }
            var k = first;
            while (k <= s.end) {
                const rs = try bits.symbol(table);
                const r: u4 = @intCast(rs >> 4);
                const size: u4 = @intCast(rs & 15);
                if (size == 0) {
                    if (r != 15) {
                        if (self.progressive) run.* = (@as(u32, 1) << r) - 1 + bits.receive(r);
                        break;
                    }
                    k += 16;
                    continue;
                }
                k += r;
                if (k > s.end) return error.Damaged;
                put(block, k, bits.signed(size) << s.low);
                k += 1;
            }
            return;
        }
        // Refinement (section G.1.2.3): one more bit of those already non-zero, and new ones of size one.
        const one: i32 = @as(i32, 1) << s.low;
        var k = first;
        if (run.* == 0) {
            while (k <= s.end) : (k += 1) {
                const rs = try bits.symbol(table);
                var r: u8 = rs >> 4;
                const size = rs & 15;
                var value: i32 = 0;
                if (size == 0) {
                    if (r != 15) {
                        run.* = (@as(u32, 1) << @intCast(r)) + bits.receive(r);
                        break;
                    }
                } else if (size == 1) {
                    value = if (bits.bit() != 0) one else -one;
                } else return error.Damaged;
                while (k <= s.end) : (k += 1) {
                    const have = block[zigzag[k]];
                    if (have != 0) {
                        refine(bits, block, k, one);
                    } else if (r == 0) break else r -= 1;
                }
                if (value != 0 and k <= s.end) put(block, k, value);
            }
        }
        if (run.* > 0) {
            while (k <= s.end) : (k += 1) {
                if (block[zigzag[k]] != 0) refine(bits, block, k, one);
            }
            run.* -= 1;
        }
    }

    fn refine(bits: *Bits, block: *[64]i16, k: usize, one: i32) void {
        const have: i32 = block[zigzag[k]];
        if (bits.bit() != 0 and have & one == 0) put(block, k, have + (if (have >= 0) one else -one));
    }

    /// Dequantizes and transforms every block into a plane of samples.
    fn plane(self: *Decoder, c: Component) Error![]u8 {
        const stride = c.across * 8;
        const out = try self.gpa.alloc(u8, stride * c.down * 8);
        var cosine: [8][8]f32 = undefined;
        for (0..8) |x| for (0..8) |u| {
            const scale: f32 = if (u == 0) @sqrt(@as(f32, 0.125)) else 0.5;
            cosine[x][u] = scale * @cos(@as(f32, @floatFromInt((2 * x + 1) * u)) * std.math.pi / 16);
        };
        const q = &self.quant[c.table];
        for (0..c.down) |by| for (0..c.across) |bx| {
            const block = c.coefficients[(by * c.across + bx) * 64 ..][0..64];
            var values: [64]f32 = undefined;
            for (0..64) |k| values[zigzag[k]] = @floatFromInt(@as(i32, block[zigzag[k]]) * q[k]);
            var rows: [64]f32 = undefined;
            for (0..8) |v| {
                for (0..8) |x| {
                    var sum: f32 = 0;
                    for (0..8) |u| sum += cosine[x][u] * values[v * 8 + u];
                    rows[v * 8 + x] = sum;
                }
            }
            for (0..8) |x| for (0..8) |y| {
                var sum: f32 = 0;
                for (0..8) |v| sum += cosine[y][v] * rows[v * 8 + x];
                out[(by * 8 + y) * stride + bx * 8 + x] = @intFromFloat(std.math.clamp(sum + 128.5, 0, 255));
            };
        };
        return out;
    }
};

fn clampByte(v: f32) u8 {
    return @intFromFloat(std.math.clamp(v + 0.5, 0, 255));
}

pub fn decode(gpa: Allocator, data: []const u8, max_pixels: u64) Error!Image {
    if (data.len < 4 or data[0] != 0xff or data[1] != 0xd8) return error.NotJpeg;
    var d: Decoder = .{ .gpa = gpa };
    defer d.deinit();
    var at: usize = 2;
    var scans: usize = 0;
    while (at + 4 <= data.len) {
        if (data[at] != 0xff) {
            at += 1;
            continue;
        }
        const marker = data[at + 1];
        if (marker == 0xff) {
            at += 1;
            continue;
        }
        at += 2;
        if (marker == 0xd9) break;
        if (marker == 0x01 or (marker >= 0xd0 and marker <= 0xd8) or marker == 0) continue;
        if (at + 2 > data.len) break;
        const len = std.mem.readInt(u16, data[at..][0..2], .big);
        if (len < 2 or len > data.len - at) return error.Damaged;
        const body = data[at + 2 .. at + len];
        at += len;
        switch (marker) {
            0xc0, 0xc1, 0xc2 => {
                d.progressive = marker == 0xc2;
                try d.frame(body, max_pixels);
            },
            0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf => return error.Unsupported,
            0xc4 => {
                var i: usize = 0;
                while (i + 17 <= body.len) {
                    const kind = body[i] >> 4;
                    const id = body[i] & 15;
                    const counts = body[i + 1 ..][0..16];
                    var total: usize = 0;
                    for (counts) |c| total += c;
                    if (kind > 1 or id > 3 or total > 256 or i + 17 + total > body.len) return error.Damaged;
                    const table = try Huffman.build(counts, body[i + 17 ..][0..total]);
                    if (kind == 0) d.dc[id] = table else d.ac[id] = table;
                    i += 17 + total;
                }
            },
            0xdb => {
                var i: usize = 0;
                while (i < body.len) {
                    const wide = body[i] >> 4 != 0;
                    const id = body[i] & 15;
                    const size: usize = if (wide) 128 else 64;
                    if (id > 3 or i + 1 + size > body.len) return error.Damaged;
                    for (0..64) |k| d.quant[id][k] = if (wide) std.mem.readInt(u16, body[i + 1 + k * 2 ..][0..2], .big) else body[i + 1 + k];
                    i += 1 + size;
                }
            },
            0xdd => if (body.len >= 2) {
                d.restart_interval = std.mem.readInt(u16, body[0..2], .big);
            },
            0xee => if (body.len >= 12 and std.mem.eql(u8, body[0..5], "Adobe")) {
                d.adobe_transform = body[11];
            },
            0xda => {
                if (d.count == 0) return error.Damaged;
                scans += 1;
                if (scans > 100) return error.Damaged;
                at = try d.scanData(body, data, at);
            },
            else => {},
        }
    }
    // A file cut short still shows what it has.
    if (d.count == 0 or scans == 0) return error.Damaged;

    var planes: [4][]u8 = @splat(&.{});
    defer for (planes) |p| gpa.free(p);
    for (d.components[0..d.count], 0..) |c, i| planes[i] = try d.plane(c);

    const out = try gpa.alloc(u8, @intCast(@as(u64, d.width) * d.height * 4));
    const rgb = d.count == 3 and (d.adobe_transform == 0 or (d.components[0].id == 'R' and d.components[1].id == 'G' and d.components[2].id == 'B'));
    for (0..d.height) |y| for (0..d.width) |x| {
        var s: [4]f32 = @splat(0);
        for (d.components[0..d.count], 0..) |c, i| {
            const sx = x * c.h / d.hmax;
            const sy = y * c.v / d.vmax;
            s[i] = @floatFromInt(planes[i][sy * c.across * 8 + sx]);
        }
        const o = out[(y * d.width + x) * 4 ..][0..4];
        o[3] = 255;
        if (d.count == 1) {
            o[0] = clampByte(s[0]);
            o[1] = o[0];
            o[2] = o[0];
            continue;
        }
        var c: [3]f32 = .{ s[0], s[1], s[2] };
        const ycc = if (d.count == 3) !rgb else d.adobe_transform == 2;
        if (ycc) {
            const cb = s[1] - 128;
            const cr = s[2] - 128;
            c = .{ s[0] + 1.402 * cr, s[0] - 0.344136 * cb - 0.714136 * cr, s[0] + 1.772 * cb };
        }
        if (d.count == 4) {
            // Adobe writes CMYK inverted; YCCK gives the colour before inversion.
            const k = s[3] / 255;
            for (&c) |*v| v.* = if (ycc) (255 - std.math.clamp(v.*, 0, 255)) * k else if (d.adobe_transform != null) v.* * k else (255 - v.*) * (1 - k);
        }
        for (0..3) |k| o[k] = clampByte(c[k]);
    };
    return .{ .width = d.width, .height = d.height, .pixels = out };
}

test "not a jpeg, and damage does not crash" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.NotJpeg, decode(gpa, "PNG here", 100));
    var prng = std.Random.DefaultPrng.init(21);
    var buf: [400]u8 = undefined;
    for (0..2000) |_| {
        prng.random().bytes(&buf);
        // A believable start, then noise.
        const head = "\xff\xd8\xff\xc0\x00\x0b\x08\x00\x10\x00\x10\x01\x01\x11\x00\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00";
        @memcpy(buf[0..head.len], head);
        buf[3] = if (prng.random().boolean()) 0xc2 else 0xc0;
        if (decode(gpa, &buf, 1000)) |im| im.deinit(gpa) else |_| {}
        if (decode(gpa, buf[0..prng.random().uintLessThan(usize, buf.len)], 1000)) |im| im.deinit(gpa) else |_| {}
    }
}
