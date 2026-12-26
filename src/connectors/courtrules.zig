//! The Michigan Court Rules as courts.michigan.gov publishes them: one PDF of every chapter, read here from the text
//! `pdftotext -layout` makes of it. A rule's heading starts at the left margin after an empty line
//! (`Rule 2.116 Summary Disposition`); its text is indented; each page ends with its chapter and that chapter's date.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Rule = struct {
    /// `2.116`, `5.743a`.
    number: []const u8,
    heading: []const u8,
    /// The rule's text in Markdown paragraphs.
    body: []const u8,
    /// `Chapter 2. Civil Procedure`, empty if no page footer named it.
    chapter: []const u8 = "",
    /// When the chapter was last updated, as the footer says.
    updated: []const u8 = "",
    /// The page of the PDF (from 1) the rule starts on.
    page: u32,
};

pub const Error = error{ NotCourtRules, OutOfMemory };

const Chapter = struct { number: []const u8, title: []const u8, updated: []const u8 };

/// `Chapter 2. Civil Procedure        Page 55        Chapter Updated September 1, 2026`
fn footer(line: []const u8) ?Chapter {
    if (!std.mem.startsWith(u8, line, "Chapter ")) return null;
    const updated_at = std.mem.indexOf(u8, line, "Chapter Updated ") orelse return null;
    const page_at = std.mem.indexOf(u8, line[0..updated_at], " Page ") orelse return null;
    const title = std.mem.trimEnd(u8, line[0..page_at], " ");
    const dot = std.mem.indexOfScalar(u8, title, '.') orelse return null;
    return .{ .number = title["Chapter ".len..dot], .title = title, .updated = std.mem.trim(u8, line[updated_at + "Chapter Updated ".len ..], " ") };
}

/// The number of a heading line and the words after it.
fn heading(line: []const u8) ?struct { []const u8, []const u8 } {
    if (!std.mem.startsWith(u8, line, "Rule ")) return null;
    var i: usize = "Rule ".len;
    const start = i;
    while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
    if (i == start or i + 1 >= line.len or line[i] != '.' or !std.ascii.isDigit(line[i + 1])) return null;
    i += 1;
    while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
    if (i < line.len and std.ascii.isLower(line[i])) i += 1;
    const number = line[start..i];
    if (i < line.len and line[i] == '.') i += 1;
    if (i >= line.len or line[i] != ' ') return null;
    const words = std.mem.trim(u8, line[i..], " ");
    // A line of the table of contents ends in dots and a page number.
    if (words.len == 0 or std.mem.indexOf(u8, words, "....") != null) return null;
    return .{ number, words };
}

/// True for a line that opens a numbered part: `(A) `, `(10) `, `(a) `, `(iv) `.
fn opensPart(text: []const u8) bool {
    if (text.len < 3 or text[0] != '(') return false;
    var i: usize = 1;
    while (i < text.len and i <= 5 and std.ascii.isAlphanumeric(text[i])) i += 1;
    return i > 1 and i + 1 < text.len and text[i] == ')' and text[i + 1] == ' ';
}

const Line = struct { text: []const u8, page: u32 };

/// The lines of the whole text without page footers, or the empty lines around them: a sentence that runs over a page
/// stays in one piece.
fn pageless(arena: Allocator, text: []const u8, chapters: *std.ArrayList(Chapter)) Allocator.Error![]const Line {
    var out: std.ArrayList(Line) = .empty;
    var page: u32 = 1;
    var after_footer = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        var line = std.mem.trimEnd(u8, raw, " \r");
        while (line.len > 0 and line[0] == '\x0c') {
            page += 1;
            line = line[1..];
        }
        if (footer(line)) |c| {
            const known = for (chapters.items) |k| {
                if (std.mem.eql(u8, k.number, c.number)) break true;
            } else false;
            if (!known) try chapters.append(arena, c);
            while (out.items.len > 0 and out.items[out.items.len - 1].text.len == 0) _ = out.pop();
            after_footer = true;
            continue;
        }
        if (after_footer and line.len == 0) continue;
        // A part that starts at the top of a page is still a new paragraph.
        after_footer = false;
        try out.append(arena, .{ .text = line, .page = page });
    }
    return out.items;
}

pub fn parse(arena: Allocator, text: []const u8) Error![]const Rule {
    if (std.ascii.findIgnoreCase(text[0..@min(text.len, 8192)], "MICHIGAN COURT RULES") == null) return error.NotCourtRules;
    var chapters: std.ArrayList(Chapter) = .empty;
    const lines = try pageless(arena, text, &chapters);
    var out: std.ArrayList(Rule) = .empty;
    var i: usize = 0;
    while (i < lines.len) {
        const found = (if (i == 0 or lines[i - 1].text.len == 0) heading(lines[i].text) else null) orelse {
            i += 1;
            continue;
        };
        const page = lines[i].page;
        var title: std.ArrayList(u8) = .empty;
        try title.appendSlice(arena, found[1]);
        i += 1;
        // A long heading runs on at the margin.
        while (i < lines.len and lines[i].text.len > 0 and lines[i].text[0] != ' ') : (i += 1)
            try title.print(arena, " {s}", .{lines[i].text});

        var body: std.ArrayList(u8) = .empty;
        var open = false;
        while (i < lines.len) : (i += 1) {
            const line = lines[i].text;
            const margin = line.len > 0 and line[0] != ' ';
            if (margin and (i == 0 or lines[i - 1].text.len == 0)) {
                // The next rule, or the heading of a subchapter or chapter.
                if (heading(line) != null or std.mem.startsWith(u8, line, "Subchapter ") or std.mem.startsWith(u8, line, "Chapter ")) break;
            }
            const words = std.mem.trim(u8, line, " ");
            if (words.len == 0) {
                open = false;
                continue;
            }
            if (body.items.len > 0) try body.appendSlice(arena, if (!open or opensPart(words)) "\n\n" else " ");
            // The layout's runs of spaces (justified lines) are one space.
            var parts = std.mem.tokenizeScalar(u8, words, ' ');
            var first = true;
            while (parts.next()) |w| {
                if (!first) try body.append(arena, ' ');
                try body.appendSlice(arena, w);
                first = false;
            }
            open = true;
        }
        const chapter_number = found[0][0..std.mem.indexOfScalar(u8, found[0], '.').?];
        var rule: Rule = .{ .number = found[0], .heading = title.items, .body = body.items, .page = page };
        for (chapters.items) |c| if (std.mem.eql(u8, c.number, chapter_number)) {
            rule.chapter = c.title;
            rule.updated = c.updated;
        };
        try out.append(arena, rule);
    }
    if (out.items.len == 0) return error.NotCourtRules;
    return out.items;
}

const testing = std.testing;

test "rules are cut at their headings, with footers, contents lines and layout taken out" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const text =
        \\                       MICHIGAN COURT RULES OF 1985
        \\
        \\    Rule 2.116 Summary Disposition ........................ 55
        \\
        \\Subchapter 2.100 Commencement of Action; Service of Process; Pleadings;
        \\Motions
        \\
        \\Rule 2.116 Summary Disposition
        \\
        \\     (A) Judgment on Stipulated Facts.
        \\         (1) The parties may submit a stipulation of facts under
        \\             (C)(8), (9) and   this rule, which the court
        \\
        \\
        \\
        \\Chapter 2. Civil Procedure             Page 55           Chapter Updated September 1, 2026
        \\
    ++ "\x0c" ++
        \\             shall consider.
        \\     (B) Motion.
        \\
        \\Rule 5.743a Appeal by a Person Returned After
        \\Alternative Treatment
        \\
        \\     The text, which cites
        \\Rule 2.116 in running words.
        \\
        \\
        \\Chapter 5. Probate Court               Page 56           Chapter Updated September 2, 2026
    ;
    const got = try parse(a, text);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("2.116", got[0].number);
    try testing.expectEqualStrings("Summary Disposition", got[0].heading);
    try testing.expectEqualStrings("(A) Judgment on Stipulated Facts.\n\n(1) The parties may submit a stipulation of facts under (C)(8), (9) and this rule, which the court shall consider.\n\n(B) Motion.", got[0].body);
    try testing.expectEqualStrings("Chapter 2. Civil Procedure", got[0].chapter);
    try testing.expectEqualStrings("September 1, 2026", got[0].updated);
    try testing.expectEqualStrings("5.743a", got[1].number);
    try testing.expectEqualStrings("Appeal by a Person Returned After Alternative Treatment", got[1].heading);
    try testing.expectEqualStrings("The text, which cites Rule 2.116 in running words.", got[1].body);
    try testing.expectEqual(@as(u32, 2), got[1].page);
    try testing.expectError(error.NotCourtRules, parse(a, "Rule 1.1 Of some other book\n"));
}
