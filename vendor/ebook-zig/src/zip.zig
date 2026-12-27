// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! A bounded, read-only ZIP reader for publication containers (EPUB's Open
//! Container Format, zipped DAISY books).
//!
//! References:
//! - PKWARE APPNOTE.TXT 6.3.10, §4.3.7 (local file header), §4.3.12 (central
//!   directory header), §4.3.14–15 (ZIP64 end record and locator), §4.3.16
//!   (end of central directory record), §4.5.3 (ZIP64 extra field).
//! - RFC 1951 (DEFLATE), decoded by `std.compress.flate`.
//!
//! Design (decision 0002):
//! - The whole file is in memory; the `Archive` borrows it.
//! - The central directory is the only source of truth. Local headers are read
//!   only to find the data and must agree with it. The directory must hold
//!   exactly the entries the end record counts and end where the end record
//!   begins (or at a digital signature record, APPNOTE 4.3.13), so that a
//!   reader that counts differently, or that finds the directory from the end
//!   record backwards, sees the same entries.
//! - Everything an entry header declares is checked against `Limits` before
//!   any allocation; the inflated output must be exactly the declared size and
//!   match the CRC-32.
//! - Where a ZIP64 value and its classic field are both present, the classic
//!   field must be all-ones or agree; otherwise a reader that ignores ZIP64
//!   would see a different archive.
//! - Not supported, and reported as such rather than guessed at: multi-disk
//!   archives, ZIP-level encryption, compression methods other than stored and
//!   deflate.

const std = @import("std");
const Io = std.Io;
const flate = std.compress.flate;
const mem = std.mem;

const diagnostics = @import("diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("limits.zig").Limits;
const fold = @import("unicode/fold.zig");

const eocd_sig = "PK\x05\x06";
const eocd_len = 22;
const zip64_eocd_sig = "PK\x06\x06";
/// Fixed part of the ZIP64 record (version 1); extensible data may follow.
const zip64_eocd_len = 56;
const zip64_locator_sig = "PK\x06\x07";
const zip64_locator_len = 20;
const zip64_extra_id = 0x0001;
const cdh_sig = "PK\x01\x02";
const cdh_len = 46;
const lfh_sig = "PK\x03\x04";
const lfh_len = 30;

/// Why an entry name is not safe to treat as a path inside the publication.
pub const NameProblem = enum {
    empty,
    /// Starts with `/` or `\`, or with a drive letter such as `C:`.
    absolute,
    /// Has a `..` component.
    parent_traversal,
    /// Contains a backslash, which some tools treat as a separator and others
    /// as an ordinary character, so the name means different things to each.
    backslash,
    /// Contains a NUL or other control character.
    control_character,
    invalid_utf8,
};

pub const Method = enum(u16) { stored = 0, deflate = 8, _ };

/// One central-directory entry. `name` borrows from the archive's bytes.
pub const Entry = struct {
    name: []const u8,
    method: Method,
    crc32: u32,
    compressed_size: u64,
    uncompressed_size: u64,
    local_header_offset: u64,
    /// General-purpose flag bit 0.
    encrypted: bool,
    /// Null when the name is usable as a relative path. An entry with a
    /// problem is listed but `Archive.read` refuses it.
    name_problem: ?NameProblem,

    pub fn isDirectory(e: Entry) bool {
        return e.name.len != 0 and e.name[e.name.len - 1] == '/';
    }
};

pub const Archive = struct {
    gpa: mem.Allocator,
    bytes: []const u8,
    limits: Limits,
    /// In central-directory order.
    entries: []Entry,
    index: std.StringHashMapUnmanaged(u32),
    /// Counted against `Limits.max_inflated_bytes` while `metered`.
    inflated_total: u64 = 0,
    /// Whether `read` counts what it unpacks. A plain archive does. The format
    /// readers `seal` theirs once a publication is open, so that re-reading
    /// cannot run out, and meter again while they work through many entries.
    metered: bool = true,
    /// For `findNormalized`; keys are owned.
    normal_index: ?std.StringHashMapUnmanaged(u32) = null,
    /// Built on the first `findIgnoreCase` miss; see there.
    fold_index: ?std.StringHashMapUnmanaged(?u32) = null,
    fold_keys: std.ArrayList([]u8) = .empty,
    /// Bytes after the end-of-central-directory record and its comment. Zero
    /// in a well-formed archive; kept so a validator can report it.
    trailing_bytes: u64 = 0,
    /// Set for an unzipped publication (`openDirectory`).
    directory: ?Directory = null,

    const Directory = struct {
        io: Io,
        dir: Io.Dir,
        /// The entry names, which have no file bytes to borrow from.
        names: std.heap.ArenaAllocator,
    };

    /// Presents the files under `dir` as the entries of an archive, so that an
    /// unzipped publication reads like a zipped one. `dir` must have been
    /// opened for iteration and must stay open as long as the archive.
    ///
    /// Symbolic links and special files are not listed, so nothing outside
    /// `dir` can be reached through a link that is already there. A process
    /// changing the tree while it is read is not guarded against.
    pub fn openDirectory(gpa: mem.Allocator, io: Io, dir: Io.Dir, limits: Limits, diag: ?*Diagnostic) Error!Archive {
        var names = std.heap.ArenaAllocator.init(gpa);
        errdefer names.deinit();
        var entries: std.ArrayList(Entry) = .empty;
        errdefer entries.deinit(gpa);

        var walker = try dir.walk(gpa);
        defer walker.deinit();
        while (walker.next(io) catch |err| return directoryError(diag, err)) |found| {
            if (found.kind == .directory) continue;
            const stat = found.dir.statFile(io, found.basename, .{ .follow_symlinks = false }) catch |err| return directoryError(diag, err);
            if (stat.kind != .file) continue;
            if (entries.items.len >= limits.max_archive_entries) return fail(diag, .limit_archive_entries, "", null, error.LimitExceeded);
            if (found.path.len > limits.max_name_bytes) return fail(diag, .limit_name_bytes, "", null, error.LimitExceeded);
            const name = try names.allocator().dupe(u8, found.path);
            if (std.fs.path.sep != '/') mem.replaceScalar(u8, name, std.fs.path.sep, '/');
            try entries.append(gpa, .{
                .name = name,
                .method = .stored,
                .crc32 = 0,
                .compressed_size = stat.size,
                .uncompressed_size = stat.size,
                .local_header_offset = 0,
                .encrypted = false,
                .name_problem = checkName(name),
            });
        }
        // The order a file system lists in is not stable.
        mem.sort(Entry, entries.items, {}, struct {
            fn less(_: void, a: Entry, b: Entry) bool {
                return mem.lessThan(u8, a.name, b.name);
            }
        }.less);

        var index: std.StringHashMapUnmanaged(u32) = .empty;
        errdefer index.deinit(gpa);
        try index.ensureTotalCapacity(gpa, @intCast(entries.items.len));
        for (entries.items, 0..) |e, i| index.putAssumeCapacity(e.name, @intCast(i));
        return .{
            .gpa = gpa,
            .bytes = "",
            .limits = limits,
            .entries = try entries.toOwnedSlice(gpa),
            .index = index,
            .directory = .{ .io = io, .dir = dir, .names = names },
        };
    }

    /// Reads the central directory of `bytes`, which must outlive the archive.
    pub fn open(gpa: mem.Allocator, bytes: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Archive {
        if (bytes.len > limits.max_archive_bytes) return fail(diag, .limit_archive_bytes, "", null, error.LimitExceeded);

        const eocd_pos = findEocd(bytes) orelse return fail(diag, .zip_not_an_archive, "", null, error.InvalidArchive);
        const end = try readEndRecords(bytes, eocd_pos, diag);

        if (end.entries > limits.max_archive_entries) return fail(diag, .limit_archive_entries, "", eocd_pos, error.LimitExceeded);
        // The directory must fit before the records that end it.
        if (end.cd_offset > end.cd_limit or end.cd_size > end.cd_limit - end.cd_offset)
            return fail(diag, .zip_truncated, "", end.cd_offset, error.InvalidArchive);
        // Each header takes at least cdh_len bytes, so this bounds the
        // allocation by the file's real size, not by a claimed count.
        if (end.entries > end.cd_size / cdh_len) return fail(diag, .zip_corrupt, "", end.cd_offset, error.InvalidArchive);
        // Both now fit in the file, so they fit in usize.
        const entry_count: u32 = @intCast(end.entries);
        const cd_offset: usize = @intCast(end.cd_offset);

        const entries = try gpa.alloc(Entry, entry_count);
        errdefer gpa.free(entries);
        var index: std.StringHashMapUnmanaged(u32) = .empty;
        errdefer index.deinit(gpa);
        try index.ensureTotalCapacity(gpa, entry_count);

        const cd = bytes[cd_offset..][0..@intCast(end.cd_size)];
        var pos: usize = 0;
        for (entries, 0..) |*entry, i| {
            const at = cd_offset + pos;
            if (cd.len - pos < cdh_len) return fail(diag, .zip_truncated, "", at, error.InvalidArchive);
            const h = cd[pos..];
            if (!mem.eql(u8, h[0..4], cdh_sig)) return fail(diag, .zip_corrupt, "", at, error.InvalidArchive);
            const flags = rd16(h[8..]);
            const method = rd16(h[10..]);
            const csize = rd32(h[20..]);
            const usize_ = rd32(h[24..]);
            const name_len = rd16(h[28..]);
            const extra_len = rd16(h[30..]);
            const comment_len = rd16(h[32..]);
            const entry_disk = rd16(h[34..]);
            const lfh_off = rd32(h[42..]);

            if (name_len > limits.max_name_bytes) return fail(diag, .limit_name_bytes, "", at, error.LimitExceeded);
            const total = @as(usize, cdh_len) + name_len + extra_len + comment_len;
            if (cd.len - pos < total) return fail(diag, .zip_truncated, "", at, error.InvalidArchive);
            const name = h[cdh_len..][0..name_len];
            const wide = zip64Extra(h[cdh_len + @as(usize, name_len) ..][0..extra_len], .{
                .uncompressed_size = usize_,
                .compressed_size = csize,
                .local_header_offset = lfh_off,
                .disk = entry_disk,
            }) orelse return fail(diag, .zip_zip64, name, at, error.InvalidArchive);
            if (wide.disk != 0) return fail(diag, .zip_multi_disk, name, at, error.Unsupported);

            entry.* = .{
                .name = name,
                .method = @fromBackingInt(@intCast(method)),
                .crc32 = rd32(h[16..]),
                .compressed_size = wide.compressed_size,
                .uncompressed_size = wide.uncompressed_size,
                .local_header_offset = wide.local_header_offset,
                .encrypted = flags & 1 != 0,
                .name_problem = checkName(name),
            };
            const slot = index.getOrPutAssumeCapacity(name);
            if (slot.found_existing) return fail(diag, .zip_duplicate_entry, name, at, error.InvalidArchive);
            slot.value_ptr.* = @intCast(i);
            pos += total;
        }
        // Entries the count leaves out, or bytes between the directory and the
        // end records, would show one set of entries to a reader that counts
        // or looks for the directory in another way.
        if (pos != cd.len) return fail(diag, .zip_corrupt, "", end.cd_offset + pos, error.InvalidArchive);
        const cd_end = end.cd_offset + end.cd_size;
        if (cd_end != end.cd_limit and !mem.startsWith(u8, bytes[@intCast(cd_end)..], "PK\x05\x05"))
            return fail(diag, .zip_corrupt, "", cd_end, error.InvalidArchive);
        return .{
            .gpa = gpa,
            .bytes = bytes,
            .limits = limits,
            .entries = entries,
            .index = index,
            .trailing_bytes = bytes.len - (eocd_pos + eocd_len + rd16(bytes[eocd_pos + 20 ..])),
        };
    }

    pub fn deinit(a: *Archive) void {
        if (a.directory) |*d| d.names.deinit();
        if (a.fold_index) |*f| f.deinit(a.gpa);
        if (a.normal_index) |*n| freeKeys(a.gpa, n);
        for (a.fold_keys.items) |k| a.gpa.free(k);
        a.fold_keys.deinit(a.gpa);
        a.index.deinit(a.gpa);
        a.gpa.free(a.entries);
        a.* = undefined;
    }

    /// Looks an entry up by its exact, case-sensitive name. Entries with a
    /// `name_problem` are found too; `read` is what refuses them.
    pub fn find(a: *const Archive, name: []const u8) ?*const Entry {
        const i = a.index.get(name) orelse return null;
        return &a.entries[i];
    }

    /// Like `find`, but if there is no exact match, a name that differs only in
    /// ASCII case. Books written on case-insensitive file systems refer to files
    /// that way, and real ones do. The fallback answers only when exactly one
    /// entry matches; two names differing only in case are ambiguous and give
    /// null. The folded index is built once, on the first miss.
    pub fn findIgnoreCase(a: *Archive, name: []const u8) mem.Allocator.Error!?*const Entry {
        if (a.find(name)) |e| return e;
        if (a.fold_index == null) try a.buildFoldIndex();
        var buf: [512]u8 = undefined;
        // Names go up to `max_name_bytes`, which is longer than `buf`.
        const long: ?[]u8 = if (name.len > buf.len) try a.gpa.alloc(u8, name.len) else null;
        defer if (long) |l| a.gpa.free(l);
        const key = std.ascii.lowerString(long orelse buf[0..name.len], name);
        const i = (a.fold_index.?.get(key) orelse return null) orelse return null;
        return &a.entries[i];
    }

    /// Stops metering and builds the lookup indexes now. After this, `find`,
    /// `findIgnoreCase`, `findNormalized` and `read` change nothing in the
    /// archive, so several threads may call them at once.
    pub fn seal(a: *Archive) mem.Allocator.Error!void {
        if (a.fold_index == null) try a.buildFoldIndex();
        if (a.normal_index == null) try a.buildNormalIndex();
        a.metered = false;
    }

    fn buildFoldIndex(a: *Archive) mem.Allocator.Error!void {
        var map: std.StringHashMapUnmanaged(?u32) = .empty;
        errdefer map.deinit(a.gpa);
        try map.ensureTotalCapacity(a.gpa, @intCast(a.entries.len));
        for (a.entries, 0..) |e, i| {
            const key = try a.gpa.alloc(u8, e.name.len);
            _ = std.ascii.lowerString(key, e.name);
            a.fold_keys.append(a.gpa, key) catch |err| {
                a.gpa.free(key);
                return err;
            };
            const slot = map.getOrPutAssumeCapacity(key);
            slot.value_ptr.* = if (slot.found_existing) null else @intCast(i);
        }
        a.fold_index = map;
    }

    /// Like `find`, but a name spelled in another Unicode normalization form
    /// (precomposed against decomposed) is found too. Only names that are not
    /// plain ASCII are compared that way; their index is built once. `gpa` is
    /// for temporary storage.
    pub fn findNormalized(a: *Archive, gpa: mem.Allocator, name: []const u8) mem.Allocator.Error!?*const Entry {
        if (a.find(name)) |e| return e;
        if (isAscii(name)) return null;
        if (a.normal_index == null) try a.buildNormalIndex();
        const wanted = try fold.nfdUtf8(gpa, name);
        defer gpa.free(wanted);
        return &a.entries[a.normal_index.?.get(wanted) orelse return null];
    }

    fn buildNormalIndex(a: *Archive) mem.Allocator.Error!void {
        var index: std.StringHashMapUnmanaged(u32) = .empty;
        errdefer freeKeys(a.gpa, &index);
        for (a.entries, 0..) |e, i| {
            if (isAscii(e.name)) continue;
            const key = try fold.nfdUtf8(a.gpa, e.name);
            errdefer a.gpa.free(key);
            const slot = try index.getOrPut(a.gpa, key);
            if (slot.found_existing) a.gpa.free(key) else slot.value_ptr.* = @intCast(i);
        }
        a.normal_index = index;
    }

    fn freeKeys(gpa: mem.Allocator, index: *std.StringHashMapUnmanaged(u32)) void {
        var keys = index.keyIterator();
        while (keys.next()) |key| gpa.free(key.*);
        index.deinit(gpa);
    }

    fn isAscii(name: []const u8) bool {
        for (name) |c| if (c >= 0x80) return false;
        return true;
    }

    /// Returns the entry's uncompressed bytes; the caller frees them with `gpa`.
    pub fn read(a: *Archive, gpa: mem.Allocator, entry: *const Entry, diag: ?*Diagnostic) Error![]u8 {
        const name = entry.name;
        if (entry.name_problem != null) return fail(diag, .zip_unsafe_path, name, null, error.UnsafePath);
        if (entry.encrypted) return fail(diag, .zip_encrypted, name, null, error.Unsupported);
        switch (entry.method) {
            .stored, .deflate => {},
            _ => return fail(diag, .zip_compression_method, name, null, error.Unsupported),
        }
        if (entry.uncompressed_size > a.limits.max_entry_bytes) return fail(diag, .limit_entry_bytes, name, null, error.LimitExceeded);
        if (a.metered) {
            if (a.limits.max_inflated_bytes - @min(a.inflated_total, a.limits.max_inflated_bytes) < entry.uncompressed_size)
                return fail(diag, .limit_inflated_bytes, name, null, error.LimitExceeded);
            // Charged before the work, so that an entry that fails its checksum
            // cannot be unpacked over and over; padded input counts as well.
            a.inflated_total +|= @max(entry.uncompressed_size, entry.compressed_size);
        }
        if (a.directory != null) return a.readFile(gpa, entry, diag);

        const data = try a.entryData(entry, diag);
        if (entry.method == .stored and data.len != entry.uncompressed_size)
            return fail(diag, .zip_size_mismatch, name, entry.local_header_offset, error.CorruptEntry);

        // A caller may raise the limit past what this target can address.
        const size = std.math.cast(usize, entry.uncompressed_size) orelse
            return fail(diag, .limit_entry_bytes, name, null, error.LimitExceeded);
        const out = try gpa.alloc(u8, size);
        errdefer gpa.free(out);
        switch (entry.method) {
            .stored => @memcpy(out, data),
            .deflate => try inflateExact(data, out, name, diag),
            _ => unreachable,
        }
        if (std.hash.Crc32.hash(out) != entry.crc32)
            return fail(diag, .zip_checksum_mismatch, name, entry.local_header_offset, error.CorruptEntry);
        return out;
    }

    fn readFile(a: *Archive, gpa: mem.Allocator, entry: *const Entry, diag: ?*Diagnostic) Error![]u8 {
        const d = a.directory.?;
        var file = d.dir.openFile(d.io, entry.name, .{ .follow_symlinks = false }) catch |err| return directoryError(diag, err);
        defer file.close(d.io);
        var buffer: [4096]u8 = undefined;
        var reader = file.reader(d.io, &buffer);
        const size = std.math.cast(usize, entry.uncompressed_size) orelse
            return fail(diag, .limit_entry_bytes, entry.name, null, error.LimitExceeded);
        const out = try gpa.alloc(u8, size);
        errdefer gpa.free(out);
        // A file that no longer has the size it was listed with is an error.
        reader.interface.readSliceAll(out) catch return fail(diag, .zip_size_mismatch, entry.name, null, error.CorruptEntry);
        var extra: [1]u8 = undefined;
        const more = reader.interface.readSliceShort(&extra) catch return fail(diag, .directory_unreadable, entry.name, null, error.InvalidArchive);
        if (more != 0) return fail(diag, .zip_size_mismatch, entry.name, null, error.CorruptEntry);
        return out;
    }

    /// Convenience: `find` then `read`.
    pub fn readByName(a: *Archive, gpa: mem.Allocator, name: []const u8, diag: ?*Diagnostic) Error![]u8 {
        const entry = a.find(name) orelse return fail(diag, .zip_entry_not_found, name, null, error.EntryNotFound);
        return a.read(gpa, entry, diag);
    }

    /// The entry's compressed bytes, located through its local header (§4.3.7),
    /// which must describe the same entry as the central directory.
    fn entryData(a: *const Archive, entry: *const Entry, diag: ?*Diagnostic) Error![]const u8 {
        const off = entry.local_header_offset;
        if (a.bytes.len < lfh_len or off > a.bytes.len - lfh_len) return fail(diag, .zip_truncated, entry.name, off, error.InvalidArchive);
        const h = a.bytes[@intCast(off)..];
        if (!mem.eql(u8, h[0..4], lfh_sig)) return fail(diag, .zip_corrupt, entry.name, off, error.InvalidArchive);
        const name_len = rd16(h[26..]);
        const extra_len = rd16(h[28..]);
        const start = off + lfh_len + name_len + extra_len;
        if (start > a.bytes.len or entry.compressed_size > a.bytes.len - start)
            return fail(diag, .zip_truncated, entry.name, off, error.InvalidArchive);
        const name = h[lfh_len..][0..name_len];
        const extra = h[lfh_len + @as(usize, name_len) ..][0..extra_len];
        if (!localHeaderAgrees(h[0..lfh_len], name, extra, entry))
            return fail(diag, .zip_header_mismatch, entry.name, off, error.InvalidArchive);
        return a.bytes[@intCast(start)..][0..@intCast(entry.compressed_size)];
    }
};

/// Where the central directory is, from the end record and, if there is one,
/// the ZIP64 record that supersedes it.
const End = struct {
    entries: u64,
    cd_size: u64,
    cd_offset: u64,
    /// The directory must end at or before this position.
    cd_limit: u64,
};

fn readEndRecords(bytes: []const u8, eocd_pos: usize, diag: ?*Diagnostic) Error!End {
    const eocd = bytes[eocd_pos..][0..eocd_len];
    const disk = rd16(eocd[4..]);
    const cd_disk = rd16(eocd[6..]);
    const entries_here = rd16(eocd[8..]);
    const entries_total = rd16(eocd[10..]);
    const cd_size = rd32(eocd[12..]);
    const cd_offset = rd32(eocd[16..]);

    // §4.3.15: a ZIP64 archive has a locator just before the end record.
    // Without one the fields mean what they say, so exactly 65535 entries is
    // an ordinary archive; a false all-ones size or offset fails the bounds.
    const locator_pos = if (eocd_pos >= zip64_locator_len) eocd_pos - zip64_locator_len else null;
    if (locator_pos == null or !mem.eql(u8, bytes[locator_pos.?..][0..4], zip64_locator_sig)) {
        if (disk != 0 or cd_disk != 0 or entries_here != entries_total)
            return fail(diag, .zip_multi_disk, "", eocd_pos, error.Unsupported);
        return .{ .entries = entries_total, .cd_size = cd_size, .cd_offset = cd_offset, .cd_limit = eocd_pos };
    }

    const locator = bytes[locator_pos.?..][0..zip64_locator_len];
    if (rd32(locator[4..]) != 0 or rd32(locator[16..]) > 1)
        return fail(diag, .zip_multi_disk, "", locator_pos.?, error.Unsupported);
    const pos = rd64(locator[8..]);
    if (locator_pos.? < zip64_eocd_len or pos > locator_pos.? - zip64_eocd_len)
        return fail(diag, .zip_zip64, "", locator_pos.?, error.InvalidArchive);
    const r = bytes[@intCast(pos)..][0..zip64_eocd_len];
    // §4.3.14.1: the size field excludes the signature and itself. The record
    // must run exactly up to the locator.
    if (!mem.eql(u8, r[0..4], zip64_eocd_sig) or rd64(r[4..]) != locator_pos.? - pos - 12)
        return fail(diag, .zip_zip64, "", pos, error.InvalidArchive);

    const disk64 = rd32(r[16..]);
    const cd_disk64 = rd32(r[20..]);
    const here64 = rd64(r[24..]);
    const total64 = rd64(r[32..]);
    const size64 = rd64(r[40..]);
    const offset64 = rd64(r[48..]);
    if (!agrees(u16, disk, disk64) or !agrees(u16, cd_disk, cd_disk64) or
        !agrees(u16, entries_here, here64) or !agrees(u16, entries_total, total64) or
        !agrees(u32, cd_size, size64) or !agrees(u32, cd_offset, offset64))
        return fail(diag, .zip_zip64, "", eocd_pos, error.InvalidArchive);
    if (disk64 != 0 or cd_disk64 != 0 or here64 != total64)
        return fail(diag, .zip_multi_disk, "", pos, error.Unsupported);
    return .{ .entries = total64, .cd_size = size64, .cd_offset = offset64, .cd_limit = pos };
}

/// §4.4.1.4: a classic field either holds the value or is all-ones.
fn agrees(comptime T: type, classic: T, wide: u64) bool {
    return classic == std.math.maxInt(T) or classic == wide;
}

/// The central-header fields that ZIP64 can widen.
const Wide = struct {
    uncompressed_size: u64,
    compressed_size: u64,
    local_header_offset: u64,
    disk: u32,
};

/// Replaces each all-ones field with its value from the ZIP64 extra field
/// (§4.5.3), which holds only those fields, in this order. Null if a value is
/// needed and missing, or the extra field appears twice. An entry with no
/// all-ones field is returned as is, without parsing its extra data.
fn zip64Extra(extra: []const u8, classic: Wide) ?Wide {
    const max32 = std.math.maxInt(u32);
    var out = classic;
    if (classic.uncompressed_size != max32 and classic.compressed_size != max32 and
        classic.local_header_offset != max32 and classic.disk != std.math.maxInt(u16)) return out;

    var found: ?[]const u8 = null;
    var rest = extra;
    while (rest.len >= 4) {
        const len = rd16(rest[2..]);
        if (len > rest.len - 4) return null;
        if (rd16(rest) == zip64_extra_id) {
            if (found != null) return null;
            found = rest[4..][0..len];
        }
        rest = rest[4 + @as(usize, len) ..];
    }

    var data = found orelse return null;
    inline for (.{ "uncompressed_size", "compressed_size", "local_header_offset" }) |field| {
        if (@field(classic, field) == max32) {
            if (data.len < 8) return null;
            @field(out, field) = rd64(data);
            data = data[8..];
        }
    }
    if (classic.disk == std.math.maxInt(u16)) {
        if (data.len < 4) return null;
        out.disk = rd32(data);
    }
    return out;
}

/// Whether a local header names the same entry, method, sizes and CRC-32 as
/// the central directory. With general-purpose bit 3 (§4.4.4) the sizes and
/// CRC-32 follow the data instead, so there is nothing here to compare.
fn localHeaderAgrees(h: *const [lfh_len]u8, name: []const u8, extra: []const u8, entry: *const Entry) bool {
    if (!mem.eql(u8, name, entry.name) or rd16(h[8..]) != @backingInt(entry.method)) return false;
    if (rd16(h[6..]) & 8 != 0) return true;
    const sizes = zip64Extra(extra, .{
        .uncompressed_size = rd32(h[22..]),
        .compressed_size = rd32(h[18..]),
        .local_header_offset = 0,
        .disk = 0,
    }) orelse return false;
    return rd32(h[14..]) == entry.crc32 and
        sizes.compressed_size == entry.compressed_size and
        sizes.uncompressed_size == entry.uncompressed_size;
}

/// Inflates a raw DEFLATE stream into exactly `out`; any shorter or longer
/// stream is a size mismatch.
fn inflateExact(compressed: []const u8, out: []u8, name: []const u8, diag: ?*Diagnostic) Error!void {
    var in: Io.Reader = .fixed(compressed);
    // The decoder needs a history window; a reader without one is only for streaming into a writer.
    var window: [flate.max_window_len]u8 = undefined;
    var dec: flate.Decompress = .init(&in, .raw, &window);
    dec.reader.readSliceAll(out) catch |err| switch (err) {
        // The stream ended before the declared size.
        error.EndOfStream => return fail(diag, .zip_size_mismatch, name, null, error.CorruptEntry),
        error.ReadFailed => return fail(diag, .zip_corrupt, name, null, error.CorruptEntry),
    };
    var extra: [1]u8 = undefined;
    const more = dec.reader.readSliceShort(&extra) catch return fail(diag, .zip_corrupt, name, null, error.CorruptEntry);
    if (more != 0) return fail(diag, .zip_size_mismatch, name, null, error.CorruptEntry);
}

/// Finds the end-of-central-directory record (§4.3.16). Searching from the
/// end, the first record whose comment ends exactly at the end of the file
/// wins. That includes a record-like byte string inside the real comment whose
/// own comment length runs to the end of the file; readers that take the last
/// signature (Python's `zipfile`) trust it too. A string whose length does not
/// fit is passed over. If none fits exactly, the last record whose comment
/// ends inside the file is used: some producers append stray bytes after the
/// archive and real books carry them.
fn findEocd(bytes: []const u8) ?usize {
    if (bytes.len < eocd_len) return null;
    const highest = bytes.len - eocd_len;
    const lowest = bytes.len - @min(bytes.len, eocd_len + 0xFFFF);
    var loose: ?usize = null;
    var pos = highest;
    while (true) {
        if (mem.eql(u8, bytes[pos..][0..4], eocd_sig)) {
            const end = pos + eocd_len + rd16(bytes[pos + 20 ..]);
            if (end == bytes.len) return pos;
            if (end < bytes.len and loose == null) loose = pos;
        }
        if (pos == lowest) return loose;
        pos -= 1;
    }
}

/// Classifies a name as a relative path inside the publication.
pub fn checkName(name: []const u8) ?NameProblem {
    if (name.len == 0) return .empty;
    if (!std.unicode.utf8ValidateSlice(name)) return .invalid_utf8;
    for (name) |c| {
        if (c < 0x20 or c == 0x7f) return .control_character;
        if (c == '\\') return .backslash;
    }
    if (name[0] == '/' or (name.len >= 2 and name[1] == ':')) return .absolute;
    var parts = mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| if (mem.eql(u8, part, "..")) return .parent_traversal;
    return null;
}

/// Whether `name` has an empty component or a `.`, other than a final empty
/// one that marks a directory.
fn needsTidying(name: []const u8) bool {
    var parts = mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (mem.eql(u8, part, ".") or (part.len == 0 and parts.peek() != null)) return true;
    }
    return false;
}

/// `name` without its empty and `.` components, which every reader treats as
/// not there; a final `/` stays.
fn tidy(a: mem.Allocator, name: []const u8) mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var parts = mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or mem.eql(u8, part, ".")) continue;
        if (out.items.len != 0) try out.append(a, '/');
        try out.appendSlice(a, part);
    }
    if (out.items.len != 0 and mem.endsWith(u8, name, "/")) try out.append(a, '/');
    return out.toOwnedSlice(a);
}

/// A safe relative path for an entry that is only listed and read, never
/// written: `name` itself, or without a leading `/`, and without empty and `.`
/// components, and with `/` for `\`, or else `entry<number>` with the same
/// extension. `a` should be an arena; the result may be `name`.
pub fn safeName(a: mem.Allocator, name: []const u8, number: u64) mem.Allocator.Error![]const u8 {
    if (checkName(name) == null and !mem.startsWith(u8, name, "./") and !needsTidying(name)) return name;
    var rest = name;
    if (mem.indexOfScalar(u8, rest, '\\') != null) {
        const turned = try a.dupe(u8, rest);
        mem.replaceScalar(u8, turned, '\\', '/');
        rest = turned;
    }
    if (needsTidying(rest) or mem.startsWith(u8, rest, "/")) rest = try tidy(a, rest);
    if (rest.len != 0 and checkName(rest) == null) return rest;
    var extension = std.fs.path.extension(name);
    if (extension.len > 8 or checkName(extension) != null) extension = "";
    return std.fmt.allocPrint(a, "entry{d}{s}", .{ number, extension });
}

fn directoryError(diag: ?*Diagnostic, err: anyerror) Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    Diagnostic.report(diag, .directory_unreadable, "", null);
    Diagnostic.locate(diag, 0, 0, @errorName(err));
    return error.InvalidArchive;
}

fn fail(diag: ?*Diagnostic, code: diagnostics.Code, resource: []const u8, offset: ?u64, err: Error) Error {
    Diagnostic.report(diag, code, resource, offset);
    return err;
}

fn rd16(b: []const u8) u16 {
    return mem.readInt(u16, b[0..2], .little);
}

fn rd32(b: []const u8) u32 {
    return mem.readInt(u32, b[0..4], .little);
}

fn rd64(b: []const u8) u64 {
    return mem.readInt(u64, b[0..8], .little);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// Builds a ZIP in memory for tests. Entries are written as given: the caller
/// supplies the compressed bytes and may declare wrong sizes to test the reader.
pub const TestZip = struct {
    out: std.ArrayList(u8) = .empty,
    central: std.ArrayList(u8) = .empty,
    count: u16 = 0,

    pub const Spec = struct {
        name: []const u8,
        data: []const u8, // as stored in the file
        method: u16 = 0,
        usize_: ?u32 = null, // declared; defaults to data.len
        crc: ?u32 = null, // declared; defaults to the CRC of `plain`
        plain: ?[]const u8 = null, // what it inflates to; defaults to data
        flags: u16 = 0,
        /// Put both sizes and the offset in a ZIP64 extra field.
        zip64: bool = false,
    };

    fn add(z: *TestZip, s: Spec) !void {
        const gpa = testing.allocator;
        const plain = s.plain orelse s.data;
        const crc = s.crc orelse std.hash.Crc32.hash(plain);
        const usize_ = s.usize_ orelse @as(u32, @intCast(plain.len));
        const off: u32 = @intCast(z.out.items.len);
        try z.out.appendSlice(gpa, lfh_sig);
        try z.put(gpa, &z.out, u16, 20);
        try z.put(gpa, &z.out, u16, s.flags);
        try z.put(gpa, &z.out, u16, s.method);
        try z.put(gpa, &z.out, u32, 0); // time, date
        try z.put(gpa, &z.out, u32, crc);
        try z.put(gpa, &z.out, u32, @intCast(s.data.len));
        try z.put(gpa, &z.out, u32, usize_);
        try z.put(gpa, &z.out, u16, @intCast(s.name.len));
        try z.put(gpa, &z.out, u16, 0);
        try z.out.appendSlice(gpa, s.name);
        try z.out.appendSlice(gpa, s.data);

        try z.central.appendSlice(gpa, cdh_sig);
        try z.put(gpa, &z.central, u16, 20);
        try z.put(gpa, &z.central, u16, 20);
        try z.put(gpa, &z.central, u16, s.flags);
        try z.put(gpa, &z.central, u16, s.method);
        try z.put(gpa, &z.central, u32, 0);
        try z.put(gpa, &z.central, u32, crc);
        const max32 = std.math.maxInt(u32);
        try z.put(gpa, &z.central, u32, if (s.zip64) max32 else @intCast(s.data.len));
        try z.put(gpa, &z.central, u32, if (s.zip64) max32 else usize_);
        try z.put(gpa, &z.central, u16, @intCast(s.name.len));
        try z.put(gpa, &z.central, u16, if (s.zip64) 28 else 0); // extra
        try z.put(gpa, &z.central, u16, 0); // comment
        try z.put(gpa, &z.central, u16, 0); // disk
        try z.put(gpa, &z.central, u16, 0); // internal attributes
        try z.put(gpa, &z.central, u32, 0); // external attributes
        try z.put(gpa, &z.central, u32, if (s.zip64) max32 else off);
        try z.central.appendSlice(gpa, s.name);
        if (s.zip64) {
            try z.put(gpa, &z.central, u16, zip64_extra_id);
            try z.put(gpa, &z.central, u16, 24);
            try z.put(gpa, &z.central, u64, usize_);
            try z.put(gpa, &z.central, u64, s.data.len);
            try z.put(gpa, &z.central, u64, off);
        }
        z.count += 1;
    }

    fn finish(z: *TestZip) ![]u8 {
        const gpa = testing.allocator;
        const cd_off: u32 = @intCast(z.out.items.len);
        try z.out.appendSlice(gpa, z.central.items);
        try z.out.appendSlice(gpa, eocd_sig);
        try z.put(gpa, &z.out, u16, 0);
        try z.put(gpa, &z.out, u16, 0);
        try z.put(gpa, &z.out, u16, z.count);
        try z.put(gpa, &z.out, u16, z.count);
        try z.put(gpa, &z.out, u32, @intCast(z.central.items.len));
        try z.put(gpa, &z.out, u32, cd_off);
        try z.put(gpa, &z.out, u16, 0);
        return z.out.toOwnedSlice(gpa);
    }

    /// Like `finish`, with a ZIP64 record and locator, and every classic
    /// field of the end record all-ones.
    fn finishZip64(z: *TestZip) ![]u8 {
        const gpa = testing.allocator;
        const cd_off = z.out.items.len;
        try z.out.appendSlice(gpa, z.central.items);
        const record = z.out.items.len;
        try z.out.appendSlice(gpa, zip64_eocd_sig);
        try z.put(gpa, &z.out, u64, zip64_eocd_len - 12);
        try z.put(gpa, &z.out, u16, 45);
        try z.put(gpa, &z.out, u16, 45);
        try z.put(gpa, &z.out, u32, 0);
        try z.put(gpa, &z.out, u32, 0);
        try z.put(gpa, &z.out, u64, z.count);
        try z.put(gpa, &z.out, u64, z.count);
        try z.put(gpa, &z.out, u64, z.central.items.len);
        try z.put(gpa, &z.out, u64, cd_off);
        try z.out.appendSlice(gpa, zip64_locator_sig);
        try z.put(gpa, &z.out, u32, 0);
        try z.put(gpa, &z.out, u64, record);
        try z.put(gpa, &z.out, u32, 1);
        try z.out.appendSlice(gpa, eocd_sig);
        try z.out.appendNTimes(gpa, 0xff, 16);
        try z.put(gpa, &z.out, u16, 0);
        return z.out.toOwnedSlice(gpa);
    }

    fn put(_: *TestZip, gpa: mem.Allocator, list: *std.ArrayList(u8), comptime T: type, v: T) !void {
        var b: [@sizeOf(T)]u8 = undefined;
        mem.writeInt(T, &b, v, .little);
        try list.appendSlice(gpa, &b);
    }

    fn deinit(z: *TestZip) void {
        z.out.deinit(testing.allocator);
        z.central.deinit(testing.allocator);
    }
};

/// Builds a ZIP in memory; the caller frees the result with `std.testing.allocator`. For tests of
/// code that sits on top of this reader.
pub fn testArchive(specs: []const TestZip.Spec) ![]u8 {
    var z: TestZip = .{};
    defer z.deinit();
    for (specs) |s| try z.add(s);
    return z.finish();
}

/// Raw DEFLATE of "a" (fixed Huffman block).
const deflate_a = [_]u8{ 0x4b, 0x04, 0x00 };

test "stored and deflated entries" {
    var z: TestZip = .{};
    defer z.deinit();
    try z.add(.{ .name = "mimetype", .data = "application/epub+zip" });
    try z.add(.{ .name = "a.txt", .data = &deflate_a, .method = 8, .plain = "a" });
    const file = try z.finish();
    defer testing.allocator.free(file);

    var ar = try Archive.open(testing.allocator, file, .{}, null);
    defer ar.deinit();
    try testing.expectEqual(@as(usize, 2), ar.entries.len);
    try testing.expectEqualStrings("mimetype", ar.entries[0].name);

    const m = try ar.readByName(testing.allocator, "mimetype", null);
    defer testing.allocator.free(m);
    try testing.expectEqualStrings("application/epub+zip", m);
    const a = try ar.readByName(testing.allocator, "a.txt", null);
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("a", a);
}

test "empty archive opens with no entries" {
    var z: TestZip = .{};
    defer z.deinit();
    const file = try z.finish();
    defer testing.allocator.free(file);
    var ar = try Archive.open(testing.allocator, file, .{}, null);
    defer ar.deinit();
    try testing.expectEqual(@as(usize, 0), ar.entries.len);
}

test "not a zip, truncated, empty" {
    var d: Diagnostic = .{};
    try testing.expectError(error.InvalidArchive, Archive.open(testing.allocator, "", .{}, &d));
    try testing.expectEqual(diagnostics.Code.zip_not_an_archive, d.code.?);
    try testing.expectError(error.InvalidArchive, Archive.open(testing.allocator, "hello, this is not a zip file at all", .{}, null));

    var z: TestZip = .{};
    defer z.deinit();
    try z.add(.{ .name = "a", .data = "x" });
    const file = try z.finish();
    defer testing.allocator.free(file);
    // Every proper prefix must fail cleanly (no crash, no success).
    for (0..file.len) |n| {
        if (Archive.open(testing.allocator, file[0..n], .{}, null)) |*ok| {
            var a = ok.*;
            a.deinit();
            return error.TestExpectedFailure;
        } else |_| {}
    }
}

test "entry count claiming more than the directory holds is rejected before allocating" {
    var z: TestZip = .{};
    defer z.deinit();
    try z.add(.{ .name = "a", .data = "x" });
    const file = try z.finish();
    defer testing.allocator.free(file);
    const p = findEocd(file).?;
    mem.writeInt(u16, file[p + 8 ..][0..2], 60000, .little);
    mem.writeInt(u16, file[p + 10 ..][0..2], 60000, .little);
    var d: Diagnostic = .{};
    try testing.expectError(error.InvalidArchive, Archive.open(testing.allocator, file, .{}, &d));
    try testing.expectEqual(diagnostics.Code.zip_corrupt, d.code.?);
}

test "duplicate names are rejected" {
    var z: TestZip = .{};
    defer z.deinit();
    try z.add(.{ .name = "a", .data = "x" });
    try z.add(.{ .name = "a", .data = "y" });
    const file = try z.finish();
    defer testing.allocator.free(file);
    var d: Diagnostic = .{};
    try testing.expectError(error.InvalidArchive, Archive.open(testing.allocator, file, .{}, &d));
    try testing.expectEqual(diagnostics.Code.zip_duplicate_entry, d.code.?);
}

test "unsafe names are listed but cannot be read" {
    const bad = [_]struct { []const u8, NameProblem }{
        .{ "../evil", .parent_traversal },
        .{ "a/../../evil", .parent_traversal },
        .{ "/etc/passwd", .absolute },
        .{ "C:/x", .absolute },
        .{ "a\\b", .backslash },
        .{ "a\x00b", .control_character },
        .{ "a\xffb", .invalid_utf8 },
    };
    for (bad) |case| {
        try testing.expectEqual(case[1], checkName(case[0]).?);
    }
    try testing.expectEqual(NameProblem.empty, checkName("").?);
    try testing.expect(checkName("OEBPS/ch1.xhtml") == null);
    try testing.expect(checkName("META-INF/") == null);
    try testing.expect(checkName("a..b/c") == null);

    var z: TestZip = .{};
    defer z.deinit();
    try z.add(.{ .name = "../evil", .data = "x" });
    const file = try z.finish();
    defer testing.allocator.free(file);
    var ar = try Archive.open(testing.allocator, file, .{}, null);
    defer ar.deinit();
    var d: Diagnostic = .{};
    try testing.expectError(error.UnsafePath, ar.readByName(testing.allocator, "../evil", &d));
    try testing.expectEqual(diagnostics.Code.zip_unsafe_path, d.code.?);
}

test "declared size and checksum are enforced" {
    var z: TestZip = .{};
    defer z.deinit();
    try z.add(.{ .name = "short", .data = "abc", .usize_ = 5 }); // stored, header lies
    try z.add(.{ .name = "crc", .data = "abc", .crc = 1 });
    try z.add(.{ .name = "defl_big", .data = &deflate_a, .method = 8, .plain = "a", .usize_ = 2 });
    try z.add(.{ .name = "defl_small", .data = &deflate_a, .method = 8, .plain = "", .usize_ = 0, .crc = 0 });
    const file = try z.finish();
    defer testing.allocator.free(file);
    var ar = try Archive.open(testing.allocator, file, .{}, null);
    defer ar.deinit();
    var d: Diagnostic = .{};
    try testing.expectError(error.CorruptEntry, ar.readByName(testing.allocator, "short", &d));
    try testing.expectEqual(diagnostics.Code.zip_size_mismatch, d.code.?);
    try testing.expectError(error.CorruptEntry, ar.readByName(testing.allocator, "crc", &d));
    try testing.expectEqual(diagnostics.Code.zip_checksum_mismatch, d.code.?);
    try testing.expectError(error.CorruptEntry, ar.readByName(testing.allocator, "defl_big", &d));
    try testing.expectEqual(diagnostics.Code.zip_size_mismatch, d.code.?);
    try testing.expectError(error.CorruptEntry, ar.readByName(testing.allocator, "defl_small", &d));
    try testing.expectEqual(diagnostics.Code.zip_size_mismatch, d.code.?);
}

test "garbage deflate data fails cleanly" {
    var z: TestZip = .{};
    defer z.deinit();
    try z.add(.{ .name = "g", .data = "\xff\xff\xff\xff", .method = 8, .plain = "x" });
    const file = try z.finish();
    defer testing.allocator.free(file);
    var ar = try Archive.open(testing.allocator, file, .{}, null);
    defer ar.deinit();
    try testing.expectError(error.CorruptEntry, ar.readByName(testing.allocator, "g", null));
}

test "limits: entry size, total inflated, entry count, name length, archive size" {
    var z: TestZip = .{};
    defer z.deinit();
    try z.add(.{ .name = "ten", .data = "0123456789" });
    try z.add(.{ .name = "huge", .data = "x", .usize_ = 0x7fff_ffff }); // header claims 2 GiB
    const file = try z.finish();
    defer testing.allocator.free(file);

    var ar = try Archive.open(testing.allocator, file, .{ .max_entry_bytes = 100 }, null);
    defer ar.deinit();
    var d: Diagnostic = .{};
    // A lying header is stopped by the limit before any allocation (the
    // testing allocator would fail the test on a 2 GiB request or a leak).
    try testing.expectError(error.LimitExceeded, ar.readByName(testing.allocator, "huge", &d));
    try testing.expectEqual(diagnostics.Code.limit_entry_bytes, d.code.?);

    var small = try Archive.open(testing.allocator, file, .{ .max_inflated_bytes = 25, .max_entry_bytes = 100 }, null);
    defer small.deinit();
    for (0..2) |_| testing.allocator.free(try small.readByName(testing.allocator, "ten", null));
    try testing.expectError(error.LimitExceeded, small.readByName(testing.allocator, "ten", &d));
    try testing.expectEqual(diagnostics.Code.limit_inflated_bytes, d.code.?);

    try testing.expectError(error.LimitExceeded, Archive.open(testing.allocator, file, .{ .max_archive_entries = 1 }, &d));
    try testing.expectEqual(diagnostics.Code.limit_archive_entries, d.code.?);
    try testing.expectError(error.LimitExceeded, Archive.open(testing.allocator, file, .{ .max_name_bytes = 2 }, &d));
    try testing.expectEqual(diagnostics.Code.limit_name_bytes, d.code.?);
    try testing.expectError(error.LimitExceeded, Archive.open(testing.allocator, file, .{ .max_archive_bytes = 10 }, &d));
    try testing.expectEqual(diagnostics.Code.limit_archive_bytes, d.code.?);
}

test "unsupported: encryption, method, multi-disk" {
    var z: TestZip = .{};
    defer z.deinit();
    try z.add(.{ .name = "enc", .data = "x", .flags = 1 });
    try z.add(.{ .name = "bz", .data = "x", .method = 12 });
    const file = try z.finish();
    defer testing.allocator.free(file);
    var ar = try Archive.open(testing.allocator, file, .{}, null);
    defer ar.deinit();
    var d: Diagnostic = .{};
    try testing.expectError(error.Unsupported, ar.readByName(testing.allocator, "enc", &d));
    try testing.expectEqual(diagnostics.Code.zip_encrypted, d.code.?);
    try testing.expectError(error.Unsupported, ar.readByName(testing.allocator, "bz", &d));
    try testing.expectEqual(diagnostics.Code.zip_compression_method, d.code.?);
    try testing.expectError(error.EntryNotFound, ar.readByName(testing.allocator, "nope", &d));
    try testing.expectEqual(diagnostics.Code.zip_entry_not_found, d.code.?);

    const p = findEocd(file).?;
    const copy = try testing.allocator.dupe(u8, file);
    defer testing.allocator.free(copy);
    mem.writeInt(u16, copy[p + 4 ..][0..2], 1, .little);
    try testing.expectError(error.Unsupported, Archive.open(testing.allocator, copy, .{}, &d));
    try testing.expectEqual(diagnostics.Code.zip_multi_disk, d.code.?);
}

test "a comment after the record is found, with a record-like string in it" {
    var z: TestZip = .{};
    defer z.deinit();
    try z.add(.{ .name = "a", .data = "x" });
    const plain = try z.finish();
    defer testing.allocator.free(plain);
    const p = findEocd(plain).?;
    // Append a comment that itself contains a bogus end record.
    const comment = "PK\x05\x06" ++ ("\x00" ++ "\x00" ++ "\x00" ++ "\x00" ++ "\x00" ++ "\x00" ++ "\x00" ++ "\x00" ++ "\x00" ++ "\x00" ++ "\x00" ++ "\x00" ++ "\x00" ++ "\x00" ++ "\x00" ++ "\x00") ++ "tail";
    var with = try testing.allocator.alloc(u8, plain.len + comment.len);
    defer testing.allocator.free(with);
    @memcpy(with[0..plain.len], plain);
    @memcpy(with[plain.len..], comment);
    mem.writeInt(u16, with[p + 20 ..][0..2], comment.len, .little);
    var ar = try Archive.open(testing.allocator, with, .{}, null);
    defer ar.deinit();
    try testing.expectEqual(@as(usize, 1), ar.entries.len);
}

test "stray bytes after the archive are tolerated and counted" {
    var z: TestZip = .{};
    defer z.deinit();
    try z.add(.{ .name = "a", .data = "x" });
    const plain = try z.finish();
    defer testing.allocator.free(plain);
    const with = try testing.allocator.alloc(u8, plain.len + 3);
    defer testing.allocator.free(with);
    @memcpy(with[0..plain.len], plain);
    @memcpy(with[plain.len..], "\xba\x00\x01");
    var ar = try Archive.open(testing.allocator, with, .{}, null);
    defer ar.deinit();
    try testing.expectEqual(@as(u64, 3), ar.trailing_bytes);
    try testing.expectEqual(@as(usize, 1), ar.entries.len);
}

test "a record-like string in the comment is trusted only if its length fits" {
    var z: TestZip = .{};
    defer z.deinit();
    try z.add(.{ .name = "a", .data = "x" });
    try z.add(.{ .name = "b", .data = "y" });
    const plain = try z.finish();
    defer testing.allocator.free(plain);
    const p = findEocd(plain).?;
    // The real record's comment holds a copy of the record with a count of 1.
    var comment: [eocd_len + 4]u8 = undefined;
    @memcpy(comment[0..eocd_len], plain[p..][0..eocd_len]);
    mem.writeInt(u16, comment[8..10], 1, .little);
    mem.writeInt(u16, comment[10..12], 1, .little);
    @memcpy(comment[eocd_len..], "tail");
    const with = try testing.allocator.alloc(u8, plain.len + comment.len);
    defer testing.allocator.free(with);
    @memcpy(with[0..plain.len], plain);
    @memcpy(with[plain.len..], &comment);
    mem.writeInt(u16, with[p + 20 ..][0..2], comment.len, .little);
    // The copy has no comment of its own: it ends before the end of the file,
    // so the real record, which does, is the one used.
    try testing.expectEqual(p, findEocd(with).?);
    var ar = try Archive.open(testing.allocator, with, .{}, null);
    defer ar.deinit();
    try testing.expectEqual(2, ar.entries.len);
    // With a comment length that runs to the end, it is the later one that
    // fits exactly, and the one found, as it is for a reader that takes the
    // last signature. This is what the comment of `findEocd` says.
    mem.writeInt(u16, with[plain.len + 20 ..][0..2], 4, .little);
    try testing.expectEqual(plain.len, findEocd(with).?);
}

test "the directory holds the entries counted, and ends where the end record begins" {
    var z: TestZip = .{};
    defer z.deinit();
    try z.add(.{ .name = "mimetype", .data = "application/epub+zip" });
    try z.add(.{ .name = "hidden.txt", .data = "h" });
    const plain = try z.finish();
    defer testing.allocator.free(plain);
    const p = findEocd(plain).?;
    var d: Diagnostic = .{};
    {
        var ok = try Archive.open(testing.allocator, plain, .{}, null);
        defer ok.deinit();
        try testing.expectEqual(2, ok.entries.len);
    }
    // A count of one: a reader that goes by the directory's size would see
    // two entries, this one would see one.
    const fewer = try testing.allocator.dupe(u8, plain);
    defer testing.allocator.free(fewer);
    mem.writeInt(u16, fewer[p + 8 ..][0..2], 1, .little);
    mem.writeInt(u16, fewer[p + 10 ..][0..2], 1, .little);
    try testing.expectError(error.InvalidArchive, Archive.open(testing.allocator, fewer, .{}, &d));
    try testing.expectEqual(diagnostics.Code.zip_corrupt, d.code.?);
    // Bytes between the directory and the end record: a reader that looks for
    // the directory from the end record backwards would find another one.
    const gap = try testing.allocator.alloc(u8, plain.len + 5);
    defer testing.allocator.free(gap);
    @memcpy(gap[0..p], plain[0..p]);
    @memcpy(gap[p..][0..5], "junk!");
    @memcpy(gap[p + 5 ..], plain[p..]);
    try testing.expectError(error.InvalidArchive, Archive.open(testing.allocator, gap, .{}, &d));
    try testing.expectEqual(diagnostics.Code.zip_corrupt, d.code.?);
    // A digital signature record (§4.3.13) may stand there.
    @memcpy(gap[p..][0..5], "PK\x05\x05\x00");
    var signed = try Archive.open(testing.allocator, gap, .{}, null);
    defer signed.deinit();
    try testing.expectEqual(2, signed.entries.len);
}

test "safe names: no empty or dot components" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "a/./1.jpg", "a/1.jpg" },
        .{ "a//2.jpg", "a/2.jpg" },
        .{ "b/.//4.jpg", "b/4.jpg" },
        .{ "./x.jpg", "x.jpg" },
        .{ "/x.jpg", "x.jpg" },
        .{ "//./x.jpg", "x.jpg" },
        .{ "a\\.\\b\\c.jpg", "a/b/c.jpg" },
        .{ "fine/name.jpg", "fine/name.jpg" },
        .{ "dir/", "dir/" },
        .{ "a//", "a/" },
        // What cannot be made safe becomes entry<number> with its extension.
        .{ "../1.jpg", "entry7.jpg" },
        .{ "a/../1.png", "entry7.png" },
        .{ ".", "entry7" },
        .{ "", "entry7" },
        .{ "./", "entry7" },
        .{ "C:/x.gif", "entry7.gif" },
    }) |case| {
        try testing.expectEqualStrings(case[1], try safeName(a, case[0], 7));
    }
}

test "case-insensitive lookup of a name longer than the buffer" {
    var long: [1000]u8 = @splat('x');
    @memcpy(long[0..4], "Book");
    var upper = long;
    @memcpy(upper[0..4], "BOOK");
    const file = try testArchive(&.{.{ .name = &long, .data = "x" }});
    defer testing.allocator.free(file);
    var ar = try Archive.open(testing.allocator, file, .{}, null);
    defer ar.deinit();
    try testing.expectEqualStrings(&long, (try ar.findIgnoreCase(&upper)).?.name);
    try testing.expectEqual(null, try ar.findIgnoreCase(upper[0..999]));
}

test "case-insensitive lookup answers only when unambiguous" {
    var z: TestZip = .{};
    defer z.deinit();
    try z.add(.{ .name = "Book/Text.HTML", .data = "x" });
    try z.add(.{ .name = "a", .data = "1" });
    try z.add(.{ .name = "A", .data = "2" });
    const file = try z.finish();
    defer testing.allocator.free(file);
    var ar = try Archive.open(testing.allocator, file, .{}, null);
    defer ar.deinit();
    try testing.expectEqualStrings("Book/Text.HTML", (try ar.findIgnoreCase("book/text.html")).?.name);
    try testing.expectEqualStrings("Book/Text.HTML", (try ar.findIgnoreCase("Book/Text.HTML")).?.name);
    try testing.expect((try ar.findIgnoreCase("nothing")) == null);
    try testing.expectEqualStrings("a", (try ar.findIgnoreCase("a")).?.name); // exact wins
    try testing.expect((try ar.findIgnoreCase("a\x00")) == null);
    var ar2 = try Archive.open(testing.allocator, file, .{}, null);
    defer ar2.deinit();
    try testing.expect((try ar2.findIgnoreCase("aA")) == null);
    // "a" and "A" collide when folded; only an exact name can find them.
    try testing.expect(ar2.find("A") != null);
    var buf: [2000]u8 = @splat('x');
    try testing.expect((try ar2.findIgnoreCase(&buf)) == null);
}

/// A two-entry ZIP64 archive; the caller frees it.
fn testZip64() ![]u8 {
    var z: TestZip = .{};
    defer z.deinit();
    try z.add(.{ .name = "mimetype", .data = "application/epub+zip", .zip64 = true });
    try z.add(.{ .name = "a.txt", .data = &deflate_a, .method = 8, .plain = "a", .zip64 = true });
    return z.finishZip64();
}

test "zip64 end record and extra fields" {
    const file = try testZip64();
    defer testing.allocator.free(file);
    var ar = try Archive.open(testing.allocator, file, .{}, null);
    defer ar.deinit();
    try testing.expectEqual(@as(usize, 2), ar.entries.len);
    try testing.expectEqual(@as(u64, 0), ar.trailing_bytes);
    try testing.expectEqual(@as(u64, 1), ar.find("a.txt").?.uncompressed_size);
    const a = try ar.readByName(testing.allocator, "a.txt", null);
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("a", a);

    var d: Diagnostic = .{};
    try testing.expectError(error.LimitExceeded, Archive.open(testing.allocator, file, .{ .max_archive_entries = 1 }, &d));
    try testing.expectEqual(diagnostics.Code.limit_archive_entries, d.code.?);
}

test "zip64: damaged or contradictory structures are rejected" {
    const file = try testZip64();
    defer testing.allocator.free(file);
    const work = try testing.allocator.dupe(u8, file);
    defer testing.allocator.free(work);
    const eocd = findEocd(file).?;
    const locator = eocd - zip64_locator_len;
    const record = locator - zip64_eocd_len;
    const max = std.math.maxInt(u64);

    const Case = struct { at: usize, value: u64, len: usize, code: diagnostics.Code };
    const cases = [_]Case{
        .{ .at = locator + 8, .value = max, .len = 8, .code = .zip_zip64 }, // record offset
        .{ .at = locator + 8, .value = 0, .len = 8, .code = .zip_zip64 }, // not a record there
        .{ .at = locator + 16, .value = 2, .len = 4, .code = .zip_multi_disk },
        .{ .at = record + 4, .value = max, .len = 8, .code = .zip_zip64 }, // record size
        .{ .at = record + 32, .value = max, .len = 8, .code = .zip_multi_disk }, // entry total
        .{ .at = record + 40, .value = max, .len = 8, .code = .zip_truncated }, // directory size
        .{ .at = record + 48, .value = max, .len = 8, .code = .zip_truncated }, // directory offset
        .{ .at = eocd + 10, .value = 1, .len = 2, .code = .zip_zip64 }, // disagrees with 2
    };
    for (cases) |c| {
        @memcpy(work, file);
        var b: [8]u8 = undefined;
        mem.writeInt(u64, &b, c.value, .little);
        @memcpy(work[c.at..][0..c.len], b[0..c.len]);
        var d: Diagnostic = .{};
        if (Archive.open(testing.allocator, work, .{}, &d)) |ok| {
            var a = ok;
            a.deinit();
            return error.TestExpectedFailure;
        } else |_| {}
        try testing.expectEqual(c.code, d.code.?);
    }

    // Huge counts that agree with each other stop at the limit, not at the
    // allocator.
    @memcpy(work, file);
    mem.writeInt(u64, work[record + 24 ..][0..8], max, .little);
    mem.writeInt(u64, work[record + 32 ..][0..8], max, .little);
    try testing.expectError(error.LimitExceeded, Archive.open(testing.allocator, work, .{}, null));
}

test "zip64: 64-bit entry values cannot overflow the bounds checks" {
    const file = try testZip64();
    defer testing.allocator.free(file);
    const p = mem.indexOf(u8, file, cdh_sig).?;
    // First entry's extra data: id, length, then size, compressed size, offset.
    const extra = p + cdh_len + "mimetype".len + 4;
    for ([_]usize{ extra + 8, extra + 16 }) |at| {
        mem.writeInt(u64, file[at..][0..8], std.math.maxInt(u64), .little);
        var ar = try Archive.open(testing.allocator, file, .{}, null);
        defer ar.deinit();
        var d: Diagnostic = .{};
        if (ar.readByName(testing.allocator, "mimetype", &d)) |data| {
            testing.allocator.free(data);
            return error.TestExpectedFailure;
        } else |_| {}
        try testing.expectEqual(diagnostics.Code.zip_truncated, d.code.?);
    }
}

test "zip64 extra field: only all-ones fields, in order" {
    const max32 = std.math.maxInt(u32);
    const classic: Wide = .{ .uncompressed_size = 7, .compressed_size = max32, .local_header_offset = max32, .disk = 0 };
    // An unrelated field first, then compressed size and offset.
    const extra = "\x55\x54\x01\x00z" ++ "\x01\x00\x10\x00" ++ "\x02\x00\x00\x00\x00\x00\x00\x00" ++ "\x03\x00\x00\x00\x00\x00\x00\x00";
    const got = zip64Extra(extra, classic).?;
    try testing.expectEqual(@as(u64, 7), got.uncompressed_size);
    try testing.expectEqual(@as(u64, 2), got.compressed_size);
    try testing.expectEqual(@as(u64, 3), got.local_header_offset);

    try testing.expect(zip64Extra("", classic) == null); // missing
    try testing.expect(zip64Extra(extra[0 .. extra.len - 1], classic) == null); // overruns
    try testing.expect(zip64Extra("\x01\x00\x00\x00", classic) == null); // too short
    try testing.expect(zip64Extra(extra ++ extra, classic) == null); // twice
    // Not needed, so not parsed: junk extra data stays harmless.
    const small: Wide = .{ .uncompressed_size = 1, .compressed_size = 1, .local_header_offset = 0, .disk = 0 };
    try testing.expect(zip64Extra("\x01\x00\xff\xff", small) != null);
}

test "65535 entries without zip64 is an ordinary field value" {
    var z: TestZip = .{};
    defer z.deinit();
    try z.add(.{ .name = "a", .data = "x" });
    const file = try z.finish();
    defer testing.allocator.free(file);
    const p = findEocd(file).?;
    @memset(file[p + 8 ..][0..4], 0xff);
    var d: Diagnostic = .{};
    // The count is taken literally and the directory is too small for it.
    try testing.expectError(error.InvalidArchive, Archive.open(testing.allocator, file, .{}, &d));
    try testing.expectEqual(diagnostics.Code.zip_corrupt, d.code.?);
}

test "a local header that disagrees with the central directory is refused" {
    var z: TestZip = .{};
    defer z.deinit();
    try z.add(.{ .name = "a", .data = "x" });
    const file = try z.finish();
    defer testing.allocator.free(file);
    const work = try testing.allocator.dupe(u8, file);
    defer testing.allocator.free(work);

    // Method, CRC-32, compressed size, size and name in the local header.
    for ([_]usize{ 8, 14, 18, 22, lfh_len }) |at| {
        @memcpy(work, file);
        work[at] ^= 1;
        var ar = try Archive.open(testing.allocator, work, .{}, null);
        defer ar.deinit();
        var d: Diagnostic = .{};
        try testing.expectError(error.InvalidArchive, ar.readByName(testing.allocator, "a", &d));
        try testing.expectEqual(diagnostics.Code.zip_header_mismatch, d.code.?);
    }

    // With bit 3 set the local sizes and CRC-32 are allowed to be zero.
    @memcpy(work, file);
    work[6] |= 8;
    @memset(work[14..26], 0);
    var ar = try Archive.open(testing.allocator, work, .{}, null);
    defer ar.deinit();
    testing.allocator.free(try ar.readByName(testing.allocator, "a", null));
}

test "fuzz: random corruption never crashes" {
    var z: TestZip = .{};
    defer z.deinit();
    try z.add(.{ .name = "mimetype", .data = "application/epub+zip" });
    try z.add(.{ .name = "a.txt", .data = &deflate_a, .method = 8, .plain = "a" });
    const classic = try z.finish();
    defer testing.allocator.free(classic);
    const wide = try testZip64();
    defer testing.allocator.free(wide);
    var prng = std.Random.DefaultPrng.init(0xEB00C);
    const rnd = prng.random();
    for ([_][]const u8{ classic, wide }) |file| {
        const work = try testing.allocator.dupe(u8, file);
        defer testing.allocator.free(work);
        for (0..3000) |_| {
            @memcpy(work, file);
            for (0..1 + rnd.uintLessThan(usize, 4)) |_| work[rnd.uintLessThan(usize, work.len)] = rnd.int(u8);
            var ar = Archive.open(testing.allocator, work, .{}, null) catch continue;
            defer ar.deinit();
            for (ar.entries) |*e| {
                if (ar.read(testing.allocator, e, null)) |data| testing.allocator.free(data) else |_| {}
            }
        }
    }
}
