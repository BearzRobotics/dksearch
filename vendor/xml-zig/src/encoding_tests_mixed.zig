// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Tests that use whichever of the encodings the build has (compiled only when it has some).

const std = @import("std");
const xml = @import("root.zig");
const encodings = @import("encodings.zig");
const t = @import("tests.zig");
const core = @import("encoding_tests.zig");
const testing = std.testing;
const Io = std.Io;
const Rand = std.Random;
const declaration = core.declaration;
const failure = core.failure;

/// The labels this build can read among the ones the random documents use.
fn mixedLabels() []const []const u8 {
    var l: []const []const u8 = &.{};
    if (encodings.japanese_enabled) l = l ++ &[_][]const u8{ "Shift_JIS", "EUC-JP" };
    if (encodings.single_byte_enabled) l = l ++ &[_][]const u8{ "koi8-r", "windows-1253", "ISO-8859-3", "windows-1255", "macintosh" };
    return l;
}

test "the reader survives any failed allocation in the new encodings, without leaking" {
    if (comptime encodings.japanese_enabled) for ([_][]const u8{ core.sjis_doc, core.eucjp_doc }) |src|
        try testing.checkAllAllocationFailures(testing.allocator, t.drainTwice, .{src});
    if (comptime encodings.single_byte_enabled)
        try testing.checkAllAllocationFailures(testing.allocator, t.drainTwice, .{"<?xml version='1.0' encoding='koi8-r'?><a b='\xC1'>\xC2<!--\xC3--></a>"});
}

test "random and damaged documents in the new encodings never crash and fail the same way when read in pieces" {
    var prng = Rand.DefaultPrng.init(0x5EED_0003);
    const rand = prng.random();
    const labels = comptime mixedLabels();
    var accepted: usize = 0;
    var refused: usize = 0;
    var doc: [200]u8 = undefined;
    for (0..4000) |i| {
        var buf: [64]u8 = undefined;
        const decl = declaration(&buf, labels[i % labels.len]);
        @memcpy(doc[0..decl.len], decl);
        var n = decl.len;
        @memcpy(doc[n..][0..3], "<a>");
        n += 3;
        // Mostly high bytes, so lead and trail bytes meet; a few ASCII ones, tag characters among them.
        const len = rand.uintLessThan(usize, 40);
        for (0..len) |_| {
            doc[n] = if (rand.uintLessThan(u8, 8) == 0) "<>&\r\n a"[rand.uintLessThan(usize, 7)] else rand.int(u8) | 0x80;
            n += 1;
        }
        @memcpy(doc[n..][0..4], "</a>");
        n += 4;
        const src = doc[0..n];
        const whole = try failure(src, .{});
        if (whole == null) accepted += 1 else refused += 1;
        // The same bytes through a source that hands out one or three at a time, with and without a buffer.
        for ([_]usize{ 1, 3 }) |chunk| {
            var small: [4]u8 = undefined;
            var tr = t.Trickle.init(if (chunk == 1) &.{} else &small, src, chunk, null);
            var diag: xml.Diagnostic = .{};
            var rd = xml.Reader.init(testing.allocator, &tr.interface, .{}, &diag);
            defer rd.deinit();
            const err: ?xml.Error = while (true) {
                const ev = rd.next() catch |e| break e;
                if (ev == .end_of_document) break null;
            };
            const whole_err: ?xml.Error = if (whole) |w| w.err else null;
            try testing.expectEqual(whole_err, err);
            if (whole) |w| {
                try testing.expectEqual(w.line, diag.line);
                try testing.expectEqual(w.column, diag.column);
            }
        }
    }
    // Neither all refused nor all accepted: the inputs reach both outcomes.
    try testing.expect(accepted > 200);
    try testing.expect(refused > 200);
}

test "a fault right after a line end is reported on the next line" {
    // The undefined byte is found while the reader looks ahead past the CR.
    if (comptime encodings.single_byte_enabled) {
        const got = (try failure("<?xml version='1.0' encoding='ISO-8859-3'?><a>\r\xA5</a>", .{})).?;
        try testing.expectEqual(error.InvalidCharacter, got.err);
        try testing.expectEqual(@as(u64, 2), got.line);
        try testing.expectEqual(@as(u64, 1), got.column);
    }
    if (comptime encodings.japanese_enabled) {
        const euc = (try failure("<?xml version='1.0' encoding='EUC-JP'?><a>\r\n\xA4\x41</a>", .{})).?;
        try testing.expectEqual(@as(u64, 2), euc.line);
        try testing.expectEqual(@as(u64, 1), euc.column);
    }
}
