// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Inputs built to waste memory or time (security review of 2026-12-07).

const std = @import("std");
const testing = std.testing;

const zip = @import("zip.zig");
const package = @import("formats/epub/package.zig");
const Diagnostic = @import("diagnostics.zig").Diagnostic;
const Publication = @import("publication.zig").Publication;

test "a failed read is charged against the inflation limit" {
    const file = try zip.testArchive(&.{.{ .name = "a", .data = "0123456789", .crc = 1 }});
    defer testing.allocator.free(file);
    var archive = try zip.Archive.open(testing.allocator, file, .{ .max_inflated_bytes = 25 }, null);
    defer archive.deinit();
    for (0..2) |_| try testing.expectError(error.CorruptEntry, archive.readByName(testing.allocator, "a", null));
    try testing.expectError(error.LimitExceeded, archive.readByName(testing.allocator, "a", null));
}

test "resolved paths are bounded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var deep: [1200]u8 = @splat('a');
    for (&deep, 0..) |*c, i| if (i % 2 == 1) {
        c.* = '/';
    };
    const long: [5000]u8 = @splat('x');
    try testing.expect(try package.resolveHref(a, &deep, "x") == .invalid);
    try testing.expect(try package.resolveHref(a, "", &long) == .invalid);
    try testing.expectEqualStrings("a/x", (try package.resolveHref(a, "a/b", "../x")).archive);
}

test "a package with too many entries is refused" {
    var diag: Diagnostic = .{};
    try testing.expectError(error.LimitExceeded, package.Package.parse(testing.allocator,
        \\<package xmlns="http://www.idpf.org/2007/opf" version="3.0"><manifest><item/><item/><item/></manifest><spine/></package>
    , "p.opf", .{ .max_package_entries = 2 }, &diag));
    try testing.expectEqual(.limit_package_entries, diag.code.?);
}

const container = "<container xmlns='urn:oasis:names:tc:opendocument:xmlns:container'><rootfiles><rootfile full-path='p.opf' media-type='application/oebps-package+xml'/></rootfiles></container>";
const opf = "<package xmlns='http://www.idpf.org/2007/opf' version='3.0'><metadata/><manifest>" ++
    "<item id='a' href='a.xhtml' media-type='application/xhtml+xml'/><item id='s' href='s.css' media-type='text/css'/></manifest>" ++
    "<spine><itemref idref='a'/></spine></package>";

/// An EPUB of one document with `body`, styled by `sheet`.
fn book(body: []const u8, sheet: []const u8) ![]u8 {
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(testing.allocator);
    try doc.print(testing.allocator, "<html xmlns='http://www.w3.org/1999/xhtml'><head><title>T</title><link rel='stylesheet' href='s.css'/></head><body>{s}</body></html>", .{body});
    return zip.testArchive(&.{
        .{ .name = "mimetype", .data = "application/epub+zip" },
        .{ .name = "META-INF/container.xml", .data = container },
        .{ .name = "p.opf", .data = opf },
        .{ .name = "a.xhtml", .data = doc.items },
        .{ .name = "s.css", .data = sheet },
    });
}

/// Passes everything to `parent` and remembers the most memory held at once.
const Counting = struct {
    parent: std.mem.Allocator,
    now: usize = 0,
    peak: usize = 0,

    fn allocator(c: *Counting) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn grow(c: *Counting, by: usize) void {
        c.now += by;
        c.peak = @max(c.peak, c.now);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        const got = c.parent.rawAlloc(len, alignment, ret) orelse return null;
        c.grow(len);
        return got;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        if (!c.parent.rawResize(memory, alignment, new_len, ret)) return false;
        c.now -= memory.len;
        c.grow(new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        const got = c.parent.rawRemap(memory, alignment, new_len, ret) orelse return null;
        c.now -= memory.len;
        c.grow(new_len);
        return got;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        c.now -= memory.len;
        c.parent.rawFree(memory, alignment, ret);
    }
};

/// The most memory `blocks` held at once for `elements` paragraphs and `sheet`.
fn peakFor(elements: usize, sheet: []const u8) !usize {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    for (0..elements) |_| try body.appendSlice(testing.allocator, "<p>a</p><ul><li>b</li></ul>");
    const file = try book(body.items, sheet);
    defer testing.allocator.free(file);
    var p = try Publication.open(testing.allocator, file, .{}, null);
    defer p.deinit();
    var count: Counting = .{ .parent = testing.allocator };
    var b = try p.blocks(count.allocator(), 0, null);
    defer b.deinit();
    return count.peak;
}

test "generated content costs memory by the budget, not by the element" {
    const big: [100_000]u8 = @splat('x');
    const without = try peakFor(300, "p { margin: 0 }");
    // The same rule on every paragraph and every item, and on every marker.
    const with = try peakFor(300, "p::before, p::after, li::before { content: '" ++ big ++ "' } li::marker { content: '" ++ big ++ "' }");
    // 600 copies of 100 kB would be 60 MB; what the document may add is 256 kB.
    try testing.expect(with < without + (2 << 20));
}

test "a saved position has a size limit" {
    const position = @import("position.zig");
    const head = "ebz1;r=0;o=0;n=0;l=f;p=a;b=";
    var saved: [position.max_encoded + 1]u8 = undefined;
    @memset(&saved, 'x');
    @memcpy(saved[0..head.len], head);
    // Exactly the limit is read, one byte more is not.
    var ok = try position.Point.parse(testing.allocator, saved[0..position.max_encoded]);
    ok.deinit(testing.allocator);
    try testing.expectError(error.InvalidPosition, position.Point.parse(testing.allocator, &saved));
}
