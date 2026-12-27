//! The owner's saved conversations (docs/decisions/0093): one JSON file each in `data_dir/chats/`, readable by the server's
//! user alone. Only the owner's are kept, and only with `[answers] save_chats = true`; everyone else's stay in memory.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const answer = @import("answer.zig");

pub const dir_name = "chats";
/// The oldest conversation is removed when a new one would be one too many.
pub const max_chats = 200;
/// The owner's own: research is kept for much longer before the oldest makes room.
pub const max_owner_chats = 2000;
/// Turns kept in one conversation; the oldest go first.
pub const max_turns = 100;
pub const max_title_bytes = 80;
const max_file_bytes = 8 * 1024 * 1024;

pub const Id = [32]u8;

pub const Saved = struct {
    title: []const u8,
    /// Unix seconds of the last answer.
    updated: i64,
    turns: []const answer.Turn,
};

pub const Listed = struct { id: Id, title: []const u8, updated: i64 };

pub const Error = error{ Io, OutOfMemory };

pub const Store = struct {
    io: Io,
    /// `data_dir/chats`.
    dir: []const u8,
    mutex: Io.Mutex = .init,
    /// The most conversations kept here, and turns in one.
    max: usize = max_chats,
    turns: usize = max_turns,
    /// Used instead of `mutex` by stores made for one request.
    shared: ?*Io.Mutex = null,

    fn lock(self: *Store) *Io.Mutex {
        const m = self.shared orelse &self.mutex;
        m.lockUncancelable(self.io);
        return m;
    }

    pub fn validId(id: []const u8) bool {
        if (id.len != @sizeOf(Id)) return false;
        for (id) |c| if (!(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'))) return false;
        return true;
    }

    fn pathOf(self: *const Store, arena: Allocator, id: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, "{s}/{s}.json", .{ self.dir, id });
    }

    /// The conversation `id`, or null if there is none.
    pub fn load(self: *Store, arena: Allocator, id: []const u8) Allocator.Error!?Saved {
        const held = self.lock();
        defer held.unlock(self.io);
        return self.read(arena, id);
    }

    fn read(self: *Store, arena: Allocator, id: []const u8) Allocator.Error!?Saved {
        if (!validId(id)) return null;
        const bytes = Io.Dir.cwd().readFileAlloc(self.io, try self.pathOf(arena, id), arena, .limited(max_file_bytes)) catch |e| {
            return if (e == error.OutOfMemory) error.OutOfMemory else null;
        };
        return std.json.parseFromSliceLeaky(Saved, arena, bytes, .{ .ignore_unknown_fields = true }) catch |e| {
            return if (e == error.OutOfMemory) error.OutOfMemory else null;
        };
    }

    /// Written whole to a new file and renamed over the old one.
    fn write(self: *Store, arena: Allocator, id: []const u8, saved: Saved) Error!void {
        const cwd = Io.Dir.cwd();
        cwd.createDirPath(self.io, self.dir) catch return error.Io;
        const path = try self.pathOf(arena, id);
        const tmp = try std.fmt.allocPrint(arena, "{s}.tmp", .{path});
        const bytes = try std.fmt.allocPrint(arena, "{f}", .{std.json.fmt(saved, .{})});
        {
            const f = cwd.createFile(self.io, tmp, .{ .truncate = true, .permissions = Io.File.Permissions.fromMode(0o600) }) catch return error.Io;
            defer f.close(self.io);
            f.setPermissions(self.io, Io.File.Permissions.fromMode(0o600)) catch return error.Io;
            f.writePositionalAll(self.io, bytes, 0) catch return error.Io;
        }
        cwd.rename(tmp, cwd, path, self.io) catch return error.Io;
    }

    /// Adds `turn` to the conversation `id`, or starts one (`id` null or gone). Returns its identifier.
    pub fn add(self: *Store, arena: Allocator, id: ?[]const u8, turn: answer.Turn, now: i64) Error!Id {
        const held = self.lock();
        defer held.unlock(self.io);
        var out: Id = undefined;
        var title: []const u8 = shortTitle(if (turn.asked.len > 0) turn.asked else turn.question);
        var before: []const answer.Turn = &.{};
        const old = if (id) |i| try self.read(arena, i) else null;
        if (old) |saved| {
            @memcpy(&out, id.?);
            title = saved.title;
            before = saved.turns[saved.turns.len -| (self.turns -| 1)..];
        } else {
            var fresh: [16]u8 = undefined;
            self.io.randomSecure(&fresh) catch return error.Io;
            out = std.fmt.bytesToHex(fresh, .lower);
            try self.makeRoom(arena);
        }
        const turns = try arena.alloc(answer.Turn, before.len + 1);
        @memcpy(turns[0..before.len], before);
        turns[before.len] = turn;
        try self.write(arena, &out, .{ .title = title, .updated = now, .turns = turns });
        return out;
    }

    /// Every conversation, the latest first.
    pub fn list(self: *Store, arena: Allocator) Allocator.Error![]const Listed {
        const held = self.lock();
        defer held.unlock(self.io);
        return self.listHeld(arena);
    }

    fn listHeld(self: *Store, arena: Allocator) Allocator.Error![]const Listed {
        var out: std.ArrayList(Listed) = .empty;
        var dir = Io.Dir.cwd().openDir(self.io, self.dir, .{ .iterate = true }) catch return &.{};
        defer dir.close(self.io);
        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
            const name = entry.name[0 .. entry.name.len - ".json".len];
            const saved = try self.read(arena, name) orelse continue;
            var id: Id = undefined;
            @memcpy(&id, name);
            try out.append(arena, .{ .id = id, .title = saved.title, .updated = saved.updated });
        }
        std.mem.sort(Listed, out.items, {}, struct {
            fn later(_: void, a: Listed, b: Listed) bool {
                return a.updated > b.updated;
            }
        }.later);
        return out.items;
    }

    fn makeRoom(self: *Store, arena: Allocator) Allocator.Error!void {
        const all = try self.listHeld(arena);
        if (all.len < self.max) return;
        for (all[self.max -| 1 ..]) |old| Io.Dir.cwd().deleteFile(self.io, try self.pathOf(arena, &old.id)) catch {};
    }

    /// False if there is no such conversation or the title is empty.
    pub fn rename(self: *Store, arena: Allocator, id: []const u8, title: []const u8) Error!bool {
        const wanted = shortTitle(std.mem.trim(u8, title, " \t\r\n"));
        if (wanted.len == 0 or !std.unicode.utf8ValidateSlice(wanted)) return false;
        const held = self.lock();
        defer held.unlock(self.io);
        var saved = try self.read(arena, id) orelse return false;
        saved.title = wanted;
        try self.write(arena, id, saved);
        return true;
    }

    pub fn delete(self: *Store, arena: Allocator, id: []const u8) Allocator.Error!bool {
        if (!validId(id)) return false;
        const held = self.lock();
        defer held.unlock(self.io);
        Io.Dir.cwd().deleteFile(self.io, try self.pathOf(arena, id)) catch return false;
        return true;
    }
};

/// `text` cut to a title's length, on a character boundary.
fn shortTitle(text: []const u8) []const u8 {
    var end = @min(text.len, max_title_bytes);
    while (end > 0 and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

const testing = std.testing;

test "a conversation is saved, read back, continued, renamed and deleted, in a private file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var store: Store = .{ .io = testing.io, .dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/chats", .{tmp.sub_path}) };
    try testing.expectEqual(@as(usize, 0), (try store.list(a)).len);
    const cited = [_]answer.Cited{.{ .n = 1, .title = "Edda", .href = "/doc/aa", .source = "books", .text = "Two ravens.", .page = 4 }};
    const id = try store.add(a, null, .{ .question = "who had ravens", .asked = "who had ravens", .answer = "Odin [1].", .sources = &cited }, 100);
    const again = try store.add(a, &id, .{ .question = "their names", .answer = "Huginn and Muninn [1]." }, 200);
    try testing.expectEqualStrings(&id, &again);
    const saved = (try store.load(a, &id)).?;
    try testing.expectEqualStrings("who had ravens", saved.title);
    try testing.expectEqual(@as(usize, 2), saved.turns.len);
    try testing.expectEqual(@as(?u32, 4), saved.turns[0].sources[0].page);
    const st = try Io.Dir.cwd().statFile(testing.io, try store.pathOf(a, &id), .{});
    try testing.expectEqual(@as(u32, 0), @as(u32, @intCast(st.permissions.toMode())) & 0o077);

    try testing.expect(try store.rename(a, &id, "  Ravens  "));
    try testing.expect(!try store.rename(a, &id, "   "));
    try testing.expectEqualStrings("Ravens", (try store.list(a))[0].title);
    // Nothing but an identifier reaches the disk.
    try testing.expect(try store.load(a, "../../etc/passwd") == null);
    try testing.expect(!try store.delete(a, "../x"));
    try testing.expect(try store.delete(a, &id));
    try testing.expect(try store.load(a, &id) == null);
}
