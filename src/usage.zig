//! How much the search is used (docs/decisions/0100), when `[server] statistics = true`: for each day, how many
//! searches there were, how many found nothing and how many came through the API. Numbers only: no words searched
//! for, no addresses, nothing about who asked (0012).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const file_name = "statistics.txt";
pub const max_days = 400;
/// Counts are written at most this often, and when the server stops: a write for each search would be slow.
const write_every_s = 60;

pub const Day = struct {
    /// Days since 1970-01-01, UTC.
    day: i64,
    searches: u64 = 0,
    nothing_found: u64 = 0,
    api: u64 = 0,
};

pub const Store = struct {
    io: Io,
    dir: Io.Dir,
    mutex: Io.Mutex = .init,
    days: [max_days]Day = undefined,
    len: usize = 0,
    written_at: i64 = 0,
    dirty: bool = false,

    /// Reads what an earlier run left; a line that cannot be read is dropped.
    pub fn load(self: *Store, gpa: Allocator) void {
        const text = self.dir.readFileAlloc(self.io, file_name, gpa, .limited(1024 * 1024)) catch return;
        defer gpa.free(text);
        var it = std.mem.tokenizeScalar(u8, text, '\n');
        while (it.next()) |line| {
            var f = std.mem.tokenizeScalar(u8, line, ' ');
            var n: [4]u64 = undefined;
            for (&n) |*v| v.* = std.fmt.parseInt(u64, f.next() orelse "", 10) catch break else {
                const day = std.math.cast(i64, n[0]) orelse continue;
                if (self.len > 0 and day <= self.days[self.len - 1].day) continue;
                self.add(.{ .day = day, .searches = n[1], .nothing_found = n[2], .api = n[3] });
            }
        }
    }

    fn add(self: *Store, d: Day) void {
        if (self.len == max_days) {
            std.mem.copyForwards(Day, self.days[0 .. max_days - 1], self.days[1..max_days]);
            self.len -= 1;
        }
        self.days[self.len] = d;
        self.len += 1;
    }

    /// One search, at `now` (seconds).
    pub fn count(self: *Store, now: i64, found: bool, api: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const day = @divFloor(now, std.time.s_per_day);
        if (self.len == 0 or self.days[self.len - 1].day < day) self.add(.{ .day = day });
        const d = &self.days[self.len - 1];
        d.searches += 1;
        d.nothing_found += @intFromBool(!found);
        d.api += @intFromBool(api);
        self.dirty = true;
        if (now - self.written_at >= write_every_s) {
            self.written_at = now;
            self.writeLocked();
        }
    }

    pub fn flush(self: *Store) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.dirty) self.writeLocked();
    }

    fn writeLocked(self: *Store) void {
        var buf: [max_days * 64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        for (self.days[0..self.len]) |d| w.print("{d} {d} {d} {d}\n", .{ d.day, d.searches, d.nothing_found, d.api }) catch return;
        // A failed write is tried again with the next one; the search itself is never held up for it.
        self.dir.writeFile(self.io, .{ .sub_path = file_name, .data = w.buffered() }) catch return;
        self.dirty = false;
    }

    /// The last `n` days that had any search, oldest first, copied into `out`.
    pub fn recent(self: *Store, out: []Day) []Day {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const n = @min(out.len, self.len);
        @memcpy(out[0..n], self.days[self.len - n .. self.len]);
        return out[0..n];
    }
};

const testing = std.testing;

test "searches are counted by day, kept across a restart, and old days go" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .{ .io = testing.io, .dir = tmp.dir };
    const day = std.time.s_per_day;
    s.count(10 * day, true, false);
    s.count(10 * day + 5, false, true);
    s.count(11 * day, true, true);
    s.flush();
    var again: Store = .{ .io = testing.io, .dir = tmp.dir };
    again.load(testing.allocator);
    var buf: [8]Day = undefined;
    const got = again.recent(&buf);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqual(Day{ .day = 10, .searches = 2, .nothing_found = 1, .api = 1 }, got[0]);
    try testing.expectEqual(Day{ .day = 11, .searches = 1, .nothing_found = 0, .api = 1 }, got[1]);
    for (0..max_days + 5) |i| again.count(@intCast((12 + i) * day), true, false);
    try testing.expectEqual(@as(usize, max_days), again.len);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = file_name, .data = "junk\n5 1\n7 1 0 0\n6 9 9 9\n" });
    var bad: Store = .{ .io = testing.io, .dir = tmp.dir };
    bad.load(testing.allocator);
    try testing.expectEqual(@as(usize, 1), bad.len);
}
