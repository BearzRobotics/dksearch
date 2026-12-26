//! The state a question names ("in Michigan"), and whether a passage is about it, so that an answer draws on that
//! state's sources first (docs/decisions/0091). A question that names none draws on everything alike.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const State = struct {
    name: []const u8,
    /// Words that find its sources: the name, and how its law is cited.
    search: []const u8,
    /// How its law is cited, as written; case matters.
    cited: []const []const u8 = &.{},
};

const states = blk: {
    const plain = [_][]const u8{
        "Alabama",      "Alaska",         "Arizona",       "Arkansas",       "California",    "Colorado",     "Connecticut",  "Delaware",
        "Florida",      "Georgia",        "Hawaii",        "Idaho",          "Illinois",      "Indiana",      "Iowa",         "Kansas",
        "Kentucky",     "Louisiana",      "Maine",         "Maryland",       "Massachusetts", "Minnesota",    "Mississippi",  "Missouri",
        "Montana",      "Nebraska",       "Nevada",        "New Hampshire",  "New Jersey",    "New Mexico",   "New York",     "North Carolina",
        "North Dakota", "Ohio",           "Oklahoma",      "Oregon",         "Pennsylvania",  "Rhode Island", "South Carolina",
        "South Dakota", "Tennessee",      "Texas",         "Utah",           "Vermont",       "West Virginia",
        "Virginia",     "Washington",     "Wisconsin",     "Wyoming",
    };
    var all: [plain.len + 1]State = undefined;
    all[0] = .{ .name = "Michigan", .search = "michigan OR mich OR mcl OR mcr", .cited = &.{ "MCL ", "MCR ", "MRE ", "MCLA ", "Mich App", "Mich. App.", "Mich. Comp. Laws" } };
    for (plain, all[1..]) |name, *s| s.* = .{ .name = name, .search = "\"" ++ name ++ "\"" };
    break :blk all;
};

/// Where `word` stands as a whole word of `text`, ignoring case.
fn wordAt(text: []const u8, word: []const u8, from: usize) ?usize {
    var i = from;
    while (std.ascii.findIgnoreCasePos(text, i, word)) |at| : (i = at + 1) {
        const end = at + word.len;
        if ((at == 0 or !std.ascii.isAlphanumeric(text[at - 1])) and (end >= text.len or !std.ascii.isAlphanumeric(text[end]))) return at;
    }
    return null;
}

/// The one state `question` names or whose law it cites. Null when it names none, or more than one.
pub fn named(question: []const u8) ?State {
    var found: ?State = null;
    for (states) |s| {
        var hit = false;
        var from: usize = 0;
        while (wordAt(question, s.name, from)) |at| : (from = at + 1) {
            // "West Virginia" is not "Virginia".
            if (at >= 5 and std.mem.eql(u8, s.name, "Virginia") and std.ascii.eqlIgnoreCase(question[at - 5 .. at], "west ")) continue;
            hit = true;
        }
        for (s.cited) |mark| if (std.mem.indexOf(u8, question, mark) != null) {
            hit = true;
        };
        if (!hit) continue;
        if (found != null) return null;
        found = s;
    }
    return found;
}

/// Whether a passage is about `state`: its title, address or source says so, or its text does more than in passing.
pub fn about(state: State, title: []const u8, url: []const u8, source: []const u8, text: []const u8) bool {
    for ([_][]const u8{ title, url, source }) |label| {
        if (wordAt(label, state.name, 0) != null) return true;
        for (state.cited) |mark| if (std.mem.indexOf(u8, label, mark) != null) return true;
    }
    var mentions: usize = 0;
    var from: usize = 0;
    while (wordAt(text, state.name, from)) |at| : (from = at + 1) mentions += 1;
    for (state.cited) |mark| mentions += std.mem.count(u8, text, mark);
    return mentions >= 2;
}

test "a state is heard when named or its law cited, and passages are told apart" {
    try std.testing.expectEqualStrings("Michigan", named("can the police arrest me without a warrant in michigan?").?.name);
    try std.testing.expectEqualStrings("Michigan", named("what does MCR 2.116 allow").?.name);
    try std.testing.expectEqualStrings("West Virginia", named("deeds in West Virginia").?.name);
    try std.testing.expect(named("can the police arrest me without a warrant?") == null);
    try std.testing.expect(named("moving from Ohio to Michigan") == null);
    try std.testing.expect(named("the mainemast and the texasite") == null);
    const mi = named("in Michigan").?;
    try std.testing.expect(about(mi, "MCL 750.317", "", "statutes", ""));
    try std.testing.expect(about(mi, "Zurcher v. Herveat, 238 Mich. App. 267 (1999)", "", "cases", ""));
    try std.testing.expect(about(mi, "civilbb", "", "books", "Under MCR 2.603 a default may be set aside. See MCL 600.5856."));
    try std.testing.expect(!about(mi, "Trial Manual", "", "books", "A summary offense in Michigan or elsewhere is handled by a magistrate."));
}
