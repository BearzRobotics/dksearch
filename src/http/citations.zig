//! Citations to copy, and the cheat sheet behind them (`/citations`). The generator sets out what the reader typed in
//! the order a style asks for. It does not look anything up or change capitals, and it says to check the result.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const guides = @import("guides");
const html = @import("html.zig");

pub const Style = enum { indigo, apa, mla, chicago };
pub const Kind = enum { book, article, web, case };

/// What the reader knows about the work. Empty means not given.
pub const Work = struct {
    style: Style = .indigo,
    kind: Kind = .book,
    /// `First Last`, several separated by `;`.
    author: []const u8 = "",
    /// For a case, its name.
    title: []const u8 = "",
    /// The journal or web site.
    container: []const u8 = "",
    publisher: []const u8 = "",
    year: []const u8 = "",
    volume: []const u8 = "",
    issue: []const u8 = "",
    /// An article's pages, or where a book's or a case's first page is.
    pages: []const u8 = "",
    /// The page being pointed to.
    pin: []const u8 = "",
    url: []const u8 = "",
    court: []const u8 = "",
    reporter: []const u8 = "",
};

const Name = struct { first: []const u8, last: []const u8 };

fn names(arena: Allocator, author: []const u8) Allocator.Error![]const Name {
    var out: std.ArrayList(Name) = .empty;
    var it = std.mem.splitScalar(u8, author, ';');
    while (it.next()) |raw| {
        const one = std.mem.trim(u8, raw, " \t,");
        if (one.len == 0) continue;
        // `Last, First` is taken as written.
        if (std.mem.indexOfScalar(u8, one, ',')) |comma| {
            try out.append(arena, .{ .last = one[0..comma], .first = std.mem.trim(u8, one[comma + 1 ..], " ") });
        } else if (std.mem.lastIndexOfScalar(u8, one, ' ')) |space| {
            try out.append(arena, .{ .first = one[0..space], .last = one[space + 1 ..] });
        } else try out.append(arena, .{ .first = "", .last = one });
    }
    return out.items;
}

/// HTML being put together: what the reader typed is escaped, the style's own italics are not.
const Out = struct {
    w: *Writer,

    fn raw(o: Out, s: []const u8) Writer.Error!void {
        try o.w.writeAll(s);
    }
    fn text(o: Out, s: []const u8) Writer.Error!void {
        try html.writeEscaped(o.w, s);
    }
    fn italic(o: Out, s: []const u8) Writer.Error!void {
        try o.raw("<i>");
        try o.text(s);
        try o.raw("</i>");
    }
    /// `s` and a full stop, if it does not end in one.
    fn sentence(o: Out, s: []const u8) Writer.Error!void {
        try o.text(s);
        if (s.len > 0 and std.mem.indexOfScalar(u8, ".?!", s[s.len - 1]) == null) try o.raw(".");
    }
};

/// `M. A.` from `Maria Anne`.
fn initials(o: Out, first: []const u8) Writer.Error!void {
    var it = std.mem.tokenizeAny(u8, first, " .");
    var n: usize = 0;
    while (it.next()) |w| : (n += 1) {
        const len = std.unicode.utf8ByteSequenceLength(w[0]) catch 1;
        if (n > 0) try o.raw(" ");
        try o.text(w[0..@min(len, w.len)]);
        try o.raw(".");
    }
}

fn authors(o: Out, style: Style, list: []const Name) Writer.Error!void {
    if (list.len == 0) return;
    switch (style) {
        .indigo => {
            for (list[0..if (list.len > 2) 1 else list.len], 0..) |n, i| {
                if (i > 0) try o.raw(" &amp; ");
                if (n.first.len > 0) {
                    try o.text(n.first);
                    try o.raw(" ");
                }
                try o.text(n.last);
            }
            if (list.len > 2) try o.raw(" et al.");
        },
        .apa => for (list, 0..) |n, i| {
            if (i > 0) try o.raw(if (i + 1 == list.len) ", &amp; " else ", ");
            try o.text(n.last);
            if (n.first.len > 0) {
                try o.raw(", ");
                try initials(o, n.first);
            }
        },
        .mla, .chicago => {
            try o.text(list[0].last);
            if (list[0].first.len > 0) {
                try o.raw(", ");
                try o.text(list[0].first);
            }
            if (style == .mla and list.len > 2) return o.raw(", et al");
            for (list[1..], 1..) |n, i| {
                try o.raw(if (i + 1 == list.len) ", and " else ", ");
                if (n.first.len > 0) {
                    try o.text(n.first);
                    try o.raw(" ");
                }
                try o.text(n.last);
            }
        },
    }
}

/// The author's part and what follows it, in the styles that end it with a full stop.
fn lead(o: Out, style: Style, list: []const Name) Writer.Error!void {
    if (list.len == 0) return;
    try authors(o, style, list);
    if (style == .indigo) return o.raw(", ");
    // Initials already end in one.
    const last = list[list.len - 1];
    if (!(style == .apa and last.first.len > 0) and !std.mem.endsWith(u8, last.first, ".")) try o.raw(".");
    try o.raw(" ");
}

/// Writes the citation of `work` as HTML.
pub fn write(arena: Allocator, w: *Writer, work: Work) (Allocator.Error || Writer.Error)!void {
    const o: Out = .{ .w = w };
    const list = try names(arena, work.author);
    const year = if (work.year.len > 0) work.year else if (work.style == .apa) "n.d." else "";
    // A case is written the legal way whatever the style.
    if (work.kind == .case) {
        try o.italic(work.title);
        if (work.volume.len > 0 or work.reporter.len > 0) {
            try o.raw(", ");
            try o.text(work.volume);
            try o.raw(" ");
            try o.text(work.reporter);
            try o.raw(" ");
            try o.text(work.pages);
        }
        if (work.pin.len > 0) {
            try o.raw(", ");
            try o.text(work.pin);
        }
        if (work.court.len > 0 or work.year.len > 0) {
            try o.raw(" (");
            try o.text(work.court);
            if (work.court.len > 0 and work.year.len > 0) try o.raw(" ");
            try o.text(work.year);
            try o.raw(")");
        }
        return o.raw(".");
    }
    try lead(o, work.style, list);
    switch (work.style) {
        .indigo => {
            if (work.kind == .article) {
                try o.italic(work.title);
                try o.raw(", ");
                if (work.volume.len > 0) {
                    try o.text(work.volume);
                    try o.raw(" ");
                }
                try o.text(work.container);
                try o.raw(" ");
                try o.text(work.pages);
                if (work.pin.len > 0) {
                    try o.raw(", ");
                    try o.text(work.pin);
                }
            } else {
                try o.italic(work.title);
                if (work.pin.len > 0) {
                    try o.raw(" ");
                    try o.text(work.pin);
                }
                if (work.container.len > 0) {
                    try o.raw(", ");
                    try o.text(work.container);
                }
            }
            if (year.len > 0) {
                try o.raw(" (");
                try o.text(year);
                try o.raw(")");
            }
            if (work.url.len > 0) {
                try o.raw(", ");
                try o.text(work.url);
            }
            try o.raw(".");
        },
        .apa => {
            // Without an author the title goes first.
            if (list.len > 0) {
                try o.raw("(");
                try o.text(year);
                try o.raw("). ");
            }
            if (work.kind == .article) {
                try o.sentence(work.title);
            } else {
                try o.raw("<i>");
                try o.text(work.title);
                try o.raw("</i>.");
            }
            if (list.len == 0) {
                try o.raw(" (");
                try o.text(year);
                try o.raw(").");
            }
            if (work.kind == .article) {
                try o.raw(" <i>");
                try o.text(work.container);
                if (work.volume.len > 0) {
                    try o.raw(", ");
                    try o.text(work.volume);
                }
                try o.raw("</i>");
                if (work.issue.len > 0) {
                    try o.raw("(");
                    try o.text(work.issue);
                    try o.raw(")");
                }
                if (work.pages.len > 0) {
                    try o.raw(", ");
                    try o.text(work.pages);
                }
                try o.raw(".");
            } else {
                const from = if (work.kind == .web) work.container else work.publisher;
                if (from.len > 0) {
                    try o.raw(" ");
                    try o.sentence(from);
                }
            }
            if (work.url.len > 0) {
                try o.raw(" ");
                try o.text(work.url);
            }
        },
        .mla, .chicago => {
            const mla = work.style == .mla;
            if (work.kind == .book) {
                try o.raw("<i>");
                try o.text(work.title);
                try o.raw("</i>.");
                if (work.publisher.len > 0) {
                    try o.raw(" ");
                    try o.text(work.publisher);
                    if (year.len > 0) try o.raw(",");
                }
                if (year.len > 0) {
                    try o.raw(" ");
                    try o.text(year);
                }
                try o.raw(".");
            } else {
                try o.raw("&ldquo;");
                try o.sentence(work.title);
                try o.raw("&rdquo;");
                if (work.container.len > 0) {
                    try o.raw(" <i>");
                    try o.text(work.container);
                    try o.raw("</i>");
                }
                if (work.kind == .article) {
                    if (work.volume.len > 0) {
                        try o.raw(if (mla) ", vol. " else " ");
                        try o.text(work.volume);
                    }
                    if (work.issue.len > 0) {
                        try o.raw(", no. ");
                        try o.text(work.issue);
                    }
                    if (year.len > 0) {
                        try o.raw(if (mla) ", " else " (");
                        try o.text(year);
                        if (!mla) try o.raw(")");
                    }
                    if (work.pages.len > 0) {
                        try o.raw(if (mla) ", pp. " else ": ");
                        try o.text(work.pages);
                    }
                } else if (year.len > 0) {
                    try o.raw(", ");
                    try o.text(year);
                }
                try o.raw(".");
                if (work.url.len > 0) {
                    try o.raw(" ");
                    try o.text(work.url);
                    try o.raw(".");
                }
            }
        },
    }
}

/// The citation of a piece of law whose title begins with how it is cited, as the law sources title theirs; null for
/// any other title.
pub fn ofLaw(arena: Allocator, title: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.startsWith(u8, title, "Pub. L. ")) {
        const open = std.mem.indexOf(u8, title, " (") orelse return null;
        const close = std.mem.indexOfScalarPos(u8, title, open, ')') orelse return null;
        return try std.fmt.allocPrint(arena, "Pub. L. No. {s}, {s}.", .{ title["Pub. L. ".len..open], title[open + 2 .. close] });
    }
    // The citation ends at the full stop before the heading.
    const marks = [_][]const u8{ " U.S.C. \u{a7} ", " C.F.R. \u{a7} ", "MCL Article ", "MCL ", "MCR ", "Fed. R. Civ. P. ", "Fed. R. Crim. P. ", "Fed. R. App. P. ", "Fed. R. Evid. ", "Fed. R. Bankr. P. " };
    for (marks) |mark| {
        const at = std.mem.indexOf(u8, title, mark) orelse continue;
        const numbered = mark[0] == ' ';
        if (if (numbered) at > 3 else at != 0) continue;
        const end = std.mem.indexOfPos(u8, title, at + mark.len, ". ") orelse title.len;
        const cited = std.mem.trimEnd(u8, title[0..end], ".");
        if (std.mem.eql(u8, mark, "MCL Article ")) {
            const rest = cited[mark.len..];
            const sign = std.mem.indexOf(u8, rest, " \u{a7} ") orelse return null;
            return try std.fmt.allocPrint(arena, "Mich. Const. art. {s}, {s}.", .{ rest[0..sign], rest[sign + 1 ..] });
        }
        if (std.mem.eql(u8, mark, "MCL ")) return try std.fmt.allocPrint(arena, "Mich. Comp. Laws \u{a7} {s}.", .{cited[mark.len..]});
        if (std.mem.eql(u8, mark, "MCR ")) return try std.fmt.allocPrint(arena, "Mich. Ct. R. {s}.", .{cited[mark.len..]});
        return try std.fmt.allocPrint(arena, "{s}.", .{cited});
    }
    return null;
}

/// `*italic*`, `**bold**` and `` `code` `` in a line of the cheat sheet, the rest escaped.
fn inline_(w: *Writer, s: []const u8) Writer.Error!void {
    var i: usize = 0;
    var italic = false;
    var bold = false;
    var code = false;
    var from: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '`') {
            try html.writeEscaped(w, s[from..i]);
            try w.writeAll(if (code) "</code>" else "<code>");
            code = !code;
        } else if (c == '*' and !code and i + 1 < s.len and s[i + 1] == '*') {
            try html.writeEscaped(w, s[from..i]);
            try w.writeAll(if (bold) "</b>" else "<b>");
            bold = !bold;
            i += 1;
        } else if (c == '*' and !code and (italic or (i + 1 < s.len and !std.ascii.isWhitespace(s[i + 1]) and !std.ascii.isDigit(s[i + 1])))) {
            try html.writeEscaped(w, s[from..i]);
            try w.writeAll(if (italic) "</i>" else "<i>");
            italic = !italic;
        } else continue;
        from = i + 1;
    }
    try html.writeEscaped(w, s[from..]);
    if (italic) try w.writeAll("</i>");
    if (bold) try w.writeAll("</b>");
    if (code) try w.writeAll("</code>");
}

/// The cheat sheet: headings, paragraphs, lists and tables, which is all it is written with.
fn writeGuide(w: *Writer, markdown: []const u8) Writer.Error!void {
    var lines = std.mem.splitScalar(u8, markdown, '\n');
    var list = false;
    var table: u8 = 0; // 1: the head row is written
    while (lines.next()) |line| {
        const row = std.mem.startsWith(u8, line, "|");
        const item = std.mem.startsWith(u8, line, "- ");
        if (table > 0 and !row) {
            try w.writeAll("</tbody></table></div>\n");
            table = 0;
        }
        if (list and !item) {
            try w.writeAll("</ul>\n");
            list = false;
        }
        if (row) {
            if (std.mem.startsWith(u8, line, "|--")) continue;
            const head = table == 0;
            try w.writeAll(if (head) "<div class=\"tablewrap\"><table class=\"data\"><thead><tr>" else "<tr>");
            var cells = std.mem.splitSequence(u8, std.mem.trim(u8, line, "| "), " | ");
            while (cells.next()) |cell| {
                try w.writeAll(if (head) "<th>" else "<td>");
                try inline_(w, std.mem.trim(u8, cell, " "));
                try w.writeAll(if (head) "</th>" else "</td>");
            }
            try w.writeAll(if (head) "</tr></thead><tbody>" else "</tr>");
            table = 1;
        } else if (item) {
            if (!list) try w.writeAll("<ul>");
            list = true;
            try w.writeAll("<li>");
            try inline_(w, line[2..]);
            try w.writeAll("</li>");
        } else if (std.mem.startsWith(u8, line, "#")) {
            const level = std.mem.indexOfNone(u8, line, "#") orelse continue;
            const n = @min(level + 1, 4);
            try w.print("<h{d}>", .{n});
            try inline_(w, std.mem.trim(u8, line[level..], " "));
            try w.print("</h{d}>\n", .{n});
        } else if (std.mem.eql(u8, line, "---")) {
            try w.writeAll("<hr>\n");
        } else if (line.len > 0) {
            try w.writeAll("<p>");
            try inline_(w, line);
            try w.writeAll("</p>\n");
        }
    }
    if (table > 0) try w.writeAll("</tbody></table></div>\n");
    if (list) try w.writeAll("</ul>\n");
}

const Field = struct { name: []const u8, label: []const u8 };
const fields = [_]Field{
    .{ .name = "author", .label = "Author (First Last; separate several with ;)" },
    .{ .name = "title", .label = "Title, or case name" },
    .{ .name = "container", .label = "Journal or web site" },
    .{ .name = "publisher", .label = "Publisher" },
    .{ .name = "year", .label = "Year" },
    .{ .name = "volume", .label = "Volume" },
    .{ .name = "issue", .label = "Issue" },
    .{ .name = "pages", .label = "Pages, or first page" },
    .{ .name = "pin", .label = "Page you are pointing to" },
    .{ .name = "court", .label = "Court (cases)" },
    .{ .name = "reporter", .label = "Reporter (cases)" },
    .{ .name = "url", .label = "Web address" },
};

/// The page: the generator, what it made from `work` (when it has a title), and the cheat sheet.
pub fn writePage(arena: Allocator, w: *Writer, work: Work) (Allocator.Error || Writer.Error)!void {
    try html.writeHead(w, "Citations - dksearch");
    try w.writeAll("<body><main>");
    try html.writeBrandHeading(w);
    try w.writeAll("<h2 id=\"make\">Make a citation</h2>\n<p class=\"notice\"><b>Check it before you use it.</b> This sets out what you type in the order the style asks for. It does not look the work up, fix capitals or know your court's or teacher's own rules.</p>\n");
    if (work.title.len > 0) {
        try w.writeAll("<p class=\"citation\">");
        try write(arena, w, work);
        try w.writeAll("</p>\n");
    }
    try w.writeAll("<form class=\"cite-form\" action=\"/citations#make\" method=\"get\"><label>Style <select name=\"style\">");
    for (std.enums.values(Style), [_][]const u8{ "Indigo (legal)", "APA 7", "MLA 9", "Chicago 18 (bibliography)" }) |s, label|
        try w.print("<option value=\"{t}\"{s}>{s}</option>", .{ s, if (s == work.style) " selected" else "", label });
    try w.writeAll("</select></label><label>Kind <select name=\"kind\">");
    for (std.enums.values(Kind), [_][]const u8{ "Book", "Article", "Web page", "Court case" }) |k, label|
        try w.print("<option value=\"{t}\"{s}>{s}</option>", .{ k, if (k == work.kind) " selected" else "", label });
    try w.writeAll("</select></label>");
    inline for (fields) |f| {
        try w.print("<label>{s} <input type=\"text\" name=\"{s}\" maxlength=\"300\" value=\"", .{ f.label, f.name });
        try html.writeEscaped(w, @field(work, f.name));
        try w.writeAll("\"></label>");
    }
    try w.writeAll("<button type=\"submit\">Make the citation</button></form>\n<hr>\n");
    try writeGuide(w, guides.citations);
    try html.writeFooter(w);
    try w.writeAll("</main></body></html>\n");
}

const testing = std.testing;

fn made(a: Allocator, work: Work) ![]const u8 {
    var aw: Writer.Allocating = .init(a);
    try write(a, &aw.writer, work);
    return aw.written();
}

test "a book and an article in each style" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var book: Work = .{ .author = "Maria A. Rivera", .title = "Small Towns", .publisher = "Lakeside Press", .year = "2021", .pin = "45" };
    try testing.expectEqualStrings("Maria A. Rivera, <i>Small Towns</i> 45 (2021).", try made(a, book));
    book.style = .apa;
    try testing.expectEqualStrings("Rivera, M. A. (2021). <i>Small Towns</i>. Lakeside Press.", try made(a, book));
    book.style = .mla;
    try testing.expectEqualStrings("Rivera, Maria A. <i>Small Towns</i>. Lakeside Press, 2021.", try made(a, book));
    var art: Work = .{ .style = .chicago, .kind = .article, .author = "Maria Rivera; Li Chen", .title = "Reading after Dark", .container = "Journal of Town Studies", .volume = "12", .issue = "3", .year = "2020", .pages = "101-18" };
    try testing.expectEqualStrings("Rivera, Maria, and Li Chen. &ldquo;Reading after Dark.&rdquo; <i>Journal of Town Studies</i> 12, no. 3 (2020): 101-18.", try made(a, art));
    art.style = .apa;
    try testing.expectEqualStrings("Rivera, M., &amp; Chen, L. (2020). Reading after Dark. <i>Journal of Town Studies, 12</i>(3), 101-18.", try made(a, art));
}

test "a case, markup in what was typed, and law titles" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expectEqualStrings("<i>Brown v. Board</i>, 347 U.S. 483, 495 (1954).", try made(a, .{ .kind = .case, .title = "Brown v. Board", .volume = "347", .reporter = "U.S.", .pages = "483", .pin = "495", .year = "1954" }));
    try testing.expect(std.mem.indexOf(u8, try made(a, .{ .title = "<script>" }), "<script>") == null);
    const cases = [_][2][]const u8{
        .{ "42 U.S.C. \u{a7} 1983. Civil action", "42 U.S.C. \u{a7} 1983." },
        .{ "29 C.F.R. \u{a7} 1910.134. Respiratory protection", "29 C.F.R. \u{a7} 1910.134." },
        .{ "MCL 750.539c. Eavesdropping", "Mich. Comp. Laws \u{a7} 750.539c." },
        .{ "MCL Article I \u{a7} 14. Jury trials", "Mich. Const. art. I, \u{a7} 14." },
        .{ "MCR 2.116. Summary Disposition", "Mich. Ct. R. 2.116." },
        .{ "Fed. R. Civ. P. 12. Defenses", "Fed. R. Civ. P. 12." },
        .{ "Pub. L. 104-191 (110 Stat. 1936). To amend", "Pub. L. No. 104-191, 110 Stat. 1936." },
    };
    for (cases) |c| try testing.expectEqualStrings(c[1], (try ofLaw(a, c[0])).?);
    try testing.expect(try ofLaw(a, "A book about MCL 750") == null);
}

test "the page holds the form and the cheat sheet" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var aw: Writer.Allocating = .init(ar.allocator());
    try writePage(ar.allocator(), &aw.writer, .{});
    for ([_][]const u8{ "Check it before you use it", "<table class=\"data\">", "Indigo", "name=\"author\"" }) |want|
        try testing.expect(std.mem.indexOf(u8, aw.written(), want) != null);
}
