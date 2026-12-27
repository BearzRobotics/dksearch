//! What kind of writing a document is (a statute, a council's decree, a commentary), so that a reader and the chat
//! can tell what stands behind a passage. It is set by the source's configuration or by a connector that knows, never
//! guessed, and is kept as the tag `material-<slug>`. It says what a thing is, not how much weight a statement in it
//! carries.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const prefix = "material-";

pub const Known = struct { slug: []const u8, label: []const u8 };

/// The kinds that have a name of their own. Any other slug may be used, and is shown as written.
pub const known = [_]Known{
    .{ .slug = "constitution", .label = "Constitution" },
    .{ .slug = "statute", .label = "Statute" },
    .{ .slug = "session-law", .label = "Session law" },
    .{ .slug = "regulation", .label = "Regulation" },
    .{ .slug = "court-rule", .label = "Court rule" },
    .{ .slug = "case-law", .label = "Court decision" },
    .{ .slug = "scripture", .label = "Scripture" },
    .{ .slug = "tradition", .label = "Sacred Tradition" },
    .{ .slug = "council", .label = "Conciliar teaching" },
    .{ .slug = "papal", .label = "Papal magisterium" },
    .{ .slug = "catechism", .label = "Official catechism" },
    .{ .slug = "canon-law", .label = "Canon law" },
    .{ .slug = "liturgy", .label = "Liturgy" },
    .{ .slug = "church-father", .label = "Patristic writing" },
    .{ .slug = "theology", .label = "Theologian's work" },
    .{ .slug = "primary", .label = "Primary source" },
    .{ .slug = "commentary", .label = "Commentary" },
    .{ .slug = "editorial", .label = "Introduction or editor's note" },
    .{ .slug = "reference", .label = "Reference work" },
    .{ .slug = "textbook", .label = "Textbook" },
    .{ .slug = "history", .label = "History" },
    .{ .slug = "news", .label = "News" },
    .{ .slug = "fiction", .label = "Fiction" },
};

pub fn label(slug: []const u8) []const u8 {
    for (known) |k| if (std.mem.eql(u8, k.slug, slug)) return k.label;
    return slug;
}

/// The label of the document with these tags; null if it has none.
pub fn fromTags(tags: []const []const u8) ?[]const u8 {
    for (tags) |t| if (std.mem.startsWith(u8, t, prefix)) return label(t[prefix.len..]);
    return null;
}

pub fn validSlug(slug: []const u8) bool {
    if (slug.len == 0 or slug.len > 32) return false;
    for (slug) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-') return false;
    return true;
}

/// Whether `rules` (`folder=slug; folder/inner=slug`) is well formed.
pub fn validRules(rules: []const u8) bool {
    var it = std.mem.splitScalar(u8, rules, ';');
    while (it.next()) |raw| {
        const rule = std.mem.trim(u8, raw, " \t\r\n");
        if (rule.len == 0) continue;
        const eq = std.mem.lastIndexOfScalar(u8, rule, '=') orelse return false;
        if (std.mem.trim(u8, rule[0..eq], " /").len == 0 or !validSlug(std.mem.trim(u8, rule[eq + 1 ..], " "))) return false;
    }
    return true;
}

/// The slug the rules give a document at `path`: the rule whose folder stands in the path as whole names, the longest
/// if several do.
pub fn byFolder(rules: []const u8, path: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_len: usize = 0;
    var it = std.mem.splitScalar(u8, rules, ';');
    while (it.next()) |raw| {
        const rule = std.mem.trim(u8, raw, " \t\r\n");
        const eq = std.mem.lastIndexOfScalar(u8, rule, '=') orelse continue;
        const folder = std.mem.trim(u8, rule[0..eq], " /");
        if (folder.len <= best_len) continue;
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, path, from, folder)) |at| : (from = at + 1) {
            const end = at + folder.len;
            if ((at == 0 or path[at - 1] == '/') and end < path.len and path[end] == '/') {
                best = std.mem.trim(u8, rule[eq + 1 ..], " ");
                best_len = folder.len;
                break;
            }
        }
    }
    return best;
}

test "a folder's rule labels what is in it, the deeper folder winning" {
    const rules = "01_Church_Fathers=church-father; 04_Roman_Catholic=theology; 04_Roman_Catholic/01_Catechisms=catechism";
    try std.testing.expect(validRules(rules));
    try std.testing.expectEqualStrings("church-father", byFolder(rules, "x/01_Church_Fathers/Augustine/a.pdf").?);
    try std.testing.expectEqualStrings("catechism", byFolder(rules, "04_Roman_Catholic/01_Catechisms/trent.pdf").?);
    try std.testing.expectEqualStrings("theology", byFolder(rules, "04_Roman_Catholic/02_Thomism/summa.pdf").?);
    try std.testing.expect(byFolder(rules, "My 01_Church_Fathers notes/a.pdf") == null);
    try std.testing.expect(!validRules("folder"));
    try std.testing.expect(!validRules("folder=Not A Slug"));
    try std.testing.expectEqualStrings("Patristic writing", fromTags(&.{ "law", "material-church-father" }).?);
}
