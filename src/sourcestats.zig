//! How many documents each source has and when one was last added, kept for a few minutes so that showing it on
//! every search page costs nothing. Counting groups the whole index, which takes a minute on a large one, so it
//! is done beside the requests: they are given the last numbers at once, or none before the first count ends.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const search = @import("search.zig");

pub const Cache = struct {
    gpa: Allocator,
    io: Io,
    ttl_seconds: u32 = 300,
    mutex: Io.Mutex = .init,
    arena: std.heap.ArenaAllocator,
    items: []const search.SourceStat = &.{},
    /// Monotonic time the numbers were made; null before the first time.
    at_ns: ?i64 = null,
    counter: ?std.Thread = null,
    counting: bool = false,

    pub fn init(gpa: Allocator, io: Io) Cache {
        return .{ .gpa = gpa, .io = io, .arena = .init(gpa) };
    }

    pub fn deinit(self: *Cache) void {
        self.wait();
        self.arena.deinit();
    }

    /// Returns when no count is running.
    pub fn wait(self: *Cache) void {
        self.mutex.lockUncancelable(self.io);
        const running = self.counter;
        self.counter = null;
        self.mutex.unlock(self.io);
        if (running) |t| t.join();
    }

    fn nowNs(self: *const Cache) i64 {
        return @intCast(Io.Timestamp.now(self.io, .awake).nanoseconds);
    }

    /// The numbers last counted, copied into `arena`. When they are older than the time to live a new count is
    /// started, and this does not wait for it.
    pub fn get(self: *Cache, arena: Allocator, searcher: search.Searcher) Allocator.Error![]const search.SourceStat {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const stale = if (self.at_ns) |t| self.nowNs() - t > @as(i64, self.ttl_seconds) * std.time.ns_per_s else true;
        if (stale and !self.counting) {
            // The last one has finished its work: `counting` is cleared as it ends.
            if (self.counter) |t| t.join();
            self.counting = true;
            self.counter = std.Thread.spawn(.{}, count, .{ self, searcher }) catch blk: {
                self.counting = false;
                break :blk null;
            };
        }
        const out = try arena.alloc(search.SourceStat, self.items.len);
        for (self.items, out) |s, *o| o.* = .{ .name = try arena.dupe(u8, s.name), .docs = s.docs, .last_added = s.last_added };
        return out;
    }

    fn count(self: *Cache, searcher: search.Searcher) void {
        var tmp = std.heap.ArenaAllocator.init(self.gpa);
        defer tmp.deinit();
        const fresh: ?[]const search.SourceStat = searcher.sourceStats(tmp.allocator()) catch null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        defer self.counting = false;
        // A failed count keeps the old numbers, and is not tried again on every request.
        self.at_ns = self.nowNs();
        const got = fresh orelse return;
        _ = self.arena.reset(.retain_capacity);
        self.items = &.{};
        const a = self.arena.allocator();
        const copy = a.alloc(search.SourceStat, got.len) catch return;
        for (got, copy) |s, *o| o.* = .{ .name = a.dupe(u8, s.name) catch "", .docs = s.docs, .last_added = s.last_added };
        self.items = copy;
    }
};

const testing = std.testing;

test "the numbers are counted once and reused until they are old" {
    const Fake = struct {
        calls: u32 = 0,
        fn stats(ptr: *anyopaque, arena: Allocator) search.Error![]const search.SourceStat {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.calls += 1;
            const out = try arena.alloc(search.SourceStat, 1);
            out[0] = .{ .name = "a", .docs = 10 + self.calls, .last_added = 5 };
            return out;
        }
        fn doSearch(_: *anyopaque, _: Allocator, _: search.Query) search.Error!search.Page {
            return .{ .hits = &.{}, .has_more = false };
        }
    };
    var fake: Fake = .{};
    const s: search.Searcher = .{ .ptr = &fake, .vtable = &.{ .search = Fake.doSearch, .source_stats = Fake.stats } };
    var c = Cache.init(testing.allocator, testing.io);
    defer c.deinit();
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    _ = try c.get(ar.allocator(), s);
    c.wait();
    const first = try c.get(ar.allocator(), s);
    try testing.expectEqual(@as(u64, 11), first[0].docs);
    try testing.expectEqual(@as(u32, 1), fake.calls);
    c.ttl_seconds = 0;
    std.Io.sleep(testing.io, .fromMilliseconds(5), .awake) catch {};
    // Old numbers are given at once while new ones are counted.
    _ = try c.get(ar.allocator(), s);
    c.wait();
    c.ttl_seconds = 300;
    const again = try c.get(ar.allocator(), s);
    try testing.expectEqual(@as(u64, 12), again[0].docs);
    // A searcher that cannot say gives nothing.
    const none: search.Searcher = .{ .ptr = &fake, .vtable = &.{ .search = Fake.doSearch } };
    var c2 = Cache.init(testing.allocator, testing.io);
    defer c2.deinit();
    try testing.expectEqual(@as(usize, 0), (try c2.get(ar.allocator(), none)).len);
}
