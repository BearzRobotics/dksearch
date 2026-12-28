//! Verses taken word for word from public-domain Bibles (docs/decisions/0119): the Douay-Rheims, the Clementine
//! Vulgate and the King James, each a file of one verse a line (`PSA 50:9 words`, eBible.org's "VPL") in
//! `data_dir/bibles`. A reference is given in either numbering of the Psalms and answered in each Bible's own.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cited = @import("cited.zig");

pub const dir_name = "bibles";

pub const Version = enum {
    douay,
    vulgate,
    kjv,

    pub fn title(self: Version) []const u8 {
        return switch (self) {
            .douay => "Douay-Rheims",
            .vulgate => "Clementine Vulgate",
            .kjv => "King James",
        };
    }

    /// The Vulgate and what follows it number the Psalms as the Septuagint does.
    pub fn greek(self: Version) bool {
        return self != .kjv;
    }
};

pub const versions = [_]Version{ .douay, .vulgate, .kjv };

const codes = [_][2][]const u8{
    .{ "Genesis", "GEN" },         .{ "Exodus", "EXO" },          .{ "Leviticus", "LEV" },       .{ "Numbers", "NUM" },
    .{ "Deuteronomy", "DEU" },     .{ "Joshua", "JOS" },          .{ "Judges", "JDG" },          .{ "Ruth", "RUT" },
    .{ "1 Samuel", "1SA" },        .{ "2 Samuel", "2SA" },        .{ "1 Kings", "1KI" },         .{ "2 Kings", "2KI" },
    .{ "1 Chronicles", "1CH" },    .{ "2 Chronicles", "2CH" },    .{ "Ezra", "EZR" },            .{ "Nehemiah", "NEH" },
    .{ "Esther", "EST" },          .{ "Job", "JOB" },             .{ "Psalms", "PSA" },          .{ "Proverbs", "PRO" },
    .{ "Ecclesiastes", "ECC" },    .{ "Song of Solomon", "SOL" }, .{ "Isaiah", "ISA" },          .{ "Jeremiah", "JER" },
    .{ "Lamentations", "LAM" },    .{ "Ezekiel", "EZE" },         .{ "Daniel", "DAN" },          .{ "Hosea", "HOS" },
    .{ "Joel", "JOE" },            .{ "Amos", "AMO" },            .{ "Obadiah", "OBA" },         .{ "Jonah", "JON" },
    .{ "Micah", "MIC" },           .{ "Nahum", "NAH" },           .{ "Habakkuk", "HAB" },        .{ "Zephaniah", "ZEP" },
    .{ "Haggai", "HAG" },          .{ "Zechariah", "ZEC" },       .{ "Malachi", "MAL" },         .{ "Tobit", "TOB" },
    .{ "Judith", "JDT" },          .{ "Wisdom", "WIS" },          .{ "Sirach", "SIR" },          .{ "Baruch", "BAR" },
    .{ "1 Maccabees", "1MA" },     .{ "2 Maccabees", "2MA" },     .{ "1 Esdras", "1ES" },        .{ "2 Esdras", "2ES" },
    .{ "Matthew", "MAT" },         .{ "Mark", "MAR" },            .{ "Luke", "LUK" },            .{ "John", "JOH" },
    .{ "Acts", "ACT" },            .{ "Romans", "ROM" },          .{ "1 Corinthians", "1CO" },   .{ "2 Corinthians", "2CO" },
    .{ "Galatians", "GAL" },       .{ "Ephesians", "EPH" },       .{ "Philippians", "PHI" },     .{ "Colossians", "COL" },
    .{ "1 Thessalonians", "1TH" }, .{ "2 Thessalonians", "2TH" }, .{ "1 Timothy", "1TI" },       .{ "2 Timothy", "2TI" },
    .{ "Titus", "TIT" },           .{ "Philemon", "PHM" },        .{ "Hebrews", "HEB" },         .{ "James", "JAM" },
    .{ "1 Peter", "1PE" },         .{ "2 Peter", "2PE" },         .{ "1 John", "1JO" },          .{ "2 John", "2JO" },
    .{ "3 John", "3JO" },          .{ "Jude", "JUD" },            .{ "Revelation", "REV" },
};

fn codeOf(book: []const u8) ?[]const u8 {
    for (codes) |c| if (std.mem.eql(u8, c[0], book)) return c[1];
    return null;
}

fn bookOf(code: []const u8) []const u8 {
    for (codes) |c| if (std.mem.eql(u8, c[1], code)) return c[0];
    return code;
}

/// The Bibles present.
pub const Library = struct {
    texts: [versions.len]?[]const u8 = @splat(null),

    pub fn load(arena: Allocator, io: Io, data_dir: []const u8) Allocator.Error!Library {
        var out: Library = .{};
        for (versions) |v| {
            const path = try std.fmt.allocPrint(arena, "{s}/{s}/{t}.txt", .{ data_dir, dir_name, v });
            out.texts[@intFromEnum(v)] = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(32 * 1024 * 1024)) catch |e| blk: {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                break :blk null;
            };
        }
        return out;
    }

    pub fn get(self: Library, v: Version) ?[]const u8 {
        return self.texts[@intFromEnum(v)];
    }

    pub fn any(self: Library) bool {
        for (self.texts) |t| if (t != null) return true;
        return false;
    }
};

/// Verses of one chapter, numbered as the King James does.
pub const Ref = struct { book: []const u8, chapter: u32, from: ?u32 = null, to: ?u32 = null };

/// `Ps 50:9-11 (Douay)`, `John 3:16`.
pub fn parseRef(arena: Allocator, typed: []const u8) Allocator.Error!?Ref {
    var text = std.mem.trim(u8, typed, " \t\r\n.;");
    var span: u32 = 0;
    // The end of a range is taken out, and the rest read as one reference.
    if (std.mem.indexOfScalar(u8, text, ':')) |colon| {
        var i = colon + 1;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        const first = std.fmt.parseInt(u32, text[colon + 1 .. i], 10) catch return null;
        const dash: usize = if (std.mem.startsWith(u8, text[i..], "-")) 1 else if (std.mem.startsWith(u8, text[i..], "\u{2013}")) 3 else 0;
        if (dash > 0) {
            var j = i + dash;
            while (j < text.len and std.ascii.isDigit(text[j])) j += 1;
            const last = std.fmt.parseInt(u32, text[i + dash .. j], 10) catch return null;
            if (last > first) span = @min(last - first, 200);
            text = try std.mem.concat(arena, u8, &.{ text[0..i], text[j..] });
        }
    }
    const c = try cited.parse(arena, text) orelse return null;
    if (c != .bible) return null;
    const b = c.bible;
    return .{ .book = b.book, .chapter = b.chapter, .from = b.verse, .to = if (b.verse) |v| v + span else null };
}

pub const Verse = struct { number: u32, text: []const u8 };

/// Square brackets mark words the translators supplied; they are no part of a quotation.
fn clean(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (std.mem.trim(u8, text, " \r\t")) |c| if (c != '[' and c != ']') try out.append(arena, c);
    return out.items;
}

/// Verses `from` to `to` (all when null) of `chapter` of the book coded `code`, as that file numbers them.
fn versesIn(arena: Allocator, text: []const u8, code: []const u8, chapter: u32, from: ?u32, to: ?u32) Allocator.Error![]const Verse {
    var out: std.ArrayList(Verse) = .empty;
    const head = try std.fmt.allocPrint(arena, "{s} {d}:", .{ code, chapter });
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, head)) |found| {
        at = found + head.len;
        if (found > 0 and text[found - 1] != '\n') continue;
        const space = std.mem.indexOfScalarPos(u8, text, at, ' ') orelse break;
        const number = std.fmt.parseInt(u32, text[at..space], 10) catch continue;
        const end = std.mem.indexOfScalarPos(u8, text, space, '\n') orelse text.len;
        at = end;
        if (from) |f| if (number < f or number > (to orelse f)) continue;
        try out.append(arena, .{ .number = number, .text = try clean(arena, text[space + 1 .. end]) });
    }
    return out.items;
}

pub const Passage = struct {
    version: Version,
    /// `Psalms 50:9`, numbered as this Bible does.
    cite: []const u8,
    verses: []const Verse,
};

/// `ref` as `v` has it; null when it has no such place.
pub fn passage(arena: Allocator, library: Library, v: Version, ref: Ref) Allocator.Error!?Passage {
    const text = library.get(v) orelse return null;
    const code = codeOf(ref.book) orelse return null;
    var chapter = ref.chapter;
    var from = ref.from;
    var to = ref.to;
    if (v.greek() and std.mem.eql(u8, ref.book, "Psalms")) {
        const there = cited.toGreek(ref.chapter, ref.from);
        chapter = there.chapter;
        from = there.verse;
        if (from) |f| to = f + (ref.to.? - ref.from.?);
    }
    const verses = try versesIn(arena, text, code, chapter, from, to);
    if (verses.len == 0) return null;
    const first = verses[0].number;
    const last = verses[verses.len - 1].number;
    const cite = if (ref.from == null)
        try std.fmt.allocPrint(arena, "{s} {d}", .{ ref.book, chapter })
    else if (last > first)
        try std.fmt.allocPrint(arena, "{s} {d}:{d}-{d}", .{ ref.book, chapter, first, last })
    else
        try std.fmt.allocPrint(arena, "{s} {d}:{d}", .{ ref.book, chapter, first });
    return .{ .version = v, .cite = cite, .verses = verses };
}

/// A passage as one quotation; verse numbers are kept when there are several.
pub fn quotation(arena: Allocator, p: Passage) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (p.verses) |v| {
        if (out.items.len > 0) try out.append(arena, ' ');
        if (p.verses.len > 1) try out.print(arena, "{d} ", .{v.number});
        try out.appendSlice(arena, v.text);
    }
    return out.items;
}

/// Lower-case words with single spaces: punctuation and capitals do not count in a search.
pub fn plainWords(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, ' ');
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c) or c >= 0x80) {
            try out.append(arena, std.ascii.toLower(c));
        } else if (c != '[' and c != ']' and c != '\'' and out.items[out.items.len - 1] != ' ') try out.append(arena, ' ');
    }
    if (out.items[out.items.len - 1] != ' ') try out.append(arena, ' ');
    return out.items;
}

pub const Found = struct { book: []const u8, chapter: u32, verse: u32, text: []const u8 };

/// The verses of `v` that hold `words` together, `max` at most.
pub fn find(arena: Allocator, library: Library, v: Version, words: []const u8, max: usize) Allocator.Error![]const Found {
    var out: std.ArrayList(Found) = .empty;
    const text = library.get(v) orelse return out.items;
    const want = try plainWords(arena, words);
    if (want.len < 4) return out.items;
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (out.items.len >= max) break;
        const s1 = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const colon = std.mem.indexOfScalarPos(u8, line, s1, ':') orelse continue;
        const s2 = std.mem.indexOfScalarPos(u8, line, colon, ' ') orelse continue;
        _ = scratch.reset(.retain_capacity);
        if (std.mem.indexOf(u8, try plainWords(scratch.allocator(), line[s2..]), want) == null) continue;
        try out.append(arena, .{
            .book = bookOf(line[0..s1]),
            .chapter = std.fmt.parseInt(u32, line[s1 + 1 .. colon], 10) catch continue,
            .verse = std.fmt.parseInt(u32, line[colon + 1 .. s2], 10) catch continue,
            .text = try clean(arena, line[s2 + 1 ..]),
        });
    }
    return out.items;
}

// ---------------------------------------------------------------- checking what a document cites

pub const Suggestion = struct {
    /// What the document says.
    found: []const u8,
    /// What it might mean to say; empty when there is nothing to offer.
    suggest: []const u8,
    why: []const u8,
};

const common = [_][]const u8{ "that", "with", "shall", "will", "unto", "thee", "thou", "thy", "from", "have", "hath", "this", "they", "them", "their", "lord", "said", "your", "which", "also", "upon", "when", "were", "been", "into" };

/// How much of `quote` is in `verse`: the share of its telling words.
fn share(arena: Allocator, quote: []const u8, verse: []const u8) Allocator.Error!f32 {
    const hay = try plainWords(arena, verse);
    var words = std.mem.tokenizeScalar(u8, try plainWords(arena, quote), ' ');
    var all: u32 = 0;
    var have: u32 = 0;
    words: while (words.next()) |word| {
        if (word.len < 4) continue;
        for (common) |c| if (std.mem.eql(u8, c, word)) continue :words;
        all += 1;
        if (std.mem.indexOf(u8, hay, try std.fmt.allocPrint(arena, " {s} ", .{word})) != null) have += 1;
    }
    return if (all < 3) 0 else @as(f32, @floatFromInt(have)) / @as(f32, @floatFromInt(all));
}

fn psalmText(arena: Allocator, library: Library, v: Version, n: u32) Allocator.Error![]const u8 {
    const text = library.get(v) orelse return "";
    var out: std.ArrayList(u8) = .empty;
    for (try versesIn(arena, text, "PSA", n, null, null)) |verse| {
        try out.appendSlice(arena, verse.text);
        try out.append(arena, ' ');
    }
    return out.items;
}

const Head = struct { written: []const u8, psalm: ?u32, verse: ?u32, greek: ?bool = null };

/// Headings that are a reference and nothing else.
fn isHeading(arena: Allocator, line: []const u8) Allocator.Error!?cited.Cite {
    if (line.len == 0 or line.len > 40) return null;
    const c = try cited.parse(arena, line) orelse return null;
    return if (c == .bible) c else null;
}

/// How many runs of four words of `passage_text` stand in `whole` (both as `plainWords` makes them).
fn runs(arena: Allocator, whole: []const u8, passage_text: []const u8) Allocator.Error!u32 {
    const plain = try plainWords(arena, passage_text);
    var starts: std.ArrayList(usize) = .empty;
    for (plain, 0..) |c, i| if (c == ' ') try starts.append(arena, i);
    var count: u32 = 0;
    var i: usize = 0;
    while (i + 4 < starts.items.len) : (i += 1) {
        if (std.mem.indexOf(u8, whole, plain[starts.items[i] .. starts.items[i + 4] + 1]) != null) count += 1;
    }
    return count;
}

/// Psalm headings numbered unlike the others of the file, judged by which psalm's words the file holds.
fn checkHeadings(arena: Allocator, library: Library, lines: []const []const u8, out: *std.ArrayList(Suggestion)) Allocator.Error!void {
    var heads: std.ArrayList(Head) = .empty;
    for (lines) |line| {
        const c = try isHeading(arena, line) orelse continue;
        if (!std.mem.eql(u8, c.bible.book, "Psalms")) continue;
        try heads.append(arena, .{ .written = line, .psalm = c.bible.chapter, .verse = c.bible.verse });
    }
    var greek_count: u32 = 0;
    var hebrew_count: u32 = 0;
    // A drawing keeps a heading and its text apart, so the whole file is searched for each candidate's wording.
    var all: std.ArrayList(u8) = .empty;
    for (lines) |line| {
        try all.appendSlice(arena, line);
        try all.append(arena, ' ');
    }
    // The first part of a very long file is enough to tell a habit, and bounds the search.
    const whole = try plainWords(arena, all.items[0..@min(all.items.len, 128 * 1024)]);
    // A heading seen again is not searched for again.
    var seen: std.AutoHashMapUnmanaged(u64, [2]u32) = .empty;
    for (heads.items[0..@min(heads.items.len, 60)]) |*h| {
        const n = h.psalm.?;
        const key = (@as(u64, n) << 32) | (h.verse orelse 0);
        const counted = seen.get(key) orelse blk: {
            // Either translation, so that the wording does not decide it.
            const greek = try runs(arena, whole, try psalmText(arena, library, .douay, n)) + try runs(arena, whole, try psalmText(arena, library, .kjv, cited.fromGreek(n, h.verse).chapter));
            const hebrew = try runs(arena, whole, try psalmText(arena, library, .kjv, n)) + try runs(arena, whole, try psalmText(arena, library, .douay, cited.toGreek(n, h.verse).chapter));
            try seen.put(arena, key, .{ greek, hebrew });
            break :blk [2]u32{ greek, hebrew };
        };
        const as_greek = counted[0];
        const as_hebrew = counted[1];
        if (@max(as_greek, as_hebrew) < 3 or @min(as_greek, as_hebrew) * 3 > @max(as_greek, as_hebrew)) continue;
        h.greek = as_greek > as_hebrew;
        if (h.greek.?) greek_count += 1 else hebrew_count += 1;
    }
    // Only a clear habit makes the others odd.
    const habit: bool = if (greek_count >= 3 and greek_count >= 3 * hebrew_count) true else if (hebrew_count >= 3 and hebrew_count >= 3 * greek_count) false else return;
    for (heads.items) |h| {
        const greek = h.greek orelse continue;
        if (greek == habit) continue;
        const other = if (habit) cited.toGreek(h.psalm.?, h.verse).chapter else cited.fromGreek(h.psalm.?, h.verse).chapter;
        if (other == h.psalm.?) continue;
        try out.append(arena, .{
            .found = h.written,
            .suggest = try std.fmt.allocPrint(arena, "Psalm {d}", .{other}),
            .why = try std.fmt.allocPrint(arena, "The file holds the words of Psalm {d} as {s} numbers it, while {d} other psalm headings here use {s} numbers.", .{ h.psalm.?, if (greek) "the Douay-Rheims" else "the King James", if (habit) greek_count else hebrew_count, if (habit) "Douay-Rheims" else "King James" }),
        });
    }
}

/// How well `quote` matches the verses of `ref`, in whichever English Bible matches best.
fn matches(arena: Allocator, library: Library, quote: []const u8, ref: Ref) Allocator.Error!?f32 {
    var best: ?f32 = null;
    for ([_]Version{ .douay, .kjv }) |v| {
        const p = try passage(arena, library, v, ref) orelse continue;
        best = @max(best orelse 0, try share(arena, quote, try quotation(arena, p)));
    }
    return best;
}

/// Quotations followed by a reference, `“…” (Lk 1:28)`, whose words are another verse of the chapter; and
/// references to verses that do not exist.
fn checkQuotes(arena: Allocator, library: Library, words: []const u8, out: *std.ArrayList(Suggestion)) Allocator.Error!void {
    var from: usize = 0;
    var last_end: usize = 0;
    var looked: usize = 0;
    while (std.mem.indexOfScalarPos(u8, words, from, '(')) |open| {
        from = open + 1;
        // A reference is short: a far ")" is not looked for.
        const close = std.mem.indexOfScalarPos(u8, words[0..@min(words.len, open + 42)], open, ')') orelse continue;
        const written = words[open + 1 .. close];
        const ref = try parseRef(arena, written) orelse continue;
        defer last_end = close;
        if (ref.from == null) continue;
        looked += 1;
        if (looked > 100) break;
        const exists = try matches(arena, library, "", ref);
        if (exists == null) {
            if (codeOf(ref.book) != null) try out.append(arena, .{ .found = written, .suggest = "", .why = "No Bible here has a verse with this number." });
            continue;
        }
        // The quotation ends just before the reference.
        const before = words[@max(last_end, open -| 1600)..open];
        const shut = std.mem.lastIndexOf(u8, before, "\u{201d}") orelse continue;
        if (before.len - shut > 16) continue;
        const start = std.mem.lastIndexOf(u8, before[0..shut], "\u{201c}") orelse continue;
        const quote = before[start + 3 .. shut];
        if (quote.len > 1500) continue;
        const have = (try matches(arena, library, quote, ref)).?;
        if (have >= 0.5) continue;
        var best: f32 = 0;
        var best_verse: u32 = 0;
        const psalms = std.mem.eql(u8, ref.book, "Psalms");
        for ([_]Version{ .douay, .kjv }) |version| {
            const whole = try passage(arena, library, version, .{ .book = ref.book, .chapter = ref.chapter }) orelse continue;
            for (whole.verses) |verse| {
                const s = try share(arena, quote, verse.text);
                if (s <= best) continue;
                best = s;
                best_verse = if (psalms and version.greek()) cited.fromGreek(cited.toGreek(ref.chapter, null).chapter, verse.number).verse.? else verse.number;
            }
        }
        if (best >= 0.7 and best >= have + 0.3 and best_verse != ref.from.?) try out.append(arena, .{
            .found = written,
            .suggest = try std.fmt.allocPrint(arena, "{s} {d}:{d}", .{ ref.book, ref.chapter, best_verse }),
            .why = try std.fmt.allocPrint(arena, "The words quoted are mostly those of verse {d}.", .{best_verse}),
        });
    }
}

/// Things in `words` worth a second look. Suggestions only: nothing is ever changed.
pub fn check(arena: Allocator, library: Library, words: []const u8) Allocator.Error![]const Suggestion {
    var out: std.ArrayList(Suggestion) = .empty;
    if (!library.any()) return out.items;
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, words, '\n');
    while (it.next()) |line| {
        if (lines.items.len >= 20_000) break;
        try lines.append(arena, std.mem.trim(u8, line, " \t\r."));
    }
    try checkHeadings(arena, library, lines.items, &out);
    // A quotation may run over several lines.
    try checkQuotes(arena, library, try std.mem.replaceOwned(u8, arena, words, "\n", " "), &out);
    return out.items;
}

const testing = std.testing;

const test_douay =
    \\PSA 25:6 I will wash my hands among the innocent; and will compass thy altar.
    \\PSA 42:1 Judge me, O God, and distinguish my cause from the nation that is not holy.
    \\PSA 50:9 Thou shalt sprinkle me with hyssop, and I shall be cleansed: washed whiter than snow.
    \\PSA 115:12 What shall I render to the Lord, for all the things that he hath rendered to me?
    \\LUK 1:28 And the angel being come in, said unto her: Hail, full of grace, blessed art thou among women.
    \\LUK 1:42 And she cried out with a loud voice: Blessed art thou among women, and blessed is the fruit of thy womb.
    \\
;
const test_kjv =
    \\PSA 51:7 Purge me with hyssop, and I shall be clean: wash me, and I shall be whiter than snow.
    \\PSA 116:12 What shall I render unto the LORD [for] all his benefits toward me?
    \\
;

fn testLibrary() Library {
    var l: Library = .{};
    l.texts[@intFromEnum(Version.douay)] = test_douay;
    l.texts[@intFromEnum(Version.kjv)] = test_kjv;
    return l;
}

test "a reference in either numbering, answered in each Bible's own" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lib = testLibrary();
    for ([_][]const u8{ "Ps 51:7", "Ps 50:9 (Douay)" }) |typed| {
        const ref = (try parseRef(a, typed)).?;
        const d = (try passage(a, lib, .douay, ref)).?;
        try testing.expectEqualStrings("Psalms 50:9", d.cite);
        try testing.expect(std.mem.startsWith(u8, d.verses[0].text, "Thou shalt sprinkle"));
        const k = (try passage(a, lib, .kjv, ref)).?;
        try testing.expectEqualStrings("Psalms 51:7", k.cite);
        try testing.expect(try passage(a, lib, .vulgate, ref) == null);
    }
    try testing.expectEqualStrings("What shall I render unto the LORD for all his benefits toward me?", (try passage(a, lib, .kjv, (try parseRef(a, "Psalm 116:12")).?)).?.verses[0].text);
    try testing.expectEqual(@as(?u32, 30), (try parseRef(a, "Luke 1:28-30")).?.to);
    const found = try find(a, lib, .douay, "hail FULL of grace", 10);
    try testing.expectEqual(@as(usize, 1), found.len);
    try testing.expectEqualStrings("Luke", found[0].book);
}

test "an odd psalm number and a wrong verse are suggested, right ones left alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc =
        \\PSALM 50
        \\Thou shalt sprinkle me with hyssop, and I shall be cleansed: washed whiter than snow.
        \\PSALM 42
        \\Judge me, O God, and distinguish my cause from the nation that is not holy.
        \\PSALM 25
        \\I will wash my hands among the innocent; and will compass thy altar.
        \\PSALM 116:12
        \\What shall I render to the Lord, for all the things that he hath rendered to me?
        \\“Blessed is the fruit of thy womb, she cried with a loud voice” (Lk 1:28)
        \\“Hail, full of grace, blessed art thou among women” (Lk 1:28)
        \\(Lk 1:99)
    ;
    const got = try check(a, testLibrary(), doc);
    if (got.len != 3) for (got) |g| std.debug.print("got {s} -> {s}\n", .{ g.found, g.suggest });
    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectEqualStrings("Psalm 115", got[0].suggest);
    try testing.expectEqualStrings("Luke 1:42", got[1].suggest);
    try testing.expectEqualStrings("Lk 1:99", got[2].found);
}
