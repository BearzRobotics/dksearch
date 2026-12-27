//! E-books read with ebook-zig (vendor/ebook-zig): which files it takes, and their text for the index. EPUB is
//! indexed by `officetext`; it is here for the browser reader (`/doc/<id>/read`, ADR 0098).

const std = @import("std");
const Allocator = std.mem.Allocator;
pub const lib = @import("ebook");
const officetext = @import("officetext.zig");

pub const Kind = enum {
    epub,
    mobi,
    fb2,
    comic,

    pub fn contentType(k: Kind) []const u8 {
        return switch (k) {
            .epub => "application/epub+zip",
            .mobi => "application/x-mobipocket-ebook",
            .fb2 => "application/x-fictionbook+xml",
            .comic => "application/vnd.comicbook+zip",
        };
    }
};

/// Which kind of e-book a file is by its name. CBR is not read: it needs a C library that is not built in.
pub fn kindOf(name: []const u8) ?Kind {
    const table = [_]struct { []const u8, Kind }{
        .{ ".epub", .epub }, .{ ".mobi", .mobi }, .{ ".azw", .mobi },  .{ ".azw3", .mobi }, .{ ".fb2", .fb2 },
        .{ ".fbz", .fb2 },   .{ ".fb2.zip", .fb2 }, .{ ".cbz", .comic }, .{ ".cbt", .comic }, .{ ".cb7", .comic },
    };
    for (table) |row| if (std.ascii.endsWithIgnoreCase(name, row[0])) return row[1];
    return null;
}

pub const Error = error{ NotABook, TooMuchText, OutOfMemory };

/// The text and the particulars of a book. A comic has no text: it is found by its title and particulars.
pub fn extract(gpa: Allocator, arena: Allocator, bytes: []const u8, name: []const u8, max_text: u64) Error!officetext.Extracted {
    var book = lib.Publication.open(gpa, bytes, .{}, null) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.NotABook,
    };
    defer book.deinit();

    var text: std.ArrayList(u8) = .empty;
    if (kindOf(name) != .comic) for (book.sections) |section| {
        const index = section.document orelse continue;
        // A part that cannot be read does not lose the rest of the book.
        var part = book.blocks(gpa, index, null) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer part.deinit();
        for (part.blocks) |block| {
            const piece = part.text[@min(block.start, part.text.len)..@min(block.end, part.text.len)];
            if (piece.len == 0) continue;
            if (text.items.len + piece.len > max_text) return error.TooMuchText;
            // The soft hyphens a book keeps for breaking lines would hide its words from a search.
            var rest = piece;
            while (std.mem.indexOf(u8, rest, "\u{ad}")) |at| {
                try text.appendSlice(arena, rest[0..at]);
                rest = rest[at + 2 ..];
            }
            try text.appendSlice(arena, rest);
            try text.append(arena, '\n');
        }
    };

    const meta = book.metadata;
    var got: officetext.Extracted = .{ .text = std.mem.trim(u8, text.items, " \n") };
    if (meta.titles.len > 0 and meta.titles[0].len > 0) got.title = try arena.dupe(u8, meta.titles[0]);
    for (meta.contributors) |c| if (c.creator and c.name.len > 0) {
        got.author = try arena.dupe(u8, c.name);
        break;
    };
    if (meta.languages.len > 0 and meta.languages[0].len > 0) got.language = try arena.dupe(u8, meta.languages[0]);
    if (meta.date.len > 0) got.date = try arena.dupe(u8, meta.date);
    if (meta.description.len > 0) got.description = try arena.dupe(u8, meta.description);
    const subjects = try arena.alloc([]const u8, meta.subjects.len);
    for (subjects, meta.subjects) |*to, s| to.* = try arena.dupe(u8, s);
    got.keywords = subjects;
    return got;
}

test "names say which files are books" {
    try std.testing.expectEqual(Kind.mobi, kindOf("A Book.AZW3").?);
    try std.testing.expectEqual(Kind.fb2, kindOf("a.fb2.zip").?);
    try std.testing.expectEqual(Kind.comic, kindOf("a.cbz").?);
    try std.testing.expect(kindOf("a.zip") == null and kindOf("a.cbr") == null);
}

test "a FictionBook gives its text and particulars" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const xml =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0"><description><title-info>
        \\<author><first-name>Ada</first-name><last-name>Penn</last-name></author><book-title>The Quarry</book-title><lang>en</lang>
        \\</title-info></description><body><section><title><p>One</p></title><p>The zeppelin landed.</p></section></body></FictionBook>
    ;
    const got = try extract(std.testing.allocator, ar.allocator(), xml, "q.fb2", 10_000);
    try std.testing.expectEqualStrings("The Quarry", got.title.?);
    try std.testing.expect(std.mem.indexOf(u8, got.text, "zeppelin") != null);
    try std.testing.expectError(error.NotABook, extract(std.testing.allocator, ar.allocator(), "not a book", "q.mobi", 10_000));
}
