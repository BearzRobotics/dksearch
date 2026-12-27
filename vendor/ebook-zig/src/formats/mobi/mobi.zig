// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! MOBI (Mobipocket) books: headers, EXTH metadata, text records.
//!
//! Mobipocket has no published specification. Everything here follows the
//! community documentation (https://wiki.mobileread.com/wiki/MOBI) and is
//! checked against real DRM-free files, which is the only ground truth there
//! is; see docs/standards.md. Offsets below are from the start of record 0.
//!
//! Layout used (all integers big-endian):
//!   0   PalmDOC header (16 bytes): compression u16, text length u32 @4,
//!       text record count u16 @8, record size u16 @10, encryption u16 @12
//!   16  "MOBI", header length u32 @20, type @24, text encoding u32 @28
//!       (1252 or 65001), unique id @32, file version @36, full name offset
//!       @84, full name length @88, first image record @108, EXTH flags @128
//!       (bit 6: an EXTH block follows the header), extra record flags @240
//!   16 + header length: "EXTH", length, count, then {type, length, data}...
//!
//! What this module does: parse and validate those, decompress PalmDOC (2) or
//! HUFF/CDIC (17480) text or return stored text (1), and convert the markup to
//! XHTML (`markup.zig`). What it does not: index records (NCX, INDX), KF8/AZW3
//! structures, decoding pictures. Encrypted books are reported, not read.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("../../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("../../limits.zig").Limits;
const palmdb = @import("palmdb.zig");
const markup = @import("markup.zig");
const huffcdic = @import("huffcdic.zig");
const index = @import("index.zig");

pub const Compression = enum(u16) {
    none = 1,
    palmdoc = 2,
    huff_cdic = 17480,
    _,
};

pub const Encoding = enum(u32) {
    cp1252 = 1252,
    utf8 = 65001,
    _,
};

/// One EXTH record. `data` borrows from the file.
pub const ExthRecord = struct {
    type: u32,
    data: []const u8,

    /// Meaning of the common record types (MobileRead wiki; third party).
    pub fn name(r: ExthRecord) ?[]const u8 {
        return switch (r.type) {
            100 => "author",
            101 => "publisher",
            103 => "description",
            104 => "isbn",
            105 => "subject",
            106 => "published",
            108 => "contributor",
            109 => "rights",
            112 => "source",
            113 => "asin",
            201 => "cover-offset",
            202 => "thumbnail-offset",
            503 => "updated-title",
            524 => "language",
            else => null,
        };
    }
};

pub const Mobi = struct {
    gpa: mem.Allocator,
    limits: Limits,
    db: palmdb.Database,
    /// The record that holds this header, which record numbers in it count
    /// from. Zero except for the KF8 half of a combined file.
    base: u32 = 0,
    compression: Compression,
    /// Declared length of the text once decompressed, in bytes.
    text_length: u32,
    /// Text records are records 1 ... `text_record_count`.
    text_record_count: u16,
    /// Uncompressed size of one text record (normally 4096).
    text_record_size: u16,
    /// PalmDOC header's encryption type: 0 none, 1 and 2 are Mobipocket DRM.
    encryption: u16,
    header_length: u32,
    mobi_type: u32,
    encoding: Encoding,
    /// MOBI file version: 6 for classic MOBI, 8 for KF8 (AZW3).
    version: u32,
    first_image_record: u32,
    /// First HUFF record and the number of HUFF + CDIC records (0 if none).
    huff_first: u32,
    huff_count: u32,
    /// 0 when the header is too short to have the field.
    extra_flags: u32,
    /// First record of each index, when the book has it. All but the table of
    /// contents are KF8's.
    ncx_index: ?u32,
    fdst_index: ?u32,
    skeleton_index: ?u32,
    fragment_index: ?u32,
    guide_index: ?u32,
    /// Title from the header's full-name field; borrows from the file.
    full_name: []const u8,
    exth: []ExthRecord,

    pub fn open(gpa: mem.Allocator, bytes: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Mobi {
        var db = try palmdb.Database.open(gpa, bytes, limits, diag);
        errdefer db.deinit();
        const palmdoc = mem.eql(u8, &db.type, "TEXt") and mem.eql(u8, &db.creator, "REAd");
        if (!palmdoc and (!mem.eql(u8, &db.type, "BOOK") or !mem.eql(u8, &db.creator, "MOBI"))) return fail(diag, .mobi_not_palmdb, 60, error.InvalidPublication);

        if (palmdoc) return openPalmDoc(gpa, db, limits, diag);
        return openAt(gpa, db, limits, diag, 0);
    }

    /// The header at record `base`. The result takes over `db`.
    fn openAt(gpa: mem.Allocator, db: palmdb.Database, limits: Limits, diag: ?*Diagnostic, base: u32) Error!Mobi {
        const r0 = db.record(base);
        if (r0.len < 16 + 24) return fail(diag, .mobi_truncated, db.offsets[base], error.InvalidPublication);
        if (!mem.eql(u8, r0[16..20], "MOBI")) return fail(diag, .mobi_header_invalid, db.offsets[base] + 16, error.InvalidPublication);
        const header_length = be32(r0[20..]);
        // The header must fit in the record and at least reach the fields read below.
        if (header_length < 24 or 16 + @as(u64, header_length) > r0.len) return fail(diag, .mobi_header_invalid, db.offsets[base] + 20, error.InvalidPublication);

        const text_length = be32(r0[4..]);
        const text_record_count = be16(r0[8..]);
        if (text_length > @min(limits.max_entry_bytes, limits.max_mobi_text)) return fail(diag, .limit_entry_bytes, db.offsets[base] + 4, error.LimitExceeded);
        if (@as(usize, text_record_count) + 1 > db.recordCount() - base) return fail(diag, .mobi_header_invalid, db.offsets[base] + 8, error.InvalidPublication);

        const hdr = r0[16..][0..header_length];
        const full_name = fullName(r0, hdr);
        const exth = try readExth(gpa, r0, hdr, diag, db.offsets[base]);
        return .{
            .gpa = gpa,
            .limits = limits,
            .db = db,
            .base = base,
            .compression = @fromBackingInt(@intCast(be16(r0[0..]))),
            .text_length = text_length,
            .text_record_count = text_record_count,
            .text_record_size = be16(r0[10..]),
            .encryption = be16(r0[12..]),
            .header_length = header_length,
            .mobi_type = be32(hdr[8..]),
            .encoding = @fromBackingInt(@intCast(be32(hdr[12..]))),
            .version = field(hdr, 20),
            .first_image_record = field(hdr, 92),
            .huff_first = field(hdr, 96),
            .huff_count = field(hdr, 100),
            // Only newer headers have the field (calibre and KindleUnpack both
            // check); older ones hold something else there.
            .extra_flags = if (field(hdr, 20) >= 5) field(hdr, 224) else 0,
            .ncx_index = recordIndex(hdr, 228),
            // Before KF8 these places hold other things.
            // With a count of 1 or less the number can be anything (libmobi
            // and KindleUnpack ignore it): the text is then one flow.
            .fdst_index = if (field(hdr, 20) == 8 and field(hdr, 180) > 1) recordIndex(hdr, 176) else null,
            .skeleton_index = if (field(hdr, 20) == 8) recordIndex(hdr, 236) else null,
            .fragment_index = if (field(hdr, 20) == 8) recordIndex(hdr, 232) else null,
            .guide_index = if (field(hdr, 20) == 8) recordIndex(hdr, 244) else null,
            .full_name = full_name,
            .exth = exth,
        };
    }

    /// A `TEXtREAd` database: the 16-byte header only. Mobipocket made books
    /// like this before it had a header of its own; their text is its markup.
    fn openPalmDoc(gpa: mem.Allocator, db: palmdb.Database, limits: Limits, diag: ?*Diagnostic) Error!Mobi {
        const r0 = db.record(0);
        if (r0.len < 16) return fail(diag, .mobi_truncated, db.offsets[0], error.InvalidPublication);
        const text_length = be32(r0[4..]);
        const text_record_count = be16(r0[8..]);
        if (text_length > @min(limits.max_entry_bytes, limits.max_mobi_text)) return fail(diag, .limit_entry_bytes, db.offsets[0] + 4, error.LimitExceeded);
        if (@as(usize, text_record_count) + 1 > db.recordCount()) return fail(diag, .mobi_header_invalid, db.offsets[0] + 8, error.InvalidPublication);
        return .{
            .gpa = gpa,
            .limits = limits,
            .db = db,
            .compression = @fromBackingInt(@intCast(be16(r0[0..]))),
            .text_length = text_length,
            .text_record_count = text_record_count,
            .text_record_size = be16(r0[10..]),
            // Bytes 12 to 15 are the reading position here.
            .encryption = 0,
            .header_length = 0,
            .mobi_type = 0,
            .encoding = .cp1252,
            .version = 0,
            // Pictures, when there are any, follow the text.
            .first_image_record = @as(u32, text_record_count) + 1,
            .huff_first = 0,
            .huff_count = 0,
            .extra_flags = 0,
            .ncx_index = null,
            .fdst_index = null,
            .skeleton_index = null,
            .fragment_index = null,
            .guide_index = null,
            .full_name = db.name,
            .exth = &.{},
        };
    }

    /// The start of the text, where a PalmDOC book keeps its Dublin Core
    /// elements; the caller frees it. Empty if it cannot be read.
    pub fn headText(m: *const Mobi, gpa: mem.Allocator) mem.Allocator.Error![]u8 {
        if (m.text_record_count == 0 or (m.compression != .none and m.compression != .palmdoc)) return gpa.alloc(u8, 0);
        const room = try gpa.alloc(u8, 16 << 10);
        defer gpa.free(room);
        const n = m.decodeRecord(1, null, room, null) catch 0;
        return gpa.dupe(u8, room[0..n]);
    }

    /// The KF8 book stored after the MOBI one in a combined file, or null.
    /// EXTH record 121 names its header record, after a `BOUNDARY` record.
    ///
    /// The result shares this book's records: end it with `discard`, or make
    /// it this book with `adopt`.
    pub fn kf8Half(m: *const Mobi, diag: ?*Diagnostic) Error!?Mobi {
        if (m.base != 0 or m.version >= 8) return null;
        const r = m.exthRecord(121) orelse return null;
        if (r.data.len != 4) return null;
        const base = be32(r.data);
        if (base == 0 or base >= m.db.recordCount()) return null;
        if (!mem.startsWith(u8, m.db.record(base - 1), "BOUNDARY")) return null;
        var half = try openAt(m.gpa, m.db, m.limits, diag, base);
        // Pictures and fonts are stored once, with the first book.
        half.first_image_record = m.first_image_record;
        return half;
    }

    /// Frees what a `kf8Half` that is not wanted holds of its own.
    pub fn discard(m: *const Mobi, half: Mobi) void {
        m.gpa.free(half.exth);
    }

    /// The record where pictures and fonts end. In a combined file they are
    /// stored once, before the `BOUNDARY` that starts the KF8 half, whichever
    /// half is read; the records after it are that half's own.
    pub fn mediaEnd(m: *const Mobi) u32 {
        if (m.base != 0) return m.base - 1;
        if (m.version < 8) if (m.exthRecord(121)) |r| if (r.data.len == 4) {
            const half = be32(r.data);
            if (half != 0 and half < m.db.recordCount() and mem.startsWith(u8, m.db.record(half - 1), "BOUNDARY")) return half - 1;
        };
        return @intCast(m.db.recordCount());
    }

    /// Replaces this book with its KF8 half.
    pub fn adopt(m: *Mobi, half: Mobi) void {
        m.gpa.free(m.exth);
        m.* = half;
    }

    pub fn deinit(m: *Mobi) void {
        m.gpa.free(m.exth);
        m.db.deinit();
        m.* = undefined;
    }

    /// First EXTH record of this type.
    pub fn exthRecord(m: *const Mobi, t: u32) ?ExthRecord {
        for (m.exth) |r| if (r.type == t) return r;
        return null;
    }

    /// The whole text, decompressed; the caller frees it with `gpa`. It is
    /// the book's markup (HTML-like) in `encoding`, not yet a document.
    pub fn text(m: *const Mobi, gpa: mem.Allocator, diag: ?*Diagnostic) Error![]u8 {
        if (m.encryption != 0) return fail(diag, .mobi_encrypted, m.db.offsets[m.base] + 12, error.Unsupported);
        switch (m.compression) {
            .none, .palmdoc, .huff_cdic => {},
            else => return fail(diag, .mobi_compression, m.db.offsets[m.base], error.Unsupported),
        }
        const full = m.flowsEnd();
        if (full > @min(m.limits.max_entry_bytes, m.limits.max_mobi_text)) return fail(diag, .limit_entry_bytes, m.db.offsets[m.base] + 4, error.LimitExceeded);
        // Room for a book whose records hold more than the header says: the
        // surplus is cut off below, as KindleUnpack and calibre do.
        var out = try gpa.alloc(u8, @as(usize, full) + max_surplus);
        errdefer gpa.free(out);
        var huff: ?huffcdic.Decoder = null;
        defer if (huff) |*h| h.deinit();
        if (m.compression == .huff_cdic) huff = try m.huffDecoder(gpa, diag);
        var n: usize = 0;
        for (1..@as(usize, m.text_record_count) + 1) |i| {
            n += try m.decodeRecord(i, if (huff) |*h| h else null, out[n..], diag);
        }
        if (n > full) n = full;
        if (n != full and n != m.text_length) return fail(diag, .mobi_text_invalid, m.db.offsets[m.base] + 4, error.CorruptEntry);
        return gpa.realloc(out, n);
    }

    /// Bytes the text records may hold beyond the declared length before the
    /// book counts as damaged.
    const max_surplus = 1 << 16;

    /// How long the text records are together. Some KF8 headers count only
    /// the first flow, and the flow table (`FDST`) says where the last ends.
    fn flowsEnd(m: *const Mobi) u32 {
        const record = m.db.record(m.recordAt(m.fdst_index orelse return m.text_length) orelse return m.text_length);
        if (record.len < 12 or !mem.startsWith(u8, record, "FDST")) return m.text_length;
        const count = be32(record[8..]);
        if (count == 0 or count > (record.len - 12) / 8) return m.text_length;
        const end = be32(record[12 + (count - 1) * 8 + 4 ..]);
        return @max(end, m.text_length);
    }

    /// Decompresses text record `i` into the start of `room`; returns its length.
    fn decodeRecord(m: *const Mobi, i: usize, huff: ?*huffcdic.Decoder, room: []u8, diag: ?*Diagnostic) Error!usize {
        const rec = m.db.record(m.base + i);
        const data = rec[0 .. rec.len - trailingSize(rec, m.extra_flags)];
        switch (m.compression) {
            .none => {
                // Stored records may carry more than the declared record size
                // only if the file lies; cap at the room left.
                if (data.len > room.len) return fail(diag, .mobi_text_invalid, m.db.offsets[m.base + i], error.CorruptEntry);
                @memcpy(room[0..data.len], data);
                return data.len;
            },
            .palmdoc => return inflatePalmDoc(data, room) catch fail(diag, .mobi_text_invalid, m.db.offsets[m.base + i], error.CorruptEntry),
            .huff_cdic => return huff.?.unpack(data, room) catch fail(diag, .mobi_text_invalid, m.db.offsets[m.base + i], error.CorruptEntry),
            else => unreachable,
        }
    }

    /// The converted markup before `<body`, for its guide, without
    /// decompressing the whole book. Gives up after `max_head_records`.
    pub fn head(m: *const Mobi, gpa: mem.Allocator, diag: ?*Diagnostic) Error!markup.Xhtml {
        if (m.encryption != 0) return fail(diag, .mobi_encrypted, m.db.offsets[m.base] + 12, error.Unsupported);
        switch (m.compression) {
            .none, .palmdoc, .huff_cdic => {},
            else => return fail(diag, .mobi_compression, m.db.offsets[m.base], error.Unsupported),
        }
        const set = try m.charset(diag);
        const out = try gpa.alloc(u8, @as(usize, m.text_length) + max_surplus);
        defer gpa.free(out);
        var huff: ?huffcdic.Decoder = null;
        defer if (huff) |*h| h.deinit();
        if (m.compression == .huff_cdic) huff = try m.huffDecoder(gpa, diag);
        var n: usize = 0;
        var end: usize = 0;
        for (1..@min(m.text_record_count, max_head_records) + 1) |i| {
            n += try m.decodeRecord(i, if (huff) |*h| h else null, out[n..], diag);
            if (std.ascii.findIgnoreCase(out[0..n], "<body")) |at| {
                end = at;
                break;
            }
            end = n;
        }
        return markup.convert(gpa, out[0..@min(end, m.text_length)], set, m.limits, diag);
    }

    const max_head_records = 16;

    fn charset(m: *const Mobi, diag: ?*Diagnostic) Error!markup.Charset {
        return switch (m.encoding) {
            .utf8 => .utf8,
            .cp1252 => .windows_1252,
            _ => fail(diag, .mobi_encoding, m.db.offsets[m.base] + 28, error.Unsupported),
        };
    }

    fn huffDecoder(m: *const Mobi, gpa: mem.Allocator, diag: ?*Diagnostic) Error!huffcdic.Decoder {
        const first: usize = @as(usize, m.base) + m.huff_first;
        if (m.huff_count < 2 or m.huff_first == 0 or first + m.huff_count > m.db.recordCount()) {
            return fail(diag, .mobi_header_invalid, m.db.offsets[m.base] + 16 + 96, error.InvalidPublication);
        }
        const cdics = try gpa.alloc([]const u8, m.huff_count - 1);
        defer gpa.free(cdics);
        for (cdics, 0..) |*c, i| c.* = m.db.record(first + 1 + i);
        return huffcdic.Decoder.init(gpa, m.db.record(first), cdics) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => fail(diag, .mobi_header_invalid, m.db.offsets[first], error.CorruptEntry),
        };
    }

    /// The book as one XHTML document (see `markup`). The caller frees it.
    pub fn xhtml(m: *const Mobi, gpa: mem.Allocator, diag: ?*Diagnostic) Error!markup.Xhtml {
        const set = try m.charset(diag);
        const t = try m.text(gpa, diag);
        defer gpa.free(t);
        // The table of contents points into the text by position. A damaged
        // one is for `contents` to report; the book still converts.
        var anchors: std.ArrayList(u32) = .empty;
        defer anchors.deinit(gpa);
        if (m.contents(gpa, null)) |found| {
            if (found) |opened| {
                var ncx = opened;
                defer ncx.deinit();
                for (ncx.entries) |e| if (e.get(1, 0)) |position| try anchors.append(gpa, position);
            }
        } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        // A byte order mark is not part of the text.
        const unmarked = if (mem.startsWith(u8, t, "\xef\xbb\xbf")) t[3..] else t;
        if (m.header_length == 0 and !mem.startsWith(u8, mem.trimStart(u8, unmarked, " \t\r\n"), "<")) {
            const marked = try paragraphs(gpa, unmarked);
            defer gpa.free(marked);
            return markup.convert(gpa, marked, set, m.limits, diag);
        }
        return markup.convertAnchored(gpa, t, set, m.limits, anchors.items, diag);
    }

    /// The table of contents index (`NCX`), or null if there is none. Tag 1 of
    /// an entry is its position in the text, tag 3 its label, tag 21 its
    /// parent.
    pub fn contents(m: *const Mobi, gpa: mem.Allocator, diag: ?*Diagnostic) Error!?index.Index {
        const first = m.recordAt(m.ncx_index orelse return null) orelse return fail(diag, .mobi_index_invalid, null, error.CorruptEntry);
        return index.read(gpa, &m.db, first) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Corrupt, error.TooManyEntries => fail(diag, .mobi_index_invalid, null, error.CorruptEntry),
        };
    }

    /// The place in the database of record `n` as this header counts them.
    pub fn recordAt(m: *const Mobi, n: u32) ?u32 {
        const at = @as(u64, m.base) + n;
        return if (at < m.db.recordCount()) @intCast(at) else null;
    }

    /// The picture a `recindex` in the markup (1-based) refers to, or null if
    /// it is out of range. Not decoded; the bytes are a JPEG, PNG or GIF (or
    /// something else; the caller sniffs).
    pub fn image(m: *const Mobi, recindex: u32) ?[]const u8 {
        if (recindex == 0 or m.first_image_record == 0) return null;
        const i = @as(u64, m.first_image_record) + recindex - 1;
        if (i >= m.db.recordCount()) return null;
        return m.db.record(@intCast(i));
    }
};

/// Plain text as markup. Blank lines divide paragraphs where there are any,
/// and otherwise every line is one.
fn paragraphs(gpa: mem.Allocator, text: []const u8) mem.Allocator.Error![]u8 {
    const blank = mem.indexOf(u8, text, "\n\n") != null or mem.indexOf(u8, text, "\n\r\n") != null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var lines = mem.splitScalar(u8, text, '\n');
    var open = false;
    while (lines.next()) |raw| {
        const line = mem.trimEnd(u8, raw, "\r");
        if (mem.trim(u8, line, " \t").len != 0) {
            try out.appendSlice(gpa, if (open) " " else "<p>");
            open = true;
            for (line) |c| switch (c) {
                '&' => try out.appendSlice(gpa, "&amp;"),
                '<' => try out.appendSlice(gpa, "&lt;"),
                else => try out.append(gpa, c),
            };
            if (blank) continue;
        }
        if (open) try out.appendSlice(gpa, "</p>");
        open = false;
    }
    if (open) try out.appendSlice(gpa, "</p>");
    return out.toOwnedSlice(gpa);
}

fn fail(diag: ?*Diagnostic, code: diagnostics.Code, offset: ?u64, err: Error) Error {
    Diagnostic.report(diag, code, "", offset);
    return err;
}

fn be16(b: []const u8) u16 {
    return mem.readInt(u16, b[0..2], .big);
}

fn be32(b: []const u8) u32 {
    return mem.readInt(u32, b[0..4], .big);
}

/// A u32 at `offset` of the MOBI header (counted from its "MOBI" magic), or 0
/// when the header is shorter than that.
fn field(hdr: []const u8, offset: usize) u32 {
    if (offset + 4 > hdr.len) return 0;
    return be32(hdr[offset..]);
}

fn recordIndex(hdr: []const u8, offset: usize) ?u32 {
    const v = field(hdr, offset);
    return if (v == 0 or v == 0xffff_ffff) null else v;
}

fn fullName(r0: []const u8, hdr: []const u8) []const u8 {
    // Offsets 84 and 88 of record 0 are 68 and 72 into the MOBI header.
    const off = field(hdr, 68);
    const len = field(hdr, 72);
    if (off == 0 or @as(u64, off) + len > r0.len) return "";
    return r0[off..][0..len];
}

fn readExth(gpa: mem.Allocator, r0: []const u8, hdr: []const u8, diag: ?*Diagnostic, base: u32) Error![]ExthRecord {
    // Bit 6 of the flags at offset 128 of record 0 (112 into the MOBI header).
    if (field(hdr, 112) & 0x40 == 0) return gpa.alloc(ExthRecord, 0);
    const start = 16 + hdr.len;
    if (start + 12 > r0.len or !mem.eql(u8, r0[start..][0..4], "EXTH")) return fail(diag, .mobi_header_invalid, base + start, error.InvalidPublication);
    const total = be32(r0[start + 4 ..]);
    const count = be32(r0[start + 8 ..]);
    if (total < 12 or start + @as(u64, total) > r0.len) return fail(diag, .mobi_header_invalid, base + start + 4, error.InvalidPublication);
    // Each record is at least 8 bytes, which bounds the allocation by real data.
    if (@as(u64, count) * 8 > total - 12) return fail(diag, .mobi_header_invalid, base + start + 8, error.InvalidPublication);

    const list = try gpa.alloc(ExthRecord, count);
    errdefer gpa.free(list);
    var pos: usize = start + 12;
    const end = start + total;
    for (list) |*rec| {
        if (pos + 8 > end) return fail(diag, .mobi_header_invalid, base + pos, error.InvalidPublication);
        const len = be32(r0[pos + 4 ..]);
        if (len < 8 or pos + @as(u64, len) > end) return fail(diag, .mobi_header_invalid, base + pos, error.InvalidPublication);
        rec.* = .{ .type = be32(r0[pos..]), .data = r0[pos + 8 .. pos + len] };
        pos += len;
    }
    return list;
}

/// Bytes at the end of a text record that are not text. `flags` is the MOBI
/// header's extra-record-data field: bit 0 says the record ends with a count
/// of overlapping multibyte-character bytes, and each higher set bit says it
/// ends with one more entry whose size is a variable-length integer read
/// backwards from the end.
fn trailingSize(rec: []const u8, flags: u32) usize {
    var size: usize = 0;
    var f = flags >> 1;
    while (f != 0) : (f >>= 1) {
        if (f & 1 == 0) continue;
        size += backwardVarint(rec[0 .. rec.len - @min(size, rec.len)]);
    }
    if (flags & 1 != 0 and size < rec.len) size += (rec[rec.len - size - 1] & 3) + 1;
    return @min(size, rec.len);
}

/// The size stored in the last bytes of `data`: 7 bits per byte, last byte
/// first, ending at a byte with the high bit set; at most 4 bytes.
fn backwardVarint(data: []const u8) usize {
    var result: usize = 0;
    var shift: u5 = 0;
    var i = data.len;
    while (i > 0) {
        i -= 1;
        const b = data[i];
        result |= @as(usize, b & 0x7f) << shift;
        shift += 7;
        if (b & 0x80 != 0 or shift >= 28) break;
    }
    return result;
}

const Inflate = error{Invalid};

/// PalmDOC LZ77 decompression of one record into `out`; returns bytes written.
/// Fails if the data would overrun `out` or refers before its start.
fn inflatePalmDoc(in: []const u8, out: []u8) Inflate!usize {
    var i: usize = 0;
    var o: usize = 0;
    while (i < in.len) {
        const c = in[i];
        i += 1;
        switch (c) {
            0x00, 0x09...0x7f => {
                if (o >= out.len) return error.Invalid;
                out[o] = c;
                o += 1;
            },
            0x01...0x08 => {
                // Next `c` bytes are literal. A truncated run is kept, as
                // readers in the wild do, but never read past the record.
                const n = @min(c, in.len - i);
                if (o + n > out.len) return error.Invalid;
                @memcpy(out[o..][0..n], in[i..][0..n]);
                o += n;
                i += n;
            },
            0x80...0xbf => {
                if (i >= in.len) return error.Invalid;
                const pair = (@as(u16, c) << 8 | in[i]) & 0x3fff;
                i += 1;
                const dist: usize = pair >> 3;
                const len: usize = (pair & 7) + 3;
                if (dist == 0 or dist > o or o + len > out.len) return error.Invalid;
                // Byte by byte: the source may overlap what is being written.
                for (0..len) |k| out[o + k] = out[o + k - dist];
                o += len;
            },
            0xc0...0xff => {
                if (o + 2 > out.len) return error.Invalid;
                out[o] = ' ';
                out[o + 1] = c ^ 0x80;
                o += 2;
            },
        }
    }
    return o;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const TestBook = struct {
    compression: u16 = 2,
    encoding: u32 = 65001,
    encryption: u16 = 0,
    version: u32 = 6,
    extra_flags: u32 = 0,
    text_length: ?u32 = null,
    exth: bool = false,
    name: []const u8 = "A Book",
    huff_first: u32 = 0,
    huff_count: u32 = 0,
};

/// Builds record 0 (PalmDOC header, MOBI header, EXTH, full name).
fn record0(a: mem.Allocator, b: TestBook, text_records: u16, declared: u32) ![]u8 {
    var r: std.ArrayList(u8) = .empty;
    errdefer r.deinit(a);
    const header_len: u32 = 232;
    try r.appendNTimes(a, 0, 16 + header_len);
    mem.writeInt(u16, r.items[0..2], b.compression, .big);
    mem.writeInt(u32, r.items[4..8], b.text_length orelse declared, .big);
    mem.writeInt(u16, r.items[8..10], text_records, .big);
    mem.writeInt(u16, r.items[10..12], 4096, .big);
    mem.writeInt(u16, r.items[12..14], b.encryption, .big);
    @memcpy(r.items[16..20], "MOBI");
    mem.writeInt(u32, r.items[20..24], header_len, .big);
    mem.writeInt(u32, r.items[24..28], 2, .big);
    mem.writeInt(u32, r.items[28..32], b.encoding, .big);
    mem.writeInt(u32, r.items[36..40], b.version, .big);
    mem.writeInt(u32, r.items[108..112], 7, .big);
    mem.writeInt(u32, r.items[112..116], b.huff_first, .big);
    mem.writeInt(u32, r.items[116..120], b.huff_count, .big);
    mem.writeInt(u32, r.items[128..132], if (b.exth) 0x40 else 0, .big);
    mem.writeInt(u32, r.items[240..244], b.extra_flags, .big);
    if (b.exth) {
        const body = [_]u8{ 0, 0, 0, 100, 0, 0, 0, 11, 'J', 'a', 'n' } ++ [_]u8{ 0, 0, 0, 0xc9, 0, 0, 0, 12, 0, 0, 0, 5 };
        try r.appendSlice(a, "EXTH");
        var h: [8]u8 = undefined;
        mem.writeInt(u32, h[0..4], 12 + body.len, .big);
        mem.writeInt(u32, h[4..8], 2, .big);
        try r.appendSlice(a, &h);
        try r.appendSlice(a, &body);
    }
    const name_off: u32 = @intCast(r.items.len);
    try r.appendSlice(a, b.name);
    mem.writeInt(u32, r.items[84..88], name_off, .big);
    mem.writeInt(u32, r.items[88..92], @intCast(b.name.len), .big);
    return r.toOwnedSlice(a);
}

fn testBook(b: TestBook, text: []const []const u8, plain_len: u32) ![]u8 {
    const r0 = try record0(testing.allocator, b, @intCast(text.len), plain_len);
    defer testing.allocator.free(r0);
    var recs: std.ArrayList([]const u8) = .empty;
    defer recs.deinit(testing.allocator);
    try recs.append(testing.allocator, r0);
    try recs.appendSlice(testing.allocator, text);
    return palmdb.testDatabase(testing.allocator, "BOOKMOBI", recs.items);
}

test "stored text, header fields, EXTH and full name" {
    const file = try testBook(.{ .compression = 1, .exth = true }, &.{ "Hello, ", "world" }, 12);
    defer testing.allocator.free(file);
    var m = try Mobi.open(testing.allocator, file, .{}, null);
    defer m.deinit();
    try testing.expectEqual(Compression.none, m.compression);
    try testing.expectEqual(Encoding.utf8, m.encoding);
    try testing.expectEqual(@as(u32, 6), m.version);
    try testing.expectEqual(@as(u32, 7), m.first_image_record);
    try testing.expectEqualStrings("A Book", m.full_name);
    try testing.expectEqual(@as(usize, 2), m.exth.len);
    try testing.expectEqualStrings("Jan", m.exthRecord(100).?.data);
    try testing.expectEqualStrings("author", m.exthRecord(100).?.name().?);
    try testing.expectEqual(@as(usize, 4), m.exthRecord(201).?.data.len);
    const t = try m.text(testing.allocator, null);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("Hello, world", t);
}

test "xhtml conversion and images" {
    const html = "<html><body><p>Caf\xc3\xa9<img recindex=1></body></html>";
    const a = html[0..20];
    const b = html[20..];
    const file = try testBook(.{ .compression = 1 }, &.{ a, b }, html.len);
    defer testing.allocator.free(file);
    var m = try Mobi.open(testing.allocator, file, .{}, null);
    defer m.deinit();
    var x = try m.xhtml(testing.allocator, null);
    defer x.deinit();
    try testing.expect(mem.indexOf(u8, x.bytes, "<p>Caf\u{e9}<img src=\"images/1\" alt=\"\"/></p>") != null);
    try testing.expectEqual(@as(u32, 1), x.max_image_index);
    try testing.expect(m.image(0) == null);
    try testing.expect(m.image(999) == null);
}

test "PalmDOC compression: literals, runs, back references, space pairs" {
    // "abcabc " "x": a b c, then copy 3 from 3 back (0x80 0x18), then 0xE1 = ' ' + 'a',
    // then the 2-byte literal run 0x02 'h' 'i'.
    const rec = [_]u8{ 'a', 'b', 'c', 0x80, 0x18, 0xe1, 0x02, 'h', 'i' };
    var out: [32]u8 = undefined;
    const n = try inflatePalmDoc(&rec, &out);
    try testing.expectEqualStrings("abcabc ahi", out[0..n]);
    // Overlapping copy: "a", then copy 5 bytes from 1 back.
    const run = [_]u8{ 'a', 0x80, 0x0a };
    const n2 = try inflatePalmDoc(&run, &out);
    try testing.expectEqualStrings("aaaaaa", out[0..n2]);

    const file = try testBook(.{}, &.{&rec}, 10);
    defer testing.allocator.free(file);
    var m = try Mobi.open(testing.allocator, file, .{}, null);
    defer m.deinit();
    const t = try m.text(testing.allocator, null);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("abcabc ahi", t);
}

test "PalmDOC rejects bad data without overrunning" {
    var out: [8]u8 = undefined;
    try testing.expectError(error.Invalid, inflatePalmDoc(&.{0x80}, &out)); // pair cut short
    try testing.expectError(error.Invalid, inflatePalmDoc(&.{ 'a', 0x80, 0x10 }, &out)); // reaches before the start
    try testing.expectError(error.Invalid, inflatePalmDoc(&.{ 0x80, 0x08 }, &out)); // nothing written yet
    try testing.expectError(error.Invalid, inflatePalmDoc("0123456789", &out)); // too long
    try testing.expectError(error.Invalid, inflatePalmDoc(&.{ 0xc1, 0xc1, 0xc1, 0xc1, 0xc1 }, &out));
    try testing.expectEqual(@as(usize, 2), try inflatePalmDoc(&.{ 0x05, 'a', 'b' }, &out)); // short literal run kept
}

test "trailing entries are stripped from text records" {
    // flags bit 0 (overlap count) and bit 1 (one varint entry).
    // Bit 1: one entry; its size, 3, is the varint in the last byte (0x83: high bit ends it).
    const rec = [_]u8{ 'h', 'i', 'Z', 0x00, 0x83 };
    try testing.expectEqual(@as(usize, 3), trailingSize(&rec, 0b10));
    const rec2 = [_]u8{ 'h', 'i', 0x00 };
    // Bit 0: the byte before the end says how many overlap bytes there are: (0 & 3) + 1.
    try testing.expectEqual(@as(usize, 1), trailingSize(&rec2, 0b1));
    try testing.expectEqual(@as(usize, 0), trailingSize(&rec2, 0));
    try testing.expectEqual(@as(usize, 0), trailingSize("", 0xffff));
    // More flags set than data cannot underflow.
    try testing.expect(trailingSize(&[_]u8{ 0x81, 0x81 }, 0xffff) <= 2);
}

test "trailing entries: several flag bits, long sizes and the multibyte bit together" {
    // Bits 1 and 2: two entries, the one of bit 1 last. Each size counts its own bytes.
    const two = "hi" ++ [_]u8{ 0xbb, 0xbb, 0x83 } ++ [_]u8{ 0xcc, 0x82 };
    try testing.expectEqual(@as(usize, 5), trailingSize(two, 0b110));
    try testing.expectEqual(@as(usize, 2), trailingSize(two, 0b010));
    // Bit 0 as well: its count is the byte before the entries (low two bits, plus one).
    const three = "hi" ++ [_]u8{ 0x99, 0x01 } ++ [_]u8{ 0xbb, 0xbb, 0x83 } ++ [_]u8{ 0xcc, 0x82 };
    try testing.expectEqual(@as(usize, 7), trailingSize(three, 0b111));
    try testing.expectEqual(@as(usize, 1), trailingSize("hi\x00", 0b001));
    try testing.expectEqual(@as(usize, 2), trailingSize("text\xa9\x01", 0b001));
    // A count that reaches past the start cannot underflow.
    try testing.expectEqual(@as(usize, 3), trailingSize("hi\x03", 0b001));
    // A size of two bytes: 130 = 1 * 128 + 2.
    const long = "text" ++ @as([128]u8, @splat('x')) ++ [_]u8{ 0x81, 0x02 };
    try testing.expectEqual(@as(usize, 130), trailingSize(long, 0b10));
    // A flag bit above the ones that matter still reads one entry.
    try testing.expectEqual(@as(usize, 3), trailingSize("hi" ++ [_]u8{ 0xaa, 0xaa, 0x83 }, 0b1000));
    try testing.expectEqual(@as(usize, 0), trailingSize("hi", 0));
}

test "trailing entries are dropped when the text is read, but only where the header has the field" {
    const gpa = testing.allocator;
    const first = "Hello" ++ [_]u8{ 0xbb, 0xbb, 0x83, 0xcc, 0x82 };
    const second = "!" ++ [_]u8{ 0xcc, 0x82, 0xdd, 0x82 };
    const file = try testBook(.{ .compression = 1, .extra_flags = 0b110 }, &.{ first, second }, 6);
    defer gpa.free(file);
    var m = try Mobi.open(gpa, file, .{}, null);
    defer m.deinit();
    const t = try m.text(gpa, null);
    defer gpa.free(t);
    try testing.expectEqualStrings("Hello!", t);
    // Before version 5 those bytes are something else, and the text is whole.
    const old = try testBook(.{ .compression = 1, .extra_flags = 0b10, .version = 4 }, &.{"Hello\xaa\x82"}, 7);
    defer gpa.free(old);
    var o = try Mobi.open(gpa, old, .{}, null);
    defer o.deinit();
    try testing.expectEqual(@as(u32, 0), o.extra_flags);
    const whole = try o.text(gpa, null);
    defer gpa.free(whole);
    try testing.expectEqualStrings("Hello\xaa\x82", whole);
}

test "records that hold more than the declared length are cut to it" {
    const gpa = testing.allocator;
    const file = try testBook(.{ .compression = 1 }, &.{ "Hello, ", "world!!" }, 12);
    defer gpa.free(file);
    var m = try Mobi.open(gpa, file, .{}, null);
    defer m.deinit();
    const t = try m.text(gpa, null);
    defer gpa.free(t);
    try testing.expectEqualStrings("Hello, world", t);
    var x = try m.xhtml(gpa, null);
    x.deinit();
    // The head is cut the same way.
    var h = try m.head(gpa, null);
    h.deinit();
    // Records that hold less are still damage.
    const short = try testBook(.{ .compression = 1 }, &.{ "Hello, ", "wor" }, 12);
    defer gpa.free(short);
    var s = try Mobi.open(gpa, short, .{}, null);
    defer s.deinit();
    try testing.expectError(error.CorruptEntry, s.text(gpa, null));
}

test "a PalmDOC book that starts with a byte order mark" {
    const gpa = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "\xef\xbb\xbf<html><body><p>one</p></body></html>", "<p>one</p>" },
        .{ "\xef\xbb\xbfplain\n\nwords", "<p>plain</p><p>words</p>" },
    };
    for (cases) |case| {
        var r0: [16]u8 = @splat(0);
        mem.writeInt(u16, r0[0..2], 1, .big);
        mem.writeInt(u32, r0[4..8], @intCast(case[0].len), .big);
        mem.writeInt(u16, r0[8..10], 1, .big);
        const file = try palmdb.testDatabase(gpa, "TEXtREAd", &.{ &r0, case[0] });
        defer gpa.free(file);
        var m = try Mobi.open(gpa, file, .{}, null);
        defer m.deinit();
        var x = try m.xhtml(gpa, null);
        defer x.deinit();
        try testing.expect(mem.indexOf(u8, x.bytes, case[1]) != null);
        try testing.expect(mem.indexOf(u8, x.bytes, "\xc3\xaf") == null); // no `ï`
        try testing.expect(mem.indexOf(u8, x.bytes, "\u{feff}") == null);
        try testing.expect(mem.indexOf(u8, x.bytes, "&lt;") == null);
    }
}

test "a book whose head is never closed keeps its text" {
    const gpa = testing.allocator;
    const html = "<html><head><title>T</title><body><p>The whole book</p></body></html>";
    const file = try testBook(.{ .compression = 1 }, &.{html}, html.len);
    defer gpa.free(file);
    var m = try Mobi.open(gpa, file, .{}, null);
    defer m.deinit();
    var x = try m.xhtml(gpa, null);
    defer x.deinit();
    try testing.expect(mem.indexOf(u8, x.bytes, "<p>The whole book</p>") != null);
    try testing.expectEqual(@as(u32, 1), x.stats.unclosed_head);
}

test "damage in the picture records or the padding leaves the text as it was" {
    // The fuzz test above only asks that nothing crashes; this asks that what
    // does not matter does not change the result.
    const gpa = testing.allocator;
    const r0 = try record0(gpa, .{ .compression = 1, .exth = true }, 2, 12);
    defer gpa.free(r0);
    const good = try palmdb.testDatabase(gpa, "BOOKMOBI", &.{ r0, "Hello, ", "world", "\x89PNG\r\n\x1a\nxx" });
    defer gpa.free(good);
    const work = try gpa.dupe(u8, good);
    defer gpa.free(work);
    const picture = mem.indexOf(u8, good, "\x89PNG").?;
    for (picture..work.len) |at| {
        @memcpy(work, good);
        for ([_]u8{ 0, 0xff, '<' }) |bad| {
            work[at] = bad;
            var m = try Mobi.open(gpa, work, .{}, null);
            defer m.deinit();
            const t = try m.text(gpa, null);
            defer gpa.free(t);
            try testing.expectEqualStrings("Hello, world", t);
        }
    }
}

test "HUFF/CDIC text, end to end" {
    const gpa = testing.allocator;
    const hc = huffcdic;
    const huff = try hc.testHuff(gpa);
    defer gpa.free(huff);
    const cdic = try hc.testCdic(gpa, &.{ .{ "ab", true }, .{ "cd", true }, .{ "e", true }, .{ "!", true }, .{ "x", true }, .{ "yz", true } });
    defer gpa.free(cdic);
    var bw: hc.BitWriter = .{};
    defer bw.list.deinit(gpa);
    try bw.put(gpa, 257 - 4, 8); // x
    try bw.put(gpa, 0x1FF - 0, 9); // ab
    try bw.put(gpa, 257 - 5, 8); // yz
    const r0 = try record0(gpa, .{ .compression = 17480, .huff_first = 2, .huff_count = 2 }, 1, 5);
    defer gpa.free(r0);
    const file = try palmdb.testDatabase(gpa, "BOOKMOBI", &.{ r0, bw.list.items, huff, cdic });
    defer gpa.free(file);
    var m = try Mobi.open(gpa, file, .{}, null);
    defer m.deinit();
    const t = try m.text(gpa, null);
    defer gpa.free(t);
    try testing.expectEqualStrings("xabyz", t);

    // Tables that are not there.
    const bad = try testBook(.{ .compression = 17480 }, &.{"x"}, 1);
    defer gpa.free(bad);
    var m2 = try Mobi.open(gpa, bad, .{}, null);
    defer m2.deinit();
    try testing.expectError(error.InvalidPublication, m2.text(gpa, null));
}

test "unsupported and damaged books" {
    var d: Diagnostic = .{};
    const huff = try testBook(.{ .compression = 99 }, &.{"x"}, 1);
    defer testing.allocator.free(huff);
    var m = try Mobi.open(testing.allocator, huff, .{}, null);
    try testing.expectError(error.Unsupported, m.text(testing.allocator, &d));
    try testing.expectEqual(diagnostics.Code.mobi_compression, d.code.?);
    m.deinit();

    const drm = try testBook(.{ .encryption = 2, .compression = 1 }, &.{"x"}, 1);
    defer testing.allocator.free(drm);
    m = try Mobi.open(testing.allocator, drm, .{}, null);
    try testing.expectError(error.Unsupported, m.text(testing.allocator, &d));
    try testing.expectEqual(diagnostics.Code.mobi_encrypted, d.code.?);
    m.deinit();

    const short = try testBook(.{ .compression = 1, .text_length = 99 }, &.{"abc"}, 3);
    defer testing.allocator.free(short);
    m = try Mobi.open(testing.allocator, short, .{}, null);
    try testing.expectError(error.CorruptEntry, m.text(testing.allocator, &d));
    try testing.expectEqual(diagnostics.Code.mobi_text_invalid, d.code.?);
    m.deinit();

    const huge = try testBook(.{ .compression = 1, .text_length = 0xFFFF_FFFF }, &.{"abc"}, 3);
    defer testing.allocator.free(huge);
    try testing.expectError(error.LimitExceeded, Mobi.open(testing.allocator, huge, .{}, &d));

    const not_mobi = try palmdb.testDatabase(testing.allocator, "DATAxxxx", &.{"x"});
    defer testing.allocator.free(not_mobi);
    try testing.expectError(error.InvalidPublication, Mobi.open(testing.allocator, not_mobi, .{}, &d));
    try testing.expectEqual(diagnostics.Code.mobi_not_palmdb, d.code.?);
}

test "fuzz: random corruption never crashes" {
    const good = try testBook(.{ .exth = true }, &.{ &[_]u8{ 'a', 'b', 'c', 0x80, 0x18, 0xe1, 0x02, 'h', 'i' }, "xyz" }, 13);
    defer testing.allocator.free(good);
    const work = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(work);
    var prng = std.Random.DefaultPrng.init(0xB00C);
    const rnd = prng.random();
    for (0..4000) |_| {
        @memcpy(work, good);
        for (0..1 + rnd.uintLessThan(usize, 5)) |_| work[rnd.uintLessThan(usize, work.len)] = rnd.int(u8);
        var m = Mobi.open(testing.allocator, work, .{}, null) catch continue;
        defer m.deinit();
        if (m.text(testing.allocator, null)) |t| testing.allocator.free(t) else |_| {}
    }
}

test "MOBI text has its own bound" {
    const file = try testBook(.{ .compression = 1 }, &.{"Hello"}, 5);
    defer testing.allocator.free(file);
    try testing.expectError(error.LimitExceeded, Mobi.open(testing.allocator, file, .{ .max_mobi_text = 4 }, null));
    // A raised entry bound must not overflow in conversion.
    var m = try Mobi.open(testing.allocator, file, .{ .max_entry_bytes = std.math.maxInt(u64) }, null);
    defer m.deinit();
    var x = try m.xhtml(testing.allocator, null);
    x.deinit();
}

test "PalmDOC books: Mobipocket markup and plain text" {
    const gpa = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "<html><body><p>one</p><p>two</p></body></html>", "<p>one</p><p>two</p>" },
        .{ "a < b\r\nstill\r\n\r\nnext", "<p>a &lt; b still</p><p>next</p>" },
        .{ "first\nsecond", "<p>first</p><p>second</p>" },
    };
    for (cases) |case| {
        var r0: [16]u8 = @splat(0);
        mem.writeInt(u16, r0[0..2], 1, .big);
        mem.writeInt(u32, r0[4..8], @intCast(case[0].len), .big);
        mem.writeInt(u16, r0[8..10], 1, .big);
        // The reading position must not be taken for encryption.
        mem.writeInt(u32, r0[12..16], 0x00020000, .big);
        const file = try palmdb.testDatabase(gpa, "TEXtREAd", &.{ &r0, case[0] });
        defer gpa.free(file);
        var m = try Mobi.open(gpa, file, .{}, null);
        defer m.deinit();
        var x = try m.xhtml(gpa, null);
        defer x.deinit();
        try testing.expect(mem.indexOf(u8, x.bytes, case[1]) != null);
        try testing.expect(m.image(1) == null);
    }
}
