// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Tar archives, for `.cbt` comics: the `ustar` and `pax` interchange formats
//! of POSIX.1 (the `pax` utility, "ustar Interchange Format" and "pax
//! Interchange Format"), the older header without a magic number, and GNU
//! tar's long names and base-256 sizes.
//!
//! Entries are the files as they lie in the archive. An archive compressed with
//! gzip, bzip2, XZ or Zstandard (`compressed.zig`) is unpacked whole when
//! opened, within `Limits.max_unpacked_tar`. Sparse files (GNU's old format and
//! the `GNU.sparse` records of pax) are left out: pictures have no holes. A
//! name that occurs again, as after `tar -r`, is the file as it was last
//! written, as extraction would leave it. Several threads may read at once.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("limits.zig").Limits;
const zip = @import("zip.zig");
const compressed = @import("compressed.zig");

const block = 512;

pub const Entry = struct {
    /// UTF-8 and a safe relative path. A name that is neither is replaced by
    /// `entry<number>` with the same extension.
    name: []const u8,
    data: []const u8,
};

/// An octal number, or GNU's base-256 form; null if it is neither.
fn number(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    if (text[0] == 0x80) {
        var value: u64 = 0;
        for (text[1..]) |b| value = std.math.add(u64, std.math.mul(u64, value, 256) catch return null, b) catch return null;
        return value;
    }
    const digits = mem.trim(u8, text, " \x00");
    var value: u64 = 0;
    for (digits) |c| {
        if (c < '0' or c > '7') return null;
        value = std.math.add(u64, std.math.mul(u64, value, 8) catch return null, c - '0') catch return null;
    }
    return value;
}

/// Whether the 512 bytes are a header whose checksum is right.
fn checks(header: *const [block]u8) bool {
    const wanted = number(header[148..156]) orelse return false;
    var sum: u64 = 0;
    for (header, 0..) |b, i| sum += if (i >= 148 and i < 156) ' ' else b;
    return sum == wanted;
}

/// Whether `bytes` begin like a tar archive.
pub fn isTar(bytes: []const u8) bool {
    return bytes.len >= block and bytes[0] != 0 and checks(bytes[0..block]);
}

fn field(bytes: []const u8) []const u8 {
    return bytes[0 .. mem.indexOfScalar(u8, bytes, 0) orelse bytes.len];
}

/// Whether `bytes` are a compressed file that begins like a tar archive. A
/// file that claims more than `Limits.max_unpacked_tar` bytes (an XZ stream,
/// which says so up front) is not looked into: it counts as one, and `open`
/// refuses it with the limit, as it does for the other compressions.
pub fn isCompressedTar(gpa: mem.Allocator, bytes: []const u8, limits: Limits) error{OutOfMemory}!bool {
    const how = compressed.kind(bytes) orelse return false;
    var first: [block]u8 = undefined;
    compressed.head(gpa, how, bytes, &first, limits.max_unpacked_tar) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge => return true,
        else => return false,
    };
    return isTar(&first);
}

const Extended = struct {
    path: ?[]const u8 = null,
    size: ?u64 = null,
    /// Any `GNU.sparse.*` record: the data is a map and the packed pieces of a
    /// file, not the file.
    sparse: bool = false,
};

/// The records of a `pax` extended header: "length key=value\n", where the
/// length counts the whole record.
fn extended(data: []const u8, into: *Extended) void {
    var rest = data;
    while (rest.len != 0) {
        const space = mem.indexOfScalar(u8, rest, ' ') orelse return;
        const length = std.fmt.parseInt(usize, rest[0..space], 10) catch return;
        if (length <= space + 1 or length > rest.len or rest[length - 1] != '\n') return;
        const record = rest[space + 1 .. length - 1];
        rest = rest[length..];
        const equals = mem.indexOfScalar(u8, record, '=') orelse continue;
        const value = record[equals + 1 ..];
        if (mem.startsWith(u8, record[0..equals], "GNU.sparse.")) into.sparse = true;
        if (mem.eql(u8, record[0..equals], "path")) into.path = value;
        if (mem.eql(u8, record[0..equals], "size")) into.size = std.fmt.parseInt(u64, value, 10) catch null;
    }
}

pub const Archive = struct {
    arena: std.heap.ArenaAllocator,
    limits: Limits,
    /// The regular files, in archive order. Their data lies in the archive, or
    /// in `unpacked`.
    entries: []const Entry,
    /// A compressed archive, unpacked; allocated with `arena`'s allocator.
    unpacked: ?[]u8 = null,
    /// Why the list stops short of the end of the file.
    problem: ?Diagnostic,

    /// Lists the archive, which may be compressed and must outlive the result.
    /// A damaged one gives the entries before the damage; it fails if there
    /// are none. A damaged compressed stream fails altogether.
    pub fn open(gpa: mem.Allocator, input: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Archive {
        if (input.len > limits.max_archive_bytes) return fail(diag, .limit_archive_bytes, error.LimitExceeded);
        var unpacked: ?[]u8 = null;
        errdefer if (unpacked) |u| gpa.free(u);
        if (compressed.kind(input)) |how| {
            unpacked = compressed.all(gpa, how, input, limits.max_unpacked_tar) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.TooLarge => fail(diag, .limit_inflated_bytes, error.LimitExceeded),
                error.Unsupported => fail(diag, .tar_invalid, error.Unsupported),
                error.Corrupt => fail(diag, .tar_invalid, error.InvalidPublication),
            };
        }
        const bytes: []const u8 = unpacked orelse input;
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var entries: std.ArrayList(Entry) = .empty;
        // Where each name, as the archive has it, went in `entries`.
        var seen: std.StringHashMapUnmanaged(usize) = .empty;
        var problem: ?Diagnostic = null;
        var next: Extended = .{};
        var at: usize = 0;
        var headers: u32 = 0;
        while (true) {
            // The end is a block of zeros; many archives are simply cut there.
            if (at == bytes.len) break;
            if (bytes.len - at < block) {
                problem = damaged();
                break;
            }
            const header = bytes[at..][0..block];
            if (mem.allEqual(u8, header, 0)) break;
            at += block;
            const kind = header[156];
            // GNU's old sparse files list more of their pieces in blocks of
            // their own between the header and the data, which `size` does
            // not count.
            if (kind == 'S' and header[482] != 0) {
                var more = true;
                while (more) {
                    if (bytes.len - at < block) {
                        problem = damaged();
                        break;
                    }
                    more = bytes[at + 504] != 0;
                    at += block;
                }
                if (problem != null) break;
            }
            var size = number(header[124..136]) orelse {
                problem = damaged();
                break;
            };
            if (!checks(header)) {
                problem = damaged();
                break;
            }
            // Headers that describe the next one have their own sizes.
            const descriptive = kind == 'x' or kind == 'g' or kind == 'L' or kind == 'K';
            if (!descriptive) size = next.size orelse size;
            // Links, devices, directories and pipes have no data.
            if (kind >= '2' and kind <= '6') size = 0;
            if (size > bytes.len - at) {
                problem = damaged();
                break;
            }
            const data = bytes[at..][0..@intCast(size)];
            // Data is padded to a whole block.
            at += @min(mem.alignForward(usize, data.len, block), bytes.len - at);
            if (headers == limits.max_archive_entries) return fail(diag, .limit_archive_entries, error.LimitExceeded);
            headers += 1;

            switch (kind) {
                'x' => extended(data, &next),
                'L' => next.path = field(data),
                'g', 'K' => {},
                else => {
                    const sparse = next.sparse;
                    defer next = .{};
                    if (kind != '0' and kind != 0 and kind != '7') continue;
                    var name = next.path orelse blk: {
                        const base = field(header[0..100]);
                        // Only POSIX headers use these bytes for the directory.
                        const prefix = if (mem.eql(u8, header[257..263], "ustar\x00")) field(header[345..500]) else "";
                        break :blk if (prefix.len == 0) base else try std.fmt.allocPrint(a, "{s}/{s}", .{ prefix, base });
                    };
                    // The old form of a directory.
                    if (mem.endsWith(u8, name, "/")) continue;
                    if (sparse) continue;
                    if (name.len > limits.max_name_bytes) return fail(diag, .limit_name_bytes, error.LimitExceeded);
                    // The same name again replaces the file, as extracting would.
                    const slot = try seen.getOrPut(a, name);
                    if (slot.found_existing) {
                        entries.items[slot.value_ptr.*].data = data;
                        continue;
                    }
                    slot.value_ptr.* = entries.items.len;
                    name = try zip.safeName(a, name, headers - 1);
                    try entries.append(a, .{ .name = name, .data = data });
                },
            }
        }
        if (problem != null and entries.items.len == 0) {
            if (diag) |d| d.* = problem.?;
            return error.InvalidPublication;
        }
        return .{
            .limits = limits,
            .entries = entries.items,
            .unpacked = unpacked,
            .problem = problem,
            // Copied last: it must hold everything allocated from it.
            .arena = arena,
        };
    }

    fn damaged() Diagnostic {
        var d: Diagnostic = .{};
        Diagnostic.report(&d, .tar_invalid, "", null);
        return d;
    }

    fn fail(diag: ?*Diagnostic, code: diagnostics.Code, err: Error) Error {
        Diagnostic.report(diag, code, "", null);
        return err;
    }

    pub fn deinit(a: *Archive) void {
        if (a.unpacked) |u| a.arena.child_allocator.free(u);
        a.arena.deinit();
        a.* = undefined;
    }

    /// A copy of `entry`'s bytes, which the caller frees with `gpa`.
    pub fn read(a: *const Archive, gpa: mem.Allocator, entry: *const Entry, diag: ?*Diagnostic) Error![]u8 {
        if (entry.data.len > a.limits.max_entry_bytes) {
            Diagnostic.report(diag, .limit_entry_bytes, entry.name, null);
            return error.LimitExceeded;
        }
        return gpa.dupe(u8, entry.data);
    }
};

pub const TestFile = struct {
    name: []const u8,
    data: []const u8,
    kind: u8 = '0',
};

/// A `ustar` archive, for tests; the caller frees it.
pub fn testArchive(gpa: mem.Allocator, files: []const TestFile) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (files) |file| {
        var header: [block]u8 = @splat(0);
        @memcpy(header[0..file.name.len], file.name);
        header[100..108].* = "0000644\x00".*;
        _ = try std.fmt.bufPrint(header[124..136], "{o:0>11}\x00", .{file.data.len});
        header[156] = file.kind;
        header[257..265].* = "ustar\x0000".*;
        header[148..156].* = @splat(' ');
        var sum: u32 = 0;
        for (header) |b| sum += b;
        _ = try std.fmt.bufPrint(header[148..156], "{o:0>6}\x00 ", .{sum});
        try out.appendSlice(gpa, &header);
        try out.appendSlice(gpa, file.data);
        try out.appendNTimes(gpa, 0, mem.alignForward(usize, file.data.len, block) - file.data.len);
    }
    try out.appendNTimes(gpa, 0, 2 * block);
    return out.toOwnedSlice(gpa);
}

const testing = std.testing;

fn repeated(comptime c: u8, comptime n: usize) *const [n]u8 {
    const all: [n]u8 = @splat(c);
    return &all;
}

/// Opens `file` and expects exactly the entries `want`, name and data.
fn expectEntries(file: []const u8, want: []const [2][]const u8) !void {
    var ar = try Archive.open(testing.allocator, file, .{}, null);
    defer ar.deinit();
    try testing.expect(ar.problem == null);
    try testing.expectEqual(want.len, ar.entries.len);
    for (want, ar.entries) |w, e| {
        try testing.expectEqualStrings(w[0], e.name);
        const data = try ar.read(testing.allocator, &e, null);
        defer testing.allocator.free(data);
        try testing.expectEqualStrings(w[1], data);
    }
}

/// Puts a header's checksum right after its fields were changed.
fn seal(header: *[block]u8) void {
    header[148..156].* = @splat(' ');
    var sum: u32 = 0;
    for (header) |b| sum += b;
    _ = std.fmt.bufPrint(header[148..156], "{o:0>6}\x00 ", .{sum}) catch unreachable;
}

// Made by GNU tar 1.35 from files with such names, then `gzip -9`: a path in
// the `prefix` field of a ustar header, a pax `path` record, and a GNU `L`
// header.
test "long names: ustar prefix, pax path and GNU long name" {
    const short: [2][]const u8 = .{ "short.jpg", "short-data" };
    try expectEntries(@embedFile("testdata/tar_ustar_prefix.cbt"), &.{
        .{ repeated('d', 60) ++ "/" ++ repeated('e', 60) ++ "/page1.jpg", "prefix-data" },
        short,
    });
    for ([_][]const u8{ @embedFile("testdata/tar_pax_long.cbt"), @embedFile("testdata/tar_gnu_long.cbt") }) |file| {
        try expectEntries(file, &.{
            .{ repeated('p', 150) ++ "/" ++ repeated('q', 120) ++ "/page2.jpg", "long-data" },
            short,
        });
    }
}

test "pax records and GNU long names written here" {
    const gpa = testing.allocator;
    // A pax header that names the next file and gives its size, which wins
    // over the header's own.
    const pax = try testArchive(gpa, &.{
        .{ .name = "PaxHeader", .data = "25 path=renamed/page.jpg\n10 size=3\n", .kind = 'x' },
        .{ .name = "orig.jpg", .data = "hello" },
        // A global header changes nothing here.
        .{ .name = "g", .data = "20 path=ignored.jpg\n", .kind = 'g' },
        .{ .name = "next.jpg", .data = "n" },
    });
    defer gpa.free(pax);
    try expectEntries(pax, &.{ .{ "renamed/page.jpg", "hel" }, .{ "next.jpg", "n" } });
    // The long name of GNU tar, ended by a zero.
    const gnu = try testArchive(gpa, &.{
        .{ .name = "././@LongLink", .data = "a/very/long/name.jpg\x00", .kind = 'L' },
        .{ .name = "truncated", .data = "d" },
        .{ .name = "after.jpg", .data = "e" },
    });
    defer gpa.free(gnu);
    try expectEntries(gnu, &.{ .{ "a/very/long/name.jpg", "d" }, .{ "after.jpg", "e" } });
}

test "GNU base-256 numbers" {
    const gpa = testing.allocator;
    const file = try testArchive(gpa, &.{.{ .name = "a.jpg", .data = "abc" }});
    defer gpa.free(file);
    // The size as 0x80, then the number, big-endian, in the rest of the field.
    file[124..136].* = .{ 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3 };
    seal(file[0..block]);
    try expectEntries(file, &.{.{ "a.jpg", "abc" }});
}

test "a header whose checksum is wrong ends the list, and says so" {
    const gpa = testing.allocator;
    const file = try testArchive(gpa, &.{ .{ .name = "a.jpg", .data = "one" }, .{ .name = "b.jpg", .data = "two" }, .{ .name = "c.jpg", .data = "three" } });
    defer gpa.free(file);
    // The second header: a changed name no longer sums to the checksum.
    file[1024] = 'x';
    var ar = try Archive.open(gpa, file, .{}, null);
    defer ar.deinit();
    try testing.expectEqual(1, ar.entries.len);
    try testing.expectEqualStrings("a.jpg", ar.entries[0].name);
    try testing.expectEqual(diagnostics.Code.tar_invalid, ar.problem.?.code.?);
    // The first one gives nothing to list.
    file[1024] = 'b';
    file[0] = 'x';
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidPublication, Archive.open(gpa, file, .{}, &diag));
    try testing.expectEqual(diagnostics.Code.tar_invalid, diag.code.?);
}

// Made by `tar --format=gnu -S` and `--format=posix -S` (GNU tar 1.35) from a
// 40 MiB file with six pieces of data, and a normal file after it: GNU's old
// format needs a block more for the map, pax writes `GNU.sparse` records.
test "sparse files are left out, and what follows them is not lost" {
    for ([_][]const u8{ @embedFile("testdata/sparse_gnu.cbt"), @embedFile("testdata/sparse_pax.cbt") }) |file| {
        try expectEntries(file, &.{.{ "z.jpg", "zzz" }});
    }
}

test "a name that comes again is the last file written" {
    const gpa = testing.allocator;
    const file = try testArchive(gpa, &.{ .{ .name = "a.jpg", .data = "old" }, .{ .name = "b.jpg", .data = "b" }, .{ .name = "a.jpg", .data = "new" } });
    defer gpa.free(file);
    try expectEntries(file, &.{ .{ "a.jpg", "new" }, .{ "b.jpg", "b" } });
}

test "limits: name length, entries, entry size, archive size" {
    const gpa = testing.allocator;
    const file = try testArchive(gpa, &.{ .{ .name = "toolong.jpg", .data = "abc" }, .{ .name = "b.jpg", .data = "b" } });
    defer gpa.free(file);
    var diag: Diagnostic = .{};
    try testing.expectError(error.LimitExceeded, Archive.open(gpa, file, .{ .max_name_bytes = 10 }, &diag));
    try testing.expectEqual(diagnostics.Code.limit_name_bytes, diag.code.?);
    var exact = try Archive.open(gpa, file, .{ .max_name_bytes = 11 }, null);
    exact.deinit();
    try testing.expectError(error.LimitExceeded, Archive.open(gpa, file, .{ .max_archive_entries = 1 }, &diag));
    try testing.expectEqual(diagnostics.Code.limit_archive_entries, diag.code.?);
    try testing.expectError(error.LimitExceeded, Archive.open(gpa, file, .{ .max_archive_bytes = 100 }, &diag));
    var ar = try Archive.open(gpa, file, .{ .max_entry_bytes = 2 }, null);
    defer ar.deinit();
    try testing.expectError(error.LimitExceeded, ar.read(gpa, &ar.entries[0], &diag));
    try testing.expectEqual(diagnostics.Code.limit_entry_bytes, diag.code.?);
    const small = try ar.read(gpa, &ar.entries[1], null);
    gpa.free(small);
}

test "directories, links and unsafe names are not files" {
    const gpa = testing.allocator;
    const file = try testArchive(gpa, &.{
        .{ .name = "dir/", .data = "", .kind = '5' },
        .{ .name = "old/", .data = "" },
        .{ .name = "link.jpg", .data = "", .kind = '2' },
        .{ .name = "../up.jpg", .data = "u" },
        .{ .name = "./a//b.jpg", .data = "p" },
    });
    defer gpa.free(file);
    // The unsafe name becomes entry<number> with its extension (the fourth
    // header is number 3); the dots and the double slash go.
    try expectEntries(file, &.{ .{ "entry3.jpg", "u" }, .{ "a/b.jpg", "p" } });
}
