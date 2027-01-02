//! What a backup holds besides the databases, how its folder is named, and how much room it needs. The databases
//! themselves are copied with `maintenance.backupFile`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const config = @import("config.zig");

/// A file in a finished backup. A folder without it was interrupted or failed.
pub const marker = "complete";

/// Larger files in the data directory are not settings, and are left out.
const max_settings_file: u64 = 256 * 1024 * 1024;
const max_depth = 8;

/// `dksearch-YYYYMMDD-HHMMSS` (UTC) under `base`.
pub fn folderName(arena: Allocator, base: []const u8, t: i64) Allocator.Error![]u8 {
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(t, 0)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(arena, "{s}/dksearch-{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{ base, yd.year, @backingInt(md.month), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute() });
}

/// The time in a folder name made by `folderName`, or null for any other name.
pub fn timeOf(name: []const u8) ?i64 {
    const prefix = "dksearch-";
    if (name.len != prefix.len + 15 or !std.mem.startsWith(u8, name, prefix) or name[prefix.len + 8] != '-') return null;
    const d = name[prefix.len..];
    const num = struct {
        fn f(s: []const u8) ?u32 {
            for (s) |ch| if (!std.ascii.isDigit(ch)) return null;
            return std.fmt.parseInt(u32, s, 10) catch null;
        }
    }.f;
    const year = num(d[0..4]) orelse return null;
    const month = num(d[4..6]) orelse return null;
    const day = num(d[6..8]) orelse return null;
    const hour = num(d[9..11]) orelse return null;
    const minute = num(d[11..13]) orelse return null;
    const second = num(d[13..15]) orelse return null;
    if (year < 1970 or month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 59) return null;
    // Days since 1970 of a date in the Gregorian calendar, counting years from March.
    const y: i64 = @as(i64, year) - @intFromBool(month <= 2);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = @mod(@as(i64, month) + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return (era * 146097 + doe - 719468) * 86400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + second;
}

/// When the newest finished backup under `base` was made, or null if there is none.
pub fn newest(io: Io, base: []const u8) ?i64 {
    var dir = Io.Dir.cwd().openDir(io, base, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var best: ?i64 = null;
    var it = dir.iterate();
    while (it.next(io) catch return best) |entry| {
        if (entry.kind != .directory) continue;
        const t = timeOf(entry.name) orelse continue;
        var buf: [64]u8 = undefined;
        const done = std.fmt.bufPrint(&buf, "{s}/" ++ marker, .{entry.name}) catch continue;
        _ = dir.statFile(io, done, .{}) catch continue;
        if (best == null or t > best.?) best = t;
    }
    return best;
}

/// About how many bytes the databases of a backup take: their size now. A copy is usually somewhat smaller.
pub fn estimate(io: Io, data_dir: []const u8, vectors: bool) u64 {
    var total: u64 = 0;
    for ([_][]const u8{ "state.db", "state.db-wal", "content.db", "content.db-wal", "vectors.db", "vectors.db-wal" }) |name| {
        if (!vectors and std.mem.startsWith(u8, name, "vectors")) continue;
        var buf: [4096]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "{s}/{s}", .{ data_dir, name }) catch continue;
        const st = Io.Dir.cwd().statFile(io, p, .{}) catch continue;
        total += st.size;
    }
    return total;
}

/// Whether a name in the data directory is a setting or something of the owner's, rather than a database (copied
/// apart, or remade), a lock or a cache.
fn wanted(name: []const u8) bool {
    return std.mem.indexOf(u8, name, ".db") == null and !std.mem.eql(u8, name, "write.lock") and !std.mem.eql(u8, name, "thumbs");
}

pub const Copied = struct {
    files: u64 = 0,
    /// Files that could not be read or were too large.
    skipped: u64 = 0,
};

/// Copies the configuration file, the seeds files of its sources and what else the data directory holds (accounts,
/// credentials, saved chats, projects) into `dest`/settings. `skip` is the folder backups go into, in case it lies
/// inside the data directory. Only the owner can read the new folder, since credentials are among the files.
pub fn copySettings(io: Io, arena: Allocator, dest: []const u8, data_dir: []const u8, config_path: ?[]const u8, sources: []const config.Source, skip: ?[]const u8) !Copied {
    const cwd = Io.Dir.cwd();
    var result: Copied = .{};
    const settings = try std.fmt.allocPrint(arena, "{s}/settings", .{dest});
    _ = try cwd.createDirPathStatus(io, settings, .fromMode(0o700));
    if (config_path) |p| {
        const to = try std.fmt.allocPrint(arena, "{s}/{s}", .{ settings, std.fs.path.basename(p) });
        copyOne(io, cwd, p, cwd, to, &result);
    }
    for (sources) |s| {
        const seeds = s.optionString("seeds_file") orelse continue;
        const to = try std.fmt.allocPrint(arena, "{s}/seeds/{s}-{s}", .{ settings, s.name, std.fs.path.basename(seeds) });
        copyOne(io, cwd, seeds, cwd, to, &result);
    }
    const skip_full = if (skip) |s| try std.fs.path.resolve(arena, &.{s}) else null;
    const data_to = try std.fmt.allocPrint(arena, "{s}/data", .{settings});
    try copyTree(io, arena, data_dir, data_to, skip_full, 0, &result);
    return result;
}

fn copyOne(io: Io, from_dir: Io.Dir, from: []const u8, to_dir: Io.Dir, to: []const u8, result: *Copied) void {
    const st = from_dir.statFile(io, from, .{}) catch {
        result.skipped += 1;
        return;
    };
    if (st.kind != .file or st.size > max_settings_file) {
        result.skipped += 1;
        return;
    }
    Io.Dir.copyFile(from_dir, from, to_dir, to, io, .{ .make_path = true }) catch {
        result.skipped += 1;
        return;
    };
    result.files += 1;
}

/// Regular files and folders only: a link is not followed.
fn copyTree(io: Io, arena: Allocator, from: []const u8, to: []const u8, skip: ?[]const u8, depth: u32, result: *Copied) !void {
    if (skip) |s| if (std.mem.eql(u8, try std.fs.path.resolve(arena, &.{from}), s)) return;
    var dir = Io.Dir.cwd().openDir(io, from, .{ .iterate = true }) catch {
        result.skipped += 1;
        return;
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!wanted(entry.name)) continue;
        const a = try std.fmt.allocPrint(arena, "{s}/{s}", .{ from, entry.name });
        const b = try std.fmt.allocPrint(arena, "{s}/{s}", .{ to, entry.name });
        switch (entry.kind) {
            .file => copyOne(io, Io.Dir.cwd(), a, Io.Dir.cwd(), b, result),
            .directory => if (depth < max_depth) try copyTree(io, arena, a, b, skip, depth + 1, result) else {
                result.skipped += 1;
            },
            else => {},
        }
    }
}

/// Marks the backup in `dest` as finished.
pub fn finish(io: Io, arena: Allocator, dest: []const u8) !void {
    const p = try std.fmt.allocPrint(arena, "{s}/" ++ marker, .{dest});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = "" });
}

const testing = std.testing;

test "a folder name and its time" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]i64{ 0, 951_827_696, 1_798_891_229, 4_102_444_799 }) |t| {
        const name = try folderName(arena.allocator(), "b", t);
        try testing.expectEqual(t, timeOf(name[2..]).?);
    }
    for ([_][]const u8{ "", "dksearch-", "dksearch-2027010-000000", "dksearch-20271301-000000", "backup-20270101-000000", "dksearch-2027+101-000000" }) |bad| {
        try testing.expectEqual(null, timeOf(bad));
    }
}

test "only a finished backup counts as the newest" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try testing.expectEqual(null, newest(testing.io, base));
    try tmp.dir.createDirPath(testing.io, "dksearch-20270101-000000");
    try tmp.dir.createDirPath(testing.io, "dksearch-20270102-000000");
    try testing.expectEqual(null, newest(testing.io, base));
    try finish(testing.io, a, try std.fmt.allocPrint(a, "{s}/dksearch-20270101-000000", .{base}));
    try testing.expectEqual(timeOf("dksearch-20270101-000000"), newest(testing.io, base));
}

test "settings, seeds and the owner's files are copied; databases, caches and the backups are not" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const io = testing.io;
    try tmp.dir.createDirPath(io, "data/chats");
    try tmp.dir.createDirPath(io, "data/thumbs");
    try tmp.dir.createDirPath(io, "data/backups/old");
    for ([_][]const u8{ "app.toml", "seeds.txt", "data/users.json", "data/chats/one.json", "data/index.db", "data/index.db-wal", "data/write.lock", "data/thumbs/a.jpg", "data/backups/old/x" }) |p| {
        try tmp.dir.writeFile(io, .{ .sub_path = p, .data = "x" });
    }
    const source: config.Source = .{ .name = "web", .kind = "crawl", .options = &.{.{ .key = "seeds_file", .value = .{ .string = try std.fmt.allocPrint(a, "{s}/seeds.txt", .{base}) } }} };
    const r = try copySettings(io, a, try std.fmt.allocPrint(a, "{s}/out", .{base}), try std.fmt.allocPrint(a, "{s}/data", .{base}), try std.fmt.allocPrint(a, "{s}/app.toml", .{base}), &.{source}, try std.fmt.allocPrint(a, "{s}/data/backups", .{base}));
    try testing.expectEqual(0, r.skipped);
    try testing.expectEqual(4, r.files);
    for ([_][]const u8{ "out/settings/app.toml", "out/settings/seeds/web-seeds.txt", "out/settings/data/users.json", "out/settings/data/chats/one.json" }) |p| {
        _ = try tmp.dir.statFile(io, p, .{});
    }
    for ([_][]const u8{ "out/settings/data/index.db", "out/settings/data/write.lock", "out/settings/data/thumbs", "out/settings/data/backups" }) |p| {
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, p, .{}));
    }
}
