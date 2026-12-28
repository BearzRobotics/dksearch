//! Editing a copy of a project's file in a program that runs elsewhere (docs/decisions/0122): the copy goes into a
//! folder the program shares, and is brought back as a new file. The original is never written.
//!
//! What is in the folder is not trusted: the program there may run anything. A name is made here, never taken from
//! it, and only a plain file is read back, never a link to one elsewhere.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// The name of the working copy of file `n` of the project `id`, which a person will see in the editor.
pub fn copyName(arena: Allocator, id: []const u8, n: u32, name: []const u8) Allocator.Error![]const u8 {
    var safe: std.ArrayList(u8) = .empty;
    for (name) |c| {
        if (safe.items.len == 80) break;
        try safe.append(arena, if (std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c >= 0x80) c else '_');
    }
    // The end is what says the kind, so a long name keeps it.
    if (name.len > 80) if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| if (name.len - dot <= 6) try safe.appendSlice(arena, name[dot..]);
    var hex: [8]u8 = @splat('0');
    for (id[0..@min(id.len, 8)], 0..) |c, i| hex[i] = if (std.ascii.isHex(c)) c else '0';
    return std.fmt.allocPrint(arena, "{s}-{d}-{s}", .{ hex, n, safe.items });
}

fn pathIn(arena: Allocator, folder: []const u8, name: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, folder, "/"), name });
}

/// Whether a working copy (or anything else by that name) is there.
pub fn exists(io: Io, arena: Allocator, folder: []const u8, name: []const u8) bool {
    const path = pathIn(arena, folder, name) catch return false;
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

/// Puts a copy there. Refuses to write over one already out, whose changes would be lost.
pub fn send(io: Io, arena: Allocator, folder: []const u8, name: []const u8, data: []const u8) !void {
    try Io.Dir.cwd().createDirPath(io, folder);
    const f = try Io.Dir.cwd().createFile(io, try pathIn(arena, folder, name), .{ .exclusive = true });
    defer f.close(io);
    try f.writePositionalAll(io, data, 0);
}

/// The working copy as it now is; null when it is not there, not a plain file, or larger than `max`.
pub fn receive(io: Io, arena: Allocator, folder: []const u8, name: []const u8, max: usize) error{OutOfMemory}!?[]const u8 {
    const path = try pathIn(arena, folder, name);
    const before = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return null;
    // Asked first, so that a pipe is never opened.
    if (before.kind != .file or before.size > max) return null;
    const f = Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false }) catch return null;
    defer f.close(io);
    const now = f.stat(io) catch return null;
    if (now.kind != .file or now.size > max) return null;
    const data = try arena.alloc(u8, @intCast(now.size));
    const got = f.readPositionalAll(io, data, 0) catch return null;
    return data[0..got];
}

pub fn discard(io: Io, arena: Allocator, folder: []const u8, name: []const u8) void {
    const path = pathIn(arena, folder, name) catch return;
    Io.Dir.cwd().deleteFile(io, path) catch {};
}

test "a copy goes out and comes back; a link or a second copy is refused" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/edit", .{tmp.sub_path});
    const name = try copyName(a, "abcdef0123456789", 2, "../My poster.svg");
    try std.testing.expectEqualStrings("abcdef01-2-.._My_poster.svg", name);
    try send(io, a, folder, name, "<svg/>");
    try std.testing.expect(exists(io, a, folder, name));
    try std.testing.expectError(error.PathAlreadyExists, send(io, a, folder, name, "x"));
    try std.testing.expectEqualStrings("<svg/>", (try receive(io, a, folder, name, 100)).?);
    try std.testing.expect((try receive(io, a, folder, name, 3)) == null);
    discard(io, a, folder, name);
    try std.testing.expect(!exists(io, a, folder, name));
    try tmp.dir.symLink(io, "/etc/hostname", "edit/link", .{});
    try std.testing.expect((try receive(io, a, folder, "link", 1000)) == null);
}
