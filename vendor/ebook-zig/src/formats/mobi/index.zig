// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! The `INDX` records of a Mobipocket file: an index of named entries, each
//! with numbered tags holding integers, plus `CNCX` records of strings. The
//! table of contents, and KF8's skeletons, fragments and guide, are all stored
//! this way.
//!
//! There is no specification. The layout follows what KindleUnpack and calibre
//! document and was checked against real files (docs/standards.md).

const std = @import("std");
const mem = std.mem;

const palmdb = @import("palmdb.zig");

pub const Error = error{ Corrupt, TooManyEntries, OutOfMemory };

/// Entries one index may hold.
pub const max_entries = 1 << 17;

/// Longer strings are cut: each entry that names one keeps a copy.
const max_string = 1024;

pub const Tag = struct { id: u8, values: []const u32 };

pub const Entry = struct {
    name: []const u8,
    tags: []const Tag,

    /// Value `n` of tag `id`, or null.
    pub fn get(e: Entry, id: u8, n: usize) ?u32 {
        for (e.tags) |t| if (t.id == id) return if (n < t.values.len) t.values[n] else null;
        return null;
    }
};

pub const Index = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const Entry,
    /// The `CNCX` records, borrowed from the file.
    strings: []const []const u8,

    pub fn deinit(i: *Index) void {
        i.arena.deinit();
        i.* = undefined;
    }

    /// The `CNCX` string at `offset`: record number in the high 16 bits.
    pub fn string(i: *const Index, offset: u32) ?[]const u8 {
        const record = offset >> 16;
        if (record >= i.strings.len) return null;
        var pos: usize = offset & 0xffff;
        const length = variable(i.strings[record], &pos) orelse return null;
        if (length > i.strings[record].len - pos) return null;
        var end: usize = @min(length, max_string);
        // Not in the middle of a UTF-8 sequence.
        while (end < length and end > 0 and i.strings[record][pos + end] & 0xc0 == 0x80) end -= 1;
        return i.strings[record][pos..][0..end];
    }
};

/// A big-endian base-128 number whose last byte has the high bit set.
fn variable(data: []const u8, pos: *usize) ?u32 {
    var value: u32 = 0;
    for (0..5) |_| {
        if (pos.* >= data.len) return null;
        const byte = data[pos.*];
        pos.* += 1;
        value = std.math.mul(u32, value, 128) catch return null;
        value += byte & 0x7f;
        if (byte & 0x80 != 0) return value;
    }
    return null;
}

fn be32(data: []const u8, offset: usize) Error!u32 {
    if (offset + 4 > data.len) return error.Corrupt;
    return mem.readInt(u32, data[offset..][0..4], .big);
}

const TagDef = struct { id: u8, per_entry: u8, mask: u8, end: u8 };

/// Reads the index whose first record is `first`.
pub fn read(gpa: mem.Allocator, db: *const palmdb.Database, first: usize) Error!Index {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    if (first >= db.recordCount()) return error.Corrupt;
    const main = db.record(first);
    if (!mem.startsWith(u8, main, "INDX")) return error.Corrupt;
    const header_length = try be32(main, 4);
    const data_records = try be32(main, 24);
    const string_records = try be32(main, 52);
    const after = db.recordCount() - first - 1;
    if (data_records > after or string_records > after - data_records) return error.Corrupt;

    // The tag table: which control bits announce which tags.
    if (header_length > main.len or !mem.startsWith(u8, main[header_length..], "TAGX")) return error.Corrupt;
    const tagx = main[header_length..];
    const tagx_length = try be32(tagx, 4);
    const control_bytes = try be32(tagx, 8);
    if (tagx_length < 12 or tagx_length > tagx.len or control_bytes > 8) return error.Corrupt;
    // Every entry walks them all. A tag id is a byte.
    if ((tagx_length - 12) / 4 > 256) return error.Corrupt;
    const defs = try a.alloc(TagDef, (tagx_length - 12) / 4);
    for (defs, 0..) |*d, i| {
        const t = tagx[12 + i * 4 ..][0..4];
        d.* = .{ .id = t[0], .per_entry = t[1], .mask = t[2], .end = t[3] };
    }

    const strings = try a.alloc([]const u8, string_records);
    for (strings, 0..) |*s, i| s.* = db.record(first + 1 + data_records + i);

    var entries: std.ArrayList(Entry) = .empty;
    for (0..data_records) |r| {
        const record = db.record(first + 1 + r);
        if (!mem.startsWith(u8, record, "INDX")) return error.Corrupt;
        const idxt = try be32(record, 20);
        const count = try be32(record, 24);
        if (idxt > record.len or !mem.startsWith(u8, record[idxt..], "IDXT")) return error.Corrupt;
        if (count > (record.len - idxt - 4) / 2) return error.Corrupt;
        if (count > max_entries - entries.items.len) return error.TooManyEntries;
        // Entries follow one another; an entry ends where the next starts, so
        // what is read from a record cannot exceed the record.
        const offsets = record[idxt + 4 ..];
        for (0..count) |n| {
            const start = mem.readInt(u16, offsets[n * 2 ..][0..2], .big);
            const end = if (n + 1 < count) mem.readInt(u16, offsets[(n + 1) * 2 ..][0..2], .big) else idxt;
            if (start >= end or end > idxt) return error.Corrupt;
            try entries.append(a, try readEntry(a, record[start..end], defs, control_bytes));
        }
    }
    return .{ .arena = arena, .entries = entries.items, .strings = strings };
}

/// `data` starts at the entry and may run past it.
fn readEntry(a: mem.Allocator, data: []const u8, defs: []const TagDef, control_bytes: u32) Error!Entry {
    if (data.len < 1) return error.Corrupt;
    const name_length = data[0];
    var pos: usize = 1 + @as(usize, name_length);
    if (pos + control_bytes > data.len) return error.Corrupt;
    const name = data[1..pos];
    const control = data[pos..][0..control_bytes];
    pos += control_bytes;

    // First which tags are present and how long, then their values in order.
    const Present = struct { id: u8, count: ?u32, bytes: u32 };
    var present: std.ArrayList(Present) = .empty;
    var byte: usize = 0;
    for (defs) |d| {
        if (d.end == 1) {
            byte += 1;
            continue;
        }
        if (byte >= control.len) return error.Corrupt;
        var value = control[byte] & d.mask;
        if (value == 0 or d.per_entry == 0) continue;
        if (value == d.mask and @popCount(d.mask) > 1) {
            // All bits set: the length in bytes of the values follows.
            const length = variable(data, &pos) orelse return error.Corrupt;
            try present.append(a, .{ .id = d.id, .count = null, .bytes = length });
        } else {
            value >>= @intCast(@ctz(d.mask));
            try present.append(a, .{ .id = d.id, .count = @as(u32, value) * d.per_entry, .bytes = 0 });
        }
    }

    const tags = try a.alloc(Tag, present.items.len);
    for (present.items, tags) |p, *tag| {
        var values: std.ArrayList(u32) = .empty;
        if (p.count) |count| {
            for (0..count) |_| try values.append(a, variable(data, &pos) orelse return error.Corrupt);
        } else {
            const end = pos + @as(usize, p.bytes);
            if (end > data.len) return error.Corrupt;
            while (pos < end) try values.append(a, variable(data[0..end], &pos) orelse return error.Corrupt);
        }
        tag.* = .{ .id = p.id, .values = values.items };
    }
    return .{ .name = name, .tags = tags };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// Builds the records of an index for tests: every entry carries every tag of
/// `ids`, with the given values.
pub const TestIndex = struct {
    pub const Row = struct { name: []const u8, values: []const []const u32 };

    pub fn records(a: mem.Allocator, ids: []const u8, rows: []const Row, strings: []const []const u8) ![]const []const u8 {
        var main: std.ArrayList(u8) = .empty;
        try main.appendSlice(a, "INDX");
        const header = [_]u32{ 192, 0, 0, 0, 0, 1, 65001, 0, @intCast(rows.len), 0, 0, 0, if (strings.len == 0) 0 else 1 };
        for (header) |v| try putInt(a, &main, v);
        try main.appendNTimes(a, 0, 192 - main.items.len);
        try main.appendSlice(a, "TAGX");
        try putInt(a, &main, @intCast(12 + (ids.len + 1) * 4));
        try putInt(a, &main, 1);
        for (ids, 0..) |id, i| try main.appendSlice(a, &.{ id, 1, @as(u8, 3) << @intCast(i * 2), 0 });
        try main.appendSlice(a, &.{ 0, 0, 0, 1 });

        var data: std.ArrayList(u8) = .empty;
        try data.appendSlice(a, "INDX");
        try data.appendNTimes(a, 0, 28);
        var offsets: std.ArrayList(u16) = .empty;
        for (rows) |row| {
            try offsets.append(a, @intCast(data.items.len));
            try data.append(a, @intCast(row.name.len));
            try data.appendSlice(a, row.name);
            // All bits of a tag's mask: its length in bytes precedes it.
            var control: u8 = 0;
            for (row.values, 0..) |v, i| if (v.len != 0) {
                control |= @as(u8, 3) << @intCast(i * 2);
            };
            try data.append(a, control);
            for (row.values) |v| {
                if (v.len == 0) continue;
                var length: u32 = 0;
                for (v) |x| length += variableLength(x);
                try putVariable(a, &data, length);
            }
            for (row.values) |v| for (v) |x| try putVariable(a, &data, x);
        }
        mem.writeInt(u32, data.items[20..24], @intCast(data.items.len), .big);
        mem.writeInt(u32, data.items[24..28], @intCast(rows.len), .big);
        try data.appendSlice(a, "IDXT");
        for (offsets.items) |o| try data.appendSlice(a, &mem.toBytes(mem.nativeToBig(u16, o)));

        var out: std.ArrayList([]const u8) = .empty;
        try out.append(a, main.items);
        try out.append(a, data.items);
        if (strings.len != 0) {
            var cncx: std.ArrayList(u8) = .empty;
            for (strings) |s| {
                try putVariable(a, &cncx, @intCast(s.len));
                try cncx.appendSlice(a, s);
            }
            try out.append(a, cncx.items);
        }
        return out.items;
    }

    fn putInt(a: mem.Allocator, list: *std.ArrayList(u8), v: u32) !void {
        try list.appendSlice(a, &mem.toBytes(mem.nativeToBig(u32, v)));
    }

    fn variableLength(v: u32) u32 {
        var n: u32 = 1;
        var rest = v >> 7;
        while (rest != 0) : (rest >>= 7) n += 1;
        return n;
    }

    fn putVariable(a: mem.Allocator, list: *std.ArrayList(u8), v: u32) !void {
        var i = variableLength(v);
        while (i > 0) {
            i -= 1;
            const byte: u8 = @intCast((v >> @intCast(7 * i)) & 0x7f);
            try list.append(a, if (i == 0) byte | 0x80 else byte);
        }
    }
};

fn testRead(gpa: mem.Allocator, bytes: []const u8) !void {
    var db = try palmdb.Database.open(gpa, bytes, .{}, null);
    defer db.deinit();
    var index = try read(gpa, &db, 0);
    index.deinit();
}

test "entries, tags and strings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const records = try TestIndex.records(arena.allocator(), &.{ 1, 6 }, &.{
        .{ .name = "one", .values = &.{ &.{300}, &.{ 7, 100_000 } } },
        .{ .name = "two", .values = &.{ &.{}, &.{ 1, 2 } } },
    }, &.{ "Label", "Other" });
    const file = try palmdb.testDatabase(testing.allocator, "BOOKMOBI", records);
    defer testing.allocator.free(file);
    var db = try palmdb.Database.open(testing.allocator, file, .{}, null);
    defer db.deinit();
    var index = try read(testing.allocator, &db, 0);
    defer index.deinit();

    try testing.expectEqual(2, index.entries.len);
    try testing.expectEqualStrings("one", index.entries[0].name);
    try testing.expectEqual(300, index.entries[0].get(1, 0).?);
    try testing.expectEqual(100_000, index.entries[0].get(6, 1).?);
    try testing.expectEqual(null, index.entries[1].get(1, 0));
    try testing.expectEqualStrings("Label", index.string(0).?);
    try testing.expectEqualStrings("Other", index.string(6).?);
    try testing.expectEqual(null, index.string(1 << 16));
    try testing.expectError(error.Corrupt, read(testing.allocator, &db, 1));
    try testing.expectError(error.Corrupt, read(testing.allocator, &db, 99));
    try testing.checkAllAllocationFailures(testing.allocator, testRead, .{file});

    // Damage every byte in turn: errors, never a crash or leak.
    for (file[palmdb.header_len..]) |*byte| {
        const old = byte.*;
        defer byte.* = old;
        for ([_]u8{ 0, 0xff }) |bad| {
            byte.* = bad;
            testRead(testing.allocator, file) catch {};
        }
    }
}

test "damage to the strings changes the labels, not the entries; damage to the structure is an error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const records = try TestIndex.records(arena.allocator(), &.{ 1, 6 }, &.{
        .{ .name = "one", .values = &.{ &.{300}, &.{ 7, 100_000 } } },
        .{ .name = "two", .values = &.{ &.{}, &.{ 1, 2 } } },
    }, &.{ "Label", "Other" });
    const file = try palmdb.testDatabase(testing.allocator, "BOOKMOBI", records);
    defer testing.allocator.free(file);
    const strings_at = mem.indexOf(u8, file, "Label").? - 1;
    for (strings_at..file.len) |at| {
        const old = file[at];
        defer file[at] = old;
        for ([_]u8{ 0, 0xff, 'z' }) |bad| {
            file[at] = bad;
            var db = try palmdb.Database.open(testing.allocator, file, .{}, null);
            defer db.deinit();
            var index = try read(testing.allocator, &db, 0);
            defer index.deinit();
            try testing.expectEqual(2, index.entries.len);
            try testing.expectEqual(300, index.entries[0].get(1, 0).?);
            try testing.expectEqual(100_000, index.entries[0].get(6, 1).?);
            // Whatever a string reads as, it stays inside its record and is short.
            for ([_]u32{ 0, 6, 1, 3 }) |offset| if (index.string(offset)) |label| try testing.expect(label.len <= max_string);
        }
    }
    // The signature of a record, and a count that cannot be true, are refused.
    const magic = mem.indexOf(u8, file, "INDX").?;
    file[magic] = 'X';
    var db = try palmdb.Database.open(testing.allocator, file, .{}, null);
    defer db.deinit();
    try testing.expectError(error.Corrupt, read(testing.allocator, &db, 0));
    file[magic] = 'I';
    const data = mem.indexOfPos(u8, file, magic + 4, "INDX").?;
    mem.writeInt(u32, file[data + 24 ..][0..4], 0xffff, .big);
    try testing.expectError(error.Corrupt, read(testing.allocator, &db, 0));
}
