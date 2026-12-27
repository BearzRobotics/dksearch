// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Undoing font obfuscation. This is not decryption: both schemes XOR the
//! start of a font with a key made from the publication's own identifier, so
//! applying one a second time restores the original.
//!
//! References:
//! - IDPF (`http://www.idpf.org/2008/embedding`): EPUB 3.3 §4.4 "Font
//!   obfuscation". Key: SHA-1 of the unique identifier without U+0020, U+0009,
//!   U+000D and U+000A; XORed over the first 1040 bytes.
//! - Adobe (`http://ns.adobe.com/pdf/enc#RC`): no specification consulted.
//!   Third-party source: calibre, `conversion/plugins/epub_input.py`. Key: the
//!   16 bytes of a UUID identifier; XORed over the first 1024 bytes.
//!   Difference from calibre: the unique identifier is preferred when it is a
//!   UUID; calibre takes the last identifier marked as one.

const std = @import("std");
const mem = std.mem;
const Sha1 = std.crypto.hash.Sha1;

const package = @import("package.zig");
const encryption = @import("encryption.zig");

pub const Scheme = enum {
    idpf,
    adobe,

    pub fn fromAlgorithm(uri: []const u8) ?Scheme {
        if (mem.eql(u8, uri, encryption.idpf_obfuscation)) return .idpf;
        if (mem.eql(u8, uri, encryption.adobe_obfuscation)) return .adobe;
        return null;
    }
};

/// Undoes (or applies) `scheme` on `bytes` in place, with the key taken from
/// `pkg`. False, leaving `bytes` alone, if the package has no identifier the
/// scheme can make a key from.
pub fn apply(scheme: Scheme, pkg: *const package.Package, bytes: []u8) bool {
    switch (scheme) {
        .idpf => {
            const id = pkg.uniqueIdentifier() orelse return false;
            const key = idpfKey(id.value) orelse return false;
            xorPrefix(bytes, &key, 1040);
        },
        .adobe => {
            const key = adobePackageKey(pkg) orelse return false;
            xorPrefix(bytes, &key, 1024);
        },
    }
    return true;
}

fn xorPrefix(bytes: []u8, key: []const u8, len: usize) void {
    for (bytes[0..@min(bytes.len, len)], 0..) |*b, i| b.* ^= key[i % key.len];
}

/// Null if nothing but whitespace is left to hash.
fn idpfKey(identifier: []const u8) ?[Sha1.digest_length]u8 {
    var sha: Sha1 = .init(.{});
    var used = false;
    var parts = mem.tokenizeAny(u8, identifier, " \t\r\n");
    while (parts.next()) |part| {
        sha.update(part);
        used = true;
    }
    return if (used) sha.finalResult() else null;
}

/// The unique identifier if it is a UUID, else the last identifier that is.
fn adobePackageKey(pkg: *const package.Package) ?[16]u8 {
    if (pkg.uniqueIdentifier()) |id| if (uuidBytes(id.value)) |key| return key;
    var found: ?[16]u8 = null;
    for (pkg.dc) |e| {
        if (!mem.eql(u8, e.term, "identifier")) continue;
        if (uuidBytes(e.value)) |key| found = key;
    }
    return found;
}

/// The 32 hex digits of a UUID, bare or after a prefix such as `urn:uuid:`.
/// Hyphens and braces are ignored.
fn uuidBytes(identifier: []const u8) ?[16]u8 {
    const trimmed = mem.trim(u8, identifier, " \t\r\n");
    const tail = if (mem.lastIndexOfScalar(u8, trimmed, ':')) |i| trimmed[i + 1 ..] else trimmed;
    var out: [16]u8 = undefined;
    var n: usize = 0;
    for (tail) |c| {
        if (c == '-' or c == '{' or c == '}') continue;
        const digit = std.fmt.charToDigit(c, 16) catch return null;
        if (n == 32) return null;
        out[n / 2] = if (n % 2 == 0) digit << 4 else out[n / 2] | digit;
        n += 1;
    }
    return if (n == 32) out else null;
}

const testing = std.testing;

test "idpf key ignores whitespace (FIPS 180 'abc' vector)" {
    const digest = "\xa9\x99\x3e\x36\x47\x06\x81\x6a\xba\x3e\x25\x71\x78\x50\xc2\x6c\x9c\xd0\xd8\x9d";
    try testing.expectEqualStrings(digest, &idpfKey(" a\tb\r\nc ").?);
    try testing.expect(idpfKey(" \t\r\n") == null);
}

test "uuid forms" {
    const want = "\x00\x11\x22\x33\x44\x55\x66\x77\x88\x99\xaa\xbb\xcc\xdd\xee\xff";
    for ([_][]const u8{
        "urn:uuid:00112233-4455-6677-8899-aabbccddeeff",
        " 00112233445566778899AABBCCDDEEFF\n",
        "{00112233-4455-6677-8899-aabbccddeeff}",
    }) |text| try testing.expectEqualStrings(want, &uuidBytes(text).?);
    for ([_][]const u8{ "", "urn:isbn:9780000000000", "00112233", "00112233445566778899aabbccddeeff00", "zz112233445566778899aabbccddeeff" }) |text|
        try testing.expect(uuidBytes(text) == null);
}

test "only the prefix changes, short files included" {
    var long: [1100]u8 = @splat(0);
    xorPrefix(&long, "\x01\x02\x03", 1040);
    try testing.expectEqualSlices(u8, "\x01\x02\x03\x01", long[0..4]);
    try testing.expect(long[1039] != 0);
    try testing.expectEqual(@as(u8, 0), long[1040]);
    var short = [_]u8{ 0, 0 };
    xorPrefix(&short, "\x01\x02\x03", 1040);
    try testing.expectEqualSlices(u8, "\x01\x02", &short);
}
