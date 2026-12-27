//! What the owner knows about their files, kept in a file of their own so that no import undoes it (ADR 0102). One
//! rule a line, `folder or file | key=value; key=value`, with paths as they are inside the source. Every rule that
//! holds for a document applies, and the longer path wins where two set the same key. `#` starts a comment.

const std = @import("std");
const Allocator = std.mem.Allocator;
const material = @import("material.zig");

pub const Labels = struct {
    title: ?[]const u8 = null,
    author: ?[]const u8 = null,
    year: ?u16 = null,
    language: ?[]const u8 = null,
    /// A slug, such as `catholic` or `us-michigan`.
    tradition: ?[]const u8 = null,
    /// `primary` or `secondary`.
    role: ?[]const u8 = null,
    material: ?[]const u8 = null,
    /// A person has checked these.
    checked: bool = false,
};

fn covers(rule: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, rule)) return false;
    return path.len == rule.len or path[rule.len] == '/' or path[rule.len] == '#';
}

/// The labels of the document at `path`. A line or value that cannot be understood is passed over.
pub fn lookup(arena: Allocator, text: []const u8, path: []const u8) Allocator.Error!Labels {
    const Rule = struct {
        at: []const u8,
        values: []const u8,
        fn shorter(_: void, a: @This(), b: @This()) bool {
            return a.at.len < b.at.len;
        }
    };
    var rules: std.ArrayList(Rule) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const bar = std.mem.indexOfScalar(u8, line, '|') orelse continue;
        const at = std.mem.trim(u8, line[0..bar], " \t/");
        if (at.len > 0 and covers(at, path)) try rules.append(arena, .{ .at = at, .values = line[bar + 1 ..] });
    }
    std.mem.sort(Rule, rules.items, {}, Rule.shorter);
    var out: Labels = .{};
    for (rules.items) |rule| {
        var parts = std.mem.splitScalar(u8, rule.values, ';');
        while (parts.next()) |part| {
            const p = std.mem.trim(u8, part, " \t");
            if (std.mem.eql(u8, p, "checked")) out.checked = true;
            const eq = std.mem.indexOfScalar(u8, p, '=') orelse continue;
            const key = std.mem.trim(u8, p[0..eq], " ");
            const v = std.mem.trim(u8, p[eq + 1 ..], " ");
            if (v.len == 0 or v.len > 300 or !std.unicode.utf8ValidateSlice(v)) continue;
            if (std.mem.eql(u8, key, "title")) out.title = v;
            if (std.mem.eql(u8, key, "author")) out.author = v;
            if (std.mem.eql(u8, key, "year")) out.year = std.fmt.parseInt(u16, v, 10) catch out.year;
            if (std.mem.eql(u8, key, "language") and v.len <= 35) out.language = v;
            if (std.mem.eql(u8, key, "tradition") and material.validSlug(v)) out.tradition = v;
            if (std.mem.eql(u8, key, "material") and material.validSlug(v)) out.material = v;
            if (std.mem.eql(u8, key, "role") and (std.mem.eql(u8, v, "primary") or std.mem.eql(u8, v, "secondary"))) out.role = v;
        }
    }
    return out;
}

/// Title, year and author of a file named `Title (1882 ...) Author.ext`; null for any other shape.
pub fn fromFileName(path: []const u8) ?struct { title: []const u8, year: u16, author: []const u8 } {
    const base = path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| i + 1 else 0..];
    const stem = base[0 .. std.mem.lastIndexOfScalar(u8, base, '.') orelse base.len];
    const open = std.mem.lastIndexOf(u8, stem, " (") orelse return null;
    const close = std.mem.indexOfScalarPos(u8, stem, open, ')') orelse return null;
    if (close < open + 6) return null;
    const year = std.fmt.parseInt(u16, stem[open + 2 .. open + 6], 10) catch return null;
    const title = std.mem.trim(u8, stem[0..open], " ");
    const author = std.mem.trim(u8, stem[close + 1 ..], " -");
    if (year < 1400 or year > 2100 or title.len == 0 or author.len == 0) return null;
    return .{ .title = title, .year = year, .author = author };
}

const testing = std.testing;

test "the longer path wins, and a file name of the known shape is read" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const text =
        \\# mine
        \\Fathers | tradition=catholic; role=primary
        \\Fathers/notes.pdf | role=secondary; author=A. Editor; checked
        \\Fathers/n | role=nonsense; tradition=Bad Slug
    ;
    const one = try lookup(a, text, "Fathers/notes.pdf#p4");
    try testing.expectEqualStrings("catholic", one.tradition.?);
    try testing.expectEqualStrings("secondary", one.role.?);
    try testing.expectEqualStrings("A. Editor", one.author.?);
    try testing.expect(one.checked);
    try testing.expect((try lookup(a, text, "Fathersx/a.pdf")).tradition == null);
    const f = fromFileName("Law/Townships (1882 2-Ed [1879]) Sanford M. Green.pdf").?;
    try testing.expectEqualStrings("Townships", f.title);
    try testing.expectEqual(@as(u16, 1882), f.year);
    try testing.expectEqualStrings("Sanford M. Green", f.author);
    try testing.expect(fromFileName("notes.txt") == null);
}
