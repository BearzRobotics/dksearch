//! The catalogue of Latin liturgical books kept by Usuarium (ELTE, Budapest), read through its API and written as one
//! Markdown file a book (docs/decisions/0132). The data is CC BY-NC 4.0, so every file carries the credit it asks for.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const credit = "Data retrieved from USUARIUM: A Digital Library and Database for the Study of Latin Liturgical " ++
    "History in the Middle Ages and Early Modern Period (http://usuarium.elte.hu) built by Miklós István Földváry " ++
    "et al. at Eötvös Loránd University (Budapest, Hungary), Research Group of Liturgical History, from 2015 " ++
    "onwards. Licence: CC BY-NC 4.0.";

pub const Book = struct { path: []const u8, url: []const u8, text: []const u8 };
pub const Page = struct { books: []const Book, next: ?[]const u8 };

const Named = struct { name: ?[]const u8 = null, label: ?[]const u8 = null, short_name: ?[]const u8 = null, city: ?[]const u8 = null, country: ?[]const u8 = null, country_code: ?[]const u8 = null };
const Listed = struct { short_name: ?[]const u8 = null, catalogue_number: ?[]const u8 = null };
const Record = struct {
    id: u64,
    short_title: ?[]const u8 = null,
    original_title: ?[]const u8 = null,
    edition: ?[]const u8 = null,
    age: ?[]const u8 = null,
    online: ?[]const u8 = null,
    remark: ?[]const u8 = null,
    manuscript: ?bool = null,
    shelfmark_of_library: ?[]const u8 = null,
    library: ?Named = null,
    origin: ?Named = null,
    printers: ?[]const Named = null,
    genres: ?[]const Named = null,
    catalogues: ?[]const Listed = null,
};

/// A value on one line: what the server sends must not add headings or lines of its own.
fn line(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const out = try a.dupe(u8, std.mem.trim(u8, text[0..@min(text.len, 2000)], " \r\n\t"));
    for (out) |*c| if (c.* < 0x20) {
        c.* = ' ';
    };
    return out;
}

fn field(a: Allocator, w: *std.Io.Writer, label: []const u8, value: ?[]const u8) !void {
    const v = try line(a, value orelse return);
    if (v.len > 0) try w.print("- {s}: {s}\n", .{ label, v });
}

fn fileName(a: Allocator, id: u64, title: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (title) |c| {
        if (out.items.len >= 80 and (c & 0xc0) != 0x80) break;
        if (c >= 0x80 or std.ascii.isAlphanumeric(c)) {
            try out.append(a, c);
        } else if (out.items.len > 0 and out.items[out.items.len - 1] != '-') try out.append(a, '-');
    }
    return std.fmt.allocPrint(a, "{s}-{d}.md", .{ std.mem.trimEnd(u8, out.items, "-"), id });
}

fn render(a: Allocator, r: Record) !Book {
    const title = try line(a, r.short_title orelse r.original_title orelse "Untitled book");
    const url = try std.fmt.allocPrint(a, "https://usuarium.elte.hu/book/{d}/view", .{r.id});
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    try w.print("# {s}", .{title});
    if (r.age) |age| try w.print(" ({s})", .{try line(a, age)});
    try w.writeAll("\n\n");
    try field(a, w, "Original title", r.original_title);
    try field(a, w, "Edition", r.edition);
    try field(a, w, "Date", r.age);
    if (r.manuscript) |m| try field(a, w, "Form", if (m) "manuscript" else "print");
    if (r.origin) |o| try field(a, w, "Use of", o.name);
    for (r.genres orelse &.{}) |g| try field(a, w, "Kind of book", g.label);
    for (r.printers orelse &.{}) |p| try field(a, w, "Printer", p.name);
    if (r.library) |l| try field(a, w, "Library", l.name);
    try field(a, w, "Shelfmark", r.shelfmark_of_library);
    for (r.catalogues orelse &.{}) |c| if (c.short_name) |name|
        try field(a, w, "Catalogued in", try std.fmt.allocPrint(a, "{s} {s}", .{ name, c.catalogue_number orelse "" }));
    try field(a, w, "Read it online", r.online);
    try field(a, w, "Remark", r.remark);
    try w.print("- Usuarium: {s}\n\n{s}\n", .{ url, credit });
    return .{ .path = try fileName(a, r.id, title), .url = url, .text = aw.written() };
}

/// One page of `/api/v1/sources`.
pub fn parse(a: Allocator, json: []const u8) error{ BadPage, OutOfMemory }!Page {
    const Body = struct { data: []const Record, page: struct { next: ?[]const u8 = null } };
    const body = std.json.parseFromSliceLeaky(Body, a, json, .{ .ignore_unknown_fields = true }) catch |e|
        return if (e == error.OutOfMemory) error.OutOfMemory else error.BadPage;
    const books = try a.alloc(Book, body.data.len);
    for (body.data, books) |r, *b| b.* = render(a, r) catch return error.OutOfMemory;
    return .{ .books = books, .next = body.page.next };
}

test "a page of the catalogue gives a file a book, and no line of the server's own making" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const page = try parse(ar.allocator(),
        \\{"data":[{"id":7,"short_title":"Missale Exemplare / ../x","age":"1501","manuscript":false,
        \\"origin":{"id":1,"name":"Nowhere"},"genres":[{"id":4,"label":"Missal"}],
        \\"remark":"one\n# two","online":null}],"page":{"limit":1,"next":"https://usuarium.elte.hu/api/v1/sources?cursor=a"}}
    );
    try std.testing.expectEqualStrings("Missale-Exemplare-x-7.md", page.books[0].path);
    try std.testing.expect(std.mem.indexOf(u8, page.books[0].text, "# Missale Exemplare / ../x (1501)\n") == 0);
    try std.testing.expect(std.mem.indexOf(u8, page.books[0].text, "- Remark: one # two\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, page.books[0].text, "CC BY-NC 4.0") != null);
    try std.testing.expect(page.next != null);
    try std.testing.expectError(error.BadPage, parse(ar.allocator(), "<html>"));
}
