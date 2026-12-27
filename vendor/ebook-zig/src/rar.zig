// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! RAR archives (versions 4 and 5), read through the vendored libarchive
//! (docs/decisions/0009-libarchive-for-rar.md). Only for comic books.
//!
//! libarchive reads an archive from front to back, so every `read` opens the
//! archive again and passes over what comes first. Nothing is shared between
//! calls, and several threads may read at once.
//!
//! Not read: encrypted entries, archives split into volumes, and solid RAR 4
//! archives (libarchive's limits). libarchive allocates with `malloc`, not
//! with the caller's allocator.
//!
//! With `-Dcbr=false`, or on a target where that is the default, every `open`
//! fails with `error.Unsupported` and nothing of libarchive is linked.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("limits.zig").Limits;
const zip = @import("zip.zig");

pub const enabled = @import("build_options").cbr;

/// Whether `bytes` begin like a RAR 4 or RAR 5 archive.
pub fn isRar(bytes: []const u8) bool {
    return mem.startsWith(u8, bytes, "Rar!\x1a\x07\x00") or mem.startsWith(u8, bytes, "Rar!\x1a\x07\x01\x00");
}

pub const Entry = struct {
    /// UTF-8 and a safe relative path. A name that is neither is replaced by
    /// `entry<number>` with the same extension.
    name: []const u8,
    /// What the header says.
    size: u64,
    encrypted: bool,
    /// Which header of the archive this is, counting from zero.
    ordinal: u32,
    /// The CRC-32 of the file that its header gives, which `read` checks:
    /// libarchive does not check it for a RAR 4 file, nor for a stored RAR 5
    /// one. Null if the header has none, or if it was not found beside what
    /// libarchive listed.
    crc32: ?u32,
};

/// What the file headers of an archive say, which libarchive does not hand
/// over (or does not use) itself.
const Header = struct {
    /// The CRC-32 of the unpacked file, if the header has one.
    crc32: ?u32,
    /// The unpacked size, to see that this is the header libarchive listed.
    size: u64,
    /// A file name that libarchive cannot give in every locale; UTF-8.
    name: ?[]const u8 = null,
};

/// The headers of the files of a RAR 4 or RAR 5 archive, in order, as far as
/// they can be followed. The block layouts are those of RAR's "technote"
/// (RAR 4: "Archive format", RAR 5: "RAR 5.0 archive format").
fn fileHeaders(a: mem.Allocator, bytes: []const u8, most: u32) mem.Allocator.Error![]const Header {
    if (mem.startsWith(u8, bytes, "Rar!\x1a\x07\x00")) return rar4Headers(a, bytes, most);
    if (mem.startsWith(u8, bytes, "Rar!\x1a\x07\x01\x00")) return rar5Headers(a, bytes, most);
    return &.{};
}

fn rar4Headers(a: mem.Allocator, bytes: []const u8, most: u32) mem.Allocator.Error![]const Header {
    const signature = "Rar!\x1a\x07\x00";
    var list: std.ArrayList(Header) = .empty;
    var rest = bytes[signature.len..];
    while (rest.len >= 7 and list.items.len < most) {
        const kind = rest[2];
        const flags = mem.readInt(u16, rest[3..5], .little);
        const size = mem.readInt(u16, rest[5..7], .little);
        if (size < 7 or size > rest.len) break;
        const is_file = kind == 0x74;
        var data: u64 = 0;
        // Files and sub-blocks are always followed by their data.
        if (is_file or kind == 0x7a or flags & 0x8000 != 0) {
            if (size < 11) break;
            data = mem.readInt(u32, rest[7..11], .little);
        }
        if (is_file) {
            if (size < 32) break;
            var unpacked: u64 = mem.readInt(u32, rest[11..15], .little);
            // With the "large" flag the sizes have a high half, and the name follows it.
            var name_at: usize = 32;
            if (flags & 0x100 != 0) {
                if (size < 40) break;
                data |= @as(u64, mem.readInt(u32, rest[32..36], .little)) << 32;
                unpacked |= @as(u64, mem.readInt(u32, rest[36..40], .little)) << 32;
                name_at = 40;
            }
            const name_len = mem.readInt(u16, rest[26..28], .little);
            const field: ?[]const u8 = if (name_len <= size - name_at) rest[name_at..][0..name_len] else null;
            try list.append(a, .{
                .crc32 = mem.readInt(u32, rest[16..20], .little),
                .size = unpacked,
                .name = if (flags & 0x200 != 0 and field != null) try unicodeName(a, field.?) else null,
            });
        }
        if (data > rest.len - size) break;
        rest = rest[size + @as(usize, @intCast(data)) ..];
    }
    return list.items;
}

/// The name of a RAR 4 file whose header has the Unicode flag, as UTF-8; null
/// if none can be made. The field holds the name in the system's codepage
/// and, after a zero byte, the same in WinRAR's compact form of UTF-16: a high
/// byte, then two bits for each character that say whether it is one byte,
/// one byte with the high byte, two bytes, or a run copied from the first
/// form. Without the zero byte the name is plain UTF-8. libarchive reads it
/// the same way but turns the result into the locale of the process, and in
/// the "C" locale that loses every name with a letter beyond ASCII.
fn unicodeName(a: mem.Allocator, field: []const u8) mem.Allocator.Error!?[]const u8 {
    const zero = mem.indexOfScalar(u8, field, 0) orelse {
        const turned = try a.dupe(u8, field);
        mem.replaceScalar(u8, turned, '\\', '/');
        return if (std.unicode.utf8ValidateSlice(turned)) turned else null;
    };
    const first = field[0..zero];
    var at = zero + 1;
    const high: u16 = if (at < field.len) field[at] else 0;
    at += @intFromBool(at < field.len);
    var units: std.ArrayList(u16) = .empty;
    defer units.deinit(a);
    var flag_byte: u8 = 0;
    var flag_bits: u4 = 0;
    // Twice the length of the first form is the most that libarchive makes.
    while (at < field.len and units.items.len < first.len * 2) {
        if (flag_bits == 0) {
            flag_byte = field[at];
            at += 1;
            flag_bits = 8;
            continue;
        }
        flag_bits -= 2;
        switch ((flag_byte >> @intCast(flag_bits)) & 3) {
            0 => {
                if (at >= field.len) break;
                try units.append(a, field[at]);
                at += 1;
            },
            1 => {
                if (at >= field.len) break;
                try units.append(a, (high << 8) | field[at]);
                at += 1;
            },
            2 => {
                if (at + 1 >= field.len) break;
                try units.append(a, mem.readInt(u16, field[at..][0..2], .little));
                at += 2;
            },
            else => {
                if (at >= field.len) break;
                var length: usize = field[at];
                at += 1;
                var extra: u8 = 0;
                var top: u16 = 0;
                if (length & 0x80 != 0) {
                    if (at >= field.len) break;
                    extra = field[at];
                    at += 1;
                    top = high << 8;
                }
                length = (length & 0x7f) + 2;
                while (length > 0 and units.items.len < first.len * 2) : (length -= 1) {
                    // The run is copied from the first form, from the same place.
                    const from = units.items.len;
                    const base: u8 = if (from < first.len) first[from] else 0;
                    try units.append(a, top | (base +% extra));
                }
            },
        }
    }
    for (units.items) |*u| {
        if (u.* == '\\') u.* = '/';
    }
    return std.unicode.utf16LeToUtf8Alloc(a, units.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

/// A RAR 5 "vint": seven bits to a byte, low first, the high bit set while
/// more follow. Null if it is cut or longer than ten bytes.
fn vint(data: []const u8, at: *usize) ?u64 {
    var value: u64 = 0;
    for (0..10) |i| {
        if (at.* >= data.len) return null;
        const b = data[at.*];
        at.* += 1;
        const bits: u64 = b & 0x7f;
        // The tenth byte has room for one bit only.
        if (i == 9 and bits > 1) return null;
        value |= bits << @intCast(7 * i);
        if (b & 0x80 == 0) return value;
    }
    return null;
}

fn rar5Headers(a: mem.Allocator, bytes: []const u8, most: u32) mem.Allocator.Error![]const Header {
    var list: std.ArrayList(Header) = .empty;
    var rest = bytes[8..];
    // Each block: the CRC-32 of the header, the header's size, the header, and
    // a data area that the header may announce.
    while (rest.len >= 7 and list.items.len < most) {
        var at: usize = 4;
        const header_size = vint(rest, &at) orelse break;
        if (header_size > rest.len - at) break;
        const header = rest[0 .. at + @as(usize, @intCast(header_size))];
        const kind = vint(header, &at) orelse break;
        const flags = vint(header, &at) orelse break;
        if (flags & 1 != 0) _ = vint(header, &at) orelse break;
        const data = if (flags & 2 != 0) vint(header, &at) orelse break else 0;
        if (kind == 2) {
            const file_flags = vint(header, &at) orelse break;
            const unpacked = vint(header, &at) orelse break;
            _ = vint(header, &at) orelse break;
            if (file_flags & 2 != 0) at += 4;
            var crc: ?u32 = null;
            if (file_flags & 4 != 0) {
                if (at > header.len or header.len - at < 4) break;
                crc = mem.readInt(u32, header[at..][0..4], .little);
            }
            // A file of unknown size (flag 8) cannot be matched with its size.
            try list.append(a, .{ .crc32 = crc, .size = if (file_flags & 8 != 0) std.math.maxInt(u64) else unpacked });
        }
        if (data > rest.len - header.len) break;
        rest = rest[header.len + @as(usize, @intCast(data)) ..];
    }
    return list.items;
}

const c = struct {
    const Handle = opaque {};
    const EntryHandle = opaque {};
    const ok = 0;
    const eof = 1;
    const warn = -20;
    const regular_file = 0o100000;

    extern fn archive_read_new() ?*Handle;
    extern fn archive_read_free(*Handle) c_int;
    extern fn archive_read_support_format_rar(*Handle) c_int;
    extern fn archive_read_support_format_rar5(*Handle) c_int;
    extern fn archive_read_open_memory(*Handle, [*]const u8, usize) c_int;
    extern fn archive_read_next_header(*Handle, *?*EntryHandle) c_int;
    extern fn archive_read_data(*Handle, [*]u8, usize) isize;
    extern fn archive_errno(*Handle) c_int;
    extern fn archive_entry_pathname(*EntryHandle) ?[*:0]const u8;
    extern fn archive_entry_pathname_utf8(*EntryHandle) ?[*:0]const u8;
    extern fn archive_entry_size(*EntryHandle) i64;
    extern fn archive_entry_size_is_set(*EntryHandle) c_int;
    extern fn archive_entry_filetype(*EntryHandle) c_uint;
    extern fn archive_entry_is_encrypted(*EntryHandle) c_int;
};

fn fail(diag: ?*Diagnostic, code: diagnostics.Code, name: []const u8, err: Error) Error {
    Diagnostic.report(diag, code, name, null);
    return err;
}

/// What went wrong with `handle`.
fn failed(handle: *c.Handle, diag: ?*Diagnostic, name: []const u8) Error {
    if (c.archive_errno(handle) == @backingInt(std.posix.E.NOMEM)) return error.OutOfMemory;
    return fail(diag, .rar_invalid, name, error.CorruptEntry);
}

fn start(bytes: []const u8, diag: ?*Diagnostic) Error!*c.Handle {
    const handle = c.archive_read_new() orelse return error.OutOfMemory;
    errdefer _ = c.archive_read_free(handle);
    // Only these two formats and no filters, so that nothing else can be fed in.
    if (c.archive_read_support_format_rar(handle) != c.ok or
        c.archive_read_support_format_rar5(handle) != c.ok or
        c.archive_read_open_memory(handle, bytes.ptr, bytes.len) != c.ok) return failed(handle, diag, "");
    return handle;
}

pub const Archive = struct {
    arena: std.heap.ArenaAllocator,
    /// Borrowed.
    bytes: []const u8,
    limits: Limits,
    /// The regular files, in archive order.
    entries: []const Entry,
    /// Why the list stops short of the end of the file.
    problem: ?Diagnostic,

    /// Lists the archive. A damaged one gives the entries before the damage;
    /// it fails if there are none.
    pub fn open(gpa: mem.Allocator, bytes: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Archive {
        if (!enabled) return fail(diag, .rar_disabled, "", error.Unsupported);
        if (bytes.len > limits.max_archive_bytes) return fail(diag, .limit_archive_bytes, "", error.LimitExceeded);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        const handle = try start(bytes, diag);
        defer _ = c.archive_read_free(handle);
        var entries: std.ArrayList(Entry) = .empty;
        var problem: ?Diagnostic = null;
        var ordinal: u32 = 0;
        const headers = try fileHeaders(a, bytes, limits.max_archive_entries);
        while (true) : (ordinal += 1) {
            var found: ?*c.EntryHandle = null;
            const result = c.archive_read_next_header(handle, &found);
            if (result == c.eof) break;
            if (result != c.ok and result != c.warn) {
                var why: Diagnostic = .{};
                const err = failed(handle, &why, "");
                if (err == error.OutOfMemory or entries.items.len == 0) {
                    if (diag) |d| d.* = why;
                    return err;
                }
                problem = why;
                break;
            }
            if (ordinal == limits.max_archive_entries) return fail(diag, .limit_archive_entries, "", error.LimitExceeded);
            const entry = found.?;
            if (c.archive_entry_filetype(entry) != c.regular_file) continue;
            const size: u64 = @intCast(@max(c.archive_entry_size(entry), 0));
            // The header that libarchive listed, if it is the one read here.
            const own: ?Header = if (ordinal < headers.len and headers[ordinal].size == size) headers[ordinal] else null;
            const raw = c.archive_entry_pathname_utf8(entry) orelse c.archive_entry_pathname(entry);
            // Our own reading of a Unicode name goes first: libarchive's is in
            // the locale of the process.
            var name: []const u8 = if (own) |h| h.name orelse "" else "";
            if (name.len == 0) name = if (raw) |r| mem.span(r) else "";
            if (name.len > limits.max_name_bytes) return fail(diag, .limit_name_bytes, "", error.LimitExceeded);
            // libarchive's string lasts only until the next header.
            name = try zip.safeName(a, try a.dupe(u8, name), ordinal);
            try entries.append(a, .{
                .name = name,
                .size = size,
                .encrypted = c.archive_entry_is_encrypted(entry) != 0,
                .ordinal = ordinal,
                .crc32 = if (own) |h| h.crc32 else null,
            });
        }
        return .{
            .bytes = bytes,
            .limits = limits,
            .entries = entries.items,
            .problem = problem,
            // Copied last: it must hold everything allocated from it.
            .arena = arena,
        };
    }

    pub fn deinit(a: *Archive) void {
        a.arena.deinit();
        a.* = undefined;
    }

    /// The bytes of `entry`, which the caller frees with `gpa`. Bounded by
    /// `Limits.max_entry_bytes`; the checksum is checked.
    pub fn read(a: *const Archive, gpa: mem.Allocator, entry: *const Entry, diag: ?*Diagnostic) Error![]u8 {
        if (!enabled) return fail(diag, .rar_disabled, "", error.Unsupported);
        const name = entry.name;
        if (entry.encrypted) return fail(diag, .rar_encrypted, name, error.Unsupported);
        if (entry.size > a.limits.max_entry_bytes) return fail(diag, .limit_entry_bytes, name, error.LimitExceeded);

        const handle = try start(a.bytes, diag);
        defer _ = c.archive_read_free(handle);
        var header: ?*c.EntryHandle = null;
        for (0..@as(usize, entry.ordinal) + 1) |_| {
            const result = c.archive_read_next_header(handle, &header);
            if (result != c.ok and result != c.warn) return failed(handle, diag, name);
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        // The declared size is only a hint: a few bytes must not reserve much.
        try out.ensureTotalCapacity(gpa, @intCast(@min(entry.size, @as(u64, a.bytes.len) *| 8)));
        var chunk: [32 * 1024]u8 = undefined;
        while (true) {
            const n = c.archive_read_data(handle, &chunk, chunk.len);
            if (n == 0) break;
            if (n < 0) return failed(handle, diag, name);
            if (@as(u64, @intCast(n)) > a.limits.max_entry_bytes - out.items.len) return fail(diag, .limit_entry_bytes, name, error.LimitExceeded);
            try out.appendSlice(gpa, chunk[0..@intCast(n)]);
        }
        if (c.archive_entry_size_is_set(header.?) != 0 and out.items.len != entry.size) return fail(diag, .rar_invalid, name, error.CorruptEntry);
        if (entry.crc32) |expected| {
            if (std.hash.Crc32.hash(out.items) != expected) return fail(diag, .rar_invalid, name, error.CorruptEntry);
        }
        return out.toOwnedSlice(gpa);
    }
};

/// A RAR 4 archive of stored (uncompressed) files, for tests; the caller frees
/// it.
pub fn testArchive(gpa: mem.Allocator, files: []const [2][]const u8) ![]u8 {
    return testArchive4(gpa, files, false);
}

/// Like `testArchive`, with each name (UTF-8) written the way WinRAR writes a
/// name that is not ASCII: the Unicode flag, the name in the system's
/// codepage (`?` for what it lacks), a zero byte, and the compact UTF-16.
pub fn testArchiveUnicode(gpa: mem.Allocator, files: []const [2][]const u8) ![]u8 {
    return testArchive4(gpa, files, true);
}

fn testArchive4(gpa: mem.Allocator, files: []const [2][]const u8, unicode: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "Rar!\x1a\x07\x00");
    // The main header: type, flags, size and two reserved fields.
    try testHeader(gpa, &out, "\x73\x00\x00\x0d\x00\x00\x00\x00\x00\x00\x00");
    for (files) |file| {
        const raw_name, const data = file;
        var field: std.ArrayList(u8) = .empty;
        defer field.deinit(gpa);
        if (unicode) {
            const units = try std.unicode.utf8ToUtf16LeAlloc(gpa, raw_name);
            defer gpa.free(units);
            for (units) |u| try field.append(gpa, if (u < 0x80) @intCast(u) else '?');
            try field.append(gpa, 0);
            // The high byte, then for every four characters one byte of
            // flags that says "two bytes" (binary 10) four times.
            try field.append(gpa, 0);
            for (units, 0..) |u, i| {
                if (i % 4 == 0) try field.append(gpa, 0xaa);
                try testInt(gpa, &field, u16, u);
            }
        } else try field.appendSlice(gpa, raw_name);
        var header: std.ArrayList(u8) = .empty;
        defer header.deinit(gpa);
        // Type "file", and the flag saying that data follows.
        try header.append(gpa, 0x74);
        try testInt(gpa, &header, u16, if (unicode) 0x8200 else 0x8000);
        try testInt(gpa, &header, u16, @intCast(32 + field.items.len));
        try testInt(gpa, &header, u32, @intCast(data.len));
        try testInt(gpa, &header, u32, @intCast(data.len));
        try header.append(gpa, 3); // made on Unix
        try testInt(gpa, &header, u32, std.hash.Crc32.hash(data));
        try testInt(gpa, &header, u32, 0x21 << 16); // 1980-01-01
        try header.appendSlice(gpa, "\x1d\x30"); // version 2.9, stored
        try testInt(gpa, &header, u16, @intCast(field.items.len));
        try testInt(gpa, &header, u32, 0o100644);
        try header.appendSlice(gpa, field.items);
        try testHeader(gpa, &out, header.items);
        try out.appendSlice(gpa, data);
    }
    try testHeader(gpa, &out, "\x7b\x00\x40\x07\x00");
    return out.toOwnedSlice(gpa);
}

/// A RAR 5 archive of stored files, for tests; the caller frees it. A name
/// ending in `/` is a directory.
pub fn testArchive5(gpa: mem.Allocator, files: []const [2][]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "Rar!\x1a\x07\x01\x00");
    // The main header: type 1, no flags, archive flags 0.
    try testBlock5(gpa, &out, &.{ 1, 0, 0 });
    for (files) |file| {
        const name, const data = file;
        const directory = mem.endsWith(u8, name, "/");
        var header: std.ArrayList(u8) = .empty;
        defer header.deinit(gpa);
        // Type 2 (file), flags 2 (a data area), its size.
        try header.append(gpa, 2);
        try header.append(gpa, 2);
        try testVint(gpa, &header, if (directory) 0 else data.len);
        // File flags: 1 directory, 4 has a CRC-32.
        try header.append(gpa, if (directory) 1 else 4);
        try testVint(gpa, &header, if (directory) 0 else data.len);
        try testVint(gpa, &header, 0o100644); // attributes
        if (!directory) try testInt(gpa, &header, u32, std.hash.Crc32.hash(data));
        try header.append(gpa, 0); // stored, no dictionary
        try header.append(gpa, 1); // made on Unix
        try testVint(gpa, &header, name.len);
        try header.appendSlice(gpa, name);
        try testBlock5(gpa, &out, header.items);
        if (!directory) try out.appendSlice(gpa, data);
    }
    // The end: type 5, no flags, end flags 0.
    try testBlock5(gpa, &out, &.{ 5, 0, 0 });
    return out.toOwnedSlice(gpa);
}

fn testVint(gpa: mem.Allocator, out: *std.ArrayList(u8), value: u64) !void {
    var rest = value;
    while (rest >= 0x80) : (rest >>= 7) try out.append(gpa, @as(u8, @intCast(rest & 0x7f)) | 0x80);
    try out.append(gpa, @intCast(rest));
}

/// A RAR 5 header behind its size and the CRC-32 of both.
fn testBlock5(gpa: mem.Allocator, out: *std.ArrayList(u8), header: []const u8) !void {
    var sized: std.ArrayList(u8) = .empty;
    defer sized.deinit(gpa);
    try testVint(gpa, &sized, header.len);
    try sized.appendSlice(gpa, header);
    try testInt(gpa, out, u32, std.hash.Crc32.hash(sized.items));
    try out.appendSlice(gpa, sized.items);
}

fn testInt(gpa: mem.Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    mem.writeInt(T, &bytes, value, .little);
    try out.appendSlice(gpa, &bytes);
}

/// `rest` behind its checksum, the low half of its CRC-32.
fn testHeader(gpa: mem.Allocator, out: *std.ArrayList(u8), rest: []const u8) !void {
    try testInt(gpa, out, u16, @truncate(std.hash.Crc32.hash(rest)));
    try out.appendSlice(gpa, rest);
}
