//! Turning stored text into HTML that is safe to show in the viewer page.
//!
//! Markdown goes through `md-zig` and then the allow-list sanitizer in `htmlsafe.zig`, so even
//! raw HTML inside a Markdown file cannot add script, styles, frames or forms to our page. Links
//! to other sites stay; links relative to the file and all images are dropped (the page's content
//! security policy would block remote images anyway, and relative addresses mean nothing here).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const md = @import("mdzig");
const htmlsafe = @import("htmlsafe.zig");

/// Largest Markdown rendered, in bytes.
pub const max_markdown_bytes = 1024 * 1024;

/// Where the pictures of a document are served from, when they can be: `base` + the number in `dkimg:N`.
const Places = struct {
    images: ?[]const u8 = null,
    /// Keep links relative to the page (a note's, to other notes and to pages here).
    relative: bool = false,
};

/// Whether `url` is an address on this server written relative to the page: no scheme and no other host.
fn isRelative(url: []const u8) bool {
    if (url.len == 0 or std.mem.startsWith(u8, url, "//")) return false;
    for (url) |c| if (c <= 0x20 or c == '\\' or c == 0x7f) return false;
    const end = std.mem.indexOfAny(u8, url, "/?#") orelse url.len;
    return std.mem.indexOfScalar(u8, url[0..end], ':') == null;
}

fn rewrite(ctx: ?*anyopaque, arena: Allocator, kind: htmlsafe.UrlKind, url: []const u8) Allocator.Error!?[]const u8 {
    const places: *const Places = @ptrCast(@alignCast(ctx.?));
    if (kind == .image) {
        // A note's picture of part of a PDF page.
        if (places.relative and std.mem.startsWith(u8, url, "projects/file?") and isRelative(url)) return url;
        const b = places.images orelse return null;
        const t = std.mem.trim(u8, url, " \t\r\n");
        if (!std.mem.startsWith(u8, t, "dkimg:")) return null;
        const n = std.fmt.parseInt(u32, t["dkimg:".len..], 10) catch return null;
        return try std.fmt.allocPrint(arena, "{s}{d}", .{ b, n });
    }
    const trimmed = std.mem.trim(u8, url, " \t\r\n");
    if (trimmed.len > 0 and trimmed[0] == '#') return trimmed; // a link within the page
    if (std.mem.indexOf(u8, trimmed, "://") != null or std.ascii.startsWithIgnoreCase(trimmed, "mailto:")) return trimmed;
    if (places.relative and isRelative(trimmed)) return trimmed;
    return null; // relative to a file we do not serve
}

pub const Error = error{ OutOfMemory, TooLarge };

/// Safe HTML for a Markdown document, allocated from `arena`.
pub fn markdown(arena: Allocator, text: []const u8, image_base: ?[]const u8) Error![]const u8 {
    return rendered(arena, text, .{ .images = image_base });
}

/// A note written here: its relative links are kept.
pub fn note(arena: Allocator, text: []const u8) Error![]const u8 {
    return rendered(arena, text, .{ .relative = true });
}

fn rendered(arena: Allocator, text: []const u8, places_in: Places) Error![]const u8 {
    if (text.len > max_markdown_bytes) return error.TooLarge;
    var doc = md.Document.parse(arena, text, .{
        .max_bytes = max_markdown_bytes,
        .extensions = .{ .tables = true, .strikethrough = true, .task_lists = true, .autolinks = true, .tagfilter = true, .footnotes = true, .front_matter = true, .definition_lists = true },
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.TooLarge, // too large, a line too long, or nested too deeply
    };
    defer doc.deinit();
    var raw: Io.Writer.Allocating = .init(arena);
    doc.writeHtml(arena, &raw.writer) catch return error.OutOfMemory;
    var places = places_in;
    return htmlsafe.sanitizeAlloc(arena, raw.written(), .{ .rewrite = rewrite, .ctx = &places }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.WriteFailed => return error.OutOfMemory,
    };
}

const testing = std.testing;

test "pictures of the original file (dkimg:N) are shown when a place to serve them from is given, and dropped otherwise" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "Before\n\n![](dkimg:2)\n\n![](https://example.org/remote.png)\n\n![x](javascript:alert(1))\n\nAfter";
    const with = try markdown(a, text, "/doc/ab12/image/");
    try expectContains(with, "<img src=\"/doc/ab12/image/2\"");
    try testing.expect(std.mem.indexOf(u8, with, "remote.png") == null);
    try testing.expect(std.mem.indexOf(u8, with, "javascript") == null);
    const without = try markdown(a, text, null);
    try testing.expect(std.mem.indexOf(u8, without, "<img") == null);
}

fn expectContains(hay: []const u8, needle: []const u8) !void {
    errdefer std.debug.print("missing: {s}\nin: {s}\n", .{ needle, hay });
    try testing.expect(std.mem.indexOf(u8, hay, needle) != null);
}

test "Markdown renders headings, lists, code, tables and links" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = try markdown(arena.allocator(),
        \\# Title
        \\
        \\Some *emphasis*, **strong**, `code` and a [site](https://example.org/a?b=1&c=2).
        \\
        \\- one
        \\- two
        \\
        \\| a | b |
        \\|---|---|
        \\| 1 | 2 |
        \\
        \\```
        \\let x = 1 < 2;
        \\```
    , null);
    for ([_][]const u8{ "<h1>Title</h1>", "<em>emphasis</em>", "<strong>strong</strong>", "<code>code</code>", "<li>one</li>", "<table>", "<td>1</td>", "<pre>", "&lt; 2", "href=\"https://example.org/a?b=1&amp;c=2\"" }) |n| try expectContains(out, n);
}

test "Markdown cannot bring script, handlers, frames, styles or local links into the page" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = try markdown(arena.allocator(),
        \\<script>alert(1)</script>
        \\
        \\<img src="x" onerror="alert(1)">
        \\
        \\<iframe src="http://evil.example"></iframe>
        \\
        \\<div style="position:fixed" class="side">overlay</div>
        \\
        \\[bad](javascript:alert(1)) [local](other.md) [frag](#top) [ok](http://example.org)
        \\
        \\![picture](pic.png) ![remote](http://example.org/p.png)
    , null);
    const lower = try std.ascii.allocLowerString(arena.allocator(), out);
    // Markup that is shown as visible text (md-zig escapes some raw tags) is fine; live markup is not.
    for ([_][]const u8{ "<script", "<iframe", "<img", " style=\"", " class=\"", " onerror=\"", "href=\"javascript:" }) |bad| {
        errdefer std.debug.print("found {s} in: {s}\n", .{ bad, out });
        try testing.expect(std.mem.indexOf(u8, lower, bad) == null);
    }
    try expectContains(out, "overlay"); // the text stays
    try expectContains(out, "picture"); // an image that cannot be shown leaves its alt text
    try expectContains(out, "href=\"#top\"");
    try expectContains(out, "href=\"http://example.org\"");
    try testing.expect(std.mem.indexOf(u8, out, "other.md") == null); // the link text stays, the address does not
}

test "too large Markdown is refused, and hostile input is only text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, max_markdown_bytes + 1);
    @memset(big, 'a');
    try testing.expectError(error.TooLarge, markdown(a, big, null));
    var nested: std.ArrayList(u8) = .empty;
    for (0..5000) |_| try nested.appendSlice(a, "> ");
    try nested.appendSlice(a, "deep");
    _ = markdown(a, nested.items, null) catch |e| try testing.expect(e == error.TooLarge);
}

test "a note keeps links relative to the page, and no script or other host by that door" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = try note(arena.allocator(), "[a](?id=1&note=2) [b](cite?q=MCL+1) [c](javascript:alert(1)) [d](//evil.example/x)");
    try expectContains(out, "href=\"?id=1&amp;note=2\"");
    try expectContains(out, "href=\"cite?q=MCL+1\"");
    try testing.expect(std.mem.indexOf(u8, out, "javascript") == null);
    try testing.expect(std.mem.indexOf(u8, out, "evil") == null);
}
