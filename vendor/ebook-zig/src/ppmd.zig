// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! PPMd decompression (PPMdH, "var.H", with 7-Zip's range coder), the PPMd of
//! 7z archives. A translation of `Ppmd7.c` and `Ppmd7Dec.c` of the LZMA SDK by
//! Igor Pavlov, after PPMd var.H by Dmitry Shkarin; both are public domain.
//!
//! The model lives in one block of memory whose size the archive names; links
//! are offsets into it, as in the original on 64-bit machines. What the model
//! holds follows from the symbols decoded, not directly from the input, so
//! damaged data only decodes to other symbols or to an error. Bounds checks
//! stay on in every build mode, so a fault in that reasoning stops the program
//! instead of reaching other memory.

const std = @import("std");
const mem = std.mem;

pub const Error = error{ Corrupt, TooLarge, OutOfMemory };

const max_frequency = 124;
const unit = 12;
const state_size = 6;
const n_indexes = 4 + 4 + 4 + (128 + 3 - 4 - 2 * 4 - 3 * 4) / 4;
const int_bits = 7;
const period_bits = 7;
const bin_scale = 1 << (int_bits + period_bits);
const min_memory = 1 << 11;
const max_order = 64;

const exp_escape = [16]u8{ 25, 14, 9, 7, 5, 5, 4, 4, 4, 3, 3, 3, 2, 2, 2, 2 };
const init_bin_escape = [8]u16{ 0x3cdd, 0x1f3f, 0x59bf, 0x48f3, 0x64a1, 0x5abc, 0x6632, 0x6051 };

const index_to_units: [n_indexes]u8 = blk: {
    var out: [n_indexes]u8 = undefined;
    var k: u8 = 0;
    for (&out, 0..) |*units, i| {
        k += if (i >= 12) 4 else (i >> 2) + 1;
        units.* = k;
    }
    break :blk out;
};

const units_to_index: [128]u8 = blk: {
    var out: [128]u8 = undefined;
    var k: usize = 0;
    for (index_to_units, 0..) |units, i| {
        while (k < units) : (k += 1) out[k] = i;
    }
    break :blk out;
};

const ns_to_bs: [256]u8 = blk: {
    var out: [256]u8 = @splat(3 << 1);
    out[0] = 0;
    out[1] = 1 << 1;
    for (out[2..11]) |*x| x.* = 2 << 1;
    break :blk out;
};

const ns_to_index: [256]u8 = blk: {
    @setEvalBranchQuota(4000);
    var out: [256]u8 = undefined;
    for (0..3) |i| out[i] = i;
    var m: u32 = 3;
    var k: u32 = 1;
    for (3..256) |i| {
        out[i] = @intCast(m);
        k -= 1;
        if (k == 0) {
            m += 1;
            k = m - 2;
        }
    }
    break :blk out;
};

/// An escape estimator.
const See = struct { summ: u16 = 0, shift: u4 = 0, count: u8 = 0 };

const Model = struct {
    /// The block: raw text growing up, then lists of states and contexts.
    m: []u8,
    min_context: u32 = 0,
    max_context: u32 = 0,
    found: u32 = 0,
    order_fall: u32 = 0,
    init_escape: u32 = 0,
    previous_success: u32 = 0,
    max_order: u32 = 0,
    high_bits: u32 = 0,
    run_length: i32 = 0,
    init_run_length: i32 = 0,
    size: u32,
    glue_count: u32 = 0,
    align_offset: u32,
    low: u32 = 0,
    high: u32 = 0,
    text: u32 = 0,
    units_start: u32 = 0,
    free: [n_indexes]u32 = @splat(0),
    dummy: See = .{},
    see: [25][16]See = undefined,
    bin: [128][64]u16 = undefined,

    // The coder.
    input: []const u8,
    at: usize = 0,
    range: u32 = 0xffff_ffff,
    code: u32 = 0,

    // ------------------------------------------------------------ memory

    // A context is a count of symbols (u16), then either the sum of their
    // frequencies (u16) and where their states are (u32), or one state; then
    // the shorter context (u32). A state is a symbol, a frequency and the
    // context that follows (u32).

    fn get16(p: *const Model, at: u32) u16 {
        @setRuntimeSafety(true);
        return mem.readInt(u16, p.m[at..][0..2], .little);
    }
    fn set16(p: *Model, at: u32, v: u32) void {
        @setRuntimeSafety(true);
        mem.writeInt(u16, p.m[at..][0..2], @truncate(v), .little);
    }
    fn get32(p: *const Model, at: u32) u32 {
        @setRuntimeSafety(true);
        return mem.readInt(u32, p.m[at..][0..4], .little);
    }
    fn set32(p: *Model, at: u32, v: u32) void {
        @setRuntimeSafety(true);
        mem.writeInt(u32, p.m[at..][0..4], v, .little);
    }

    fn numStats(p: *const Model, c: u32) u32 {
        @setRuntimeSafety(true);
        return p.get16(c);
    }
    fn summFreq(p: *const Model, c: u32) u32 {
        @setRuntimeSafety(true);
        return p.get16(c + 2);
    }
    fn stats(p: *const Model, c: u32) u32 {
        @setRuntimeSafety(true);
        return p.get32(c + 4);
    }
    fn suffix(p: *const Model, c: u32) u32 {
        @setRuntimeSafety(true);
        return p.get32(c + 8);
    }
    fn symbol(p: *const Model, s: u32) u8 {
        @setRuntimeSafety(true);
        return p.m[s];
    }
    fn freq(p: *const Model, s: u32) u32 {
        @setRuntimeSafety(true);
        return p.m[s + 1];
    }
    fn setFreq(p: *Model, s: u32, v: u32) void {
        @setRuntimeSafety(true);
        p.m[s + 1] = @truncate(v);
    }
    fn successor(p: *const Model, s: u32) u32 {
        @setRuntimeSafety(true);
        return p.get32(s + 2);
    }
    fn setSuccessor(p: *Model, s: u32, v: u32) void {
        @setRuntimeSafety(true);
        p.set32(s + 2, v);
    }
    fn copyState(p: *Model, to: u32, from: u32) void {
        @setRuntimeSafety(true);
        const s = p.m[from..][0..state_size].*;
        p.m[to..][0..state_size].* = s;
    }
    fn swapStates(p: *Model, a: u32, b: u32) void {
        @setRuntimeSafety(true);
        const s = p.m[a..][0..state_size].*;
        p.copyState(a, b);
        p.m[b..][0..state_size].* = s;
    }
    fn find(p: *const Model, first: u32, sym: u8) u32 {
        @setRuntimeSafety(true);
        var s = first;
        while (p.symbol(s) != sym) s += state_size;
        return s;
    }

    fn insertNode(p: *Model, node: u32, index: usize) void {
        @setRuntimeSafety(true);
        p.set32(node, p.free[index]);
        p.free[index] = node;
    }

    fn removeNode(p: *Model, index: usize) u32 {
        @setRuntimeSafety(true);
        const node = p.free[index];
        p.free[index] = p.get32(node);
        return node;
    }

    fn splitBlock(p: *Model, ptr: u32, old: usize, new: usize) void {
        @setRuntimeSafety(true);
        const nu: u32 = index_to_units[old] - index_to_units[new];
        const rest = ptr + @as(u32, index_to_units[new]) * unit;
        var i: usize = units_to_index[nu - 1];
        if (index_to_units[i] != nu) {
            i -= 1;
            const k: u32 = index_to_units[i];
            p.insertNode(rest + k * unit, nu - k - 1);
        }
        p.insertNode(rest, i);
    }

    /// Joins neighbouring free blocks. A free block is marked by a stamp of 0
    /// where a context has its count and a state its symbol and frequency.
    fn glue(p: *Model) void {
        @setRuntimeSafety(true);
        p.glue_count = 255;
        // A guard at the end of the free space.
        if (p.low != p.high) p.set16(p.low, 1);

        // Every free block, in one list: stamp, units (u16), next (u32).
        var n: u32 = 0;
        for (0..n_indexes) |i| {
            var next = p.free[i];
            p.free[i] = 0;
            while (next != 0) {
                const node = next;
                next = p.get32(node);
                p.set16(node, 0);
                p.set16(node + 2, index_to_units[i]);
                p.set32(node + 4, n);
                n = node;
            }
        }

        var head = n;
        // Where the link to the current node is: 0 for `head`.
        var previous: u32 = 0;
        while (n != 0) {
            const node = n;
            var nu: u32 = p.get16(node + 2);
            n = p.get32(node + 4);
            if (nu == 0) {
                if (previous == 0) head = n else p.set32(previous, n);
                continue;
            }
            previous = node + 4;
            while (true) {
                const next = node + nu * unit;
                if (next + unit > p.m.len) break;
                nu += p.get16(next + 2);
                if (p.get16(next) != 0 or nu >= 0x10000) break;
                p.set16(node + 2, nu);
                p.set16(next + 2, 0);
            }
        }

        n = head;
        while (n != 0) {
            var node = n;
            var nu: u32 = p.get16(node + 2);
            n = p.get32(node + 4);
            if (nu == 0) continue;
            while (nu > 128) : ({
                nu -= 128;
                node += 128 * unit;
            }) p.insertNode(node, n_indexes - 1);
            var i: usize = units_to_index[nu - 1];
            if (index_to_units[i] != nu) {
                i -= 1;
                const k: u32 = index_to_units[i];
                p.insertNode(node + k * unit, nu - k - 1);
            }
            p.insertNode(node, i);
        }
    }

    fn allocUnitsRare(p: *Model, index: usize) ?u32 {
        @setRuntimeSafety(true);
        if (p.glue_count == 0) {
            p.glue();
            if (p.free[index] != 0) return p.removeNode(index);
        }
        var i = index;
        while (true) {
            i += 1;
            if (i == n_indexes) {
                const bytes: u32 = @as(u32, index_to_units[index]) * unit;
                p.glue_count -%= 1;
                if (p.units_start - p.text <= bytes) return null;
                p.units_start -= bytes;
                return p.units_start;
            }
            if (p.free[i] != 0) break;
        }
        const found = p.removeNode(i);
        p.splitBlock(found, i, index);
        return found;
    }

    fn allocUnits(p: *Model, index: usize) ?u32 {
        @setRuntimeSafety(true);
        if (p.free[index] != 0) return p.removeNode(index);
        const bytes: u32 = @as(u32, index_to_units[index]) * unit;
        if (p.high - p.low >= bytes) {
            p.low += bytes;
            return p.low - bytes;
        }
        return p.allocUnitsRare(index);
    }

    // ------------------------------------------------------------- model

    fn restart(p: *Model) void {
        @setRuntimeSafety(true);
        p.free = @splat(0);
        p.text = p.align_offset;
        p.high = p.text + p.size;
        p.units_start = p.high - p.size / 8 / unit * 7 * unit;
        p.low = p.units_start;
        p.glue_count = 0;

        p.order_fall = p.max_order;
        p.init_run_length = -@as(i32, @intCast(@min(p.max_order, 12))) - 1;
        p.run_length = p.init_run_length;
        p.previous_success = 0;

        p.high -= unit;
        const root = p.high;
        var s = p.low;
        p.low += 256 / 2 * unit;
        p.max_context = root;
        p.min_context = root;
        p.found = s;
        p.set16(root, 256);
        p.set16(root + 2, 256 + 1);
        p.set32(root + 4, s);
        p.set32(root + 8, 0);
        for (0..256) |i| {
            p.m[s] = @intCast(i);
            p.m[s + 1] = 1;
            p.setSuccessor(s, 0);
            s += state_size;
        }

        for (&p.bin, 0..) |*row, i| for (0..8) |k| {
            const value: u16 = @intCast(bin_scale - init_bin_escape[k] / (i + 2));
            var m: usize = 0;
            while (m < 64) : (m += 8) row[k + m] = value;
        };
        for (&p.see, 0..) |*row, i| for (row) |*s2| {
            s2.* = .{ .summ = @intCast((5 * i + 10) << (period_bits - 4)), .shift = period_bits - 4, .count = 4 };
        };
        p.dummy = .{ .summ = 0, .shift = period_bits, .count = 64 };
    }

    /// Makes the contexts that were so far only places in the raw text.
    fn createSuccessors(p: *Model) ?u32 {
        @setRuntimeSafety(true);
        var c = p.min_context;
        var up: u32 = p.successor(p.found);
        var ps: [max_order + 1]u32 = undefined;
        var n: usize = 0;
        if (p.order_fall != 0) {
            ps[n] = p.found;
            n += 1;
        }
        const found_symbol = p.symbol(p.found);
        while (p.suffix(c) != 0) {
            c = p.suffix(c);
            const s = if (p.numStats(c) != 1) p.find(p.stats(c), found_symbol) else c + 2;
            const next = p.successor(s);
            if (next != up) {
                c = next;
                if (n == 0) return c;
                break;
            }
            ps[n] = s;
            n += 1;
        }

        const new_symbol = p.m[up];
        up += 1;
        var new_freq: u32 = undefined;
        if (p.numStats(c) == 1) {
            new_freq = p.freq(c + 2);
        } else {
            const s = p.find(p.stats(c), new_symbol);
            const cf = p.freq(s) -% 1;
            const s0 = p.summFreq(c) -% p.numStats(c) -% cf;
            new_freq = 1 +% if (2 *% cf <= s0)
                @intFromBool(5 *% cf > s0)
            else
                (2 *% cf +% s0 -% 1) / @max(2 *% s0, 1) + 1;
        }

        while (true) {
            var c1: u32 = undefined;
            if (p.high != p.low) {
                p.high -= unit;
                c1 = p.high;
            } else if (p.free[0] != 0) {
                c1 = p.removeNode(0);
            } else c1 = p.allocUnitsRare(0) orelse return null;
            p.set16(c1, 1);
            p.m[c1 + 2] = new_symbol;
            p.m[c1 + 3] = @truncate(new_freq);
            p.setSuccessor(c1 + 2, up);
            p.set32(c1 + 8, c);
            n -= 1;
            p.setSuccessor(ps[n], c1);
            c = c1;
            if (n == 0) return c;
        }
    }

    fn updateModel(p: *Model) void {
        @setRuntimeSafety(true);
        const found_symbol = p.symbol(p.found);
        if (p.freq(p.found) < max_frequency / 4 and p.suffix(p.min_context) != 0) {
            // The frequencies of the shorter context.
            const c = p.suffix(p.min_context);
            if (p.numStats(c) == 1) {
                if (p.freq(c + 2) < 32) p.m[c + 3] += 1;
            } else {
                var s = p.stats(c);
                if (p.symbol(s) != found_symbol) {
                    s = p.find(s, found_symbol);
                    if (p.freq(s) >= p.freq(s - state_size)) {
                        p.swapStates(s, s - state_size);
                        s -= state_size;
                    }
                }
                if (p.freq(s) < max_frequency - 9) {
                    p.setFreq(s, p.freq(s) + 2);
                    p.set16(c + 2, p.summFreq(c) + 2);
                }
            }
        }

        if (p.order_fall == 0) {
            const c = p.createSuccessors() orelse return p.restart();
            p.min_context = c;
            p.max_context = c;
            p.setSuccessor(p.found, c);
            return;
        }

        p.m[p.text] = found_symbol;
        p.text += 1;
        if (p.text >= p.units_start) return p.restart();
        var max_successor = p.text;
        var min_successor = p.successor(p.found);
        if (min_successor != 0) {
            if (min_successor <= max_successor) {
                min_successor = p.createSuccessors() orelse return p.restart();
            }
            p.order_fall -= 1;
            if (p.order_fall == 0) {
                max_successor = min_successor;
                p.text -= @intFromBool(p.max_context != p.min_context);
            }
        } else {
            p.setSuccessor(p.found, max_successor);
            min_successor = p.min_context;
        }

        const mc = p.min_context;
        var c = p.max_context;
        p.min_context = min_successor;
        p.max_context = min_successor;
        if (c == mc) return;

        const ns = p.numStats(mc);
        // The escape frequency alone.
        const s0 = p.summFreq(mc) -% ns -% (p.freq(p.found) - 1);

        while (c != mc) : (c = p.suffix(c)) {
            const ns1 = p.numStats(c);
            var sum: u32 = undefined;
            if (ns1 != 1) {
                if (ns1 & 1 == 0) {
                    // One unit more.
                    const old = ns1 >> 1;
                    const i = units_to_index[old - 1];
                    if (i != units_to_index[old]) {
                        const ptr = p.allocUnits(i + 1) orelse return p.restart();
                        const from = p.stats(c);
                        @memcpy(p.m[ptr..][0 .. old * unit], p.m[from..][0 .. old * unit]);
                        p.insertNode(from, i);
                        p.set32(c + 4, ptr);
                    }
                }
                sum = p.summFreq(c);
                sum +%= @as(u32, @intFromBool(2 * ns1 < ns)) +
                    2 * (@as(u32, @intFromBool(4 * ns1 <= ns)) & @intFromBool(sum <= 8 * ns1));
            } else {
                const s = p.allocUnits(0) orelse return p.restart();
                var f = p.freq(c + 2);
                p.m[s] = p.m[c + 2];
                p.setSuccessor(s, p.get32(c + 4));
                p.set32(c + 4, s);
                if (f < max_frequency / 4 - 1) f <<= 1 else f = max_frequency - 4;
                p.setFreq(s, f);
                sum = f + p.init_escape + @intFromBool(ns > 3);
            }
            const s = p.stats(c) + ns1 * state_size;
            var cf: u32 = 2 *% (sum +% 6) *% p.freq(p.found);
            const sf = s0 +% sum;
            p.m[s] = found_symbol;
            p.set16(c, ns1 + 1);
            p.setSuccessor(s, max_successor);
            if (cf < 6 *% sf) {
                cf = 1 + @as(u32, @intFromBool(cf > sf)) + @intFromBool(cf >= 4 *% sf);
                sum +%= 3;
            } else {
                cf = 4 + @as(u32, @intFromBool(cf >= 9 *% sf)) + @intFromBool(cf >= 12 *% sf) + @intFromBool(cf >= 15 *% sf);
                sum +%= cf;
            }
            p.set16(c + 2, sum);
            p.setFreq(s, cf);
        }
    }

    /// Halves the frequencies of the context in use, keeping them sorted.
    fn rescale(p: *Model) void {
        @setRuntimeSafety(true);
        const mc = p.min_context;
        const first = p.stats(mc);
        var s = p.found;
        if (s != first) {
            const held = p.m[s..][0..state_size].*;
            while (s != first) : (s -= state_size) p.copyState(s, s - state_size);
            p.m[s..][0..state_size].* = held;
        }
        var sum_freq = p.freq(s);
        var escape = p.summFreq(mc) -% sum_freq;
        const adder: u32 = @intFromBool(p.order_fall != 0);
        sum_freq = (sum_freq + 4 + adder) >> 1;
        var i = p.numStats(mc) - 1;
        p.setFreq(s, sum_freq);

        while (i != 0) : (i -= 1) {
            s += state_size;
            var f = p.freq(s);
            escape -%= f;
            f = (f + adder) >> 1;
            sum_freq += f;
            p.setFreq(s, f);
            if (f > p.freq(s - state_size)) {
                const held = p.m[s..][0..state_size].*;
                var s1 = s;
                while (true) {
                    p.copyState(s1, s1 - state_size);
                    s1 -= state_size;
                    if (s1 == first or f <= p.freq(s1 - state_size)) break;
                }
                p.m[s1..][0..state_size].* = held;
            }
        }

        if (p.freq(s) == 0) {
            // Forget the symbols that fell to nothing.
            var gone: u32 = 0;
            while (true) {
                gone += 1;
                s -= state_size;
                if (p.freq(s) != 0) break;
            }
            escape +%= gone;
            const count = p.numStats(mc);
            const left = count - gone;
            p.set16(mc, left);
            const n0 = (count + 1) >> 1;
            if (left == 1) {
                var f = p.freq(first);
                while (true) {
                    escape >>= 1;
                    f = (f + 1) >> 1;
                    if (escape <= 1) break;
                }
                p.copyState(mc + 2, first);
                p.setFreq(mc + 2, f);
                p.found = mc + 2;
                p.insertNode(first, units_to_index[n0 - 1]);
                return;
            }
            const n1 = (left + 1) >> 1;
            if (n0 != n1) {
                const from_index = units_to_index[n0 - 1];
                const to_index = units_to_index[n1 - 1];
                if (from_index != to_index) {
                    if (p.free[to_index] != 0) {
                        const ptr = p.removeNode(to_index);
                        p.set32(mc + 4, ptr);
                        @memcpy(p.m[ptr..][0 .. n1 * unit], p.m[first..][0 .. n1 * unit]);
                        p.insertNode(first, from_index);
                    } else p.splitBlock(first, from_index, to_index);
                }
            }
        }
        p.set16(mc + 2, sum_freq +% escape -% (escape >> 1));
        p.found = p.stats(mc);
    }

    fn makeEscapeFreq(p: *Model, masked: u32, escape: *u32) *See {
        @setRuntimeSafety(true);
        const mc = p.min_context;
        const count = p.numStats(mc);
        if (count == 256) {
            escape.* = 1;
            return &p.dummy;
        }
        const rest = count - masked;
        const column = @as(u32, @intFromBool(rest < p.numStats(p.suffix(mc)) -% count)) +
            2 * @as(u32, @intFromBool(p.summFreq(mc) < 11 * count)) +
            4 * @as(u32, @intFromBool(masked > rest)) +
            p.high_bits;
        const see = &p.see[ns_to_index[rest - 1]][column];
        const r = see.summ >> see.shift;
        see.summ -%= r;
        escape.* = @as(u32, r) + @intFromBool(r == 0);
        return see;
    }

    fn nextContext(p: *Model) void {
        @setRuntimeSafety(true);
        const c = p.successor(p.found);
        if (p.order_fall == 0 and c > p.text) {
            p.min_context = c;
            p.max_context = c;
        } else p.updateModel();
    }

    fn update1(p: *Model) void {
        @setRuntimeSafety(true);
        var s = p.found;
        const f = p.freq(s) + 4;
        p.set16(p.min_context + 2, p.summFreq(p.min_context) + 4);
        p.setFreq(s, f);
        if (f > p.freq(s - state_size)) {
            p.swapStates(s, s - state_size);
            s -= state_size;
            p.found = s;
            if (f > max_frequency) p.rescale();
        }
        p.nextContext();
    }

    fn update10(p: *Model) void {
        @setRuntimeSafety(true);
        const s = p.found;
        const mc = p.min_context;
        var f = p.freq(s);
        const sum = p.summFreq(mc);
        p.previous_success = @intFromBool(2 * f > sum);
        p.run_length +%= @intCast(p.previous_success);
        p.set16(mc + 2, sum + 4);
        f += 4;
        p.setFreq(s, f);
        if (f > max_frequency) p.rescale();
        p.nextContext();
    }

    fn update2(p: *Model) void {
        @setRuntimeSafety(true);
        const f = p.freq(p.found) + 4;
        p.run_length = p.init_run_length;
        p.set16(p.min_context + 2, p.summFreq(p.min_context) + 4);
        p.setFreq(p.found, f);
        if (f > max_frequency) p.rescale();
        p.updateModel();
    }

    // ------------------------------------------------------------- coder

    fn nextByte(p: *Model) Error!u8 {
        @setRuntimeSafety(true);
        if (p.at >= p.input.len) return error.Corrupt;
        p.at += 1;
        return p.input[p.at - 1];
    }

    fn normalize(p: *Model) Error!void {
        @setRuntimeSafety(true);
        for (0..2) |_| {
            if (p.range >= 1 << 24) return;
            p.code = (p.code << 8) | try p.nextByte();
            p.range <<= 8;
        }
    }

    fn threshold(p: *Model, total: u32) Error!u32 {
        @setRuntimeSafety(true);
        if (total == 0) return error.Corrupt;
        p.range /= total;
        if (p.range == 0) return error.Corrupt;
        return p.code / p.range;
    }

    fn decode(p: *Model, start: u32, size: u32) void {
        @setRuntimeSafety(true);
        p.code -%= start *% p.range;
        p.range *%= size;
    }

    fn highBits(sym: u8, bits: u5) u32 {
        @setRuntimeSafety(true);
        return ((@as(u32, sym) + 0xc0) >> (8 - bits)) & (@as(u32, 1) << bits);
    }

    /// The next byte of the data. The end mark is an error: the length of a 7z
    /// file is known.
    fn decodeSymbol(p: *Model) Error!u8 {
        @setRuntimeSafety(true);
        // 0xffffffff for a symbol still possible, 0 for one already refused.
        var mask: [256]u32 = undefined;
        const mc = p.min_context;
        if (p.numStats(mc) != 1) {
            var s = p.stats(mc);
            const sum = p.summFreq(mc);
            var count = try p.threshold(sum);
            const high = count;
            if (count < p.freq(s)) {
                p.decode(0, p.freq(s));
                try p.normalize();
                p.found = s;
                const sym = p.symbol(s);
                p.update10();
                return sym;
            }
            count -= p.freq(s);
            p.previous_success = 0;
            var below = p.freq(s);
            for (1..p.numStats(mc)) |_| {
                s += state_size;
                const f = p.freq(s);
                if (count < f) {
                    p.decode(below, f);
                    try p.normalize();
                    p.found = s;
                    const sym = p.symbol(s);
                    p.update1();
                    return sym;
                }
                count -= f;
                below += f;
            }
            if (high >= sum or below >= sum) return error.Corrupt;
            p.decode(below, sum - below);
            p.high_bits = highBits(p.symbol(p.found), 3);
            mask = @splat(0xffff_ffff);
            var s2 = p.stats(mc);
            for (0..p.numStats(mc)) |_| {
                mask[p.symbol(s2)] = 0;
                s2 += state_size;
            }
        } else {
            const s = mc + 2;
            p.high_bits = highBits(p.symbol(p.found), 3);
            const column = p.previous_success +
                @as(u32, @intCast((p.run_length >> 26) & 0x20)) +
                ns_to_bs[p.numStats(p.suffix(mc)) - 1] +
                highBits(p.symbol(s), 4) + p.high_bits;
            const prob = &p.bin[p.freq(s) - 1][column];
            var pr: u32 = prob.*;
            const size0 = (p.range >> 14) * pr;
            pr -= (pr + (1 << (period_bits - 2))) >> period_bits;
            if (p.code < size0) {
                prob.* = @intCast(pr + (1 << int_bits));
                p.range = size0;
                try p.normalize();
                const f = p.freq(s);
                const c = p.successor(s);
                const sym = p.symbol(s);
                p.found = s;
                p.previous_success = 1;
                p.run_length +%= 1;
                p.setFreq(s, f + @intFromBool(f < 128));
                if (p.order_fall == 0 and c > p.text) {
                    p.min_context = c;
                    p.max_context = c;
                } else p.updateModel();
                return sym;
            }
            prob.* = @intCast(pr);
            p.init_escape = exp_escape[pr >> 10];
            p.code -= size0;
            p.range -%= size0;
            mask = @splat(0xffff_ffff);
            mask[p.symbol(s)] = 0;
            p.previous_success = 0;
        }

        while (true) {
            try p.normalize();
            var c = p.min_context;
            const masked = p.numStats(c);
            while (true) {
                p.order_fall +%= 1;
                if (p.suffix(c) == 0) return error.Corrupt;
                c = p.suffix(c);
                if (p.numStats(c) != masked) break;
            }
            const first = p.stats(c);
            const count_all = p.numStats(c);
            var high: u32 = 0;
            var s = first;
            for (0..count_all) |_| {
                high += p.freq(s) & mask[p.symbol(s)];
                s += state_size;
            }
            p.min_context = c;

            var total: u32 = 0;
            const see = p.makeEscapeFreq(masked, &total);
            total +%= high;
            var count = try p.threshold(total);
            if (count < high) {
                s = first;
                const target = count;
                while (true) : (s += state_size) {
                    const f = p.freq(s) & mask[p.symbol(s)];
                    if (count < f) break;
                    count -= f;
                }
                p.decode(target - count, p.freq(s));
                try p.normalize();
                if (see.shift < period_bits) {
                    see.count -%= 1;
                    if (see.count == 0) {
                        see.summ <<= 1;
                        see.count = @as(u8, 3) << @intCast(see.shift);
                        see.shift += 1;
                    }
                }
                p.found = s;
                const sym = p.symbol(s);
                p.update2();
                return sym;
            }
            if (count >= total) return error.Corrupt;
            p.decode(high, total - high);
            see.summ +%= @truncate(total);
            s = first;
            for (0..count_all) |_| {
                mask[p.symbol(s)] = 0;
                s += state_size;
            }
        }
    }
};

/// Decompresses `total` bytes. `props` is the coder property of the archive:
/// the order and the size of the model's memory, which may not exceed
/// `max_memory`. `sink` has `write(bytes)` and `full()`, as `lzma.Sink` does.
pub fn decompress(gpa: mem.Allocator, props: []const u8, input: []const u8, total: u64, max_memory: u64, sink: anytype) Error!void {
    @setRuntimeSafety(true);
    if (props.len < 5) return error.Corrupt;
    const order = props[0];
    const size = mem.readInt(u32, props[1..5], .little);
    if (order < 2 or order > max_order or size < min_memory or size > 0xffff_ffff - 12 * 3) return error.Corrupt;
    if (size > max_memory) return error.TooLarge;
    if (input.len < 5 or input[0] != 0) return error.Corrupt;

    // So that the units at the end of the block are aligned.
    const offset = (4 -% size) & 3;
    const model = try gpa.create(Model);
    defer gpa.destroy(model);
    const memory = try gpa.alloc(u8, @as(usize, offset) + size);
    defer gpa.free(memory);
    @memset(memory, 0);
    model.* = .{ .m = memory, .size = size, .align_offset = offset, .input = input };
    model.max_order = order;
    model.code = mem.readInt(u32, input[1..5], .big);
    model.at = 5;
    if (model.code == 0xffff_ffff) return error.Corrupt;
    model.restart();

    var buffer: [4096]u8 = undefined;
    var filled: usize = 0;
    var produced: u64 = 0;
    while (produced < total and !sink.full()) {
        buffer[filled] = try model.decodeSymbol();
        filled += 1;
        produced += 1;
        if (filled == buffer.len or produced == total) {
            sink.write(buffer[0..filled]);
            filled = 0;
        }
    }
}

const testing = std.testing;
const Sink = @import("lzma.zig").Sink;

test "PPMd: damaged and random data never crash" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(5);
    const random = prng.random();
    var input: [300]u8 = undefined;
    var out: [3000]u8 = undefined;
    for (0..1500) |_| {
        random.bytes(&input);
        input[0] = 0;
        // Small memory, so that the model restarts and glues often.
        var props = [5]u8{ 2 + random.uintAtMost(u8, 62), 0, 0, 0, 0 };
        mem.writeInt(u32, props[1..5], 2048 + random.uintAtMost(u32, 8192), .little);
        var sink: Sink = .{ .out = &out, .skip = 0 };
        decompress(gpa, &props, input[0..random.uintAtMost(usize, input.len)], out.len, 1 << 20, &sink) catch |err| switch (err) {
            error.Corrupt, error.TooLarge => {},
            error.OutOfMemory => return err,
        };
    }
}

test "PPMd: memory beyond the limit is refused" {
    var out: [1]u8 = undefined;
    var sink: Sink = .{ .out = &out, .skip = 0 };
    try testing.expectError(error.TooLarge, decompress(testing.allocator, &.{ 6, 0, 0, 0, 1 }, &.{ 0, 0, 0, 0, 0 }, 1, 1 << 20, &sink));
}
