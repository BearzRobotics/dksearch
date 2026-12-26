//! "Is this case still good law?": which later cases cite it, and which of those citations stand near words such as
//! "overruled" (docs/decisions/0090). It points a reader at what to read. It cannot say that a case is good law: a
//! later court may overturn a rule without citing the case, cite it by another reporter or a short form, or use words
//! this does not know, and the words it finds may be about something else.

const std = @import("std");
const Allocator = std.mem.Allocator;
const answer = @import("answer.zig");

/// The citation a case's title carries (`Roe v. Wade, 410 U.S. 113 (1973)`); null for a document that is not a case.
pub fn citationOf(title: []const u8) ?[]const u8 {
    if (title.len < 8 or title[title.len - 1] != ')') return null;
    const open = std.mem.lastIndexOf(u8, title, " (") orelse return null;
    const year = title[open + 2 .. title.len - 1];
    if (year.len != 4) return null;
    for (year) |c| if (!std.ascii.isDigit(c)) return null;
    const comma = std.mem.lastIndexOf(u8, title[0..open], ", ") orelse return null;
    const cite = answer.citationIn(title[comma + 2 .. open]) orelse return null;
    return if (cite.len == open - comma - 2) cite else null;
}

/// Words that may mean a later court undid or narrowed the case, by their stems.
const warnings = [_]struct { stem: []const u8, label: []const u8 }{
    .{ .stem = "overrul", .label = "overruled" },
    .{ .stem = "abrogat", .label = "abrogated" },
    .{ .stem = "supersed", .label = "superseded" },
    .{ .stem = "disapprov", .label = "disapproved" },
    .{ .stem = "no longer good law", .label = "no longer good law" },
    .{ .stem = "declined to follow", .label = "not followed" },
    .{ .stem = "decline to follow", .label = "not followed" },
    .{ .stem = "revers", .label = "reversed" },
    .{ .stem = "vacat", .label = "vacated" },
};

/// How far before and after the citation a warning word is looked for.
const before_bytes = 240;
const after_bytes = 160;
const max_mentions = 4;

pub const Mention = struct {
    /// What the word near it says, if any.
    warning: ?[]const u8,
    /// The text around the citation.
    excerpt: []const u8,
};

/// `text` without `<!-- page 5 -->` and other comments, whole or cut off at either end.
fn withoutComments(arena: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    if (std.mem.indexOf(u8, text, "-->")) |end| if (std.mem.indexOf(u8, text[0..end], "<!--") == null) {
        at = end + 3;
    };
    while (std.mem.indexOfPos(u8, text, at, "<!--")) |open| {
        try out.appendSlice(arena, text[at..open]);
        const close = std.mem.indexOfPos(u8, text, open, "-->") orelse return out.items;
        at = close + 3;
    }
    try out.appendSlice(arena, text[at..]);
    return out.items;
}

/// Where `text` cites `cite` at or after `from`. Spaces and full stops do not count: courts print `410 U.S. 113`,
/// `410 U. S. 113` and `410 US 113`. The volume and page must be whole numbers.
fn find(text: []const u8, from: usize, cite: []const u8) ?struct { usize, usize } {
    const skip = struct {
        fn f(c: u8) bool {
            return c == ' ' or c == '.' or c == '\n';
        }
    }.f;
    var i = from;
    outer: while (std.mem.indexOfScalarPos(u8, text, i, cite[0])) |start| {
        i = start + 1;
        if (start > 0 and std.ascii.isDigit(text[start - 1])) continue;
        var t = start;
        for (cite) |want| {
            if (skip(want)) continue;
            while (t < text.len and skip(text[t])) t += 1;
            if (t >= text.len or text[t] != want) continue :outer;
            t += 1;
        }
        if (t < text.len and std.ascii.isDigit(text[t])) continue;
        // The page number must not have been run together with the reporter: `1 U.S. 3 7` is not `1 U.S. 37`.
        const page_at = std.mem.lastIndexOfScalar(u8, cite, ' ') orelse 0;
        const page = cite[@min(page_at + 1, cite.len)..];
        if (!std.mem.endsWith(u8, text[start..t], page)) continue;
        return .{ start, t };
    }
    return null;
}

/// The places `text` cites `cite`, those with a warning first; at most four.
pub fn mentions(arena: Allocator, text: []const u8, cite: []const u8) Allocator.Error![]const Mention {
    var warned: std.ArrayList(Mention) = .empty;
    var plain: std.ArrayList(Mention) = .empty;
    var at: usize = 0;
    while (find(text, at, cite)) |found| {
        const i = found[0];
        at = found[1];
        var from = i -| before_bytes;
        while (from < i and (text[from] & 0xC0) == 0x80) from += 1;
        var to = @min(at + after_bytes, text.len);
        while (to < text.len and (text[to] & 0xC0) == 0x80) to += 1;
        const around = try withoutComments(arena, text[from..to]);
        for (around) |*c| if (c.* == '\n') {
            c.* = ' ';
        };
        const warning: ?[]const u8 = for (warnings) |w| {
            if (std.ascii.findIgnoreCase(around, w.stem) != null) break w.label;
        } else null;
        const list = if (warning != null) &warned else &plain;
        if (list.items.len < max_mentions) try list.append(arena, .{ .warning = warning, .excerpt = around });
    }
    try warned.appendSlice(arena, plain.items);
    return warned.items[0..@min(warned.items.len, max_mentions)];
}

const testing = std.testing;

test "a case title gives its citation, other titles do not" {
    try testing.expectEqualStrings("410 U.S. 113", citationOf("Roe v. Wade, 410 U.S. 113 (1973)").?);
    try testing.expectEqualStrings("30 Mich. App. 384", citationOf("People v. Smith, 30 Mich. App. 384 (1971)").?);
    for ([_][]const u8{ "18 U.S.C. § 4. Misprision of felony", "Annual report (2019)", "Minutes, 12 May (2020)", "" }) |t|
        try testing.expect(citationOf(t) == null);
}

test "warnings are found near the citation and listed first" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const text = "We rely on Plessy, 1 U.S. 37, for the rule.\n" ++ &@as([600]u8, @splat('x')) ++ "To that extent 1 U.S. 37 is\noverruled. See also 11 U.S. 37 and 1 U.S. 370.";
    const got = try mentions(a, text, "1 U.S. 37");
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("overruled", got[0].warning.?);
    try testing.expect(got[1].warning == null);
    try testing.expect(std.mem.indexOfScalar(u8, got[0].excerpt, '\n') == null);
    try testing.expectEqual(@as(usize, 0), (try mentions(a, "nothing here", "1 U.S. 37")).len);
    for ([_][]const u8{ "in 478 U. S. 186 we", "478 US 186", "478 U.S.\n186" }) |as_printed|
        try testing.expectEqual(@as(usize, 1), (try mentions(a, as_printed, "478 U.S. 186")).len);
    try testing.expectEqualStrings("a  b 1 U.S. 37 c ", (try mentions(a, "age 3 -->a <!-- page 9 --> b 1 U.S. 37 c <!-- pa", "1 U.S. 37"))[0].excerpt);
    try testing.expectEqual(@as(usize, 0), (try mentions(a, "478 U.S. 1 86 and 1478 U.S. 186", "478 U.S. 186")).len);
}
