//! The separate works of an anthology, from the bookmarks of its PDF (ADR 0102). A volume of collected writings holds
//! many works by many hands, and one label for the whole of it misleads. Nothing is guessed from the text: a work
//! starts at a bookmark of the first level, at one that has its own "Title Page", or under a heading that is an
//! author's name in capitals. Introductions and notes are set apart, as they are usually an editor's.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Item = struct { depth: u8, page: u32, title: []const u8 };

pub const Work = struct {
    title: []const u8,
    /// From an author heading; null when the bookmarks do not say.
    author: ?[]const u8,
    /// An introduction, preface, note or index rather than the work itself.
    editorial: bool,
    first: u32,
    last: u32,
};

const max_items = 20_000;

/// The bookmarks in what `pdftohtml -xml` prints.
pub fn parseOutline(arena: Allocator, xml: []const u8) Allocator.Error![]const Item {
    var out: std.ArrayList(Item) = .empty;
    var at = std.mem.indexOf(u8, xml, "<outline>") orelse return out.items;
    var depth: u8 = 0;
    while (std.mem.indexOfScalarPos(u8, xml, at, '<')) |open| {
        const rest = xml[open..];
        if (std.mem.startsWith(u8, rest, "<outline>")) {
            depth +|= 1;
        } else if (std.mem.startsWith(u8, rest, "</outline>")) {
            depth -|= 1;
        } else if (std.mem.startsWith(u8, rest, "<item page=\"")) {
            const num = rest["<item page=\"".len..];
            const quote = std.mem.indexOfScalar(u8, num, '"') orelse break;
            const close = std.mem.indexOf(u8, num, "</item>") orelse break;
            const gt = std.mem.indexOfScalarPos(u8, num, quote, '>') orelse break;
            if (std.fmt.parseInt(u32, num[0..quote], 10)) |page| {
                if (gt < close and page > 0 and out.items.len < max_items) try out.append(arena, .{ .depth = depth, .page = page, .title = try plain(arena, num[gt + 1 .. close]) });
            } else |_| {}
        }
        at = open + 1;
    }
    return out.items;
}

/// Entities undone, tags dropped, runs of white space made one blank.
fn plain(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var in_tag = false;
    outer: while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '<') in_tag = true;
        if (in_tag) {
            if (c == '>') in_tag = false;
            continue;
        }
        if (c == '&') {
            for ([_]struct { []const u8, u8 }{ .{ "&amp;", '&' }, .{ "&lt;", '<' }, .{ "&gt;", '>' }, .{ "&quot;", '"' }, .{ "&#39;", '\'' }, .{ "&apos;", '\'' } }) |e| {
                if (std.mem.startsWith(u8, s[i..], e[0])) {
                    try out.append(arena, e[1]);
                    i += e[0].len - 1;
                    continue :outer;
                }
            }
        }
        if (std.ascii.isWhitespace(c)) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(arena, ' ');
        } else try out.append(arena, c);
    }
    return std.mem.trim(u8, out.items, " ");
}

fn starts(title: []const u8, words: []const []const u8) bool {
    for (words) |w| if (std.ascii.startsWithIgnoreCase(title, w)) return true;
    return false;
}

fn isFront(title: []const u8) bool {
    return starts(title, &.{ "cover", "about this book", "table of contents", "title page", "contents", "credits", "related books" });
}

fn isEditorial(title: []const u8) bool {
    return starts(title, &.{ "introduc", "general introduc", "historical introduc", "bibliograph", "preface", "prefatory", "prolegomena", "elucidation", "excurs", "appendix", "appended note", "index", "dedication", "note by" });
}

/// Capitals and no small letters, such as "CLEMENT OF ROME".
fn isShout(title: []const u8) bool {
    var letters: usize = 0;
    for (title) |c| {
        if (std.ascii.isLower(c)) return false;
        if (std.ascii.isUpper(c)) letters += 1;
    }
    return letters > 2 and !isEditorial(title) and !isFront(title);
}

/// "CLEMENT OF ROME" as "Clement of Rome".
fn nameCase(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    const out = try arena.dupe(u8, s);
    var start = true;
    for (out) |*c| {
        c.* = if (start) c.* else std.ascii.toLower(c.*);
        start = c.* == ' ' or c.* == '-';
    }
    // "IRENÆUS": the ligature is not an ASCII letter.
    for ([_][2][]const u8{ .{ "\u{c6}", "\u{e6}" }, .{ "\u{152}", "\u{153}" } }) |pair| {
        var from: usize = 1;
        while (std.mem.indexOfPos(u8, out, from, pair[0])) |at| : (from = at + 2) if (out[at - 1] != ' ') @memcpy(out[at..][0..2], pair[1]);
    }
    for ([_][]const u8{ " Of ", " The ", " And " }) |small| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, out, from, small)) |at| : (from = at + 1) out[at + 1] = std.ascii.toLower(out[at + 1]);
    }
    return out;
}

fn hasChild(items: []const Item, i: usize, prefix: ?[]const u8) bool {
    for (items[i + 1 ..]) |it| {
        if (it.depth <= items[i].depth) break;
        if (it.depth == items[i].depth + 1 and (prefix == null or std.ascii.startsWithIgnoreCase(it.title, prefix.?))) return true;
    }
    return false;
}

/// The works of a volume of `pages` pages, in order; null when the bookmarks do not show at least three.
pub fn split(arena: Allocator, items: []const Item, pages: u32) Allocator.Error!?[]const Work {
    const Open = struct { title: []const u8, author: ?[]const u8, editorial: bool, first: u32, depth: u8 };
    var found: std.ArrayList(Open) = .empty;
    // The works that enclose where we are, outermost first.
    var around: std.ArrayList(Open) = .empty;
    var author: ?[]const u8 = null;
    var heading_depth: u8 = 0;
    for (items, 0..) |it, i| {
        if (it.page > pages or it.title.len == 0) continue;
        while (around.items.len > 0 and around.items[around.items.len - 1].depth >= it.depth) _ = around.pop();
        if (it.depth == 1) {
            author = null;
            heading_depth = 0;
            if (isShout(it.title) and hasChild(items, i, null)) {
                author = try nameCase(arena, it.title);
                heading_depth = 1;
                continue;
            }
        }
        if (isFront(it.title)) continue;
        const editorial = isEditorial(it.title);
        const own_page = hasChild(items, i, "title page");
        const boundary = it.depth == 1 or own_page or (heading_depth > 0 and it.depth == heading_depth + 1) or (editorial and it.depth <= 3);
        if (boundary) {
            const outer: ?Open = if (around.items.len > 0) around.items[around.items.len - 1] else null;
            const title = if (editorial and outer != null) try std.fmt.allocPrint(arena, "{s} \u{2014} {s}", .{ it.title, outer.?.title }) else it.title;
            const open: Open = .{ .title = title, .author = author, .editorial = editorial, .first = it.page, .depth = it.depth };
            try found.append(arena, open);
            if (!editorial) try around.append(arena, open);
        } else if (found.items.len > 0 and found.items[found.items.len - 1].editorial and it.depth <= found.items[found.items.len - 1].depth and around.items.len > 0) {
            // The work goes on after its introduction.
            var back = around.items[around.items.len - 1];
            back.first = it.page;
            try found.append(arena, back);
        }
    }
    var out: std.ArrayList(Work) = .empty;
    for (found.items, 0..) |w, i| {
        const next = if (i + 1 < found.items.len) found.items[i + 1].first else pages + 1;
        const last = @max(w.first, next -| 1);
        // A heading page of a work that resumes after its introduction is not worth a document.
        if (!w.editorial and last <= w.first) {
            const again = for (found.items[i + 1 ..]) |later| {
                if (!later.editorial and std.mem.eql(u8, later.title, w.title)) break true;
            } else false;
            if (again) continue;
        }
        // Two bookmarks of one page: the later one has it.
        if (next == w.first and i + 1 < found.items.len and w.editorial == found.items[i + 1].editorial) continue;
        try out.append(arena, .{ .title = w.title, .author = w.author, .editorial = w.editorial, .first = w.first, .last = @min(last, pages) });
    }
    return if (out.items.len >= 3) out.items else null;
}

const testing = std.testing;

test "an anthology's bookmarks give its works, authors and editor's matter" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const xml =
        \\<pdf2xml><outline>
        \\<item page="1">Cover</item>
        \\<item page="3">CLEMENT OF ROME</item>
        \\<outline>
        \\<item page="4">Introductory Note</item>
        \\<item page="6">First Epistle</item>
        \\<outline><item page="7">Chapter I.</item></outline>
        \\</outline>
        \\<item page="20">A Treatise on Grace &amp; Nature.</item>
        \\<outline>
        \\<item page="20">Title Page.</item>
        \\<item page="21">Preface.</item>
        \\<item page="23">Book I</item>
        \\</outline>
        \\</outline></pdf2xml>
    ;
    const works = (try split(a, try parseOutline(a, xml), 30)).?;
    try testing.expectEqual(@as(usize, 4), works.len);
    try testing.expectEqualStrings("Introductory Note", works[0].title);
    try testing.expect(works[0].editorial);
    try testing.expectEqualStrings("First Epistle", works[1].title);
    try testing.expectEqualStrings("Clement of Rome", works[1].author.?);
    try testing.expectEqual(@as(u32, 6), works[1].first);
    try testing.expectEqual(@as(u32, 19), works[1].last);
    try testing.expectEqualStrings("Preface. \u{2014} A Treatise on Grace & Nature.", works[2].title);
    try testing.expectEqualStrings("A Treatise on Grace & Nature.", works[3].title);
    try testing.expectEqual(@as(u32, 23), works[3].first);
    try testing.expectEqual(@as(u32, 30), works[3].last);
    try testing.expect(works[3].author == null);
    try testing.expectEqualStrings("Iren\u{e6}us of Lyons", try nameCase(a, "IREN\u{c6}US OF LYONS"));
    // A book with too few bookmarks stays whole.
    try testing.expect((try split(a, &.{.{ .depth = 1, .page = 1, .title = "Only" }}, 10)) == null);
}
