// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! The filters 7z puts before compression, undone: the branch converters
//! (BCJ), which turn the absolute addresses of jump instructions back into
//! relative ones, and BCJ2. After `Bra.c`, `Bra86.c` and `Bcj2.c` of the LZMA
//! SDK by Igor Pavlov, which are public domain.
//!
//! Each branch converter works over the whole of a decompressed block, in
//! place, with the start address `ip` that the coder's properties give.

const std = @import("std");
const mem = std.mem;

pub const Branch = enum { x86, powerpc, ia64, arm, armt, sparc, arm64, riscv };

pub fn branch(kind: Branch, data: []u8, ip: u32) void {
    switch (kind) {
        .x86 => x86(data, ip),
        .powerpc => powerpc(data, ip),
        .ia64 => ia64(data, ip),
        .arm => arm(data, ip),
        .armt => armt(data, ip),
        .sparc => sparc(data, ip),
        .arm64 => arm64(data, ip),
        .riscv => riscv(data, ip),
    }
}

fn get(data: []const u8, i: usize) u32 {
    return mem.readInt(u32, data[i..][0..4], .little);
}

fn put(data: []u8, i: usize, v: u32) void {
    mem.writeInt(u32, data[i..][0..4], v, .little);
}

fn getBig(data: []const u8, i: usize) u32 {
    return mem.readInt(u32, data[i..][0..4], .big);
}

fn putBig(data: []u8, i: usize, v: u32) void {
    mem.writeInt(u32, data[i..][0..4], v, .big);
}

/// The address of the byte at `i`.
fn address(ip: u32, i: usize) u32 {
    return ip +% @as(u32, @truncate(i));
}

fn signByte(b: u32) bool {
    return (b +% 1) & 0xfe == 0;
}

fn x86(data: []u8, ip: u32) void {
    if (data.len < 5) return;
    const limit = data.len - 4;
    var at: usize = 0;
    // Which of the bytes just passed could have begun an instruction.
    var mask: u32 = 0;
    while (true) {
        var i = at;
        while (i < limit and data[i] & 0xfe != 0xe8) i += 1;
        if (i >= limit) return;
        mask = if (i - at >= 3) 0 else mask >> @intCast(i - at);
        // The operand follows the opcode.
        const p = i + 1;
        at = p;
        // `mask` stays as it is until it is used or the instruction is skipped:
        // Bra86.c tests the sign byte that the unshifted mask names, which for
        // mask 1 is the low byte of the operand.
        if (mask != 0) {
            const skip = mask > 4 or mask == 3;
            if (skip or signByte(data[p + (mask >> 1)])) {
                mask = (mask >> 1) | 4;
                continue;
            }
        }
        var v = get(data, p) +% (1 << 24);
        if (v & 0xfe00_0000 != 0) {
            mask = (mask >> 1) | 4;
            continue;
        }
        // Relative to the next instruction.
        const c = address(ip, p + 4);
        v -%= c;
        if (mask != 0) {
            const shift: u5 = @intCast((mask & 6) << 2);
            if (signByte((v >> shift) & 0xff)) {
                v ^= (@as(u32, 0x100) << shift) -% 1;
                v -%= c;
            }
            mask = 0;
        }
        v &= (1 << 25) - 1;
        put(data, p, v -% (1 << 24));
        at = p + 4;
    }
}

fn powerpc(data: []u8, ip: u32) void {
    var i: usize = 0;
    while (i + 4 <= data.len) : (i += 4) {
        const v = getBig(data, i);
        if (v & 0xfc00_0003 != 0x4800_0001) continue;
        putBig(data, i, ((v -% address(ip, i)) & 0x03ff_ffff) | 0x4800_0000);
    }
}

fn arm(data: []u8, ip: u32) void {
    var i: usize = 0;
    while (i + 4 <= data.len) : (i += 4) {
        if (data[i + 3] != 0xeb) continue;
        const v = get(data, i) -% (address(ip, i +% 8) >> 2);
        put(data, i, (v & 0x00ff_ffff) | 0xeb00_0000);
    }
}

fn armt(data: []u8, ip: u32) void {
    var i: usize = 0;
    while (i + 4 <= data.len) {
        if (data[i + 1] & 0xf8 != 0xf0 or data[i + 3] & 0xf8 != 0xf8) {
            i += 2;
            continue;
        }
        const high: u32 = mem.readInt(u16, data[i..][0..2], .little);
        const low: u32 = mem.readInt(u16, data[i + 2 ..][0..2], .little);
        const v = ((high << 11) | (low & 0x7ff)) -% (address(ip, i +% 4) >> 1);
        mem.writeInt(u16, data[i..][0..2], @truncate(((v >> 11) & 0x7ff) | 0xf000), .little);
        mem.writeInt(u16, data[i + 2 ..][0..2], @truncate(v | 0xf800), .little);
        i += 4;
    }
}

fn sparc(data: []u8, ip: u32) void {
    const flag: u32 = 1 << 22;
    var i: usize = 0;
    while (i + 4 <= data.len) : (i += 4) {
        var v = std.math.rotl(u32, getBig(data, i), 2) +% ((flag << 2) - 1);
        if (v & (3 -% (flag << 3)) != 0) continue;
        v -%= address(ip, i);
        v &= (flag << 3) - 1;
        v -%= (flag << 2) - 1;
        putBig(data, i, std.math.rotr(u32, v, 2));
    }
}

fn arm64(data: []u8, ip: u32) void {
    const flag: u32 = 1 << 20;
    const outside: u32 = (1 << 24) - (flag << 1);
    var i: usize = 0;
    while (i + 4 <= data.len) : (i += 4) {
        var v = get(data, i);
        if ((v -% 0x9400_0000) & 0xfc00_0000 == 0) {
            // BL
            v -%= address(ip, i) >> 2;
            put(data, i, (v & 0x03ff_ffff) | 0x9400_0000);
            continue;
        }
        v -%= 0x9000_0000;
        if (v & 0x9f00_0000 != 0) continue;
        // ADRP
        v +%= flag;
        if (v & outside != 0) continue;
        var z = (v & 0xffff_ffe0) | (v >> 26);
        z -%= (address(ip, i) >> 9) & ~@as(u32, 7);
        v &= 0x1f;
        v |= 0x9000_0000;
        v |= z << 26;
        v |= 0x00ff_ffe0 & ((z & ((flag << 1) - 1)) -% flag);
        put(data, i, v);
    }
}

fn ia64(data: []u8, ip: u32) void {
    const low: u32 = (0x1f_ffff << 1) | 1;
    var pc: u32 = (ip -% 16) >> 3;
    var bundle: usize = 0;
    while (bundle + 16 <= data.len) : (bundle += 16) {
        pc +%= 2;
        // Which slots of the bundle, by its template, hold branches.
        var m: u32 = (@as(u32, 0x334b_0000) >> @intCast(data[bundle] & 0x1e)) & 3;
        if (m == 0) continue;
        var q = bundle + m * 5 - 4;
        while (m != 0) : (q += 5) {
            const shift: u5 = @intCast(m);
            const t: u32 = mem.readInt(u16, data[q..][0..2], .little);
            var z = get(data, q + 1) >> shift;
            if ((t >> shift) & (0x70 << 1) == 0 and (z -% (0x500_0000 << 1)) & (0xf00_0000 << 1) == 0) {
                var v = z & ((0x8f_ffff << 1) | 1);
                z ^= v;
                v -%= pc | ~low;
                v &= ~@as(u32, 0x60_0000 << 1);
                v +%= 0x70_0000 << 1;
                v &= (0x8f_ffff << 1) | 1;
                z |= v;
                put(data, q + 1, z << shift);
            }
            m = (m + 1) & 3;
        }
    }
}

fn riscv(data: []u8, ip: u32) void {
    const size = data.len & ~@as(usize, 1);
    if (size <= 6) return;
    const limit = size - 6;
    var i: usize = 0;
    while (i < limit) {
        const half: u32 = mem.readInt(u16, data[i..][0..2], .little);
        var a = (half ^ 0x10) + 1;
        if (a & 0x77 != 0) {
            i += 2;
            continue;
        }
        if (a & 8 == 0) {
            // JAL
            a -%= 0x100 - 0x7f;
            if (a & 0xd80 != 0) {
                i += 2;
                continue;
            }
            const kept = (a +% (0xef - 0x7f)) & 0xfff;
            var v = (@as(u32, data[i + 3]) << 1) | (@as(u32, data[i + 2]) << 9) | ((a & 0xf000) << 5);
            v -%= address(ip, i);
            put(data, i, kept |
                ((v << 11) & (1 << 31)) |
                ((v << 20) & (0x3ff << 21)) |
                ((v << 9) & (1 << 20)) |
                (v & (0xff << 12)));
            i += 4;
            continue;
        }
        // AUIPC
        const v = a;
        a = get(data, i);
        if (v & 0xe80 == 0) {
            const r = a >> 27;
            if ((v -% ((3 << 12) | (2 << 7) | 8)) << 18 < r & 0x1d) {
                const b = getBig(data, i + 4) -% address(ip, i);
                const second = (a >> 12) | (b << 20);
                put(data, i, (r << 7) +% 0x17 +% ((b +% 0x800) & 0xffff_f000));
                put(data, i + 4, second);
                i += 8;
            } else i += 4;
        } else {
            const b = get(data, i + 4);
            if (((b -% 3) ^ (v << 8)) & (0xf8000 + 3) != 0) {
                i += 6;
            } else {
                put(data, i, (b << 12) | (0x17 + (2 << 7)));
                put(data, i + 4, (a & 0xffff_f000) | (b >> 20));
                i += 8;
            }
        }
    }
}

pub const Error = error{Corrupt};

/// Undoes BCJ2, which keeps the main stream, the targets of calls, the targets
/// of jumps and the choices between them apart. Fills `out` or fails.
pub fn bcj2(out: []u8, main: []const u8, calls: []const u8, jumps: []const u8, choices: []const u8) Error!void {
    if (choices.len < 5 or choices[0] != 0) return error.Corrupt;
    var code = mem.readInt(u32, choices[1..5], .big);
    var range: u32 = 0xffff_ffff;
    var choice_at: usize = 5;
    var probs: [258]u16 = @splat(1024);
    var in: usize = 0;
    var call_at: usize = 0;
    var jump_at: usize = 0;
    var n: usize = 0;
    var previous: u8 = 0;
    while (n < out.len) {
        if (in >= main.len) return error.Corrupt;
        const b = main[in];
        in += 1;
        out[n] = b;
        n += 1;
        const jcc = previous == 0x0f and b & 0xf0 == 0x80;
        if (b & 0xfe != 0xe8 and !jcc) {
            previous = b;
            continue;
        }
        // The stream may end right after the opcode.
        if (n == out.len) break;
        const index: usize = if (b == 0xe8) 2 + @as(usize, previous) else @intFromBool(b == 0xe9);
        if (range < 1 << 24) {
            if (choice_at >= choices.len) return error.Corrupt;
            range <<= 8;
            code = (code << 8) | choices[choice_at];
            choice_at += 1;
        }
        const p = &probs[index];
        const bound = (range >> 11) * p.*;
        if (code < bound) {
            range = bound;
            p.* += (2048 - p.*) >> 5;
            previous = b;
            continue;
        }
        range -|= bound;
        code -= bound;
        p.* -= p.* >> 5;
        const stream = if (b == 0xe8) calls else jumps;
        const at = if (b == 0xe8) &call_at else &jump_at;
        if (stream.len - at.* < 4) return error.Corrupt;
        var target: [4]u8 = undefined;
        mem.writeInt(u32, &target, mem.readInt(u32, stream[at.*..][0..4], .big) -% @as(u32, @truncate(n + 4)), .little);
        at.* += 4;
        const take = @min(4, out.len - n);
        @memcpy(out[n..][0..take], target[0..take]);
        n += take;
        previous = target[3];
    }
}

// Ten pairs of 300 bytes: opcode-dense data, then what `7z a -m0=BCJ -m1=Copy`
// (7-Zip 26.00) packed for it. The first five failed while the converter
// shifted its mask too early (the previous opcode one byte back).
test "x86 BCJ gives back what 7-Zip converted" {
    const pairs = @embedFile("testdata/x86_bcj.bin");
    var at: usize = 0;
    while (at < pairs.len) : (at += 600) {
        var packed_copy: [300]u8 = pairs[at + 300 ..][0..300].*;
        branch(.x86, &packed_copy, 0);
        try std.testing.expectEqualSlices(u8, pairs[at..][0..300], &packed_copy);
    }
}

// Calls and jumps with the same absolute target become the same bytes, and
// converting back gives the relative operand: E8 at 0 with absolute 0x1005
// is relative 0x1000.
test "x86 BCJ turns an absolute call target relative" {
    var data = [_]u8{ 0xe8, 0x05, 0x10, 0x00, 0x00, 0x90, 0x90, 0x90, 0x90 };
    branch(.x86, &data, 0);
    try std.testing.expectEqualSlices(u8, &.{ 0xe8, 0x00, 0x10, 0x00, 0x00, 0x90, 0x90, 0x90, 0x90 }, &data);
    // The start address moves the result.
    var moved = [_]u8{ 0xe8, 0x05, 0x10, 0x00, 0x00, 0x90, 0x90, 0x90, 0x90 };
    branch(.x86, &moved, 0x100);
    try std.testing.expectEqualSlices(u8, &.{ 0xe8, 0x00, 0x0f, 0x00, 0x00, 0x90, 0x90, 0x90, 0x90 }, &moved);
}

test "branch converters and BCJ2 take any bytes" {
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    var data: [400]u8 = undefined;
    var out: [400]u8 = undefined;
    for (0..3000) |_| {
        const n = random.uintAtMost(usize, data.len);
        random.bytes(data[0..n]);
        // Many opcodes, so that the converting paths run.
        for (data[0..n]) |*b| switch (random.uintAtMost(u8, 15)) {
            0 => b.* = 0xe8,
            1 => b.* = 0xeb,
            2 => b.* = 0x0f,
            3 => b.* = 0,
            4 => b.* = 0xff,
            5 => b.* = 0x17,
            6 => b.* = 0xef,
            else => {},
        };
        for (std.enums.values(Branch)) |kind| {
            var copy = data;
            branch(kind, copy[0..n], random.int(u32));
        }
        const a = random.uintAtMost(usize, n);
        if (n != 0) data[0] = 0;
        bcj2(out[0..random.uintAtMost(usize, out.len)], data[0..n], data[a..n], data[0..a], data[0..n]) catch {};
    }
}
