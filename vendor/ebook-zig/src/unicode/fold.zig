// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Canonical normalization (NFD, UAX #15) and canonical caseless matching
//! (Unicode §3.13, D145), as EPUB 3.3 §4.2.3 requires for telling whether two
//! file names collide.

const std = @import("std");
const mem = std.mem;

const tables = @import("tables.zig");

const List = std.ArrayList(u21);

fn combiningClass(c: u21) u8 {
    var low: usize = 0;
    var high: usize = tables.classes.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        const r = tables.classes[mid];
        if (c < r.first) high = mid else if (c > r.last) low = mid + 1 else return r.class;
    }
    return 0;
}

fn find(comptime T: type, table: []const T, c: u21) ?T {
    var low: usize = 0;
    var high: usize = table.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (c < table[mid].code) high = mid else if (c > table[mid].code) low = mid + 1 else return table[mid];
    }
    return null;
}

fn decompose(a: mem.Allocator, out: *List, c: u21) mem.Allocator.Error!void {
    // Hangul syllables decompose by arithmetic (§3.12).
    if (c >= 0xAC00 and c <= 0xD7A3) {
        const s = c - 0xAC00;
        try out.append(a, 0x1100 + s / 588);
        try out.append(a, 0x1161 + (s % 588) / 28);
        if (s % 28 != 0) try out.append(a, 0x11A7 + s % 28);
        return;
    }
    if (find(tables.Decomposition, &tables.decompositions, c)) |d| {
        // The data has no cycles, and chains are a few steps long.
        try decompose(a, out, d.first);
        if (d.second != 0) try decompose(a, out, d.second);
        return;
    }
    try out.append(a, c);
}

/// NFD of `text`.
pub fn nfd(a: mem.Allocator, text: []const u21) mem.Allocator.Error![]u21 {
    var out: List = .empty;
    errdefer out.deinit(a);
    for (text) |c| try decompose(a, &out, c);
    // Canonical ordering: each run of combining marks is sorted by class,
    // keeping the order of equal classes.
    var i: usize = 0;
    while (i < out.items.len) {
        if (combiningClass(out.items[i]) == 0) {
            i += 1;
            continue;
        }
        var end = i + 1;
        while (end < out.items.len and combiningClass(out.items[end]) != 0) end += 1;
        std.sort.block(u21, out.items[i..end], {}, struct {
            fn less(_: void, x: u21, y: u21) bool {
                return combiningClass(x) < combiningClass(y);
            }
        }.less);
        i = end;
    }
    return out.toOwnedSlice(a);
}

fn caseFold(a: mem.Allocator, text: []const u21) mem.Allocator.Error![]u21 {
    var out: List = .empty;
    errdefer out.deinit(a);
    for (text) |c| {
        if (find(tables.Fold, &tables.folds, c)) |f| {
            for (f.to) |t| if (t != 0) try out.append(a, t);
        } else try out.append(a, c);
    }
    return out.toOwnedSlice(a);
}

/// NFD of UTF-8 `text`; invalid UTF-8 is returned unchanged. The caller frees.
pub fn nfdUtf8(gpa: mem.Allocator, text: []const u8) mem.Allocator.Error![]u8 {
    // ASCII is already in the form.
    for (text) |c| {
        if (c >= 0x80) break;
    } else return gpa.dupe(u8, text);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var points: List = .empty;
    var view = std.unicode.Utf8View.init(text) catch return gpa.dupe(u8, text);
    var it = view.iterator();
    while (it.nextCodepoint()) |c| try points.append(a, c);
    return encode(gpa, try nfd(a, points.items));
}

fn encode(gpa: mem.Allocator, points: []const u21) mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (points) |c| {
        var utf8: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(c, &utf8) catch continue;
        try out.appendSlice(gpa, utf8[0..n]);
    }
    return out.toOwnedSlice(gpa);
}

/// A key equal for two names that differ only in case or normalization:
/// NFD(toCasefold(NFD(name))), as UTF-8. Invalid UTF-8 is returned unchanged.
/// The caller frees it.
pub fn key(gpa: mem.Allocator, name: []const u8) mem.Allocator.Error![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var points: List = .empty;
    var view = std.unicode.Utf8View.init(name) catch return gpa.dupe(u8, name);
    var it = view.iterator();
    while (it.nextCodepoint()) |c| try points.append(a, c);
    return encode(gpa, try nfd(a, try caseFold(a, try nfd(a, points.items))));
}

const testing = std.testing;

fn expectSame(x: []const u8, y: []const u8) !void {
    const a = try key(testing.allocator, x);
    defer testing.allocator.free(a);
    const b = try key(testing.allocator, y);
    defer testing.allocator.free(b);
    try testing.expectEqualStrings(a, b);
}

test "case and normalization" {
    try expectSame("Caf\u{e9}.xhtml", "cafe\u{301}.XHTML"); // precomposed, decomposed
    try expectSame("stra\u{df}e", "STRASSE"); // full folding
    try expectSame("\u{AC01}", "\u{1100}\u{1161}\u{11A8}"); // Hangul
    try expectSame("a\u{323}\u{302}", "a\u{302}\u{323}"); // mark order
    try expectSame("\u{212B}", "\u{e5}"); // singleton: angstrom sign
    const a = try key(testing.allocator, "a.html");
    defer testing.allocator.free(a);
    const b = try key(testing.allocator, "a.htm");
    defer testing.allocator.free(b);
    try testing.expect(!mem.eql(u8, a, b));
    const bad = try key(testing.allocator, "\xff");
    defer testing.allocator.free(bad);
    try testing.expectEqualStrings("\xff", bad);
}
