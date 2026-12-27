//! What a person lets the assistant keep in mind about them, and their chat preferences: one TOML file per account,
//! off until they turn it on. It shapes how answers are put and is never a source.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const toml = @import("toml");

pub const max_notes = 40;
pub const max_note_bytes = 300;
const max_file_bytes = 64 * 1024;

pub const Profile = struct {
    /// The notes are given to the model.
    enabled: bool = false,
    /// Fuller answers may draw diagrams.
    diagrams: bool = false,
    /// The answer mode a new chat starts in; empty for the account's.
    mode: []const u8 = "",
    notes: []const []const u8 = &.{},
};

/// The lines of `text` as notes: trimmed, empty and repeated ones dropped, long ones cut.
pub fn notesFrom(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var note = std.mem.trim(u8, line, " \t\r-*");
        var end = @min(note.len, max_note_bytes);
        while (end > 0 and end < note.len and (note[end] & 0xC0) == 0x80) end -= 1;
        note = note[0..end];
        if (note.len == 0 or !std.unicode.utf8ValidateSlice(note) or out.items.len >= max_notes) continue;
        for (out.items) |have| {
            if (std.ascii.eqlIgnoreCase(have, note)) break;
        } else try out.append(arena, note);
    }
    return out.items;
}

fn writeString(out: *std.ArrayList(u8), arena: Allocator, s: []const u8) Allocator.Error!void {
    try out.append(arena, '"');
    for (s) |c| switch (c) {
        '"', '\\' => try out.appendSlice(arena, &.{ '\\', c }),
        else => if (c < 0x20 or c == 0x7f) try out.print(arena, "\\u{x:0>4}", .{c}) else try out.append(arena, c),
    };
    try out.append(arena, '"');
}

pub fn format(arena: Allocator, p: Profile) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "# What the assistant keeps in mind about you. It is never used as a source.\n");
    try out.print(arena, "enabled = {}\ndiagrams = {}\nmode = ", .{ p.enabled, p.diagrams });
    try writeString(&out, arena, p.mode);
    try out.appendSlice(arena, "\nnotes = [\n");
    for (p.notes) |n| {
        try out.appendSlice(arena, "  ");
        try writeString(&out, arena, n);
        try out.appendSlice(arena, ",\n");
    }
    try out.appendSlice(arena, "]\n");
    return out.items;
}

/// A file that cannot be understood reads as the default, which is off.
pub fn parse(gpa: Allocator, arena: Allocator, text: []const u8) Allocator.Error!Profile {
    var diag: toml.Diagnostic = .{};
    var doc = toml.Document.parse(gpa, text, .{}, &diag) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .{};
    defer doc.deinit();
    var p: Profile = .{};
    if (doc.root.get("enabled")) |v| if (v == .boolean) {
        p.enabled = v.boolean;
    };
    if (doc.root.get("diagrams")) |v| if (v == .boolean) {
        p.diagrams = v.boolean;
    };
    if (doc.root.get("mode")) |v| if (v == .string) {
        p.mode = try arena.dupe(u8, v.string);
    };
    if (doc.root.get("notes")) |v| if (v == .array) {
        var joined: std.ArrayList(u8) = .empty;
        for (v.array.items.items) |item| if (item == .string) {
            const one = try arena.dupe(u8, item.string);
            std.mem.replaceScalar(u8, one, '\n', ' ');
            try joined.print(arena, "{s}\n", .{one});
        };
        p.notes = try notesFrom(arena, joined.items);
    };
    return p;
}

pub fn load(gpa: Allocator, io: Io, arena: Allocator, path: []const u8) Allocator.Error!Profile {
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_bytes)) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else .{};
    return parse(gpa, arena, text);
}

pub fn save(io: Io, arena: Allocator, path: []const u8, p: Profile) error{ Io, OutOfMemory }!void {
    const cwd = Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| cwd.createDirPath(io, dir) catch return error.Io;
    cwd.writeFile(io, .{ .sub_path = path, .data = try format(arena, p) }) catch return error.Io;
}

test "a profile survives being written and read, and a broken one is off" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const notes = try notesFrom(a, "- Prefers \"primary\" sources\n\nprefers \"primary\" sources\nWrites about canon law\n");
    try testing.expectEqual(@as(usize, 2), notes.len);
    const got = try parse(testing.allocator, a, try format(a, .{ .enabled = true, .mode = "balanced", .notes = notes }));
    try testing.expect(got.enabled);
    try testing.expectEqualStrings("balanced", got.mode);
    try testing.expectEqualStrings("Prefers \"primary\" sources", got.notes[0]);
    try testing.expect(!(try parse(testing.allocator, a, "enabled = tru")).enabled);
}
