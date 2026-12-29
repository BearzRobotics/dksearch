//! A citation on its own, taken to the document it names: a Bible verse, a paragraph of the Catechism, an article of
//! the Summa, a canon, or a statute, rule or case. The answer is the document itself and the place in it, never a
//! document that only mentions the citation; when the library has none, that is said (docs/decisions/0114).

const std = @import("std");
const Allocator = std.mem.Allocator;
const search = @import("search.zig");
const storage = @import("storage.zig");
const citelink = @import("citelink.zig");
const queryparse = @import("queryparse.zig");

pub const Cite = union(enum) {
    bible: struct { book: []const u8, chapter: u32, verse: ?u32 },
    catechism: u32,
    summa: struct { part: []const u8, question: u32, article: ?u32 },
    canon: u32,
    /// A statute, court rule or case, as `citelink` reads it.
    legal: citelink.Citation,
};

pub const Target = struct {
    hit: search.Hit,
    /// Where in the stored text the place begins; null when the document as a whole is what is cited.
    at: ?usize = null,
};

pub const Result = struct {
    /// The citation written out: `John 3:16`.
    label: []const u8,
    targets: []const Target,
};

const Book = struct { name: []const u8, short: []const u8 = "", chapters: u32 = 2 };

/// Names as the King James titles have them; `short` holds the usual abbreviations, lower case.
const books = [_]Book{
    .{ .name = "Genesis", .short = "gen gn" },           .{ .name = "Exodus", .short = "ex exod" },
    .{ .name = "Leviticus", .short = "lev lv" },         .{ .name = "Numbers", .short = "num nm" },
    .{ .name = "Deuteronomy", .short = "deut dt" },      .{ .name = "Joshua", .short = "josh jos" },
    .{ .name = "Judges", .short = "judg jdg" },          .{ .name = "Ruth", .short = "ru" },
    .{ .name = "1 Samuel", .short = "1 sam 1 sm" },      .{ .name = "2 Samuel", .short = "2 sam 2 sm" },
    .{ .name = "1 Kings", .short = "1 kgs" },            .{ .name = "2 Kings", .short = "2 kgs" },
    .{ .name = "1 Chronicles", .short = "1 chr 1 chron" }, .{ .name = "2 Chronicles", .short = "2 chr 2 chron" },
    .{ .name = "Ezra" },                                 .{ .name = "Nehemiah", .short = "neh" },
    .{ .name = "Esther", .short = "est esth" },          .{ .name = "Job", .short = "jb" },
    .{ .name = "Psalms", .short = "ps pss psalm psa" },  .{ .name = "Proverbs", .short = "prov prv" },
    .{ .name = "Ecclesiastes", .short = "eccl eccles qoh" }, .{ .name = "Song of Solomon", .short = "song canticles" },
    .{ .name = "Isaiah", .short = "isa is" },            .{ .name = "Jeremiah", .short = "jer" },
    .{ .name = "Lamentations", .short = "lam" },         .{ .name = "Ezekiel", .short = "ezek ez" },
    .{ .name = "Daniel", .short = "dan dn" },            .{ .name = "Hosea", .short = "hos" },
    .{ .name = "Joel", .short = "jl" },                  .{ .name = "Amos", .short = "am" },
    .{ .name = "Obadiah", .short = "obad ob", .chapters = 1 }, .{ .name = "Jonah", .short = "jon" },
    .{ .name = "Micah", .short = "mic mi" },             .{ .name = "Nahum", .short = "nah na" },
    .{ .name = "Habakkuk", .short = "hab" },             .{ .name = "Zephaniah", .short = "zeph zep" },
    .{ .name = "Haggai", .short = "hag hg" },            .{ .name = "Zechariah", .short = "zech zec" },
    .{ .name = "Malachi", .short = "mal" },              .{ .name = "Tobit", .short = "tob tb" },
    .{ .name = "Judith", .short = "jdt" },               .{ .name = "Wisdom", .short = "wis" },
    .{ .name = "Sirach", .short = "sir ecclesiasticus" }, .{ .name = "Baruch", .short = "bar" },
    .{ .name = "1 Maccabees", .short = "1 macc 1 mc" },  .{ .name = "2 Maccabees", .short = "2 macc 2 mc" },
    .{ .name = "1 Esdras", .short = "1 esd" },           .{ .name = "2 Esdras", .short = "2 esd" },
    .{ .name = "Matthew", .short = "matt mt" },          .{ .name = "Mark", .short = "mk mrk" },
    .{ .name = "Luke", .short = "lk" },                  .{ .name = "John", .short = "jn jhn" },
    .{ .name = "Acts" },                                 .{ .name = "Romans", .short = "rom rm" },
    .{ .name = "1 Corinthians", .short = "1 cor" },      .{ .name = "2 Corinthians", .short = "2 cor" },
    .{ .name = "Galatians", .short = "gal" },            .{ .name = "Ephesians", .short = "eph" },
    .{ .name = "Philippians", .short = "phil php" },     .{ .name = "Colossians", .short = "col" },
    .{ .name = "1 Thessalonians", .short = "1 thess 1 thes" }, .{ .name = "2 Thessalonians", .short = "2 thess 2 thes" },
    .{ .name = "1 Timothy", .short = "1 tim" },          .{ .name = "2 Timothy", .short = "2 tim" },
    .{ .name = "Titus", .short = "tit" },                .{ .name = "Philemon", .short = "phlm philem", .chapters = 1 },
    .{ .name = "Hebrews", .short = "heb" },              .{ .name = "James", .short = "jas" },
    .{ .name = "1 Peter", .short = "1 pet 1 pt" },       .{ .name = "2 Peter", .short = "2 pet 2 pt" },
    .{ .name = "1 John", .short = "1 jn" },              .{ .name = "2 John", .short = "2 jn", .chapters = 1 },
    .{ .name = "3 John", .short = "3 jn", .chapters = 1 }, .{ .name = "Jude", .chapters = 1 },
    .{ .name = "Revelation", .short = "rev rv apocalypse" },
};

/// Names the Douay-Rheims and the Orthodox Study Bible use.
const other_names = [_][2][]const u8{
    .{ "1 Kingdoms", "1 Samuel" },      .{ "2 Kingdoms", "2 Samuel" },      .{ "3 Kingdoms", "1 Kings" },
    .{ "4 Kingdoms", "2 Kings" },       .{ "1 Paralipomenon", "1 Chronicles" }, .{ "2 Paralipomenon", "2 Chronicles" },
    .{ "Apocalypse", "Revelation" },    .{ "Ecclesiasticus", "Sirach" },    .{ "Canticle of Canticles", "Song of Solomon" },
    .{ "Josue", "Joshua" },             .{ "Tobias", "Tobit" },             .{ "Isaias", "Isaiah" },
    .{ "Jeremias", "Jeremiah" },        .{ "Ezechiel", "Ezekiel" },         .{ "Osee", "Hosea" },
    .{ "Abdias", "Obadiah" },           .{ "Jonas", "Jonah" },              .{ "Micheas", "Micah" },
    .{ "Habacuc", "Habakkuk" },         .{ "Sophonias", "Zephaniah" },      .{ "Aggeus", "Haggai" },
    .{ "Zacharias", "Zechariah" },      .{ "Malachias", "Malachi" },
};

/// In the Douay-Rheims these numbers name other books than they do today.
const douay_names = [_][2][]const u8{
    .{ "1 Kings", "1 Samuel" }, .{ "2 Kings", "2 Samuel" }, .{ "3 Kings", "1 Kings" },
    .{ "4 Kings", "2 Kings" },  .{ "1 Esdras", "Ezra" },    .{ "2 Esdras", "Nehemiah" },
};

fn bookNamed(typed: []const u8) ?Book {
    for (other_names) |pair| if (std.ascii.eqlIgnoreCase(typed, pair[0])) return bookNamed(pair[1]);
    for (books) |b| if (std.ascii.eqlIgnoreCase(typed, b.name)) return b;
    for (books) |b| {
        var rest = b.short;
        // Abbreviations are one word, or a number and a word.
        while (rest.len > 0) {
            var end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
            if (end == 1 and std.ascii.isDigit(rest[0])) end = std.mem.indexOfScalarPos(u8, rest, 2, ' ') orelse rest.len;
            if (std.ascii.eqlIgnoreCase(typed, rest[0..end])) return b;
            rest = std.mem.trimStart(u8, rest[end..], " ");
        }
    }
    return null;
}

fn number(text: []const u8) ?u32 {
    if (text.len == 0 or text.len > 5) return null;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return null;
    const n = std.fmt.parseInt(u32, text, 10) catch return null;
    return if (n == 0) null else n;
}

// ---------------------------------------------------------------- the two numberings of the Psalms

/// Psalms whose title the Hebrew, Vulgate and Douay count as a verse (or, the last four, as two), by their King
/// James number.
const one_title_verse = [_]u32{ 3, 4, 5, 6, 7, 8, 9, 12, 13, 18, 19, 20, 21, 22, 30, 31, 34, 36, 38, 39, 40, 41, 42, 44, 45, 46, 47, 48, 49, 53, 55, 56, 57, 58, 59, 61, 62, 63, 64, 65, 67, 68, 69, 70, 75, 76, 77, 80, 81, 83, 84, 85, 88, 89, 92, 102, 108, 140, 142 };
const two_title_verses = [_]u32{ 51, 52, 54, 60 };

fn titleVerses(psalm: u32) u32 {
    if (std.mem.indexOfScalar(u32, &one_title_verse, psalm) != null) return 1;
    return if (std.mem.indexOfScalar(u32, &two_title_verses, psalm) != null) 2 else 0;
}

pub const Psalm = struct { chapter: u32, verse: ?u32 };

/// The King James psalm and verse for a number in the Septuagint's order, which the Vulgate, the Douay-Rheims and
/// the Orthodox Study Bible follow.
pub fn fromGreek(chapter: u32, verse: ?u32) Psalm {
    const less = struct {
        fn title(c: u32, v: ?u32) ?u32 {
            return if (v) |n| @max(1, n -| titleVerses(c)) else null;
        }
    }.title;
    return switch (chapter) {
        9 => if (verse != null and verse.? > 21) .{ .chapter = 10, .verse = verse.? - 21 } else .{ .chapter = 9, .verse = less(9, verse) },
        10...112, 116...145 => .{ .chapter = chapter + 1, .verse = less(chapter + 1, verse) },
        113 => if (verse != null and verse.? > 8) .{ .chapter = 115, .verse = verse.? - 8 } else .{ .chapter = 114, .verse = verse },
        114, 115 => .{ .chapter = 116, .verse = verse },
        146, 147 => .{ .chapter = 147, .verse = verse },
        else => .{ .chapter = chapter, .verse = less(chapter, verse) },
    };
}

/// The other way about.
pub fn toGreek(chapter: u32, verse: ?u32) Psalm {
    const more = struct {
        fn title(c: u32, v: ?u32) ?u32 {
            return if (v) |n| n + titleVerses(c) else null;
        }
    }.title;
    return switch (chapter) {
        10 => .{ .chapter = 9, .verse = if (verse) |v| v + 21 else null },
        11...113, 117...146 => .{ .chapter = chapter - 1, .verse = more(chapter, verse) },
        114 => .{ .chapter = 113, .verse = verse },
        115 => .{ .chapter = 113, .verse = if (verse) |v| v + 8 else null },
        116 => .{ .chapter = if (verse != null and verse.? > 9) 115 else 114, .verse = verse },
        147 => .{ .chapter = if (verse != null and verse.? > 11) 147 else 146, .verse = verse },
        else => .{ .chapter = chapter, .verse = more(chapter, verse) },
    };
}

/// Words after a reference that say it is numbered as the Douay-Rheims or the Septuagint.
const greek_marks = [_][]const u8{ "Douay-Rheims", "Douay", "DR", "Vulgate", "Vulg", "Septuagint", "LXX", "OSB", "Orthodox" };

/// A Bible reference, in whichever numbering it says it is, as the King James numbers it.
fn scripture(typed: []const u8) ?Cite {
    var text = std.mem.trim(u8, typed, " \t\r\n\"';.");
    var greek = false;
    const bare = std.mem.trimEnd(u8, text, ")");
    for (greek_marks) |mark| {
        if (bare.len <= mark.len or !std.ascii.endsWithIgnoreCase(bare, mark)) continue;
        const before = bare[bare.len - mark.len - 1];
        if (before != ' ' and before != '(') continue;
        text = std.mem.trimEnd(u8, bare[0 .. bare.len - mark.len], " (,");
        greek = true;
        break;
    }
    // `Psalm 50 (51)`, as the Orthodox Study Bible heads it: the second number is the King James'.
    if (std.mem.endsWith(u8, text, ")")) if (std.mem.lastIndexOfScalar(u8, text, '(')) |open| {
        const second = number(text[open + 1 .. text.len - 1]) orelse return null;
        const first = bibleRef(std.mem.trimEnd(u8, text[0..open], " ")) orelse return null;
        if (!std.mem.eql(u8, first.bible.book, "Psalms")) return null;
        return .{ .bible = .{ .book = "Psalms", .chapter = second, .verse = null } };
    };
    var cite: Cite = undefined;
    var renamed = false;
    if (greek) for (douay_names) |pair| {
        if (text.len > pair[0].len and std.ascii.startsWithIgnoreCase(text, pair[0]) and text[pair[0].len] == ' ') {
            var buf: [64]u8 = undefined;
            const joined = std.fmt.bufPrint(&buf, "{s}{s}", .{ pair[1], text[pair[0].len..] }) catch return null;
            cite = bibleRef(joined) orelse return null;
            renamed = true;
            break;
        }
    };
    if (!renamed) cite = bibleRef(text) orelse return null;
    if (greek and std.mem.eql(u8, cite.bible.book, "Psalms")) {
        const there = fromGreek(cite.bible.chapter, cite.bible.verse);
        cite.bible.chapter = there.chapter;
        cite.bible.verse = there.verse;
    }
    return cite;
}

fn bibleRef(text: []const u8) ?Cite {
    const space = std.mem.lastIndexOfScalar(u8, text, ' ') orelse return null;
    const book = bookNamed(std.mem.trim(u8, text[0..space], " .")) orelse return null;
    var numbers = text[space + 1 ..];
    // A range is found by its first verse.
    if (std.mem.indexOfAny(u8, numbers, "-,")) |at| numbers = numbers[0..at];
    if (std.mem.indexOf(u8, numbers, "\u{2013}")) |at| numbers = numbers[0..at];
    if (std.mem.indexOfScalar(u8, numbers, ':')) |colon| {
        return .{ .bible = .{ .book = book.name, .chapter = number(numbers[0..colon]) orelse return null, .verse = number(numbers[colon + 1 ..]) orelse return null } };
    }
    const n = number(numbers) orelse return null;
    if (book.chapters == 1) return .{ .bible = .{ .book = book.name, .chapter = 1, .verse = n } };
    return .{ .bible = .{ .book = book.name, .chapter = n, .verse = null } };
}

/// The words of `text` after one of `names`, or null.
fn after(text: []const u8, names: []const []const u8) ?[]const u8 {
    for (names) |n| {
        if (text.len > n.len and std.ascii.startsWithIgnoreCase(text, n) and (text[n.len] == ' ' or text[n.len] == '.' or text[n.len] == ',')) {
            return std.mem.trim(u8, text[n.len..], " .,");
        }
    }
    return null;
}

fn summaRef(text: []const u8) ?Cite {
    const rest = after(text, &.{ "Summa Theologica", "Summa Theologiae", "Summa", "STh", "S.T.", "ST" }) orelse return null;
    var it = std.mem.tokenizeAny(u8, rest, " ,.");
    const typed = it.next() orelse return null;
    // `IIa-IIae` and `II-II` are the same part.
    const parts = [_]struct { []const u8, []const u8 }{ .{ "I", "I" }, .{ "Ia", "I" }, .{ "I-II", "I-II" }, .{ "Ia-IIae", "I-II" }, .{ "II-II", "II-II" }, .{ "IIa-IIae", "II-II" }, .{ "III", "III" }, .{ "IIIa", "III" } };
    const part = for (parts) |p| {
        if (std.ascii.eqlIgnoreCase(typed, p[0])) break p[1];
    } else return null;
    var question: ?u32 = null;
    var article: ?u32 = null;
    while (it.next()) |word| {
        if (std.ascii.eqlIgnoreCase(word, "q")) {
            question = number(it.next() orelse return null);
        } else if (std.ascii.eqlIgnoreCase(word, "a") or std.ascii.eqlIgnoreCase(word, "art")) {
            article = number(it.next() orelse return null);
        } else return null;
    }
    return .{ .summa = .{ .part = part, .question = question orelse return null, .article = article } };
}

/// The citation `typed` is, when it is nothing but one.
pub fn parse(arena: Allocator, typed: []const u8) Allocator.Error!?Cite {
    var text = std.mem.trim(u8, typed, " \t\r\n\"'()[];.");
    // The closing parenthesis of a court rule's subrule is part of the citation.
    const whole = std.mem.trim(u8, typed, " \t\r\n\"';.");
    if (text.len == 0 or text.len > 120) return null;
    if (scripture(typed)) |c| return c;
    if (summaRef(text)) |c| return c;
    if (after(text, &.{ "CCC", "Catechism of the Catholic Church", "Catechism" })) |rest| {
        const n = std.mem.trim(u8, std.mem.trimStart(u8, rest, "\u{a7}"), " ");
        return if (number(n)) |p| .{ .catechism = p } else null;
    }
    if (after(text, &.{ "CIC/1983", "CIC", "Canon", "can", "c" })) |rest| {
        if (number(rest)) |n| return .{ .canon = n };
    }
    // A case given with its name is found by its reporter citation.
    if (std.mem.indexOf(u8, text, " v. ") != null) if (std.mem.indexOfScalar(u8, text, ',')) |comma| {
        text = std.mem.trim(u8, text[comma + 1 ..], " ");
        if (std.mem.indexOfScalar(u8, text, '(')) |paren| text = std.mem.trim(u8, text[0..paren], " ,");
    };
    for ([_][]const u8{ text, whole }) |t| {
        if (try citelink.at(arena, t)) |c| if (c.len >= t.len) return .{ .legal = c };
    }
    // `MCL` written with full stops, and rules `citelink` reads from their beginning.
    if (try queryparse.referenceAt(arena, whole)) |r| if (r.len >= whole.len) {
        const close = std.mem.indexOfScalarPos(u8, r.names, 1, '"') orelse return null;
        return .{ .legal = .{ .phrase = r.names[1..close], .len = r.len, .statute = true } };
    };
    return null;
}

pub fn label(arena: Allocator, c: Cite, typed: []const u8) Allocator.Error![]const u8 {
    return switch (c) {
        .bible => |b| blk: {
            const here = if (b.verse) |v| try std.fmt.allocPrint(arena, "{s} {d}:{d}", .{ b.book, b.chapter, v }) else try std.fmt.allocPrint(arena, "{s} {d}", .{ b.book, b.chapter });
            if (!std.mem.eql(u8, b.book, "Psalms")) break :blk here;
            const greek = toGreek(b.chapter, b.verse);
            if (greek.chapter == b.chapter and greek.verse == b.verse) break :blk here;
            const there = if (greek.verse) |v| try std.fmt.allocPrint(arena, "{d}:{d}", .{ greek.chapter, v }) else try std.fmt.allocPrint(arena, "{d}", .{greek.chapter});
            break :blk std.fmt.allocPrint(arena, "{s} (King James numbering; {s} in the Douay-Rheims, Vulgate and Orthodox)", .{ here, there });
        },
        .catechism => |n| std.fmt.allocPrint(arena, "Catechism of the Catholic Church, paragraph {d}", .{n}),
        .summa => |s| if (s.article) |a| std.fmt.allocPrint(arena, "Summa Theologica {s}, question {d}, article {d}", .{ s.part, s.question, a }) else std.fmt.allocPrint(arena, "Summa Theologica {s}, question {d}", .{ s.part, s.question }),
        .canon => |n| std.fmt.allocPrint(arena, "Code of Canon Law, canon {d}", .{n}),
        .legal => std.mem.trim(u8, typed, " \t\r\n\"';."),
    };
}

// ---------------------------------------------------------------- citations in running text

/// The Bible verses and Catechism paragraphs named in `text`, each once, in the order met: `Luke 1:28`, `CCC 1385`.
pub fn inText(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const add = struct {
        fn one(a: Allocator, list: *std.ArrayList([]const u8), what: []const u8) Allocator.Error!void {
            for (list.items) |have| if (std.mem.eql(u8, have, what)) return;
            if (list.items.len < 500) try list.append(a, what);
        }
    }.one;
    // A heading that is a reference and nothing else: `PSALM 50`, `JOHN 1`.
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r.");
        if (line.len > 40) continue;
        const c = bibleRef(line) orelse continue;
        const b = c.bible;
        const name = if (std.mem.eql(u8, b.book, "Psalms")) "Psalm" else b.book;
        try add(arena, &out, if (b.verse) |v| try std.fmt.allocPrint(arena, "{s} {d}:{d}", .{ name, b.chapter, v }) else try std.fmt.allocPrint(arena, "{s} {d}", .{ name, b.chapter }));
    }
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (std.mem.startsWith(u8, text[i..], "CCC ") and (i == 0 or !std.ascii.isAlphanumeric(text[i - 1]))) {
            var end = i + 4;
            while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
            if (number(text[i + 4 .. end]) != null) try add(arena, &out, text[i..end]);
            continue;
        }
        // Chapter and verse, with the book's name before.
        if (text[i] != ':' or i == 0 or i + 1 >= text.len or !std.ascii.isDigit(text[i - 1]) or !std.ascii.isDigit(text[i + 1])) continue;
        var chapter = i;
        while (chapter > 0 and std.ascii.isDigit(text[chapter - 1])) chapter -= 1;
        var end = i + 1;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        var name_end = chapter;
        while (name_end > 0 and (text[name_end - 1] == ' ' or text[name_end - 1] == '\n' or text[name_end - 1] == '.')) name_end -= 1;
        if (name_end == chapter) continue;
        var from = name_end;
        var found: ?Book = null;
        // The longest of the last three words that names a book: `1 Cor`, `Song of Solomon`.
        var words: usize = 0;
        while (words < 3 and from > 0) : (words += 1) {
            while (from > 0 and std.ascii.isAlphanumeric(text[from - 1])) from -= 1;
            if (bookNamed(text[from..name_end])) |b| found = b;
            if (from == 0 or text[from - 1] != ' ') break;
            from -= 1;
        }
        const book = found orelse continue;
        const name = if (std.mem.eql(u8, book.name, "Psalms")) "Psalm" else book.name;
        try add(arena, &out, try std.fmt.allocPrint(arena, "{s} {s}", .{ name, text[chapter..end] }));
    }
    return out.items;
}

// ---------------------------------------------------------------- finding the place

/// The number that begins the line at `from`, if words follow it: verses and paragraphs are printed so.
fn leading(text: []const u8, from: usize) ?u32 {
    var i = from;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\x0c')) i += 1;
    const start = i;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    const n = number(text[start..i]) orelse return null;
    if (i >= text.len or text[i] != ' ') return null;
    while (i < text.len and text[i] == ' ') i += 1;
    if (i >= text.len or text[i] == '\n' or std.ascii.isDigit(text[i])) return null;
    return n;
}

/// Where verse `verse` of chapter `chapter` begins. Chapters carry no heading in the text: a chapter begins where the
/// verse numbers start again at 1. A null verse is the chapter's first.
pub fn verseAt(text: []const u8, chapter: u32, verse: ?u32) ?usize {
    const want = verse orelse 1;
    var now: u32 = 0;
    var last: u32 = 0;
    var line: usize = 0;
    while (line < text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, line, '\n') orelse text.len;
        // A running head (`1 John 1:1 ... 1500`) is not a verse.
        const head = std.mem.indexOfScalar(u8, text[line..end], ':') != null and std.mem.indexOf(u8, text[line..end], "     ") != null;
        if (!head) if (leading(text, line)) |n| {
            // One or two numbers may be lost to the page's layout.
            if (n == 1 and last != 0) {
                now += 1;
                last = 1;
            } else if (n == 1) {
                now = 1;
                last = 1;
            } else if (n > last and n <= last + 3) {
                last = n;
            }
            if (now == chapter and last == want and n == want) return line;
            if (now > chapter) return null;
        };
        line = end + 1;
    }
    return null;
}

/// The Catechism's five parts, as the titles of their documents begin, and the paragraphs each holds.
const catechism_parts = [_]struct { title: []const u8, first: u32, last: u32 }{
    .{ .title = "Prologue", .first = 1, .last = 25 },
    .{ .title = "Part One.", .first = 26, .last = 1065 },
    .{ .title = "Part Two.", .first = 1066, .last = 1690 },
    .{ .title = "Part Three.", .first = 1691, .last = 2557 },
    .{ .title = "Part Four.", .first = 2558, .last = 2865 },
};

/// A line that opens with a number: a paragraph, or a footnote.
const Numbered = struct {
    n: u32,
    line: usize,
    /// Empty lines before it.
    gap: usize,
    /// A new page began before it.
    page: bool,
};

fn numbered(arena: Allocator, text: []const u8) Allocator.Error![]const Numbered {
    var out: std.ArrayList(Numbered) = .empty;
    var line: usize = 0;
    var gap: usize = 0;
    var page = false;
    while (line < text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, line, '\n') orelse text.len;
        if (std.mem.indexOfScalar(u8, text[line..end], '\x0c') != null) page = true;
        const s = std.mem.trim(u8, text[line..end], " \t\r\x0c");
        next: {
            if (s.len == 0) {
                gap += 1;
                break :next;
            }
            var i: usize = 0;
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
            const digits = i;
            while (i < s.len and s[i] == ' ') i += 1;
            // Prose or a reference follows, not the `§` of the tables at the back.
            const prose = i < s.len and i > digits and (std.ascii.isUpper(s[i]) or std.ascii.isDigit(s[i]) or std.mem.indexOfScalar(u8, "\"'(", s[i]) != null or
                std.mem.startsWith(u8, s[i..], "\u{201c}") or std.mem.startsWith(u8, s[i..], "\u{2018}"));
            if (prose) if (number(s[0..digits])) |n| try out.append(arena, .{ .n = n, .line = line, .gap = gap, .page = page });
            gap = 0;
            page = false;
        }
        line = end + 1;
    }
    return out.items;
}

/// Where paragraph `n` begins in a part that starts at paragraph `first`. Paragraphs are followed in order; footnotes
/// are told apart by the two empty lines that stand between them. One that cannot be told is answered with the
/// paragraph just before it, to be read down from.
pub fn paragraphAt(arena: Allocator, text: []const u8, first: u32, n: u32) Allocator.Error!?usize {
    const lines = try numbered(arena, text);
    var last: u32 = first - 1;
    var footnote: u32 = 0;
    var before: ?usize = null;
    for (lines, 0..) |e, i| {
        const run = i + 1 < lines.len and lines[i + 1].n == e.n + 1 and lines[i + 1].gap == 2 and !lines[i + 1].page;
        // At the top of a page the spacing says nothing: only a run of footnotes does.
        const is_footnote = if (e.page) run else e.gap == 2 and (e.n == footnote +| 1 or run);
        if (is_footnote) {
            footnote = e.n;
            continue;
        }
        // A few may be lost to the page's layout.
        if (e.n <= last or e.n > last + 8) continue;
        last = e.n;
        if (e.n == n) return e.line;
        if (e.n > n) return before;
        if (n - e.n <= 3) before = e.line;
    }
    return before;
}

pub const Library = struct {
    searcher: search.Searcher,
    content: ?storage.ContentStore,
    /// What the caller may see: every search is this one with other words.
    base: search.Query = .{ .text = "" },

    fn run(self: Library, words: []const u8, arena: Allocator) Allocator.Error![]const search.Hit {
        var q = self.base;
        // A picture out of a book carries the book's title, and is not what a citation of it means.
        q.text = try std.fmt.allocPrint(arena, "{s} -tag:image", .{words});
        q.limit = 100;
        q.offset = 0;
        q.after = null;
        // Every part of one book, not the few per site a page of results shows.
        q.per_domain = 0;
        const page = self.searcher.search(arena, q) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return &.{},
        };
        return page.hits;
    }

    fn text(self: Library, arena: Allocator, hit: search.Hit) ?[]const u8 {
        const store = self.content orelse return null;
        return store.get(arena, hit.id) catch null;
    }
};

const max_targets = 6;

/// The page of the original that `at` is on, when the text keeps the page breaks of a PDF.
pub fn pageAt(text: []const u8, at: usize) ?usize {
    const breaks = std.mem.count(u8, text[0..@min(at, text.len)], "\x0c");
    return if (breaks == 0) null else breaks + 1;
}

/// The documents that are what `c` cites, with the place in each.
pub fn find(arena: Allocator, library: Library, c: Cite) Allocator.Error![]const Target {
    var out: std.ArrayList(Target) = .empty;
    switch (c) {
        .bible => |b| for ([_][]const u8{ "Version", "Bible" }) |kind| {
            for (try library.run(try std.fmt.allocPrint(arena, "title:\"{s}\" title:{s}", .{ b.book, kind }), arena)) |h| {
                if (out.items.len >= max_targets) break;
                const title = h.title orelse continue;
                // `John (King James Version)`: the book itself, not `1 John`, nor a book about John.
                if (title.len < b.book.len + 3 or !std.ascii.startsWithIgnoreCase(title, b.book) or !std.mem.startsWith(u8, title[b.book.len..], " (")) continue;
                if (std.mem.indexOf(u8, title, kind) == null) continue;
                const t = library.text(arena, h) orelse continue;
                if (verseAt(t, b.chapter, b.verse)) |at| try out.append(arena, .{ .hit = h, .at = at });
            }
        },
        .catechism => |n| for (catechism_parts) |part| {
            if (n < part.first or n > part.last) continue;
            for (try library.run("title:\"Catechism of the Catholic Church\"", arena)) |h| {
                if (!std.mem.startsWith(u8, h.title orelse continue, part.title)) continue;
                const t = library.text(arena, h) orelse continue;
                if (try paragraphAt(arena, t, part.first, n)) |at| {
                    try out.append(arena, .{ .hit = h, .at = at });
                    break;
                }
            }
        },
        .summa => |s| {
            const want = try std.fmt.allocPrint(arena, "Part {s} (", .{s.part});
            for (try library.run("title:\"Summa Theologica\" title:Part", arena)) |h| {
                const title = h.title orelse continue;
                if (std.mem.indexOf(u8, title, want) == null) continue;
                const t = library.text(arena, h) orelse continue;
                const mark = if (s.article) |a|
                    try std.fmt.allocPrint(arena, "[{s}, Q. {d}, Art. {d}]", .{ s.part, s.question, a })
                else
                    try std.fmt.allocPrint(arena, "\nQUESTION {d}\n", .{s.question});
                if (std.mem.indexOf(u8, t, mark)) |at| {
                    try out.append(arena, .{ .hit = h, .at = std.mem.lastIndexOfScalar(u8, t[0..at], '\n') orelse at });
                    break;
                }
            }
        },
        .canon => |n| for (try library.run("title:\"Code of Canon Law\"", arena)) |h| {
            const t = library.text(arena, h) orelse continue;
            const mark = try std.fmt.allocPrint(arena, "\nCan. {d} ", .{n});
            const dotted = try std.fmt.allocPrint(arena, "\nCan. {d}.", .{n});
            if (std.mem.indexOf(u8, t, mark) orelse std.mem.indexOf(u8, t, dotted)) |at| {
                try out.append(arena, .{ .hit = h, .at = at + 1 });
                break;
            }
        },
        .legal => |l| {
            const law = std.mem.startsWith(u8, l.phrase, "pub l ") or std.mem.indexOf(u8, l.phrase, " stat ") != null;
            // A title only has to hold the words, so `names` picks. A session law is looked for among the session
            // laws, many code sections mentioning it in their titles.
            const words = try std.fmt.allocPrint(arena, "title:\"{s}\"{s}", .{ l.phrase, if (law) " tag:statutes-at-large" else "" });
            for (try library.run(words, arena)) |h| {
                if (out.items.len >= max_targets) break;
                if (h.node == null and citelink.names(h.title orelse continue, l)) try out.append(arena, .{ .hit = h });
            }
            // A page inside a law: no title has it, but the law's list of its pages does.
            if (out.items.len == 0) if (std.mem.indexOf(u8, l.phrase, " stat ")) |at| {
                const inside = try std.fmt.allocPrint(arena, "\"{s}p{s}\" tag:statutes-at-large", .{ l.phrase[0..at], l.phrase[at + " stat ".len ..] });
                for (try library.run(inside, arena)) |h| if (h.node == null) {
                    try out.append(arena, .{ .hit = h });
                    break;
                };
            };
        },
    }
    return out.items;
}

const testing = std.testing;

test "a citation on its own is read, and words that only hold one are not" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "John 3:16", "John 3:16" },
        .{ "1 Cor 13:4-7", "1 Corinthians 13:4" },
        .{ "Ps. 23", "Psalms 23 (King James numbering; 22 in the Douay-Rheims, Vulgate and Orthodox)" },
        .{ "Jude 6", "Jude 1:6" },
        .{ "CCC 1385", "Catechism of the Catholic Church, paragraph 1385" },
        .{ "ST II-II, q. 64, a. 7", "Summa Theologica II-II, question 64, article 7" },
        .{ "Summa Theologica IIa-IIae q.64", "Summa Theologica II-II, question 64" },
        .{ "Canon 916", "Code of Canon Law, canon 916" },
        .{ "MCL 566.108", "MCL 566.108" },
        .{ "238 Mich. App. 267", "238 Mich. App. 267" },
        .{ "Marbury v. Madison, 5 U.S. 137 (1803)", "Marbury v. Madison, 5 U.S. 137 (1803)" },
        .{ "42 U.S.C. \u{a7} 1983", "42 U.S.C. \u{a7} 1983" },
    };
    for (cases) |c| {
        const got = (try parse(a, c[0])) orelse {
            std.debug.print("not read: {s}\n", .{c[0]});
            return error.TestUnexpectedResult;
        };
        try testing.expectEqualStrings(c[1], try label(a, got, c[0]));
    }
    for ([_][]const u8{ "john", "what does John 3:16 mean", "the statute of frauds", "chapter 7", "route 66", "MCL 566.108 and tenants" }) |t| {
        try testing.expect((try parse(a, t)) == null);
    }
}

test "verses are counted from where their numbers start again, and paragraphs are not footnotes" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const text = "John 1:1                          1487                  John 1:30\n" ++
        "   1 In the beginning was the Word.\n   2 The same was in the beginning.\n  3 All things were made.\n" ++
        "   1 There was a man of the Pharisees.\n   2 The same came to Jesus.\n  3 \u{b6} Jesus answered.\n";
    const at = verseAt(text, 2, 2).?;
    try testing.expect(std.mem.startsWith(u8, text[at..], "   2 The same came"));
    try testing.expect(std.mem.startsWith(u8, text[verseAt(text, 1, null).?..], "   1 In the"));
    try testing.expect(verseAt(text, 3, 1) == null and verseAt(text, 2, 9) == null);
    const ccc = "1384 The Lord addresses an invitation.\n\n1385 To respond to this invitation.\n\n\n1 Gal 4:4.\n\n\n2 Mk 1:1.\n\n\n3 Lk 1:2.\n\n1386 Before so great a sacrament.\n";
    try testing.expect(std.mem.startsWith(u8, ccc[(try paragraphAt(a, ccc, 1384, 1385)).?..], "1385 To"));
    try testing.expect(std.mem.startsWith(u8, ccc[(try paragraphAt(a, ccc, 1384, 1386)).?..], "1386 Before"));
    // Footnote 3 is not paragraph 3, and a paragraph that is not there is answered with the one before it.
    try testing.expect((try paragraphAt(a, ccc, 1, 3)) == null);
    try testing.expect(std.mem.startsWith(u8, ccc[(try paragraphAt(a, ccc, 1384, 1388)).?..], "1386 Before"));
    try testing.expect((try paragraphAt(a, "26 \u{a7} 1 1930\n27 \u{a7} 1 1931\n", 26, 27)) == null);
}

test "verses and paragraphs named in running text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const got = try inText(arena.allocator(), "Humility (Lk 1:28); see 1 Cor. 11:27, Song of Solomon 4:7 and CCC 1385. At 10:30. Lk 1:28 again, Jn 3:16-17.");
    const want = [_][]const u8{ "Luke 1:28", "1 Corinthians 11:27", "Song of Solomon 4:7", "CCC 1385", "John 3:16" };
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w_, g| try std.testing.expectEqualStrings(w_, g);
}

test "the Psalms in both numberings, and the other names of books" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const want = [_]struct { []const u8, []const u8, u32, ?u32 }{
        .{ "Psalm 50 (Douay)", "Psalms", 51, null },
        .{ "Ps 50:9 DR", "Psalms", 51, 7 },
        .{ "Psalm 115:12 Vulgate", "Psalms", 116, 12 },
        .{ "Psalm 22 (LXX)", "Psalms", 23, null },
        .{ "Psalm 50 (51)", "Psalms", 51, null },
        .{ "Psalm 50", "Psalms", 50, null },
        .{ "3 Kingdoms 2:19", "1 Kings", 2, 19 },
        .{ "3 Kings 2:19 Douay", "1 Kings", 2, 19 },
        .{ "1 Kings 3:1 (Douay)", "1 Samuel", 3, 1 },
        .{ "1 Kings 3:1", "1 Kings", 3, 1 },
        .{ "Isaias 7:14", "Isaiah", 7, 14 },
    };
    for (want) |w_| {
        const got = (try parse(a, w_[0])).?.bible;
        try std.testing.expectEqualStrings(w_[1], got.book);
        try std.testing.expectEqual(w_[2], got.chapter);
        try std.testing.expectEqual(w_[3], got.verse);
    }
    try std.testing.expectEqualStrings("Psalms 51:7 (King James numbering; 50:9 in the Douay-Rheims, Vulgate and Orthodox)", try label(a, (try parse(a, "Ps 51:7")).?, ""));
    try std.testing.expectEqualStrings("Psalms 1", try label(a, (try parse(a, "Psalm 1")).?, ""));
    // Every psalm goes over and comes back to where it was, or to the psalm it is joined with.
    var n: u32 = 1;
    while (n <= 150) : (n += 1) {
        const back = fromGreek(toGreek(n, null).chapter, null).chapter;
        try std.testing.expect(back == n or (n == 10 and back == 9) or (n == 115 and back == 114));
    }
    const heads = try inText(a, "PSALM 50\nwords\nJOHN 1\nPSALM 116:12-3\n");
    try std.testing.expectEqualStrings("Psalm 50", heads[0]);
    try std.testing.expectEqualStrings("John 1", heads[1]);
    try std.testing.expectEqualStrings("Psalm 116:12", heads[2]);
}
