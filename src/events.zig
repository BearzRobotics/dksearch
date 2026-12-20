//! Recent operational events and errors of this process, for the administration interface
//! (docs/decisions/0087): failed jobs, scheduler and peer trouble, external programs that failed. Kept in memory
//! only, the newest `capacity`. Never a search query or anything about a client (ADR 0012): callers pass names
//! from the configuration, paths and error names.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const capacity = 200;
const max_message = 300;

pub const Level = enum { info, warning, @"error" };
pub const Area = enum { import, maintenance, scheduler, peer, program };

pub const Event = struct {
    /// Seconds since 1970.
    at: i64,
    level: Level,
    area: Area,
    message: []const u8,
};

const Slot = struct { at: i64 = 0, level: Level = .info, area: Area = .import, len: u16 = 0, text: [max_message]u8 = undefined };

pub const Log = struct {
    mutex: Io.Mutex = .init,
    slots: [capacity]Slot = @splat(.{}),
    /// Events ever added; the newest is in slot `(added - 1) % capacity`.
    added: u64 = 0,

    pub fn add(self: *Log, io: Io, level: Level, area: Area, comptime fmt: []const u8, args: anytype) void {
        var slot: Slot = .{ .at = Io.Clock.real.now(io).toSeconds(), .level = level, .area = area };
        var w: Io.Writer = .fixed(&slot.text);
        w.print(fmt, args) catch {}; // a long message is cut
        var len = w.end;
        // Not in the middle of a character, and no control characters.
        while (len > 0 and !std.unicode.utf8ValidateSlice(slot.text[0..len])) len -= 1;
        for (slot.text[0..len]) |*c| if (c.* < 0x20 or c.* == 0x7f) {
            c.* = ' ';
        };
        slot.len = @intCast(len);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.slots[@intCast(self.added % capacity)] = slot;
        self.added += 1;
    }

    /// The events kept, newest first, copied into `arena`.
    pub fn list(self: *Log, io: Io, arena: Allocator) Allocator.Error![]Event {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const n: usize = @intCast(@min(self.added, capacity));
        const out = try arena.alloc(Event, n);
        for (out, 0..) |*o, i| {
            const s = &self.slots[@intCast((self.added - 1 - i) % capacity)];
            o.* = .{ .at = s.at, .level = s.level, .area = s.area, .message = try arena.dupe(u8, s.text[0..s.len]) };
        }
        return out;
    }
};

/// The process's log.
pub var process: Log = .{};

pub fn add(io: Io, level: Level, area: Area, comptime fmt: []const u8, args: anytype) void {
    process.add(io, level, area, fmt, args);
}

const testing = std.testing;

test "the newest events are kept, newest first, cut and cleaned" {
    var log: Log = .{};
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for (0..capacity + 5) |i| log.add(testing.io, .info, .import, "event {d}", .{i});
    var got = try log.list(testing.io, arena.allocator());
    try testing.expectEqual(@as(usize, capacity), got.len);
    try testing.expectEqualStrings("event 204", got[0].message);
    try testing.expectEqualStrings("event 5", got[capacity - 1].message);

    var long: [2 * max_message]u8 = undefined;
    for (0..max_message) |i| long[2 * i ..][0..2].* = "é".*;
    log.add(testing.io, .@"error", .peer, "a\nb{s}", .{@as([]const u8, &long)});
    got = try log.list(testing.io, arena.allocator());
    try testing.expect(std.unicode.utf8ValidateSlice(got[0].message));
    try testing.expect(got[0].message.len <= max_message);
    try testing.expect(std.mem.startsWith(u8, got[0].message, "a bé"));
    try testing.expectEqual(Level.@"error", got[0].level);
}
