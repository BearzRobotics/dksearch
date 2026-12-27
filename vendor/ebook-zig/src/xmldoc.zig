// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! XML parsing for publication documents, over xml-zig (decision 0001).
//!
//! This is the one place that turns `Limits` into xml-zig options and xml-zig
//! failures into this library's diagnostics. Format modules call `parse` and
//! never touch xml-zig's error set.
//!
//! xml-zig never reads DTD declarations or expands declared entities, so a
//! "billion laughs" document cannot grow. A DOCTYPE is accepted and skipped,
//! because EPUB 2 NCX and XHTML 1.1 documents carry one.

const std = @import("std");
const xml = @import("xml");

const diagnostics = @import("diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("limits.zig").Limits;

pub const Document = xml.Document;
pub const Element = xml.Element;
pub const xml_namespace = xml.xml_namespace;

/// Parses `bytes` into a tree the caller frees with `deinit`.
/// `resource` names the document in the diagnostic (for example its path in
/// the publication).
pub fn parse(gpa: std.mem.Allocator, bytes: []const u8, resource: []const u8, limits: Limits, diag: ?*Diagnostic) Error!Document {
    return parseWith(gpa, bytes, resource, limits, .{}, diag);
}

pub const Extra = struct {
    /// Accept XHTML 1.0 named entities (`&nbsp;`) without a declaration.
    xhtml_entities: bool = false,
};

/// The encoding names that xml-zig does not know but that mean UTF-8 or
/// US-ASCII, as generators write them ("UTF8", "utf_8", "ASCII"). Names are
/// compared without case.
const encoding_aliases = [_][2][]const u8{
    .{ "utf8", "UTF-8" },
    .{ "utf_8", "UTF-8" },
    .{ "ascii", "US-ASCII" },
    .{ "us_ascii", "US-ASCII" },
};

/// `bytes` with the encoding name in the XML declaration replaced by the
/// standard one, if it is one of `encoding_aliases`; null if nothing changes.
/// Only an ASCII-compatible declaration at the start (after a byte order mark)
/// is looked at. The caller frees the copy.
fn withStandardEncoding(gpa: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error!?[]u8 {
    const start: usize = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) 3 else 0;
    if (!std.mem.startsWith(u8, bytes[start..], "<?xml")) return null;
    const end = std.mem.indexOfPos(u8, bytes, start, "?>") orelse return null;
    const decl = bytes[start..end];
    const at = std.mem.indexOf(u8, decl, "encoding") orelse return null;
    var i = at + "encoding".len;
    while (i < decl.len and (decl[i] == ' ' or decl[i] == '\t' or decl[i] == '\r' or decl[i] == '\n')) i += 1;
    if (i >= decl.len or decl[i] != '=') return null;
    i += 1;
    while (i < decl.len and (decl[i] == ' ' or decl[i] == '\t' or decl[i] == '\r' or decl[i] == '\n')) i += 1;
    if (i >= decl.len or (decl[i] != '"' and decl[i] != '\'')) return null;
    const quote = decl[i];
    const name_start = i + 1;
    const name_end = std.mem.indexOfScalarPos(u8, decl, name_start, quote) orelse return null;
    const name = decl[name_start..name_end];
    for (encoding_aliases) |alias| {
        if (!std.ascii.eqlIgnoreCase(name, alias[0])) continue;
        const out = try gpa.alloc(u8, bytes.len - name.len + alias[1].len);
        const from = start + name_start;
        @memcpy(out[0..from], bytes[0..from]);
        @memcpy(out[from..][0..alias[1].len], alias[1]);
        @memcpy(out[from + alias[1].len ..], bytes[from + name.len ..]);
        return out;
    }
    return null;
}

pub fn parseWith(gpa: std.mem.Allocator, input: []const u8, resource: []const u8, limits: Limits, extra: Extra, diag: ?*Diagnostic) Error!Document {
    const renamed = try withStandardEncoding(gpa, input);
    defer if (renamed) |r| gpa.free(r);
    const bytes = renamed orelse input;
    var xml_diag: xml.Diagnostic = .{};
    return xml.Document.parse(gpa, bytes, .{
        .trim_blank_text = false,
        .reader = .{
            .doctype = .skip,
            .entities = if (extra.xhtml_entities) &xml.entities.xhtml else &.{},
            .max_depth = limits.max_xml_depth,
            .max_input_bytes = limits.max_xml_bytes,
        },
    }, &xml_diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            Diagnostic.report(diag, if (err == error.LimitExceeded) .limit_xml else .xml_malformed, resource, null);
            Diagnostic.locate(diag, xml_diag.line, xml_diag.column, xml_diag.message);
            return if (err == error.LimitExceeded) error.LimitExceeded else error.MalformedDocument;
        },
    };
}

/// The text directly in `el`, without that of its child elements.
pub fn ownText(a: std.mem.Allocator, el: *const Element) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (el.children) |c| switch (c) {
        .text, .cdata => |t| try out.appendSlice(a, t),
        else => {},
    };
    return out.items;
}

test "well-formed document parses" {
    var doc = try parse(std.testing.allocator, "<?xml version=\"1.0\"?><package><metadata/></package>", "OEBPS/content.opf", .{}, null);
    defer doc.deinit();
    try std.testing.expectEqualStrings("package", doc.root.name.local);
}

test "DOCTYPE is skipped and declared entities are not expanded" {
    const bomb =
        \\<?xml version="1.0"?>
        \\<!DOCTYPE a [<!ENTITY x "0123456789"><!ENTITY y "&x;&x;&x;&x;&x;&x;&x;&x;&x;&x;">]>
        \\<a>&y;</a>
    ;
    var d: Diagnostic = .{};
    try std.testing.expectError(error.MalformedDocument, parse(std.testing.allocator, bomb, "x.xml", .{}, &d));
    try std.testing.expectEqual(diagnostics.Code.xml_malformed, d.code.?);
    try std.testing.expectEqualStrings("x.xml", d.resource());

    var doc = try parse(std.testing.allocator, "<!DOCTYPE html PUBLIC \"-//W3C//DTD XHTML 1.1//EN\" \"x.dtd\"><html/>", "x", .{}, null);
    doc.deinit();
}

test "malformed document reports a position" {
    var d: Diagnostic = .{};
    try std.testing.expectError(error.MalformedDocument, parse(std.testing.allocator, "<a>\n  <b>\n</a>", "n.xml", .{}, &d));
    try std.testing.expectEqual(@as(u64, 3), d.line);
    try std.testing.expect(d.detail().len > 0);
}

test "depth and size limits" {
    var d: Diagnostic = .{};
    const deep = "<a><a><a><a></a></a></a></a>";
    try std.testing.expectError(error.LimitExceeded, parse(std.testing.allocator, deep, "d", .{ .max_xml_depth = 3 }, &d));
    try std.testing.expectEqual(diagnostics.Code.limit_xml, d.code.?);
    try std.testing.expectError(error.LimitExceeded, parse(std.testing.allocator, deep, "d", .{ .max_xml_bytes = 5 }, &d));
}

test "empty input and out of memory" {
    try std.testing.expectError(error.MalformedDocument, parse(std.testing.allocator, "", "e", .{}, null));
    var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, parse(fa.allocator(), "<a/>", "e", .{}, null));
}

test "XHTML entities only when asked" {
    const doc = "<a>x&nbsp;y&mdash;z</a>";
    try std.testing.expectError(error.MalformedDocument, parse(std.testing.allocator, doc, "e", .{}, null));
    var d = try parseWith(std.testing.allocator, doc, "e", .{}, .{ .xhtml_entities = true }, null);
    defer d.deinit();
    const t = try d.root.textContent(std.testing.allocator);
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings("x\u{a0}y\u{2014}z", t);
    try std.testing.expectError(error.MalformedDocument, parseWith(std.testing.allocator, "<a>&bogus;</a>", "e", .{}, .{ .xhtml_entities = true }, null));
}

test "windows-1252 documents are read (xml-zig 0.3.0)" {
    const doc = "<?xml version=\"1.0\" encoding=\"windows-1252\"?><a>caf\xe9 \x93q\x94</a>";
    var d = try parse(std.testing.allocator, doc, "w", .{}, null);
    defer d.deinit();
    const t = try d.root.textContent(std.testing.allocator);
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings("caf\u{e9} \u{201c}q\u{201d}", t);
    try std.testing.expectError(error.MalformedDocument, parse(std.testing.allocator, "<?xml version=\"1.0\" encoding=\"klingon\"?><a/>", "w", .{}, null));
}

test "common spellings of UTF-8 and US-ASCII are accepted" {
    for ([_][]const u8{ "UTF8", "utf8", "Utf_8", "ascii", "US_ASCII", "utf-8" }) |name| {
        var buffer: [96]u8 = undefined;
        const doc = try std.fmt.bufPrint(&buffer, "<?xml version=\"1.0\" encoding=\"{s}\"?><a>x</a>", .{name});
        var d = try parse(std.testing.allocator, doc, "e", .{}, null);
        d.deinit();
    }
    // Single quotes, spaces round the equals sign and a byte order mark.
    var d = try parse(std.testing.allocator, "\xef\xbb\xbf<?xml version='1.0' encoding = 'UTF8' standalone='yes'?><a>\xc3\xa9</a>", "e", .{}, null);
    defer d.deinit();
    const t = try d.root.textContent(std.testing.allocator);
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings("\u{e9}", t);
    // What xml-zig does not read stays an error, and text that only looks like a declaration is left alone.
    try std.testing.expectError(error.MalformedDocument, parse(std.testing.allocator, "<?xml version=\"1.0\" encoding=\"iso-8859-15\"?><a/>", "e", .{}, null));
    var ok = try parse(std.testing.allocator, "<?xml version=\"1.0\"?><a b='encoding=\"utf8\"'/>", "e", .{}, null);
    ok.deinit();
    var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, parse(fa.allocator(), "<?xml version=\"1.0\" encoding=\"UTF8\"?><a/>", "e", .{}, null));
}
