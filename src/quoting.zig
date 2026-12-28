//! The exact words of a passage in a stored document, and its citation (docs/decisions/0119). What the document does
//! not say about itself (its author, its page) is reported as unknown, never guessed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const cited = @import("cited.zig");

pub const Quote = struct { text: []const u8, at: usize, page: ?usize };

fn space(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\r' or c == '\t' or c == '\x0c';
}

/// Whether `phrase` begins at `i`, any run of spacing matching any other; where it ends.
fn matchAt(text: []const u8, i: usize, phrase: []const u8) ?usize {
    var t = i;
    var p: usize = 0;
    while (p < phrase.len) {
        if (space(phrase[p])) {
            while (p < phrase.len and space(phrase[p])) p += 1;
            if (t >= text.len or !space(text[t])) return null;
            while (t < text.len and space(text[t])) t += 1;
        } else {
            if (t >= text.len or std.ascii.toLower(text[t]) != std.ascii.toLower(phrase[p])) return null;
            t += 1;
            p += 1;
        }
    }
    return t;
}

fn sentenceEnd(text: []const u8, i: usize) bool {
    const c = text[i];
    if (c == '\n') return i + 1 < text.len and text[i + 1] == '\n';
    if (c != '.' and c != '?' and c != '!') return false;
    var j = i + 1;
    while (j < text.len and (text[j] == '"' or text[j] == '\'' or text[j] == ')')) j += 1;
    return j >= text.len or space(text[j]);
}

/// The whole sentences of `text` around the first place it holds `phrase`, on one line.
pub fn around(arena: Allocator, text: []const u8, phrase: []const u8) Allocator.Error!?Quote {
    const wanted = std.mem.trim(u8, phrase, " \t\r\n\"");
    if (wanted.len < 3) return null;
    var i: usize = 0;
    const end = while (i < text.len) : (i += 1) {
        if (matchAt(text, i, wanted)) |e| break e;
    } else return null;
    var from = i;
    while (from > 0 and i - from < 600 and !sentenceEnd(text, from - 1)) from -= 1;
    var to = end;
    while (to < text.len and to - end < 600 and !sentenceEnd(text, to - 1)) to += 1;
    while (from < to and (space(text[from]) or text[from] == '"')) from += 1;
    var out: std.ArrayList(u8) = .empty;
    var gap = false;
    for (text[from..to]) |c| {
        if (space(c)) {
            gap = true;
            continue;
        }
        if (gap and out.items.len > 0) try out.append(arena, ' ');
        gap = false;
        try out.append(arena, c);
    }
    // A cut inside a character at either limit is trimmed off.
    var s: []const u8 = out.items;
    while (s.len > 0 and (s[0] & 0xC0) == 0x80) s = s[1..];
    while (s.len > 0 and !std.unicode.utf8ValidateSlice(s)) s = s[0 .. s.len - 1];
    return .{ .text = s, .at = i, .page = cited.pageAt(text, i) };
}

pub const Style = enum { chicago, mla, indigo };

pub const Work = struct { title: []const u8, author: ?[]const u8 = null, year: ?i32 = null };

/// A note-style citation from what is known.
pub fn citation(arena: Allocator, style: Style, w: Work, page: ?usize) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const author = if (w.author) |a| std.mem.trim(u8, a, " .,") else "";
    switch (style) {
        .chicago => {
            if (author.len > 0) try out.print(arena, "{s}, ", .{author});
            try out.print(arena, "*{s}*", .{w.title});
            if (w.year) |y| try out.print(arena, " ({d})", .{y});
            if (page) |p| try out.print(arena, ", {d}", .{p});
        },
        .mla => {
            if (author.len > 0) try out.print(arena, "{s}. ", .{author});
            try out.print(arena, "*{s}*", .{w.title});
            if (w.year) |y| try out.print(arena, ", {d}", .{y});
            if (page) |p| try out.print(arena, ", p. {d}", .{p});
        },
        .indigo => {
            if (author.len > 0) try out.print(arena, "{s}, ", .{author});
            try out.print(arena, "*{s}*", .{w.title});
            if (page) |p| try out.print(arena, " {d}", .{p});
            if (w.year) |y| try out.print(arena, " ({d})", .{y});
        },
    }
    try out.append(arena, '.');
    return out.items;
}

test "the sentences around a phrase, with the page, and a citation from what is known" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "Page one.\x0cFirst. Liberty is\nnot  license. It asks more. Last.";
    const q = (try around(a, text, "is not LICENSE")).?;
    try std.testing.expectEqualStrings("Liberty is not license.", q.text);
    try std.testing.expectEqual(@as(?usize, 2), q.page);
    try std.testing.expect(try around(a, text, "absent words") == null);
    try std.testing.expectEqualStrings("A. Writer, *On Liberty* (1859), 2.", try citation(a, .chicago, .{ .title = "On Liberty", .author = "A. Writer", .year = 1859 }, q.page));
    try std.testing.expectEqualStrings("*On Liberty*.", try citation(a, .mla, .{ .title = "On Liberty" }, null));
}
