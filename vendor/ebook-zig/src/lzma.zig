// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! LZMA and LZMA2 decompression for 7z archives, written from Igor Pavlov's
//! LZMA specification (`lzma-specification.txt` and `LzmaSpec.cpp` of the
//! LZMA SDK, public domain). The LZMA2 chunk layout follows `Lzma2Dec.c`.
//!
//! The standard library's decoders are not used: they keep the whole output in
//! memory or, in Zig 0.17.1, fail once the output is longer than the
//! dictionary. This one holds a window of at most the dictionary size and
//! copies only the wanted part of the output, so a file in the middle of a
//! solid archive needs no memory for what comes before it.

const std = @import("std");
const mem = std.mem;

pub const Error = error{ Corrupt, TooLarge, OutOfMemory };

/// Receives the output of a decoder and keeps the bytes `skip..skip+out.len`.
pub const Sink = struct {
    out: []u8,
    skip: u64,
    /// How many bytes have come.
    pos: u64 = 0,
    /// The distance of 7z's Delta filter, undone here; 0 for none.
    delta: u16 = 0,
    history: [256]u8 = @splat(0),

    pub fn write(s: *Sink, bytes: []const u8) void {
        if (s.delta != 0) {
            for (bytes) |byte| {
                const at: u8 = @truncate(s.pos);
                const b = byte +% s.history[at -% @as(u8, @truncate(s.delta))];
                s.history[at] = b;
                if (s.pos >= s.skip and s.pos - s.skip < s.out.len) s.out[@intCast(s.pos - s.skip)] = b;
                s.pos += 1;
            }
            return;
        }
        // Where these bytes and the wanted ones overlap.
        const from = @max(s.pos, s.skip);
        const to = @min(s.pos + bytes.len, s.end());
        if (from < to) {
            const n: usize = @intCast(to - from);
            @memcpy(s.out[@intCast(from - s.skip)..][0..n], bytes[@intCast(from - s.pos)..][0..n]);
        }
        s.pos += bytes.len;
    }

    /// Where the wanted bytes end.
    pub fn end(s: *const Sink) u64 {
        return s.skip +| s.out.len;
    }

    /// Whether everything wanted has come.
    pub fn full(s: *const Sink) bool {
        return s.pos >= s.end();
    }
};

const Prob = u16;
const half: Prob = 1024;

const RangeDecoder = struct {
    input: []const u8,
    at: usize,
    range: u32,
    code: u32,

    fn init(input: []const u8) Error!RangeDecoder {
        if (input.len < 5 or input[0] != 0) return error.Corrupt;
        return .{ .input = input, .at = 5, .range = 0xffff_ffff, .code = mem.readInt(u32, input[1..5], .big) };
    }

    fn normalize(r: *RangeDecoder) Error!void {
        if (r.range >= 1 << 24) return;
        if (r.at >= r.input.len) return error.Corrupt;
        r.range <<= 8;
        r.code = (r.code << 8) | r.input[r.at];
        r.at += 1;
    }

    inline fn bit(r: *RangeDecoder, p: *Prob) Error!u1 {
        const bound = (r.range >> 11) * p.*;
        var symbol: u1 = 0;
        if (r.code < bound) {
            p.* += (2048 - p.*) >> 5;
            r.range = bound;
        } else {
            p.* -= p.* >> 5;
            // `code >= bound`; `range < bound` only in damaged input.
            r.code -= bound;
            r.range -|= bound;
            symbol = 1;
        }
        try r.normalize();
        return symbol;
    }

    fn direct(r: *RangeDecoder, count: u5) Error!u32 {
        var result: u32 = 0;
        for (0..count) |_| {
            r.range >>= 1;
            r.code -%= r.range;
            const borrow = 0 -% (r.code >> 31);
            r.code +%= r.range & borrow;
            try r.normalize();
            result = (result << 1) +% (borrow +% 1);
        }
        return result;
    }

    fn tree(r: *RangeDecoder, probs: []Prob, comptime bits: u4) Error!u32 {
        var m: u32 = 1;
        for (0..bits) |_| m = (m << 1) | try r.bit(&probs[m]);
        return m - (1 << bits);
    }

    fn reverse(r: *RangeDecoder, probs: []Prob, bits: u32) Error!u32 {
        var m: u32 = 1;
        var result: u32 = 0;
        for (0..bits) |i| {
            const b = try r.bit(&probs[m]);
            m = (m << 1) | b;
            result |= @as(u32, b) << @intCast(i);
        }
        return result;
    }
};

const Lengths = struct {
    choice: Prob,
    choice2: Prob,
    low: [16][8]Prob,
    mid: [16][8]Prob,
    high: [256]Prob,

    fn reset(l: *Lengths) void {
        l.choice = half;
        l.choice2 = half;
        l.low = @splat(@splat(half));
        l.mid = @splat(@splat(half));
        l.high = @splat(half);
    }

    fn decode(l: *Lengths, r: *RangeDecoder, pos_state: usize) Error!u32 {
        if (try r.bit(&l.choice) == 0) return r.tree(&l.low[pos_state], 3);
        if (try r.bit(&l.choice2) == 0) return 8 + try r.tree(&l.mid[pos_state], 3);
        return 16 + try r.tree(&l.high, 8);
    }
};

/// The probabilities and the state of the LZMA coder.
const Model = struct {
    lc: u4,
    lp: u3,
    pb: u3,
    literals: []Prob,
    is_match: [12 << 4]Prob,
    is_rep: [12]Prob,
    is_rep_g0: [12]Prob,
    is_rep_g1: [12]Prob,
    is_rep_g2: [12]Prob,
    is_rep0_long: [12 << 4]Prob,
    slots: [4][64]Prob,
    positions: [115]Prob,
    align_bits: [16]Prob,
    len: Lengths,
    rep_len: Lengths,
    state: u32,
    reps: [4]u32,

    fn reset(m: *Model) void {
        @memset(m.literals, half);
        m.is_match = @splat(half);
        m.is_rep = @splat(half);
        m.is_rep_g0 = @splat(half);
        m.is_rep_g1 = @splat(half);
        m.is_rep_g2 = @splat(half);
        m.is_rep0_long = @splat(half);
        m.slots = @splat(@splat(half));
        m.positions = @splat(half);
        m.align_bits = @splat(half);
        m.len.reset();
        m.rep_len.reset();
        m.state = 0;
        m.reps = @splat(0);
    }

    /// Sets lc, lp and pb from their byte and starts afresh.
    fn properties(m: *Model, gpa: mem.Allocator, byte: u8) Error!void {
        if (byte >= 9 * 5 * 5) return error.Corrupt;
        m.lc = @intCast(byte % 9);
        m.lp = @intCast(byte / 9 % 5);
        m.pb = @intCast(byte / 45);
        const count = @as(usize, 0x300) << (@as(u5, m.lc) + m.lp);
        if (m.literals.len != count) {
            gpa.free(m.literals);
            m.literals = &.{};
            m.literals = try gpa.alloc(Prob, count);
        }
        m.reset();
    }
};

const Decoder = struct {
    gpa: mem.Allocator,
    model: Model,
    /// The last bytes of the output.
    window: []u8,
    at: usize = 0,
    /// Up to where the window has gone to the sink.
    flushed: usize = 0,
    /// Bytes since the dictionary was last reset.
    held: u64 = 0,
    sink: *Sink,

    fn init(gpa: mem.Allocator, dictionary: u64, total: u64, max_window: u64, sink: *Sink) Error!Decoder {
        // No match reaches back further than the output is long.
        const size = @max(@min(@max(dictionary, 4096), total), 1);
        if (size > max_window) return error.TooLarge;
        var d: Decoder = .{ .gpa = gpa, .model = undefined, .window = try gpa.alloc(u8, @intCast(size)), .sink = sink };
        d.model.literals = &.{};
        d.model.lc = 0;
        d.model.lp = 0;
        d.model.pb = 0;
        return d;
    }

    fn deinit(d: *Decoder) void {
        d.gpa.free(d.window);
        d.gpa.free(d.model.literals);
    }

    fn flush(d: *Decoder) void {
        d.sink.write(d.window[d.flushed..d.at]);
        d.flushed = d.at;
    }

    /// Moves on past `n` bytes just written to the window, which do not cross
    /// its end.
    fn advance(d: *Decoder, n: usize) void {
        d.at += n;
        d.held += n;
        if (d.at == d.window.len) {
            d.flush();
            d.at = 0;
            d.flushed = 0;
        }
    }

    inline fn put(d: *Decoder, byte: u8) void {
        d.window[d.at] = byte;
        d.advance(1);
    }

    /// Appends bytes as they are.
    fn store(d: *Decoder, bytes: []const u8) void {
        var rest = bytes;
        while (rest.len != 0) {
            const n = @min(rest.len, d.window.len - d.at);
            @memcpy(d.window[d.at..][0..n], rest[0..n]);
            d.advance(n);
            rest = rest[n..];
        }
    }

    /// Where the byte `dist` back is, 1 for the last.
    fn find(d: *const Decoder, dist: u64) Error!usize {
        if (dist > d.held or dist > d.window.len) return error.Corrupt;
        const n: usize = @intCast(dist);
        return if (n <= d.at) d.at - n else d.window.len - n + d.at;
    }

    fn back(d: *const Decoder, dist: u64) Error!u8 {
        return d.window[try d.find(dist)];
    }

    /// Repeats `len` bytes from `dist` back; they may overlap what they make.
    fn copy(d: *Decoder, dist: u64, len: usize) Error!void {
        var from = try d.find(dist);
        var left = len;
        while (left != 0) {
            const n = @min(left, @min(d.window.len - d.at, d.window.len - from));
            const target = d.window[d.at..][0..n];
            if (n <= dist) {
                @memmove(target, d.window[from..][0..n]);
            } else for (target, d.window[from..][0..n]) |*out, byte| out.* = byte;
            d.advance(n);
            from += n;
            if (from == d.window.len) from = 0;
            left -= n;
        }
    }

    fn literal(d: *Decoder, r: *RangeDecoder) Error!void {
        const m = &d.model;
        const previous: u32 = if (d.held == 0) 0 else try d.back(1);
        const state = ((@as(usize, @truncate(d.held)) & ((@as(usize, 1) << m.lp) - 1)) << m.lc) +
            (previous >> @intCast(8 - @as(u5, m.lc)));
        const probs = m.literals[0x300 * state ..][0..0x300];
        var symbol: u32 = 1;
        if (m.state >= 7) {
            var match: u32 = try d.back(@as(u64, m.reps[0]) + 1);
            while (symbol < 0x100) {
                const match_bit = (match >> 7) & 1;
                match <<= 1;
                const b = try r.bit(&probs[((1 + match_bit) << 8) + symbol]);
                symbol = (symbol << 1) | b;
                if (match_bit != b) break;
            }
        }
        while (symbol < 0x100) symbol = (symbol << 1) | try r.bit(&probs[symbol]);
        d.put(@truncate(symbol));
        m.state = if (m.state < 4) 0 else if (m.state < 10) m.state - 3 else m.state - 6;
    }

    fn distance(d: *Decoder, r: *RangeDecoder, len: u32) Error!u32 {
        const m = &d.model;
        const slot = try r.tree(&m.slots[@min(len, 3)], 6);
        if (slot < 4) return slot;
        const bits: u5 = @intCast((slot >> 1) - 1);
        var result: u32 = (2 | (slot & 1)) << bits;
        if (slot < 14) {
            result += try r.reverse(m.positions[result - slot ..], bits);
        } else {
            result +%= try r.direct(bits - 4) << 4;
            result +%= try r.reverse(&m.align_bits, 4);
        }
        return result;
    }

    /// How many bytes the sink still wants beyond those in the window.
    fn wanted(d: *const Decoder) u64 {
        return d.sink.end() -| (d.sink.pos + (d.at - d.flushed));
    }

    /// Decodes until `limit` bytes have been produced since the dictionary was
    /// reset, the sink has all it wants, or the end marker comes.
    fn run(d: *Decoder, r: *RangeDecoder, limit: u64) Error!void {
        const m = &d.model;
        const stop = @min(limit, d.held +| d.wanted());
        defer d.flush();
        while (d.held < stop) {
            const pos_state: usize = @as(usize, @truncate(d.held)) & ((@as(usize, 1) << m.pb) - 1);
            if (try r.bit(&m.is_match[(m.state << 4) + pos_state]) == 0) {
                try d.literal(r);
                continue;
            }
            var len: u32 = undefined;
            if (try r.bit(&m.is_rep[m.state]) != 0) {
                if (try r.bit(&m.is_rep_g0[m.state]) == 0) {
                    if (try r.bit(&m.is_rep0_long[(m.state << 4) + pos_state]) == 0) {
                        m.state = if (m.state < 7) 9 else 11;
                        d.put(try d.back(@as(u64, m.reps[0]) + 1));
                        continue;
                    }
                } else {
                    var dist: u32 = undefined;
                    if (try r.bit(&m.is_rep_g1[m.state]) == 0) {
                        dist = m.reps[1];
                    } else {
                        if (try r.bit(&m.is_rep_g2[m.state]) == 0) {
                            dist = m.reps[2];
                        } else {
                            dist = m.reps[3];
                            m.reps[3] = m.reps[2];
                        }
                        m.reps[2] = m.reps[1];
                    }
                    m.reps[1] = m.reps[0];
                    m.reps[0] = dist;
                }
                len = try m.rep_len.decode(r, pos_state);
                m.state = if (m.state < 7) 8 else 11;
            } else {
                m.reps[3] = m.reps[2];
                m.reps[2] = m.reps[1];
                m.reps[1] = m.reps[0];
                len = try m.len.decode(r, pos_state);
                m.state = if (m.state < 7) 7 else 10;
                m.reps[0] = try d.distance(r, len);
                // The end marker.
                if (m.reps[0] == 0xffff_ffff) return;
            }
            if (len + 2 > limit - d.held) return error.Corrupt;
            try d.copy(@as(u64, m.reps[0]) + 1, @intCast(@min(len + 2, stop - d.held)));
        }
    }
};

/// Decodes a raw LZMA stream of `total` bytes. `props` is the coder property
/// of 7z: the lc/lp/pb byte and the dictionary size.
pub fn decompress(gpa: mem.Allocator, props: []const u8, input: []const u8, total: u64, max_window: u64, sink: *Sink) Error!void {
    if (props.len != 5) return error.Corrupt;
    var d = try Decoder.init(gpa, mem.readInt(u32, props[1..5], .little), total, max_window, sink);
    defer d.deinit();
    try d.model.properties(gpa, props[0]);
    var r = try RangeDecoder.init(input);
    try d.run(&r, total);
    if (!sink.full()) return error.Corrupt;
}

/// Decodes an LZMA2 stream of `total` bytes. `props` is the one byte that
/// gives the dictionary size.
pub fn decompress2(gpa: mem.Allocator, props: []const u8, input: []const u8, total: u64, max_window: u64, sink: *Sink) Error!void {
    if (props.len != 1 or props[0] > 40) return error.Corrupt;
    const dictionary: u64 = if (props[0] == 40) 0xffff_ffff else @as(u64, 2 | (props[0] & 1)) << @intCast(props[0] / 2 + 11);
    var d = try Decoder.init(gpa, dictionary, total, max_window, sink);
    defer d.deinit();
    var at: usize = 0;
    var produced: u64 = 0;
    var started = false;
    var has_properties = false;
    while (!sink.full()) {
        if (at >= input.len) return error.Corrupt;
        const control = input[at];
        at += 1;
        // The end comes only after everything wanted.
        if (control == 0 or (control > 2 and control < 0x80)) return error.Corrupt;
        // The first chunk starts the dictionary.
        if (control == 1 or control >= 0xe0) {
            d.held = 0;
            started = true;
        } else if (!started) return error.Corrupt;
        if (input.len - at < 2) return error.Corrupt;
        const low = mem.readInt(u16, input[at..][0..2], .big);
        at += 2;
        if (control < 0x80) {
            // A stored chunk.
            const size = @as(usize, low) + 1;
            if (input.len - at < size or size > total - produced) return error.Corrupt;
            d.store(input[at..][0..size]);
            d.flush();
            at += size;
            produced += size;
            continue;
        }
        const size = (@as(u64, control & 0x1f) << 16 | low) + 1;
        if (input.len - at < 2 or size > total - produced) return error.Corrupt;
        const packed_size = @as(usize, mem.readInt(u16, input[at..][0..2], .big)) + 1;
        at += 2;
        if (control >= 0xc0) {
            if (at >= input.len) return error.Corrupt;
            const byte = input[at];
            at += 1;
            if (byte % 9 + byte / 9 % 5 > 4) return error.Corrupt;
            try d.model.properties(gpa, byte);
            has_properties = true;
        } else {
            if (!has_properties) return error.Corrupt;
            if (control >= 0xa0) d.model.reset();
        }
        if (input.len - at < packed_size) return error.Corrupt;
        var r = try RangeDecoder.init(input[at..][0..packed_size]);
        // `held` counts from the last dictionary reset.
        const end = d.held + size;
        try d.run(&r, end);
        if (!sink.full() and d.held != end) return error.Corrupt;
        at += packed_size;
        produced += size;
    }
}

const testing = std.testing;

test "a stored LZMA2 chunk, whole and in part" {
    const stream = "\x01\x00\x04hello\x02\x00\x05 world\x00";
    var whole: [11]u8 = undefined;
    var sink: Sink = .{ .out = &whole, .skip = 0 };
    try decompress2(testing.allocator, "\x00", stream, 11, 1 << 20, &sink);
    try testing.expectEqualStrings("hello world", &whole);
    var part: [3]u8 = undefined;
    sink = .{ .out = &part, .skip = 6 };
    try decompress2(testing.allocator, "\x00", stream, 11, 1 << 20, &sink);
    try testing.expectEqualStrings("wor", &part);
    // Cut short anywhere.
    for (0..stream.len - 1) |n| {
        sink = .{ .out = &whole, .skip = 0 };
        try testing.expectError(error.Corrupt, decompress2(testing.allocator, "\x00", stream[0..n], 11, 1 << 20, &sink));
    }
}

test "the Delta filter" {
    var out: [5]u8 = undefined;
    var sink: Sink = .{ .out = &out, .skip = 0, .delta = 2 };
    sink.write(&.{ 1, 10, 1 });
    sink.write(&.{ 1, 1 });
    try testing.expectEqualSlices(u8, &.{ 1, 10, 2, 11, 3 }, &out);
}

test "noise is an error or output, never a crash" {
    var prng = std.Random.DefaultPrng.init(0x7a);
    const random = prng.random();
    var input: [512]u8 = undefined;
    var out: [2000]u8 = undefined;
    for (0..2000) |i| {
        random.bytes(&input);
        input[0] = 0;
        const n = random.uintAtMost(usize, input.len);
        var sink: Sink = .{ .out = &out, .skip = random.uintAtMost(u64, 100) };
        const props = [5]u8{ random.uintLessThan(u8, 225), 0, 16, 0, 0 };
        decompress(testing.allocator, &props, input[0..n], 4000, 1 << 20, &sink) catch {};
        // The same noise behind a valid LZMA2 chunk header.
        input[0..6].* = .{ 0xe0, 0x07, 0xcf, 0x01, 0xf0, @intCast(i % 45) };
        sink = .{ .out = &out, .skip = 0 };
        decompress2(testing.allocator, "\x08", &input, 2000, 1 << 20, &sink) catch {};
    }
}
