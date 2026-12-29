//! Titles that are only a file's name, made readable where they are shown (docs/decisions/0127). Nothing stored is
//! changed: a title is tidied as it is read from the index.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The ending of a picture's title, ` (picture 3)`, or "".
fn pictureEnding(title: []const u8) []const u8 {
    if (!std.mem.endsWith(u8, title, ")")) return "";
    const at = std.mem.lastIndexOf(u8, title, " (picture ") orelse return "";
    const number = title[at + " (picture ".len .. title.len - 1];
    if (number.len == 0) return "";
    for (number) |c| if (!std.ascii.isDigit(c)) return "";
    return title[at..];
}

/// Whether `name` is the name of the file at `url`, with or without its last extension.
fn isFileName(url: []const u8, name: []const u8) bool {
    if (!std.mem.startsWith(u8, url, "file://")) return false;
    var path = url[0 .. std.mem.indexOfScalar(u8, url, '#') orelse url.len];
    path = path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| slash + 1 else 0..];
    var at: usize = 0;
    var i: usize = 0;
    // The address is percent-encoded and the title is not.
    while (i < path.len and at < name.len) : (at += 1) {
        var byte = path[i];
        if (byte == '%' and i + 2 < path.len) {
            if (std.fmt.parseInt(u8, path[i + 1 .. i + 3], 16)) |decoded| {
                byte = decoded;
                i += 2;
            } else |_| {}
        }
        i += 1;
        if (byte != name[at]) return false;
    }
    const rest = path[i..];
    return at == name.len and (rest.len == 0 or (rest[0] == '.' and std.mem.indexOfScalar(u8, rest[1..], '.') == null));
}

/// `title` of the document at `url`, readable. A title that is not the file's name is left as it is. The words a
/// person put in square brackets stay; empty brackets go.
pub fn tidy(arena: Allocator, title: []const u8, url: []const u8) Allocator.Error![]const u8 {
    const ending = pictureEnding(title);
    const name = title[0 .. title.len - ending.len];
    if (!isFileName(url, name)) return title;
    var rest = name;
    while (true) {
        rest = std.mem.trimStart(u8, rest, " _~-.,;:!#");
        if (!std.mem.startsWith(u8, rest, "[]")) break;
        rest = rest[2..];
    }
    for ([_][]const u8{ ".pdf", ".epub", ".docx", ".doc", ".txt" }) |extension| {
        if (std.ascii.endsWithIgnoreCase(rest, extension)) rest = rest[0 .. rest.len - extension.len];
    }
    // A name written with hyphens for spaces: small letters only, so that codes and identifiers are left.
    var hyphens: usize = 0;
    const slug = for (rest) |c| {
        if (c == '-') hyphens += 1 else if (!std.ascii.isLower(c)) break false;
    } else hyphens > 1;
    var out: std.ArrayList(u8) = .empty;
    for (rest, 0..) |c, i| {
        // A file name cannot hold a colon, and `_ ` is what is usually left of one.
        if (c == '_' and i + 1 < rest.len and rest[i + 1] == ' ' and out.items.len > 0 and out.items[out.items.len - 1] != ' ') {
            try out.append(arena, ':');
            continue;
        }
        const next: u8 = if (c == '_' or (slug and c == '-')) ' ' else c;
        if (next == ' ' and (out.items.len == 0 or out.items[out.items.len - 1] == ' ')) continue;
        try out.append(arena, next);
    }
    const clean = std.mem.trimEnd(u8, out.items, " ");
    if (clean.len == 0) return title;
    return if (ending.len > 0) try std.mem.concat(arena, u8, &.{ clean, ending }) else clean;
}

/// A title as a citation names the work: without a picture's number, or the filing labels in square brackets before it.
pub fn forCitation(title: []const u8) []const u8 {
    var rest = title[0 .. title.len - pictureEnding(title).len];
    while (std.mem.startsWith(u8, rest, "[")) {
        const close = std.mem.indexOfScalar(u8, rest, ']') orelse break;
        rest = std.mem.trimStart(u8, rest[close + 1 ..], " _");
    }
    return if (rest.len > 0) rest else title;
}

test "a title that is a file's name is made readable, and no other is touched" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][3][]const u8{
        .{ "[]  Ash v. Elm, 1 U.S. 1 (1900)", "file:///m/%5B%5D%20%20Ash%20v.%20Elm%2C%201%20U.S.%201%20%281900%29.md", "Ash v. Elm, 1 U.S. 1 (1900)" },
        .{ "[at will] Oak v. Fir", "file:///m/%5Bat%20will%5D%20Oak%20v.%20Fir.md", "[at will] Oak v. Fir" },
        .{ "Lanterns_  A Study__of Roads (picture 12)", "file:///m/Lanterns_%20%20A%20Study__of%20Roads.md#image=11", "Lanterns: A Study of Roads (picture 12)" },
        .{ "old_roads_1904", "file:///m/old_roads_1904.md", "old roads 1904" },
        .{ "lantern-gate-plans.pdf", "file:///m/lantern-gate-plans.pdf.md", "lantern gate plans" },
        .{ "ab-12-cd-3", "file:///m/ab-12-cd-3.txt", "ab-12-cd-3" },
        // Not the file's name, and not a file at all.
        .{ "What is __init__?", "file:///m/q1.md", "What is __init__?" },
        .{ "a_b", "https://example.org/a_b", "a_b" },
        .{ "___", "file:///m/___.md", "___" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[2], try tidy(a, c[0], c[1]));
    try std.testing.expectEqualStrings("Oak v. Fir", forCitation("[at will] Oak v. Fir (picture 3)"));
    try std.testing.expectEqualStrings("Roads [2nd ed.]", forCitation("[] [10] Roads [2nd ed.]"));
    try std.testing.expectEqualStrings("[untitled]", forCitation("[untitled]"));
}
