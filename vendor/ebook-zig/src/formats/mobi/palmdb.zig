// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! The Palm Database container (PDB) that MOBI and AZW3 files are stored in.
//!
//! Reference: the PDB layout is documented in Palm's "Palm File Format
//! Specification" (1.0, 2001). Third-party summary used to cross-check:
//! https://wiki.mobileread.com/wiki/PDB. The 78-byte header is followed by an
//! 8-byte entry per record; all integers are big-endian.
//!
//! Only the structure is checked here: every record offset lies inside the
//! file and offsets never decrease, so a record's bytes are `[offset, next
//! offset)` and cannot overlap another or run past the end.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("../../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("../../limits.zig").Limits;

pub const header_len = 78;
const record_entry_len = 8;

pub const Database = struct {
    gpa: mem.Allocator,
    bytes: []const u8,
    /// Database name, without the NUL padding.
    name: []const u8,
    type: [4]u8,
    creator: [4]u8,
    /// Start offset of each record, in order. The last record ends at the end
    /// of the file.
    offsets: []u32,

    pub fn open(gpa: mem.Allocator, bytes: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Database {
        if (bytes.len > limits.max_archive_bytes) return fail(diag, .limit_archive_bytes, null, error.LimitExceeded);
        if (bytes.len < header_len) return fail(diag, .mobi_not_palmdb, 0, error.InvalidPublication);
        const count = mem.readInt(u16, bytes[76..78], .big);
        if (count == 0) return fail(diag, .mobi_not_palmdb, 76, error.InvalidPublication);
        const table_end = @as(u64, header_len) + @as(u64, count) * record_entry_len;
        if (table_end > bytes.len) return fail(diag, .mobi_truncated, header_len, error.InvalidPublication);

        const offsets = try gpa.alloc(u32, count);
        errdefer gpa.free(offsets);
        var prev: u32 = 0;
        for (offsets, 0..) |*o, i| {
            const at = header_len + i * record_entry_len;
            o.* = mem.readInt(u32, bytes[at..][0..4], .big);
            if (o.* < table_end or o.* > bytes.len or o.* < prev) return fail(diag, .mobi_truncated, at, error.InvalidPublication);
            prev = o.*;
        }
        const name_field = bytes[0..32];
        const name_len = mem.indexOfScalar(u8, name_field, 0) orelse name_field.len;
        return .{
            .gpa = gpa,
            .bytes = bytes,
            .name = name_field[0..name_len],
            .type = bytes[60..64].*,
            .creator = bytes[64..68].*,
            .offsets = offsets,
        };
    }

    pub fn deinit(d: *Database) void {
        d.gpa.free(d.offsets);
        d.* = undefined;
    }

    pub fn recordCount(d: *const Database) usize {
        return d.offsets.len;
    }

    /// Bytes of record `i`; empty if `i` is out of range.
    pub fn record(d: *const Database, i: usize) []const u8 {
        if (i >= d.offsets.len) return "";
        const end: usize = if (i + 1 < d.offsets.len) d.offsets[i + 1] else d.bytes.len;
        return d.bytes[d.offsets[i]..end];
    }
};

fn fail(diag: ?*Diagnostic, code: diagnostics.Code, offset: ?u64, err: Error) Error {
    Diagnostic.report(diag, code, "", offset);
    return err;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// Builds a database from record contents. For tests of code above this.
pub fn testDatabase(gpa: mem.Allocator, type_creator: *const [8]u8, records: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendNTimes(gpa, 0, header_len);
    @memcpy(out.items[0..4], "test");
    @memcpy(out.items[60..68], type_creator);
    mem.writeInt(u16, out.items[76..78], @intCast(records.len), .big);
    var offset: u32 = @intCast(header_len + records.len * record_entry_len + 2);
    for (records) |r| {
        var e: [8]u8 = @splat(0);
        mem.writeInt(u32, e[0..4], offset, .big);
        try out.appendSlice(gpa, &e);
        offset += @intCast(r.len);
    }
    try out.appendNTimes(gpa, 0, 2);
    for (records) |r| try out.appendSlice(gpa, r);
    return out.toOwnedSlice(gpa);
}

test "records are sliced by offsets" {
    const file = try testDatabase(testing.allocator, "BOOKMOBI", &.{ "one", "", "three" });
    defer testing.allocator.free(file);
    var db = try Database.open(testing.allocator, file, .{}, null);
    defer db.deinit();
    try testing.expectEqualStrings("test", db.name);
    try testing.expectEqualStrings("BOOK", &db.type);
    try testing.expectEqual(@as(usize, 3), db.recordCount());
    try testing.expectEqualStrings("one", db.record(0));
    try testing.expectEqualStrings("", db.record(1));
    try testing.expectEqualStrings("three", db.record(2));
    try testing.expectEqualStrings("", db.record(99));
}

test "damaged tables are rejected" {
    var d: Diagnostic = .{};
    try testing.expectError(error.InvalidPublication, Database.open(testing.allocator, "", .{}, &d));
    try testing.expectEqual(diagnostics.Code.mobi_not_palmdb, d.code.?);
    var zero: [100]u8 = @splat(0);
    try testing.expectError(error.InvalidPublication, Database.open(testing.allocator, &zero, .{}, &d)); // no records

    const file = try testDatabase(testing.allocator, "BOOKMOBI", &.{ "one", "two" });
    defer testing.allocator.free(file);
    const work = try testing.allocator.dupe(u8, file);
    defer testing.allocator.free(work);
    // Record count larger than the table that fits.
    mem.writeInt(u16, work[76..78], 5000, .big);
    try testing.expectError(error.InvalidPublication, Database.open(testing.allocator, work, .{}, &d));
    try testing.expectEqual(diagnostics.Code.mobi_truncated, d.code.?);
    // Offset past the end, and offsets going backwards.
    @memcpy(work, file);
    mem.writeInt(u32, work[78..82], @intCast(file.len + 1), .big);
    try testing.expectError(error.InvalidPublication, Database.open(testing.allocator, work, .{}, null));
    @memcpy(work, file);
    mem.writeInt(u32, work[86..90], 90, .big);
    try testing.expectError(error.InvalidPublication, Database.open(testing.allocator, work, .{}, null));
    // Every prefix fails cleanly.
    for (0..file.len) |n| {
        if (Database.open(testing.allocator, file[0..n], .{}, null)) |ok| {
            var db = ok;
            db.deinit();
            // A prefix can still be valid only if all declared offsets fit.
            try testing.expect(n >= 90);
        } else |_| {}
    }
}
