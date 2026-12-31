//! Looking a word up in the dictionaries of the library (docs/decisions/0140): which word a question asks for, where in
//! a passage an entry for it begins, and how much of it to quote. Entries are quoted as they stand; no model writes them.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_term_bytes = 80;
/// The most of one entry that is quoted.
pub const max_entry_bytes = 700;

/// The word or phrase `question` asks about: "define estoppel", "what does estoppel mean?" and "estoppel" all give
/// "estoppel". Characters the query language would read become spaces. Null when nothing is left to look up.
pub fn term(arena: Allocator, question: []const u8) Allocator.Error!?[]const u8 {
    var t = std.mem.trim(u8, question, " \t\r\n?.!");
    for ([_][]const u8{ "what is the definition of ", "what is the meaning of ", "definition of ", "meaning of ", "define ", "what does ", "what is an ", "what is a ", "what is " }) |lead| {
        if (!std.ascii.startsWithIgnoreCase(t, lead)) continue;
        t = t[lead.len..];
        if (std.mem.eql(u8, lead, "what does ") and std.ascii.endsWithIgnoreCase(t, " mean")) t = t[0 .. t.len - " mean".len];
        break;
    }
    const out = try arena.dupe(u8, t);
    for (out) |*c| if (std.mem.indexOfScalar(u8, "():*~+\"\r\n\t", c.*) != null) {
        c.* = ' ';
    };
    const clean = std.mem.trim(u8, out, " -'");
    return if (clean.len == 0 or clean.len > max_term_bytes) null else clean;
}

/// The word or phrase whose meaning `question` asks for, or null when it asks something else: only a question put
/// as one of definition draws on the dictionaries.
pub fn asked(arena: Allocator, question: []const u8) Allocator.Error!?[]const u8 {
    const t = std.mem.trim(u8, question, " \t\r\n?.!");
    // The most words the thing asked about may be: fewer after the openings that also begin other questions.
    var most: usize = 0;
    for ([_][]const u8{ "define:", "define ", "definition of ", "meaning of " }) |lead| {
        if (std.ascii.findIgnoreCase(t, lead)) |at| if (at == 0 or t[at - 1] == ' ') {
            most = 5;
            break;
        };
    }
    var rest = t;
    if (most > 0) {
        for ([_][]const u8{ "define:", "define ", "definition of ", "meaning of " }) |lead| if (std.ascii.findIgnoreCase(t, lead)) |at| {
            rest = t[at + lead.len ..];
            break;
        };
    } else if (std.ascii.startsWithIgnoreCase(t, "what does ") and std.ascii.endsWithIgnoreCase(t, " mean")) {
        rest = t["what does ".len .. t.len - " mean".len];
        most = 4;
    } else for ([_][]const u8{ "what is a ", "what is an ", "what is " }) |lead| {
        if (!std.ascii.startsWithIgnoreCase(t, lead)) continue;
        rest = t[lead.len..];
        if (std.ascii.startsWithIgnoreCase(rest, "the ")) return null;
        most = 2;
        break;
    }
    if (most == 0) return null;
    // `estoppel in Michigan`, `consideration under the UCC`: where it is meant is not part of the word.
    for ([_][]const u8{ " in ", " under ", " according to ", " as used " }) |tail| {
        if (std.ascii.findIgnoreCase(rest, tail)) |at| rest = rest[0..at];
    }
    rest = std.mem.trim(u8, rest, " \t\"'");
    if (rest.len == 0 or std.mem.count(u8, rest, " ") >= most) return null;
    return term(arena, rest);
}

/// Where in `text` an entry headed by `word` begins: a line that starts with it. Dictionaries print headwords in capitals
/// and with syllable marks (ES-TOP'PEL), so case, hyphens, apostrophes and accent marks inside the word are ignored, as
/// is Markdown before it. Null when the passage only mentions the word.
pub fn headword(text: []const u8, word: []const u8) ?usize {
    var start: usize = 0;
    while (start < text.len) {
        const end = std.mem.findScalarPos(u8, text, start, '\n') orelse text.len;
        var i = start;
        while (i < end and std.mem.indexOfScalar(u8, " \t#*_>|-[]•", text[i]) != null) i += 1;
        if (startsWithWord(text[i..end], word)) return i;
        start = end + 1;
    }
    return null;
}

fn startsWithWord(line: []const u8, word: []const u8) bool {
    var i: usize = 0;
    for (word) |w| {
        while (i < line.len and std.ascii.toLower(line[i]) != std.ascii.toLower(w)) {
            // Only between letters of the word, and only the marks of a printed headword.
            if (i == 0) return false;
            if (std.mem.startsWith(u8, line[i..], "·")) {
                i += "·".len;
            } else if (std.mem.indexOfScalar(u8, "-'`*.\"", line[i]) != null) {
                i += 1;
            } else return false;
        }
        if (i >= line.len) return false;
        i += 1;
    }
    return i >= line.len or !std.ascii.isAlphabetic(line[i]);
}

/// The entry that begins at `at`: up to the next blank line when there is a fair amount before it, and never more
/// than `max_entry_bytes`, ending on a whole character.
pub fn entry(text: []const u8, at: usize) []const u8 {
    const rest = text[at..];
    var cut = @min(rest.len, max_entry_bytes);
    if (std.mem.findPos(u8, rest, @min(rest.len, 160), "\n\n")) |blank| cut = @min(cut, blank);
    while (cut > 0 and cut < rest.len and (rest[cut] & 0xC0) == 0x80) cut -= 1;
    return std.mem.trim(u8, rest[0..cut], " \t\r\n");
}

test "the word a question asks for" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("estoppel", (try term(a, "Define estoppel.")).?);
    try std.testing.expectEqualStrings("usury", (try term(a, "What does usury mean?")).?);
    try std.testing.expectEqualStrings("res judicata", (try term(a, "res judicata")).?);
    try std.testing.expectEqualStrings("title x", (try term(a, "title:x")).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try term(a, " ?! "));
}

test "an entry is a line headed by the word, however it is printed" {
    const text = "plead, v. to argue.\n\n**ES-TOP'PEL**, n. (Law) a bar to denying what one said before.\n\nestovers, n. wood.";
    const at = headword(text, "estoppel").?;
    try std.testing.expectStringStartsWith(text[at..], "ES-TOP'PEL");
    try std.testing.expectEqual(@as(?usize, null), headword("a plea in estoppel was entered", "estoppel"));
    try std.testing.expectEqual(@as(?usize, null), headword("estoppels, plural", "estoppel"));
    try std.testing.expect(std.mem.endsWith(u8, entry(text, at), "estovers, n. wood."));
}

test "a long entry is cut on a whole character" {
    var long: [1205]u8 = undefined;
    @memcpy(long[0..5], "word ");
    for (0..600) |i| @memcpy(long[5 + 2 * i ..][0..2], "é");
    const got = entry(&long, 0);
    try std.testing.expect(got.len <= max_entry_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(got));
}

test "only a question of meaning names a word for the dictionaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{ .{ "Define estoppel.", "estoppel" }, .{ "define: res judicata", "res judicata" }, .{ "What is the definition of estoppel in Michigan?", "estoppel" }, .{ "what does laches mean?", "laches" }, .{ "What is a tort?", "tort" }, .{ "Can you give me the meaning of consideration", "consideration" } }) |c| {
        try std.testing.expectEqualStrings(c[1], (try asked(a, c[0])).?);
    }
    for ([_][]const u8{ "What is the statute of limitations for battery?", "What is required to prove fraud?", "Who may sue?", "what does the court do when a party defaults" }) |q| try std.testing.expect(try asked(a, q) == null);
}
