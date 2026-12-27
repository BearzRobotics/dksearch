//! Citations in a document's text made into links, so that one can go from a section or a case to the one it cites
//! (docs/decisions/0087). Recognised: statute citations (`18 U.S.C. § 4`, `MCL 750.1`) and case citations by volume,
//! reporter and page (`543 U.S. 37`). "Section 4 of this title" and the like are left as they are.

const std = @import("std");
const Allocator = std.mem.Allocator;
const queryparse = @import("queryparse.zig");
const answer = @import("answer.zig");

pub const Citation = struct {
    /// What finds it, as words in order: `18 u s c 4`, `543 U.S. 37`.
    phrase: []const u8,
    /// Bytes of the text it takes.
    len: usize,
    statute: bool,
};

/// The citation `text` begins with.
pub fn at(arena: Allocator, text: []const u8) Allocator.Error!?Citation {
    if (try queryparse.statuteAt(arena, text)) |s| return .{ .phrase = std.mem.trim(u8, s[0], "\""), .len = s[1], .statute = std.mem.indexOf(u8, s[0], " stat ") == null };
    // A Michigan court rule: the first of the ways it is written finds it.
    if (std.mem.startsWith(u8, text, "MCR ") or std.mem.startsWith(u8, text, "Fed. R. ")) if (try queryparse.referenceAt(arena, text)) |r| {
        const close = std.mem.indexOfScalarPos(u8, r.names, 1, '"') orelse return null;
        return .{ .phrase = r.names[1..close], .len = r.len, .statute = true };
    };
    // A canon is a link only beside its code's name: `canon 5` alone could be of anything.
    if (std.mem.startsWith(u8, text, "can") or std.mem.startsWith(u8, text, "Can") or std.mem.startsWith(u8, text, "c. ") or std.mem.startsWith(u8, text, "CIC") or std.mem.startsWith(u8, text, "CCEO")) if (try queryparse.referenceAt(arena, text)) |r| {
        const cited = text[0..r.len];
        if (std.mem.indexOf(u8, cited, "CIC") == null and std.mem.indexOf(u8, cited, "CCEO") == null) return null;
        const close = std.mem.indexOfScalarPos(u8, r.names, 1, '"') orelse return null;
        return .{ .phrase = r.names[1..close], .len = r.len, .statute = false };
    };
    if (text.len == 0 or !std.ascii.isDigit(text[0])) return null;
    var end = @min(text.len, 48);
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    const found = answer.citationIn(text[0..end]) orelse return null;
    // Volume, reporter and page stand together: `328, Eff. Sept. 18` in a history note is no case.
    if (found.ptr != text.ptr or std.mem.indexOfAny(u8, found, ",;:()\n") != null) return null;
    return .{ .phrase = found, .len = found.len, .statute = false };
}

/// Equal but for case, and an en dash being a hyphen: the U.S. Code writes section `2000e\u{2013}2`.
fn sameSection(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        const x: u8 = if (std.mem.startsWith(u8, a[i..], "\u{2013}")) blk: {
            i += 3;
            break :blk '-';
        } else blk: {
            i += 1;
            break :blk a[i - 1];
        };
        const y: u8 = if (std.mem.startsWith(u8, b[j..], "\u{2013}")) blk: {
            j += 3;
            break :blk '-';
        } else blk: {
            j += 1;
            break :blk b[j - 1];
        };
        if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    }
    return i == a.len and j == b.len;
}

/// Whether a document with this title is the one cited, not one that only mentions it: a section's title begins with
/// its citation, a case's holds it.
pub fn names(title: []const u8, c: Citation) bool {
    const want = std.mem.tokenizeAny(u8, c.phrase, " .");
    var start: usize = 0;
    while (start < title.len) {
        // A public law's number is two words in what is looked for: `104-191`.
        var have = std.mem.tokenizeAny(u8, title[start..], if (std.mem.startsWith(u8, c.phrase, "pub l ")) " .,()-" else " .,()\u{a7}");
        var rest = want;
        const matched = while (rest.next()) |w| {
            const h = have.next() orelse break false;
            if (!sameSection(w, h)) break false;
        } else true;
        if (matched) return true;
        if (c.statute) return false;
        start = (std.mem.indexOfAnyPos(u8, title, start, " (") orelse return false) + 1;
    }
    return false;
}

/// The code the document being read belongs to, from its title: what "section 4 of this title" refers to.
pub const Within = struct {
    usc_title: ?[]const u8 = null,
    michigan: bool = false,

    pub fn of(title: []const u8) Within {
        if (std.mem.startsWith(u8, title, "MCL ")) return .{ .michigan = true };
        const space = std.mem.indexOfScalar(u8, title, ' ') orelse return .{};
        if (space == 0 or !std.mem.startsWith(u8, title[space..], " U.S.C.")) return .{};
        for (title[0..space]) |c| if (!std.ascii.isDigit(c)) return .{};
        return .{ .usc_title = title[0..space] };
    }
};

/// A section number at the start of `s`: digits, letters and hyphens, or with `dotted`, `333.7401a`.
fn sectionNumber(s: []const u8, dotted: bool) ?usize {
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == 0) return null;
    if (dotted) {
        if (i + 1 >= s.len or s[i] != '.' or !std.ascii.isDigit(s[i + 1])) return null;
        i += 1;
    }
    while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or (!dotted and s[i] == '-' and i + 1 < s.len and std.ascii.isAlphanumeric(s[i + 1])))) i += 1;
    return i;
}

/// A reference relative to the code being read: `section 1983 of this title`, `section 4 of title 18`, or in Michigan
/// `section 333.7401`. `skip` is what comes before the number, `len` what the link covers.
fn relative(arena: Allocator, text: []const u8, within: Within) Allocator.Error!?struct { skip: usize, len: usize, cite: []const u8 } {
    var skip: usize = 0;
    for ([_][]const u8{ "section ", "sections ", "Section " }) |word| if (std.mem.startsWith(u8, text, word)) {
        skip = word.len;
    };
    if (skip == 0) return null;
    const rest = text[skip..];
    if (within.michigan) {
        const len = sectionNumber(rest, true) orelse return null;
        return .{ .skip = skip, .len = len, .cite = try std.fmt.allocPrint(arena, "MCL {s}", .{rest[0..len]}) };
    }
    const own = within.usc_title orelse return null;
    const number = sectionNumber(rest, false) orelse return null;
    var after = number;
    while (after < rest.len and rest[after] == '(') after = (std.mem.indexOfScalarPos(u8, rest, after, ')') orelse return null) + 1;
    var title = own;
    if (std.mem.startsWith(u8, rest[after..], " of title ")) {
        const other = rest[after + " of title ".len ..];
        var n: usize = 0;
        while (n < other.len and std.ascii.isDigit(other[n])) n += 1;
        if (n == 0) return null;
        title = other[0..n];
    } else if (!std.mem.startsWith(u8, rest[after..], " of this title")) return null; // a section of some act
    return .{ .skip = skip, .len = number, .cite = try std.fmt.allocPrint(arena, "{s} U.S.C. {s}", .{ title, rest[0..number] }) };
}

/// `html` (already made safe) with the citations in its text linked to `/cite`. Headings, links and code are left.
pub fn link(arena: Allocator, html: []const u8, within: Within) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    write(arena, &out.writer, html, within) catch return error.OutOfMemory;
    return out.written();
}

fn write(arena: Allocator, w: *std.Io.Writer, html: []const u8, within: Within) !void {
    const skipped = [_][]const u8{ "a", "code", "pre", "h1", "h2", "h3", "h4", "h5", "h6" };
    var skip: usize = 0;
    var i: usize = 0;
    var copied: usize = 0;
    var boundary = true;
    // The code of the last statute cited in full, for a short form such as `\u{a7} 106`.
    var last: Within = .{};
    while (i < html.len) {
        const c = html[i];
        if (c == '<') {
            const end = std.mem.indexOfScalarPos(u8, html, i, '>') orelse break;
            const closing = i + 1 < html.len and html[i + 1] == '/';
            var names_it = std.mem.tokenizeAny(u8, html[i + 1 .. end], "/ \t\n");
            const tag = names_it.next() orelse "";
            for (skipped) |s| if (std.mem.eql(u8, tag, s)) {
                if (closing) skip -|= 1 else skip += 1;
            };
            i = end + 1;
            boundary = true;
            continue;
        }
        if (skip == 0 and boundary and (std.ascii.isDigit(c) or c == 'M' or c == 'F' or c == 'P' or c == 'C' or c == 'c')) {
            // Only to the next tag: a citation does not run from one element into another.
            const stop = std.mem.indexOfScalarPos(u8, html, i, '<') orelse html.len;
            if (try at(arena, html[i..stop])) |found| {
                const shown = html[i .. i + found.len];
                try w.writeAll(html[copied..i]);
                try anchor(w, shown, shown);
                if (found.statute) last = lastCode(found.phrase);
                i += found.len;
                copied = i;
                boundary = false;
                continue;
            }
        }
        if (skip == 0 and boundary and std.mem.startsWith(u8, html[i..], "\u{a7}")) {
            const stop = std.mem.indexOfScalarPos(u8, html, i, '<') orelse html.len;
            if (try short(arena, html[i..stop], if (otherNumbering(html[0..i])) .{} else last)) |found| {
                try w.writeAll(html[copied..i]);
                try anchor(w, found.cite, html[i .. i + found.len]);
                i += found.len;
                copied = i;
                boundary = false;
                continue;
            }
        }
        if (skip == 0 and boundary and (c == 's' or c == 'S')) {
            const stop = std.mem.indexOfScalarPos(u8, html, i, '<') orelse html.len;
            if (try relative(arena, html[i..stop], within)) |found| {
                const from = i + found.skip;
                try w.writeAll(html[copied..from]);
                try anchor(w, found.cite, html[from .. from + found.len]);
                i = from + found.len;
                copied = i;
                boundary = false;
                continue;
            }
        }
        boundary = c == ' ' or c == '\n' or c == '(' or c == '[';
        i += 1;
    }
    try w.writeAll(html[copied..]);
}

/// The code a full citation belongs to, from what is looked for: `17 u s c 107` or `mcl 750 1`.
fn lastCode(phrase: []const u8) Within {
    if (std.mem.startsWith(u8, phrase, "mcl ")) return .{ .michigan = true };
    const at_code = std.mem.indexOf(u8, phrase, " u s c ") orelse return .{};
    return .{ .usc_title = phrase[0..at_code] };
}

/// Whether what stands just before a section sign says it numbers something else than the code last cited: "U.S.
/// Const. art. I, \u{a7} 8", "Act \u{a7} 5", "C.F.R. \u{a7} 2".
fn otherNumbering(before: []const u8) bool {
    const near = before[before.len -| 40..];
    for ([_][]const u8{ "art.", "Art.", "Const", "Act", "Pub. L.", "C.F.R.", "CFR", "amend." }) |word| if (std.mem.indexOf(u8, near, word) != null) return true;
    return false;
}

/// `\u{a7} 106` after a full citation is a section of the same code. `\u{a7} 5 of the Act` is some other numbering.
fn short(arena: Allocator, text: []const u8, last: Within) Allocator.Error!?struct { len: usize, cite: []const u8 } {
    var skip: usize = "\u{a7}".len;
    while (skip < text.len and text[skip] == ' ') skip += 1;
    const rest = text[skip..];
    const number = sectionNumber(rest, last.michigan) orelse return null;
    if (std.mem.startsWith(u8, rest[number..], " of ")) return null;
    const cite = if (last.michigan)
        try std.fmt.allocPrint(arena, "MCL {s}", .{rest[0..number]})
    else if (last.usc_title) |title|
        try std.fmt.allocPrint(arena, "{s} U.S.C. {s}", .{ title, rest[0..number] })
    else
        return null;
    return .{ .len = skip + number, .cite = cite };
}

fn anchor(w: *std.Io.Writer, cite: []const u8, shown: []const u8) !void {
    try w.writeAll("<a class=\"cite\" href=\"/cite?q=");
    try writeEncoded(w, cite);
    try w.print("\">{s}</a>", .{shown});
}

fn writeEncoded(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_.~", c) != null) try w.writeByte(c) else try w.print("%{X:0>2}", .{c});
    }
}

const testing = std.testing;

test "citations in a document's text become links; headings and links are left alone" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expectEqualStrings(
        "<h1>MCL 750.1</h1><p>See <a class=\"cite\" href=\"/cite?q=MCL%20333.7401\">MCL 333.7401</a>; (<a class=\"cite\" href=\"/cite?q=543%20U.S.%2037\">543 U.S. 37</a>) and <a href=\"x\">18 U.S.C. 4</a>, 12 men.</p>",
        try link(a, "<h1>MCL 750.1</h1><p>See MCL 333.7401; (543 U.S. 37) and <a href=\"x\">18 U.S.C. 4</a>, 12 men.</p>", .{}),
    );
    try testing.expectEqualStrings(
        "<p>See section <a class=\"cite\" href=\"/cite?q=18%20U.S.C.%203\">3</a>(a) of this title, section <a class=\"cite\" href=\"/cite?q=42%20U.S.C.%201983\">1983</a> of title 42, and section 5 of the Act.</p>",
        try link(a, "<p>See section 3(a) of this title, section 1983 of title 42, and section 5 of the Act.</p>", .of("18 U.S.C. \u{a7} 4. Misprision")),
    );
    try testing.expectEqualStrings(
        "<p>sections <a class=\"cite\" href=\"/cite?q=MCL%20333.7401\">333.7401</a>, but section 7401 alone.</p>",
        try link(a, "<p>sections 333.7401, but section 7401 alone.</p>", .of("MCL 768.32. Indictment")),
    );
    try testing.expect(try at(a, "368, Eff. Sept. 30") == null);
    try testing.expect(try at(a, "1978; Am. 1988") == null);
    const s = (try at(a, "18 U.S.C. \u{a7} 4(a) applies")).?;
    try testing.expect(names("18 U.S.C. \u{a7} 4. Misprision of felony", s));
    try testing.expect(!names("18 U.S.C. \u{a7} 41. Other", s));
    try testing.expect(!names("28 U.S.C. \u{a7} 1. About 18 U.S.C. 4", s));
    const c = (try at(a, "543 U.S. 37, 40")).?;
    try testing.expect(names("Smith v. Texas, 543 U.S. 37 (2004)", c));
    try testing.expect(!names("Smith v. Texas, 543 U.S. 370 (2004)", c));
}

test "an en dash in a title is the hyphen of the citation" {
    try std.testing.expect(sameSection("2000e-2", "2000e\u{2013}2"));
    try std.testing.expect(!sameSection("2000e-2", "2000e\u{2013}3"));
    try std.testing.expect(!sameSection("2000e", "2000e\u{2013}2"));
}

test "a Michigan court rule is a link to that rule" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const found = (try at(a, "MCR 2.116(C)(10) and more")).?;
    try std.testing.expectEqualStrings("mcr 2 116", found.phrase);
    try std.testing.expectEqualStrings("MCR 2.116(C)(10)", "MCR 2.116(C)(10) and more"[0..found.len]);
    try std.testing.expect(names("MCR 2.116. Summary Disposition", found));
    try std.testing.expect(!names("MCR 2.119. Motion Practice", found));
}

test "a section sign after a full citation is a section of the same code" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const got = try link(a, "<p>\u{a7} 1 alone. 17 U.S.C. \u{a7} 107. See \u{a7} 106, but \u{a7} 5 of the Act.</p>", .{});
    try std.testing.expect(std.mem.indexOf(u8, got, "/cite?q=17%20U.S.C.%20106\">\u{a7} 106</a>") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "<p>\u{a7} 1 alone") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "but \u{a7} 5 of the Act") != null);
}

test "session laws are links, by number or by page" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const title = "Pub. L. 104-191 (110 Stat. 1936). To amend";
    for ([_][]const u8{ "Pub. L. 104-191", "110 Stat. 1936" }) |text|
        try std.testing.expect(names(title, (try at(a, text)).?));
}

test "a canon named with its code is a link" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const got = try link(a, "<p>See can. 915 CIC and CCEO c. 780, not canon 5 or c. 1900.</p>", .{});
    try std.testing.expect(std.mem.indexOf(u8, got, ">can. 915 CIC</a>") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, ">CCEO c. 780</a>") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "not canon 5 or c. 1900.") != null);
}
