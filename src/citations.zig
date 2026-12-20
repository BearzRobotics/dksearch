//! The citations a legal text makes (docs/decisions/0094), in the forms the legal readers use for a document's own
//! `cite`, so that `meta.cites:"MCL 750.81"` finds what refers to the section that `meta.cite` names. Pure.

const std = @import("std");
const Allocator = std.mem.Allocator;
const doc = @import("document.zig");

/// The most kept for one document.
pub const max_cites = 200;

/// Reporters, longest spellings first, with the form they are stored in.
const reporters = [_][2][]const u8{
    .{ "Mich. App.", "Mich. App." },     .{ "Mich App", "Mich. App." },      .{ "Mich.", "Mich." },              .{ "Mich", "Mich." },
    .{ "N.W.2d", "N.W.2d" },             .{ "NW2d", "N.W.2d" },              .{ "N.W.", "N.W." },                .{ "U.S.", "U.S." },
    .{ "US", "U.S." },                   .{ "S. Ct.", "S. Ct." },            .{ "S Ct", "S. Ct." },             .{ "L. Ed. 2d", "L. Ed. 2d" },
    .{ "L. Ed.", "L. Ed." },             .{ "F. Supp. 3d", "F. Supp. 3d" },  .{ "F. Supp. 2d", "F. Supp. 2d" }, .{ "F Supp 2d", "F. Supp. 2d" },
    .{ "F. Supp.", "F. Supp." },         .{ "F Supp", "F. Supp." },          .{ "F.4th", "F.4th" },             .{ "F.3d", "F.3d" },
    .{ "F3d", "F.3d" },                  .{ "F.2d", "F.2d" },                .{ "F2d", "F.2d" },                .{ "F.", "F." },
    .{ "N.E.3d", "N.E.3d" },             .{ "N.E.2d", "N.E.2d" },            .{ "N.E.", "N.E." },               .{ "A.3d", "A.3d" },
    .{ "A.2d", "A.2d" },                 .{ "P.3d", "P.3d" },                .{ "P.2d", "P.2d" },               .{ "So. 2d", "So. 2d" },
};

pub const Found = struct {
    arena: Allocator,
    seen: std.StringArrayHashMapUnmanaged(void) = .empty,

    pub fn add(self: *Found, cite: []const u8) Allocator.Error!void {
        if (cite.len == 0 or cite.len > 120 or self.seen.count() >= max_cites or self.seen.contains(cite)) return;
        try self.seen.put(self.arena, try self.arena.dupe(u8, cite), {});
    }

    /// Appends a `cites` field for each, leaving out the document's own citations (those already in `extra`).
    pub fn appendTo(self: *const Found, extra: *std.ArrayList(doc.Extra)) Allocator.Error!void {
        const own = extra.items.len;
        outer: for (self.seen.keys()) |c| {
            for (extra.items[0..own]) |e| if (std.mem.eql(u8, e.key, "cite") and std.ascii.eqlIgnoreCase(e.value, c)) continue :outer;
            try extra.append(self.arena, .{ .key = "cites", .value = c });
        }
    }

    pub fn scan(self: *Found, text: []const u8) Allocator.Error!void {
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            const c = text[i];
            if (i > 0 and (std.ascii.isAlphanumeric(text[i - 1]) or text[i - 1] == '.')) continue;
            if (std.ascii.isDigit(c)) {
                try self.numbered(text, i);
            } else if (c == 'M') {
                try self.michigan(text, i);
            }
        }
    }

    /// `MCL 750.81a`, also written `M.C.L.` or `MCLA`.
    fn michigan(self: *Found, text: []const u8, at: usize) Allocator.Error!void {
        var rest = text[at..];
        for ([_][]const u8{ "MCL ", "M.C.L. ", "MCLA ", "M.C.L.A. " }) |p| {
            if (std.mem.startsWith(u8, rest, p)) {
                rest = skipMarks(rest[p.len..]);
                break;
            }
        } else return;
        const chapter = sectionToken(rest);
        if (std.mem.indexOfScalar(u8, chapter, '.') == null) return;
        var buf: [64]u8 = undefined;
        try self.add(std.fmt.bufPrint(&buf, "MCL {s}", .{chapter}) catch return);
    }

    /// What starts with a number: a volume and reporter, or a title of the U.S. Code or the C.F.R.
    fn numbered(self: *Found, text: []const u8, at: usize) Allocator.Error!void {
        var end = at;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        if (end - at > 4 or end >= text.len or text[end] != ' ') return;
        const volume = text[at..end];
        const rest = text[end + 1 ..];
        var buf: [96]u8 = undefined;
        for ([_][]const u8{ "U.S.C.A. ", "U.S.C. ", "USC " }) |p| if (std.mem.startsWith(u8, rest, p)) {
            const s = sectionToken(skipMarks(rest[p.len..]));
            if (s.len > 0) try self.add(std.fmt.bufPrint(&buf, "{s} U.S.C. § {s}", .{ volume, s }) catch return);
            return;
        };
        for ([_][]const u8{ "C.F.R. ", "CFR " }) |p| if (std.mem.startsWith(u8, rest, p)) {
            var after = rest[p.len..];
            var part = false;
            for ([_][]const u8{ "Part ", "part ", "pt. " }) |w| if (std.mem.startsWith(u8, after, w)) {
                after = after[w.len..];
                part = true;
            };
            const s = sectionToken(skipMarks(after));
            if (s.len == 0) return;
            const whole = part or std.mem.indexOfScalar(u8, s, '.') == null;
            try self.add(std.fmt.bufPrint(&buf, "{s} CFR {s} {s}", .{ volume, if (whole) "Part" else "§", s }) catch return);
            return;
        };
        for (reporters) |r| {
            if (!std.mem.startsWith(u8, rest, r[0]) or rest.len <= r[0].len or rest[r[0].len] != ' ') continue;
            var page = r[0].len + 1;
            const from = page;
            while (page < rest.len and std.ascii.isDigit(rest[page])) page += 1;
            if (page == from or page - from > 5 or (page < rest.len and std.ascii.isAlphabetic(rest[page]))) return;
            try self.add(std.fmt.bufPrint(&buf, "{s} {s} {s}", .{ volume, r[1], rest[from..page] }) catch return);
            return;
        }
    }
};

/// Past `§`, `§§`, `sec.` and the spaces after them.
fn skipMarks(s_in: []const u8) []const u8 {
    var s = s_in;
    while (true) {
        const before = s.len;
        for ([_][]const u8{ "§", " ", "\u{a0}", "sec. ", "section " }) |m| if (std.mem.startsWith(u8, s, m)) {
            s = s[m.len..];
        };
        if (s.len == before) return s;
    }
}

/// A section number: `1983`, `2000e-5`, `60.1`, `750.81a`. A trailing period or hyphen is the sentence's.
fn sectionToken(s: []const u8) []const u8 {
    if (s.len == 0 or !std.ascii.isDigit(s[0])) return "";
    var end: usize = 0;
    while (end < s.len and end < 24 and (std.ascii.isAlphanumeric(s[end]) or s[end] == '.' or s[end] == '-')) end += 1;
    while (end > 0 and (s[end - 1] == '.' or s[end - 1] == '-')) end -= 1;
    return s[0..end];
}

/// `/us/usc/t42/s1983` (and below) as `42 U.S.C. § 1983`.
pub fn fromUslmHref(buf: []u8, href: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, href, "/us/usc/t")) return null;
    var it = std.mem.splitScalar(u8, href["/us/usc/t".len..], '/');
    const title = it.next() orelse return null;
    const section = it.next() orelse return null;
    if (title.len == 0 or section.len < 2 or section[0] != 's' or !std.ascii.isDigit(section[1])) return null;
    return std.fmt.bufPrint(buf, "{s} U.S.C. § {s}", .{ title, section[1..] }) catch null;
}

const testing = std.testing;

test "citations are read from text in the stored forms" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var found: Found = .{ .arena = arena.allocator() };
    try found.scan("See MCL 750.81a(2); M.C.L. § 600.1. Under 42 U.S.C. §§ 2000e-5, and 40 CFR 60.1 and 40 C.F.R. part 63, " ++
        "as in Roe v. Wade, 410 U.S. 113, 93 S. Ct. 705; 275 Mich App 1 (2007), 750 NW2d 1, 12 F.3d 45, 410 U.S. 113.");
    const want = [_][]const u8{ "MCL 750.81a", "MCL 600.1", "42 U.S.C. § 2000e-5", "40 CFR § 60.1", "40 CFR Part 63", "410 U.S. 113", "93 S. Ct. 705", "275 Mich. App. 1", "750 N.W.2d 1", "12 F.3d 45" };
    try testing.expectEqual(want.len, found.seen.count());
    for (want) |w| try testing.expect(found.seen.contains(w));
    var none: Found = .{ .arena = arena.allocator() };
    try none.scan("In 2005 there were 3 cases of MCL 750 and 12 US soldiers; 100 Fahrenheit.");
    try testing.expectEqual(@as(usize, 0), none.seen.count());
    var b: [64]u8 = undefined;
    try testing.expectEqualStrings("42 U.S.C. § 1983", fromUslmHref(&b, "/us/usc/t42/s1983/a").?);
    try testing.expect(fromUslmHref(&b, "/us/pl/1/2") == null);
}
