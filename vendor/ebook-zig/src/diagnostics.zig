// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Errors and diagnostics (SPEC §7).
//!
//! A failing call returns a Zig error from `Error` and, when the caller passed
//! a `Diagnostic`, fills it with the details a Zig error cannot carry: a stable
//! identifier, a category, which resource and where in it. The library never
//! allocates for a diagnostic, so one can be reported even when memory is the
//! problem.

const std = @import("std");
const shown = @import("text.zig");

/// What kind of problem this is. Mirrors the list in SPEC §7.
pub const Category = enum {
    /// The publication breaks a mandatory rule of its format.
    invalid_publication,
    /// A document inside the publication is not well formed.
    malformed_document,
    /// The publication uses something this library does not implement.
    unsupported_feature,
    /// The publication is of a version this library does not implement.
    unsupported_version,
    /// The publication refers to a resource that is not in it.
    missing_resource,
    /// The library went on after repairing or skipping something.
    recoverable,
    warning,
    /// The content is fine; a renderer cannot show it.
    rendering_limitation,
    /// A configured resource limit stopped the work.
    limit_exceeded,
};

/// Stable identifiers. Names and meanings are never reused: new problems get a
/// new member, and a retired one stays in the list. `id` gives the text form.
pub const Code = enum {
    zip_not_an_archive,
    zip_truncated,
    zip_corrupt,
    zip_multi_disk,
    zip_zip64,
    zip_compression_method,
    zip_encrypted,
    zip_duplicate_entry,
    zip_unsafe_path,
    zip_size_mismatch,
    zip_checksum_mismatch,
    zip_entry_not_found,
    zip_header_mismatch,
    directory_unreadable,
    xml_malformed,
    epub_missing_container,
    epub_container_invalid,
    epub_no_package,
    epub_package_invalid,
    epub_version_unsupported,
    epub_nav_invalid,
    epub_encryption_invalid,
    epub_resource_protected,
    epub_font_key_missing,
    epub_not_content_document,
    daisy_missing_ncc,
    daisy_ncc_invalid,
    daisy_smil_invalid,
    daisy_missing_package,
    daisy_package_invalid,
    mobi_not_palmdb,
    mobi_truncated,
    mobi_header_invalid,
    mobi_encrypted,
    mobi_compression,
    mobi_text_invalid,
    mobi_encoding,
    mobi_index_invalid,
    mobi_font_invalid,
    fb2_invalid,
    fb2_binary_invalid,
    comic_no_pages,
    sevenz_invalid,
    sevenz_encrypted,
    tar_invalid,
    rar_invalid,
    rar_encrypted,
    rar_disabled,
    limit_archive_bytes,
    limit_archive_entries,
    limit_name_bytes,
    limit_entry_bytes,
    limit_inflated_bytes,
    limit_xml,
    limit_css,
    limit_package_entries,
    limit_references,
    format_unsupported,

    pub const Info = struct {
        id: []const u8,
        category: Category,
        message: []const u8,
    };

    pub fn info(code: Code) Info {
        return switch (code) {
            .zip_not_an_archive => .{ .id = "EBZ-ZIP-001", .category = .invalid_publication, .message = "not a ZIP archive: no end-of-central-directory record" },
            .zip_truncated => .{ .id = "EBZ-ZIP-002", .category = .invalid_publication, .message = "ZIP archive ends before a structure it declares" },
            .zip_corrupt => .{ .id = "EBZ-ZIP-003", .category = .invalid_publication, .message = "ZIP structure is inconsistent" },
            .zip_multi_disk => .{ .id = "EBZ-ZIP-004", .category = .unsupported_feature, .message = "multi-disk ZIP archives are not supported" },
            .zip_zip64 => .{ .id = "EBZ-ZIP-005", .category = .invalid_publication, .message = "ZIP64 record or extra field is damaged or contradicts the classic fields" },
            .zip_compression_method => .{ .id = "EBZ-ZIP-006", .category = .unsupported_feature, .message = "entry uses a ZIP compression method other than stored or deflate" },
            .zip_encrypted => .{ .id = "EBZ-ZIP-007", .category = .unsupported_feature, .message = "entry is encrypted at the ZIP level" },
            .zip_duplicate_entry => .{ .id = "EBZ-ZIP-008", .category = .invalid_publication, .message = "two entries have the same name" },
            .zip_unsafe_path => .{ .id = "EBZ-ZIP-009", .category = .invalid_publication, .message = "entry name is not a safe relative path" },
            .zip_size_mismatch => .{ .id = "EBZ-ZIP-010", .category = .invalid_publication, .message = "entry data does not have the size its header declares" },
            .zip_checksum_mismatch => .{ .id = "EBZ-ZIP-011", .category = .invalid_publication, .message = "entry data does not match its CRC-32" },
            .zip_entry_not_found => .{ .id = "EBZ-ZIP-012", .category = .missing_resource, .message = "no entry with this name" },
            .zip_header_mismatch => .{ .id = "EBZ-ZIP-013", .category = .invalid_publication, .message = "local file header disagrees with the central directory" },
            .xml_malformed => .{ .id = "EBZ-XML-001", .category = .malformed_document, .message = "XML document is not well formed" },
            .epub_missing_container => .{ .id = "EBZ-EPUB-001", .category = .missing_resource, .message = "META-INF/container.xml is missing" },
            .epub_container_invalid => .{ .id = "EBZ-EPUB-002", .category = .invalid_publication, .message = "META-INF/container.xml does not follow the OCF container format" },
            .epub_no_package => .{ .id = "EBZ-EPUB-003", .category = .missing_resource, .message = "no package document (OPF) can be found through container.xml" },
            .epub_package_invalid => .{ .id = "EBZ-EPUB-004", .category = .invalid_publication, .message = "package document does not follow the EPUB package format" },
            .epub_version_unsupported => .{ .id = "EBZ-EPUB-005", .category = .unsupported_version, .message = "package document declares an EPUB version this library does not read" },
            .epub_nav_invalid => .{ .id = "EBZ-EPUB-006", .category = .invalid_publication, .message = "navigation document does not follow the EPUB navigation format" },
            .epub_encryption_invalid => .{ .id = "EBZ-EPUB-007", .category = .malformed_document, .message = "META-INF/encryption.xml does not follow the OCF encryption format" },
            .epub_resource_protected => .{ .id = "EBZ-EPUB-008", .category = .unsupported_feature, .message = "resource is encrypted with a scheme other than font obfuscation; it is not decrypted" },
            .epub_font_key_missing => .{ .id = "EBZ-EPUB-009", .category = .invalid_publication, .message = "font is obfuscated and the package has no identifier to make the key from" },
            .epub_not_content_document => .{ .id = "EBZ-EPUB-010", .category = .unsupported_feature, .message = "item is not an XHTML or SVG content document" },
            .directory_unreadable => .{ .id = "EBZ-DIR-001", .category = .missing_resource, .message = "a file or folder of the publication cannot be read" },
            .daisy_missing_ncc => .{ .id = "EBZ-DAISY-001", .category = .missing_resource, .message = "ncc.html (navigation control centre) is missing" },
            .daisy_ncc_invalid => .{ .id = "EBZ-DAISY-002", .category = .invalid_publication, .message = "ncc.html does not follow the DAISY 2.02 NCC format" },
            .daisy_smil_invalid => .{ .id = "EBZ-DAISY-003", .category = .invalid_publication, .message = "not a SMIL file in a dialect this library reads" },
            .daisy_missing_package => .{ .id = "EBZ-DAISY-004", .category = .missing_resource, .message = "DAISY 3 package file (.opf) is missing" },
            .daisy_package_invalid => .{ .id = "EBZ-DAISY-005", .category = .invalid_publication, .message = "package file does not follow the DAISY 3 (OEB 1.2) format" },
            .mobi_not_palmdb => .{ .id = "EBZ-MOBI-001", .category = .invalid_publication, .message = "not a Palm database with a MOBI book inside" },
            .mobi_truncated => .{ .id = "EBZ-MOBI-002", .category = .invalid_publication, .message = "file ends before a record or header it declares" },
            .mobi_header_invalid => .{ .id = "EBZ-MOBI-003", .category = .invalid_publication, .message = "MOBI header is inconsistent" },
            .mobi_encrypted => .{ .id = "EBZ-MOBI-004", .category = .unsupported_feature, .message = "book text is encrypted (DRM); it is not decrypted" },
            .mobi_compression => .{ .id = "EBZ-MOBI-005", .category = .unsupported_feature, .message = "text compression is not supported yet" },
            .mobi_text_invalid => .{ .id = "EBZ-MOBI-006", .category = .invalid_publication, .message = "text records do not decompress to the declared length" },
            .mobi_encoding => .{ .id = "EBZ-MOBI-007", .category = .unsupported_feature, .message = "text encoding is neither UTF-8 nor windows-1252" },
            .mobi_index_invalid => .{ .id = "EBZ-MOBI-008", .category = .invalid_publication, .message = "an index or flow table of the book is damaged" },
            .mobi_font_invalid => .{ .id = "EBZ-MOBI-009", .category = .invalid_publication, .message = "an embedded font record cannot be decoded" },
            .fb2_invalid => .{ .id = "EBZ-FB2-001", .category = .invalid_publication, .message = "not a FictionBook document with a body" },
            .fb2_binary_invalid => .{ .id = "EBZ-FB2-002", .category = .invalid_publication, .message = "a binary element is not valid base64" },
            .comic_no_pages => .{ .id = "EBZ-CBZ-001", .category = .invalid_publication, .message = "comic archive holds no pictures" },
            .sevenz_invalid => .{ .id = "EBZ-7Z-001", .category = .invalid_publication, .message = "7z archive is damaged or uses something that is not read" },
            .sevenz_encrypted => .{ .id = "EBZ-7Z-002", .category = .unsupported_feature, .message = "7z archive or entry is encrypted" },
            .tar_invalid => .{ .id = "EBZ-TAR-001", .category = .invalid_publication, .message = "tar archive is damaged or cut short" },
            .rar_invalid => .{ .id = "EBZ-RAR-001", .category = .invalid_publication, .message = "RAR archive is damaged or uses something that is not read" },
            .rar_encrypted => .{ .id = "EBZ-RAR-002", .category = .unsupported_feature, .message = "RAR entry is encrypted" },
            .rar_disabled => .{ .id = "EBZ-RAR-003", .category = .unsupported_feature, .message = "this build does not read RAR archives (-Dcbr)" },
            .limit_archive_bytes => .{ .id = "EBZ-LIM-001", .category = .limit_exceeded, .message = "publication is larger than Limits.max_archive_bytes" },
            .limit_archive_entries => .{ .id = "EBZ-LIM-002", .category = .limit_exceeded, .message = "archive lists more entries than Limits.max_archive_entries" },
            .limit_name_bytes => .{ .id = "EBZ-LIM-003", .category = .limit_exceeded, .message = "entry name is longer than Limits.max_name_bytes" },
            .limit_entry_bytes => .{ .id = "EBZ-LIM-004", .category = .limit_exceeded, .message = "entry is larger than Limits.max_entry_bytes" },
            .limit_inflated_bytes => .{ .id = "EBZ-LIM-005", .category = .limit_exceeded, .message = "more would be unpacked than Limits.max_inflated_bytes allows" },
            .limit_xml => .{ .id = "EBZ-LIM-006", .category = .limit_exceeded, .message = "XML document exceeds Limits.max_xml_depth or max_xml_bytes" },
            .limit_css => .{ .id = "EBZ-LIM-007", .category = .limit_exceeded, .message = "style sheet exceeds Limits.max_css_depth or max_css_bytes" },
            .limit_package_entries => .{ .id = "EBZ-LIM-008", .category = .limit_exceeded, .message = "package lists more than Limits.max_package_entries" },
            .limit_references => .{ .id = "EBZ-LIM-009", .category = .limit_exceeded, .message = "document has more references than Limits.max_references" },
            .format_unsupported => .{ .id = "EBZ-FMT-001", .category = .unsupported_feature, .message = "not a publication format this library can open" },
        };
    }

    pub fn id(code: Code) []const u8 {
        return code.info().id;
    }

    pub fn category(code: Code) Category {
        return code.info().category;
    }

    pub fn message(code: Code) []const u8 {
        return code.info().message;
    }
};

/// Everything the library can fail with. Which `Code` goes with an error is
/// in the `Diagnostic`, not in the error: one error may have several causes.
pub const Error = error{
    /// Not a ZIP archive, or damaged beyond use.
    InvalidArchive,
    /// A feature this library does not implement (multi-disk ZIP, encryption, ...).
    Unsupported,
    /// An entry name that could escape the publication's own directory tree.
    UnsafePath,
    /// The entry data and its header disagree (size or checksum).
    CorruptEntry,
    EntryNotFound,
    /// The publication breaks a mandatory rule of its format.
    InvalidPublication,
    /// A version of the format this library does not read.
    UnsupportedVersion,
    /// An XML document is not well formed, or exceeds an XML limit.
    MalformedDocument,
    /// A `Limits` field stopped the work.
    LimitExceeded,
    OutOfMemory,
};

/// Details of the most recent failure. Fixed size, no allocation. Pass a
/// pointer to any call that takes one; it is written only on failure.
pub const Diagnostic = struct {
    code: ?Code = null,
    /// Byte offset in the publication file, when the problem has one.
    offset: ?u64 = null,
    /// 1-based position inside a text document (XML); 0 when unknown.
    line: u64 = 0,
    column: u64 = 0,
    resource_buf: [resource_capacity]u8 = undefined,
    resource_len: u16 = 0,
    /// A parser's own wording, truncated; empty when there is none.
    detail_buf: [detail_capacity]u8 = undefined,
    detail_len: u8 = 0,

    pub const resource_capacity = 256;
    pub const detail_capacity = 128;

    /// The entry or file the problem is in; truncated to fit, empty if unknown.
    pub fn resource(d: *const Diagnostic) []const u8 {
        return d.resource_buf[0..d.resource_len];
    }

    pub fn detail(d: *const Diagnostic) []const u8 {
        return d.detail_buf[0..d.detail_len];
    }

    /// Adds a position and a parser message to a failure already reported.
    pub fn locate(diag: ?*Diagnostic, line: u64, column: u64, text: []const u8) void {
        const d = diag orelse return;
        d.line = line;
        d.column = column;
        d.detail_len = @intCast(copyShown(&d.detail_buf, text));
    }

    /// Records a failure. Safe to call with a null `diag`.
    pub fn report(diag: ?*Diagnostic, code: Code, resource_name: []const u8, offset: ?u64) void {
        const d = diag orelse return;
        d.code = code;
        d.offset = offset;
        d.line = 0;
        d.column = 0;
        d.detail_len = 0;
        d.resource_len = @intCast(copyShown(&d.resource_buf, resource_name));
    }

    /// Copies as much as fits, with `?` for control characters and bytes that
    /// are not UTF-8: names come from the book and get printed.
    fn copyShown(to: []u8, from: []const u8) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < from.len) {
            var cp = shown.decode(from, &i);
            if (shown.isControl(cp) or cp == 0xFFFD) cp = '?';
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(cp, &buf) catch unreachable;
            if (n + len > to.len) break;
            @memcpy(to[n..][0..len], buf[0..len]);
            n += len;
        }
        return n;
    }

    /// The length of `text` without a last UTF-8 sequence that is cut short:
    /// for copying a message into a buffer that may be too small.
    pub fn utf8Prefix(text: []const u8) usize {
        var start = text.len;
        // A sequence is a lead byte and up to three bytes after it.
        while (start > 0 and text.len - start < 4) {
            start -= 1;
            if (text[start] & 0xC0 != 0x80) {
                const need = std.unicode.utf8ByteSequenceLength(text[start]) catch return start;
                return if (text.len - start < need) start else text.len;
            }
        }
        return text.len;
    }

    /// "EBZ-ZIP-009: entry name is not a safe relative path (../x)".
    pub fn format(d: Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const code = d.code orelse return w.writeAll("no diagnostic");
        try w.print("{s}: {s}", .{ code.id(), code.message() });
        if (d.resource_len != 0) try w.print(" ({s})", .{d.resource_buf[0..d.resource_len]});
        if (d.offset) |o| try w.print(" at byte {d}", .{o});
        if (d.line != 0) try w.print(" at {d}:{d}", .{ d.line, d.column });
        if (d.detail_len != 0) try w.print(": {s}", .{d.detail()});
    }
};

test "every code has a unique id and a message" {
    const codes = std.enums.values(Code);
    for (codes, 0..) |a, i| {
        try std.testing.expect(a.message().len > 0);
        for (codes[i + 1 ..]) |b| try std.testing.expect(!std.mem.eql(u8, a.id(), b.id()));
    }
}

test "report truncates the resource and ignores a null diagnostic" {
    Diagnostic.report(null, .zip_corrupt, "x", null);
    var d: Diagnostic = .{};
    const long: [1000]u8 = @splat('a');
    Diagnostic.report(&d, .zip_unsafe_path, &long, 12);
    try std.testing.expectEqual(Code.zip_unsafe_path, d.code.?);
    try std.testing.expectEqual(@as(usize, Diagnostic.resource_capacity), d.resource().len);
    try std.testing.expectEqual(@as(u64, 12), d.offset.?);
}

test "format" {
    var d: Diagnostic = .{};
    Diagnostic.report(&d, .zip_unsafe_path, "../x", 7);
    var buf: [200]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.print("{f}", .{d});
    try std.testing.expectEqualStrings("EBZ-ZIP-009: entry name is not a safe relative path (../x) at byte 7", w.buffered());
}

test "shown text has no control characters or invalid UTF-8, and details are capped" {
    var d: Diagnostic = .{};
    Diagnostic.report(&d, .zip_corrupt, "a\x00b\n\xffc\xc3\xa9\xc3", null);
    try std.testing.expectEqualStrings("a?b??c\xc3\xa9?", d.resource());
    const long: [300]u8 = @splat('d');
    Diagnostic.locate(&d, 1, 2, &long);
    try std.testing.expectEqual(@as(usize, Diagnostic.detail_capacity), d.detail().len);
    Diagnostic.locate(&d, 1, 2, "x\x07y");
    try std.testing.expectEqualStrings("x?y", d.detail());
    // Text that does not fit is cut between characters.
    var tight: Diagnostic = .{};
    var name: [300]u8 = undefined; // 100 times the euro sign
    for (0..100) |i| @memcpy(name[i * 3 ..][0..3], "\xe2\x82\xac");
    Diagnostic.report(&tight, .zip_corrupt, &name, null);
    try std.testing.expectEqual(@as(usize, 255), tight.resource().len); // 85 whole characters
    try std.testing.expect(std.unicode.utf8ValidateSlice(tight.resource()));
}

test "utf8Prefix drops only a sequence that is cut short" {
    const euro = "\xe2\x82\xac";
    try std.testing.expectEqual(@as(usize, 0), Diagnostic.utf8Prefix(""));
    try std.testing.expectEqual(@as(usize, 2), Diagnostic.utf8Prefix("ab"));
    try std.testing.expectEqual(@as(usize, 1), Diagnostic.utf8Prefix("a" ++ euro[0..1]));
    try std.testing.expectEqual(@as(usize, 1), Diagnostic.utf8Prefix("a" ++ euro[0..2]));
    try std.testing.expectEqual(@as(usize, 4), Diagnostic.utf8Prefix("a" ++ euro));
    try std.testing.expectEqual(@as(usize, 0), Diagnostic.utf8Prefix("\xf0\x9f\x98"));
    try std.testing.expectEqual(@as(usize, 4), Diagnostic.utf8Prefix("\xf0\x9f\x98\x80"));
}
