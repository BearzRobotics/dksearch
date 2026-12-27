//! Counting wrong passwords and PINs for each visitor separately, so that someone guessing cannot keep everyone else
//! out, with a ceiling for the whole server (the check of a hash is slow, and there are many addresses to guess from).
//! The caller holds its own lock.

const std = @import("std");

pub const Tries = struct {
    const Slot = struct { key: u64 = 0, n: u16 = 0, strikes: u3 = 0, until: i64 = 0 };

    slots: [256]Slot = @splat(.{}),
    window_end: i64 = 0,
    total: u32 = 0,

    /// Counts a try by `key` at `now` (seconds). False, and nothing counted, when `key` has had `per_key` in its
    /// minute or everyone together `in_all`. With `backoff`, each run of `per_key` doubles the wait, up to an hour.
    pub fn take(self: *Tries, now: i64, key: u64, per_key: u16, in_all: u32, backoff: bool) bool {
        if (now >= self.window_end) {
            self.window_end = now + 60;
            self.total = 0;
        }
        const slot = &self.slots[key % self.slots.len];
        if (slot.key != key) slot.* = .{ .key = key };
        if (now >= slot.until) {
            slot.n = 0;
            slot.until = now + 60;
        }
        if (slot.n >= per_key or self.total >= in_all) return false;
        slot.n += 1;
        self.total += 1;
        if (backoff and slot.n == per_key) {
            slot.strikes = @min(slot.strikes + 1, 6);
            slot.until = now + (@as(i64, 60) << slot.strikes >> 1);
        }
        return true;
    }

    /// A try that turned out right is not held against anyone.
    pub fn right(self: *Tries, key: u64) void {
        const slot = &self.slots[key % self.slots.len];
        if (slot.key == key) {
            slot.n -|= 1;
            slot.strikes = 0;
        }
        self.total -|= 1;
    }

    pub fn clear(self: *Tries) void {
        self.* = .{};
    }
};

/// What a visitor is counted as: their address without the port, and for IPv6 the network (one machine has many).
pub fn keyOf(address: std.Io.net.IpAddress) u64 {
    return switch (address) {
        .ip4 => |a| std.hash.Wyhash.hash(4, &a.bytes),
        .ip6 => |a| std.hash.Wyhash.hash(6, a.bytes[0..8]),
    };
}

pub fn isLoopback(address: std.Io.net.IpAddress) bool {
    return switch (address) {
        .ip4 => |a| a.bytes[0] == 127,
        .ip6 => |a| std.mem.allEqual(u8, a.bytes[0..15], 0) and a.bytes[15] == 1,
    };
}

test "one visitor's wrong tries do not lock out another, the whole server has a ceiling, and backoff grows" {
    var t: Tries = .{};
    for (0..5) |_| try std.testing.expect(t.take(100, 1, 5, 12, false));
    try std.testing.expect(!t.take(100, 1, 5, 12, false));
    for (0..5) |_| try std.testing.expect(t.take(100, 2, 5, 12, false));
    try std.testing.expect(t.take(100, 3, 5, 12, false) and t.take(100, 3, 5, 12, false));
    try std.testing.expect(!t.take(100, 4, 5, 12, false)); // the ceiling
    try std.testing.expect(t.take(161, 1, 5, 12, false)); // a minute on
    var p: Tries = .{};
    for (0..5) |_| _ = p.take(0, 9, 5, 100, true);
    try std.testing.expect(!p.take(59, 9, 5, 100, true));
    for (0..5) |_| try std.testing.expect(p.take(61, 9, 5, 100, true));
    try std.testing.expect(!p.take(61 + 90, 9, 5, 100, true)); // two minutes this time
    try std.testing.expect(p.take(61 + 121, 9, 5, 100, true));
}
