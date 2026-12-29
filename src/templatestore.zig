//! Templates people add themselves (docs/decisions/0131): files under `data_dir/templates`, `system` for everyone and
//! `users/NAME` for one person.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const projects = @import("projects.zig");

pub const max_bytes = 20 * 1024 * 1024;
pub const max_templates = 100;
const max_name = 120;

pub const Error = error{ OutOfMemory, BadName, Unsupported, TooLarge, TooMany, Io };

/// A plain file name: no folders, not hidden, no control characters or quotes.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name or name[0] == '.' or !std.unicode.utf8ValidateSlice(name)) return false;
    for (name) |c| if (c < 0x20 or c == 0x7f or c == '/' or c == '\\' or c == '"') return false;
    return true;
}

/// The names in `dir`, in order; none if it is not there.
pub fn list(arena: Allocator, io: Io, dir: []const u8) error{OutOfMemory}![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return names.items;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file or !validName(entry.name)) continue;
        if (names.items.len >= max_templates) break;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn before(_: void, a: []const u8, b: []const u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.before);
    return names.items;
}

/// Keeps `data` as `name` in `dir`, replacing one of the same name. It must be of a kind a project takes.
pub fn add(arena: Allocator, io: Io, dir: []const u8, name: []const u8, data: []const u8) Error!void {
    if (!validName(name)) return error.BadName;
    const kind = projects.fileKind(name) orelse return error.Unsupported;
    if (data.len > max_bytes) return error.TooLarge;
    if (!projects.fits(kind, data)) return error.Unsupported;
    const held = try list(arena, io, dir);
    for (held) |h| {
        if (std.mem.eql(u8, h, name)) break;
    } else if (held.len >= max_templates) return error.TooMany;
    Io.Dir.cwd().createDirPath(io, dir) catch return error.Io;
    const f = Io.Dir.cwd().createFile(io, try std.fs.path.join(arena, &.{ dir, name }), .{ .truncate = true, .permissions = Io.File.Permissions.fromMode(0o600) }) catch return error.Io;
    defer f.close(io);
    f.writePositionalAll(io, data, 0) catch return error.Io;
}

pub fn read(arena: Allocator, io: Io, dir: []const u8, name: []const u8) error{OutOfMemory}!?[]const u8 {
    if (!validName(name)) return null;
    return Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ dir, name }), arena, .limited(max_bytes + 1)) catch |e| {
        return if (e == error.OutOfMemory) error.OutOfMemory else null;
    };
}

pub fn remove(arena: Allocator, io: Io, dir: []const u8, name: []const u8) error{OutOfMemory}!void {
    if (!validName(name)) return;
    Io.Dir.cwd().deleteFile(io, try std.fs.path.join(arena, &.{ dir, name })) catch {};
}

test "a template is kept under its own name and nowhere else" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/t", .{tmp.sub_path});

    try std.testing.expectEqual(@as(usize, 0), (try list(a, io, dir)).len);
    try add(a, io, dir, "b.md", "words");
    try add(a, io, dir, "A.gabc", "name: x;\n%%\n(c4) a(f)\n");
    try std.testing.expectError(error.BadName, add(a, io, dir, "../up.md", "x"));
    try std.testing.expectError(error.BadName, add(a, io, dir, ".hidden.md", "x"));
    try std.testing.expectError(error.Unsupported, add(a, io, dir, "run.sh", "x"));
    try std.testing.expectError(error.Unsupported, add(a, io, dir, "fake.pdf", "x"));
    const names = try list(a, io, dir);
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("A.gabc", names[0]);
    try std.testing.expectEqualStrings("words", (try read(a, io, dir, "b.md")).?);
    try std.testing.expect(try read(a, io, dir, "../b.md") == null);
    try remove(a, io, dir, "b.md");
    try std.testing.expectEqual(@as(usize, 1), (try list(a, io, dir)).len);
}
