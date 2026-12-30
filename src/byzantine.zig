//! The words of a Byzantine chant score as Neanes saves it (`.byzx`, JSON; `.byz` is that file in a zip): titles
//! and other text, and the lyrics with the syllables of a word joined (docs/decisions/0136).

const std = @import("std");
const Allocator = std.mem.Allocator;

fn string(object: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = object.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

/// "" for what is not a score.
pub fn words(arena: Allocator, data: []const u8) error{OutOfMemory}![]const u8 {
    const json = if (std.mem.startsWith(u8, data, "\xef\xbb\xbf")) data[3..] else data;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else "";
    if (root != .object) return "";
    const staff = root.object.get("staff") orelse return "";
    if (staff != .object) return "";
    const elements = staff.object.get("elements") orelse return "";
    if (elements != .array) return "";
    var out: std.ArrayList(u8) = .empty;
    var joined = false;
    var singing = false;
    for (elements.array.items) |e| {
        if (e != .object) continue;
        const what = string(e.object, "elementType");
        if (std.mem.eql(u8, what, "TextBox")) {
            const text = string(e.object, "content");
            if (text.len == 0) continue;
            if (out.items.len > 0) try out.append(arena, '\n');
            try out.appendSlice(arena, text);
            singing = false;
            continue;
        }
        const drop = std.mem.eql(u8, what, "DropCap");
        const text = if (drop) string(e.object, "content") else string(e.object, "lyrics");
        if (text.len == 0) continue;
        if (out.items.len > 0 and !joined) try out.append(arena, if (singing) ' ' else '\n');
        try out.appendSlice(arena, text);
        singing = true;
        const hyphen = e.object.get("isHyphen");
        joined = drop or (hyphen != null and hyphen.? == .bool and hyphen.?.bool);
    }
    return out.items;
}

test "a score's title and lyrics are read, and other JSON gives nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Hymn\nLord have mercy", try words(a,
        \\{"staff":{"elements":[{"elementType":"TextBox","content":"Hymn"},{"elementType":"DropCap","content":"L"},
        \\{"elementType":"Note","lyrics":"ord"},{"elementType":"Note","lyrics":"have"},{"elementType":"Note","lyrics":"mer","isHyphen":true},
        \\{"elementType":"Note"},{"elementType":"Note","lyrics":"cy"}]}}
    ));
    for ([_][]const u8{ "", "[1]", "{\"staff\":3}", "not json" }) |bad| try std.testing.expectEqualStrings("", try words(a, bad));
}
