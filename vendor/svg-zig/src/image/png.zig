// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! PNG, both ways (Portable Network Graphics, Third Edition, https://www.w3.org/TR/png-3/): reading every colour
//! type and bit depth, interlaced or not, for pictures inside SVG; writing 8-bit RGBA for what is rendered.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

const signature = "\x89PNG\r\n\x1a\n";

/// Straight (not premultiplied) 8-bit RGBA, rows from the top.
pub const Image = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    pub fn deinit(self: Image, gpa: Allocator) void {
        gpa.free(self.pixels);
    }
};

pub const Error = error{ NotPng, Damaged, Unsupported, TooLarge, OutOfMemory };

fn be32(bytes: []const u8) u32 {
    return std.mem.readInt(u32, bytes[0..4], .big);
}

const Header = struct { width: u32, height: u32, depth: u8, color: u8, interlace: u8 };

fn channels(color: u8) u32 {
    return switch (color) {
        0, 3 => 1,
        4 => 2,
        2 => 3,
        6 => 4,
        else => 0,
    };
}

/// `max_pixels` bounds what a small file can make the program allocate.
pub fn decode(gpa: Allocator, data: []const u8, max_pixels: u64) Error!Image {
    if (!std.mem.startsWith(u8, data, signature)) return error.NotPng;
    var header: ?Header = null;
    var palette: []const u8 = "";
    var transparency: []const u8 = "";
    var compressed: std.ArrayList(u8) = .empty;
    defer compressed.deinit(gpa);
    var at: usize = signature.len;
    // Chunk checksums are not verified: a picture with a bad one is shown by every viewer.
    while (at + 8 <= data.len) {
        const n = be32(data[at..]);
        const kind = data[at + 4 .. at + 8];
        at += 8;
        if (n > data.len - at) return error.Damaged;
        const body = data[at .. at + n];
        at += n;
        at += @min(4, data.len - at);
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (n != 13 or header != null) return error.Damaged;
            header = .{ .width = be32(body), .height = be32(body[4..]), .depth = body[8], .color = body[9], .interlace = body[12] };
            if (body[10] != 0 or body[11] != 0 or body[12] > 1) return error.Unsupported;
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            palette = body;
        } else if (std.mem.eql(u8, kind, "tRNS")) {
            transparency = body;
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try compressed.appendSlice(gpa, body);
        } else if (std.mem.eql(u8, kind, "IEND")) break;
    }
    const h = header orelse return error.Damaged;
    if (h.width == 0 or h.height == 0) return error.Damaged;
    if (@as(u64, h.width) * h.height > max_pixels) return error.TooLarge;
    const depth_ok = switch (h.color) {
        0 => h.depth == 1 or h.depth == 2 or h.depth == 4 or h.depth == 8 or h.depth == 16,
        3 => h.depth == 1 or h.depth == 2 or h.depth == 4 or h.depth == 8,
        2, 4, 6 => h.depth == 8 or h.depth == 16,
        else => false,
    };
    if (!depth_ok) return error.Unsupported;
    if (h.color == 3 and palette.len < 3) return error.Damaged;

    var in: Io.Reader = .fixed(compressed.items);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var z: flate.Decompress = .init(&in, .zlib, window);

    const out = try gpa.alloc(u8, @intCast(@as(u64, h.width) * h.height * 4));
    errdefer gpa.free(out);
    @memset(out, 0);

    // Adam7: where each of the seven passes starts and how it steps. A plain image is one pass of everything.
    const passes = [_][4]u32{ .{ 0, 0, 8, 8 }, .{ 4, 0, 8, 8 }, .{ 0, 4, 4, 8 }, .{ 2, 0, 4, 4 }, .{ 0, 2, 2, 4 }, .{ 1, 0, 2, 2 }, .{ 0, 1, 1, 2 } };
    const whole = [_][4]u32{.{ 0, 0, 1, 1 }};
    const bits_per_pixel = channels(h.color) * h.depth;
    const stride_back = @max(1, bits_per_pixel / 8);
    for (if (h.interlace == 1) @as([]const [4]u32, &passes) else &whole) |pass| {
        if (pass[0] >= h.width or pass[1] >= h.height) continue;
        const pw = (h.width - pass[0] + pass[2] - 1) / pass[2];
        const ph = (h.height - pass[1] + pass[3] - 1) / pass[3];
        const row_bytes: usize = @intCast((@as(u64, pw) * bits_per_pixel + 7) / 8);
        const rows = try gpa.alloc(u8, row_bytes * 2);
        defer gpa.free(rows);
        @memset(rows, 0);
        var row = rows[0..row_bytes];
        var above = rows[row_bytes..];
        for (0..ph) |y| {
            var filter: [1]u8 = undefined;
            z.reader.readSliceAll(&filter) catch return error.Damaged;
            z.reader.readSliceAll(row) catch return error.Damaged;
            for (row, 0..) |*byte, i| {
                const a: u16 = if (i >= stride_back) row[i - stride_back] else 0;
                const b: u16 = above[i];
                const c: u16 = if (i >= stride_back) above[i - stride_back] else 0;
                const predicted: u16 = switch (filter[0]) {
                    0 => 0,
                    1 => a,
                    2 => b,
                    3 => (a + b) / 2,
                    4 => paeth(a, b, c),
                    else => return error.Damaged,
                };
                byte.* +%= @truncate(predicted);
            }
            const out_y = pass[1] + @as(u32, @intCast(y)) * pass[3];
            for (0..pw) |x| {
                const out_x = pass[0] + @as(u32, @intCast(x)) * pass[2];
                const o = out[@intCast((@as(u64, out_y) * h.width + out_x) * 4)..][0..4];
                pixel(h, row, x, palette, transparency, o);
            }
            std.mem.swap([]u8, &row, &above);
        }
    }
    return .{ .width = h.width, .height = h.height, .pixels = out };
}

fn paeth(a: u16, b: u16, c: u16) u16 {
    const p = @as(i32, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    return if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
}

/// The sample `n` of a row, at the image's bit depth.
fn sample(row: []const u8, depth: u8, n: usize) u16 {
    return switch (depth) {
        16 => std.mem.readInt(u16, row[n * 2 ..][0..2], .big),
        8 => row[n],
        else => blk: {
            const per = 8 / depth;
            const shift: u3 = @intCast(8 - depth * (n % per + 1));
            break :blk (row[n / per] >> shift) & ((@as(u8, 1) << @intCast(depth)) - 1);
        },
    };
}

fn scaled(value: u16, depth: u8) u8 {
    return switch (depth) {
        16 => @intCast(value >> 8),
        8 => @intCast(value),
        4 => @intCast(value * 17),
        2 => @intCast(value * 85),
        else => @intCast(value * 255),
    };
}

fn pixel(h: Header, row: []const u8, x: usize, palette: []const u8, transparency: []const u8, out: *[4]u8) void {
    const d = h.depth;
    switch (h.color) {
        3 => {
            const i: usize = sample(row, d, x);
            if (i * 3 + 2 >= palette.len) return;
            out.* = .{ palette[i * 3], palette[i * 3 + 1], palette[i * 3 + 2], if (i < transparency.len) transparency[i] else 255 };
        },
        0, 4 => {
            const n: usize = if (h.color == 4) 2 else 1;
            const g = sample(row, d, x * n);
            const v = scaled(g, d);
            var alpha: u8 = 255;
            if (h.color == 4) {
                alpha = scaled(sample(row, d, x * n + 1), d);
            } else if (transparency.len >= 2 and g == std.mem.readInt(u16, transparency[0..2], .big)) alpha = 0;
            out.* = .{ v, v, v, alpha };
        },
        else => {
            const n: usize = if (h.color == 6) 4 else 3;
            var raw: [3]u16 = undefined;
            for (0..3) |k| {
                raw[k] = sample(row, d, x * n + k);
                out[k] = scaled(raw[k], d);
            }
            out[3] = 255;
            if (h.color == 6) {
                out[3] = scaled(sample(row, d, x * n + 3), d);
            } else if (transparency.len >= 6) {
                var same = true;
                for (0..3) |k| same = same and raw[k] == std.mem.readInt(u16, transparency[k * 2 ..][0..2], .big);
                if (same) out[3] = 0;
            }
        },
    }
}

fn chunk(out: *Io.Writer, kind: *const [4]u8, body: []const u8) Io.Writer.Error!void {
    try out.writeInt(u32, @intCast(body.len), .big);
    try out.writeAll(kind);
    try out.writeAll(body);
    var crc: std.hash.Crc32 = .init();
    crc.update(kind);
    crc.update(body);
    try out.writeInt(u32, crc.final(), .big);
}

/// Writes straight 8-bit RGBA as a PNG.
pub fn encode(gpa: Allocator, out: *Io.Writer, width: u32, height: u32, pixels: []const u8) (Io.Writer.Error || Allocator.Error)!void {
    std.debug.assert(pixels.len == @as(usize, width) * height * 4);
    try out.writeAll(signature);
    var header: [13]u8 = @splat(0);
    std.mem.writeInt(u32, header[0..4], width, .big);
    std.mem.writeInt(u32, header[4..8], height, .big);
    header[8] = 8;
    header[9] = 6;
    try chunk(out, "IHDR", &header);

    var packed_data: Io.Writer.Allocating = try .initCapacity(gpa, 1024);
    defer packed_data.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var z = flate.Compress.init(&packed_data.writer, window, .zlib, .default) catch return error.OutOfMemory;
    const row_bytes = @as(usize, width) * 4;
    const line = try gpa.alloc(u8, row_bytes);
    defer gpa.free(line);
    for (0..height) |y| {
        const row = pixels[y * row_bytes ..][0..row_bytes];
        // The "up" filter: flat areas and vertical edges, which drawings are full of, become zeros.
        if (y == 0) @memcpy(line, row) else for (line, row, pixels[(y - 1) * row_bytes ..][0..row_bytes]) |*l, v, u| {
            l.* = v -% u;
        }
        z.writer.writeByte(if (y == 0) 0 else 2) catch return error.OutOfMemory;
        z.writer.writeAll(line) catch return error.OutOfMemory;
    }
    z.finish() catch return error.OutOfMemory;
    try chunk(out, "IDAT", packed_data.written());
    try chunk(out, "IEND", "");
}

test "what is written reads back" {
    const gpa = std.testing.allocator;
    var pixels: [7 * 5 * 4]u8 = undefined;
    for (&pixels, 0..) |*p, i| p.* = @truncate(i * 37);
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try encode(gpa, &aw.writer, 7, 5, &pixels);
    const image = try decode(gpa, aw.written(), 100);
    defer image.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &pixels, image.pixels);
    try std.testing.expectError(error.TooLarge, decode(gpa, aw.written(), 34));
    try std.testing.expectError(error.NotPng, decode(gpa, "GIF89a", 100));
    // Damaged and cut files are refused or read, never worse.
    var prng = std.Random.DefaultPrng.init(5);
    const copy = try gpa.dupe(u8, aw.written());
    defer gpa.free(copy);
    for (0..400) |_| {
        const i = prng.random().uintLessThan(usize, copy.len);
        const old = copy[i];
        copy[i] = prng.random().int(u8);
        if (decode(gpa, copy[0..prng.random().uintLessThan(usize, copy.len + 1)], 1000)) |im| im.deinit(gpa) else |_| {}
        copy[i] = old;
    }
}
