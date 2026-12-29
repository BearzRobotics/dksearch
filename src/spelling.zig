//! Spelling suggestions from the operator's own word list (`search.spelling_file`, one word a line). A word not in the
//! list is offered the listed words one edit away: a letter left out, added, changed, or two letters swapped. Words
//! near the top of the file are offered first, so a list should start with the everyday ones.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Words shorter than this, or longer than `max_letters`, are never questioned.
const min_letters = 3;
const max_letters = 30;
/// The most words of one question that are answered, and the most suggestions for each.
pub const max_wrong = 8;
pub const max_suggestions = 3;

pub const Dictionary = struct {
    /// Lower-cased (ASCII) word to its line in the file. The keys point into `gpa` memory owned by `arena`.
    words: std.StringHashMapUnmanaged(u32) = .empty,
    arena: std.heap.ArenaAllocator,

    pub fn load(gpa: Allocator, text: []const u8) error{OutOfMemory}!Dictionary {
        var d: Dictionary = .{ .arena = .init(gpa) };
        errdefer d.deinit();
        const a = d.arena.allocator();
        var lines = std.mem.splitScalar(u8, text, '\n');
        var n: u32 = 0;
        while (lines.next()) |raw| : (n +|= 1) {
            const word = std.mem.trim(u8, raw, " \t\r");
            if (word.len == 0 or word[0] == '#' or word.len > max_letters * 4 or !std.unicode.utf8ValidateSlice(word)) continue;
            const entry = try d.words.getOrPut(a, try std.ascii.allocLowerString(a, word));
            if (!entry.found_existing) entry.value_ptr.* = n;
        }
        return d;
    }

    pub fn deinit(d: *Dictionary) void {
        d.arena.deinit();
    }

    pub fn known(d: *const Dictionary, word: []const u8) bool {
        return d.words.contains(word);
    }
};

pub const Wrong = struct { word: []const u8, suggestions: []const []const u8 };

/// The words of `text` that are not listed and have a listed word one edit away. Field filters (`site:`), addresses,
/// words with digits and words with nothing near them are passed over.
pub fn check(arena: Allocator, d: *const Dictionary, text: []const u8) error{OutOfMemory}![]const Wrong {
    var out: std.ArrayList(Wrong) = .empty;
    var chunks = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (chunks.next()) |chunk| {
        if (std.mem.indexOfAny(u8, chunk, ":/\\@=_0123456789") != null) continue;
        var parts = std.mem.tokenizeAny(u8, chunk, ".,;!?()[]{}\"+-*~^|<>#$%&");
        while (parts.next()) |part| {
            if (out.items.len >= max_wrong) return out.items;
            var word = std.mem.trim(u8, part, "'");
            if (std.mem.endsWith(u8, word, "'s")) word = word[0 .. word.len - 2];
            const count = std.unicode.utf8CountCodepoints(word) catch continue;
            if (count < min_letters or count > max_letters) continue;
            const lower = try std.ascii.allocLowerString(arena, word);
            if (d.known(lower)) continue;
            for (out.items) |w| {
                if (std.ascii.eqlIgnoreCase(w.word, word)) break;
            } else {
                const found = try suggest(arena, d, lower);
                if (found.len > 0) try out.append(arena, .{ .word = word, .suggestions = found });
            }
        }
    }
    return out.items;
}

const Candidate = struct {
    word: []const u8,
    swapped: bool,
    line: u32,

    fn before(_: void, a: Candidate, b: Candidate) bool {
        if (a.swapped != b.swapped) return a.swapped;
        return a.line < b.line;
    }
};

/// The letters tried in place of or beside those of `first`'s script.
fn alphabet(first: u21) []const u21 {
    const latin = comptime letters("abcdefghijklmnopqrstuvwxyz");
    const greek = comptime letters("αβγδεζηθικλμνξοπρσςτυφχψωάέήίόύώ");
    const hebrew = comptime letters("אבגדהוזחטיכךלמםנןסעפףצץקרשת");
    return switch (first) {
        0x0370...0x03ff, 0x1f00...0x1fff => greek,
        0x0590...0x05ff => hebrew,
        else => latin,
    };
}

fn letters(comptime s: []const u8) []const u21 {
    @setEvalBranchQuota(10_000);
    var out: []const u21 = &.{};
    var it = std.unicode.Utf8View.initComptime(s).iterator();
    while (it.nextCodepoint()) |c| out = out ++ [_]u21{c};
    return out;
}

fn suggest(arena: Allocator, d: *const Dictionary, word: []const u8) error{OutOfMemory}![]const []const u8 {
    var buf: [max_letters + 1]u21 = undefined;
    var len: usize = 0;
    var it = (std.unicode.Utf8View.init(word) catch return &.{}).iterator();
    while (it.nextCodepoint()) |c| : (len += 1) buf[len] = c;
    const w = buf[0..len];
    const abc = alphabet(w[0]);

    var found: std.ArrayList(Candidate) = .empty;
    var trial: [max_letters + 1]u21 = undefined;
    for (0..len + 1) |i| {
        // A letter added before position i.
        @memcpy(trial[0..i], w[0..i]);
        @memcpy(trial[i + 1 .. len + 1], w[i..]);
        for (abc) |c| {
            trial[i] = c;
            try consider(arena, d, &found, trial[0 .. len + 1], false);
        }
        if (i == len) break;
        // Left out.
        @memcpy(trial[i .. len - 1], w[i + 1 ..]);
        try consider(arena, d, &found, trial[0 .. len - 1], false);
        // Changed.
        @memcpy(trial[0..len], w);
        for (abc) |c| {
            if (c == w[i]) continue;
            trial[i] = c;
            try consider(arena, d, &found, trial[0..len], false);
        }
        // Swapped with the next.
        if (i + 1 < len and w[i] != w[i + 1]) {
            @memcpy(trial[0..len], w);
            trial[i] = w[i + 1];
            trial[i + 1] = w[i];
            try consider(arena, d, &found, trial[0..len], true);
        }
    }
    std.mem.sort(Candidate, found.items, {}, Candidate.before);
    const out = try arena.alloc([]const u8, @min(found.items.len, max_suggestions));
    for (out, 0..) |*s, i| s.* = found.items[i].word;
    return out;
}

fn consider(arena: Allocator, d: *const Dictionary, found: *std.ArrayList(Candidate), points: []const u21, swapped: bool) error{OutOfMemory}!void {
    var bytes: [(max_letters + 1) * 4]u8 = undefined;
    var n: usize = 0;
    for (points) |c| n += std.unicode.utf8Encode(c, bytes[n..]) catch return;
    const entry = d.words.getEntry(bytes[0..n]) orelse return;
    for (found.items) |c| if (std.mem.eql(u8, c.word, entry.key_ptr.*)) return;
    try found.append(arena, .{ .word = entry.key_ptr.*, .swapped = swapped, .line = entry.value_ptr.* });
}

test "a word one edit from a listed word is offered it, and other words are left alone" {
    var d = try Dictionary.load(std.testing.allocator, "the\nreceive\nlantern\n# a comment\nTheotokos\nten\nλόγος\nשלום\n");
    defer d.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const wrong = try check(a, &d, "Teh lantrn's recieve theotokos site:exmaple.org x9 zzzzzz λόγοσ שלוםם teh");
    try std.testing.expectEqual(@as(usize, 5), wrong.len);
    try std.testing.expectEqualStrings("Teh", wrong[0].word);
    // The swapped letters come before the changed one.
    try std.testing.expectEqualStrings("the", wrong[0].suggestions[0]);
    try std.testing.expectEqualStrings("ten", wrong[0].suggestions[1]);
    try std.testing.expectEqualStrings("lantern", wrong[1].suggestions[0]);
    try std.testing.expectEqualStrings("receive", wrong[2].suggestions[0]);
    try std.testing.expectEqualStrings("λόγος", wrong[3].suggestions[0]);
    try std.testing.expectEqualStrings("שלום", wrong[4].suggestions[0]);
}
