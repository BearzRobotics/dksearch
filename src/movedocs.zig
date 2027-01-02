//! Moves a crawl source's documents to other sources without fetching them again (`dksearch move`).
//!
//! A document's id is made from its source's name and its address, so a move rewrites the id wherever it is kept:
//! the records, the retained text, the index and the vectors. The index's full-text rows are keyed by row number,
//! not by id, and stay as they are.
//!
//! The destination of each page is the source whose seeds file lists the closest starting address: the same site,
//! then the most leading path segments in common, then the shorter starting address, then the order given.
//!
//! The four databases have no common transaction. Each batch is committed to the records last, and every step
//! before that does nothing when repeated, so a run that stops part-way is finished by running it again.

const std = @import("std");
const Allocator = std.mem.Allocator;
const doc = @import("document.zig");
const sqlite = @import("sqlite.zig");
const connector = @import("connector.zig");

const c = sqlite.c;
const Stmt = sqlite.Stmt;

const batch_size = 500;

pub const Destination = struct {
    /// The source's name.
    name: []const u8,
    /// The text of its seeds file: one address a line.
    seeds: []const u8,
};

pub const Databases = struct {
    state: *c.sqlite3,
    content: *c.sqlite3,
    index: *c.sqlite3,
    /// Null when no vectors were ever made.
    vectors: ?*c.sqlite3 = null,
};

pub const Result = struct {
    /// Documents of the source that were looked at.
    seen: u64 = 0,
    /// Moved (or, on a dry run, that would move), per destination and in their order.
    moved: []u64,
    /// No destination lists their site; they stay.
    unmatched: u64 = 0,
    /// The destination already has this address; the old copy stays.
    duplicate: u64 = 0,
    /// False when stopped before the end.
    complete: bool = true,
};

const Address = struct {
    host: []const u8,
    path: []const u8,
};

/// The site and path of a web address, for comparing only. Null for anything else.
fn split(arena: Allocator, url: []const u8) Allocator.Error!?Address {
    const at = std.mem.indexOf(u8, url, "://") orelse return null;
    const rest = url[at + 3 ..];
    const end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    var host = rest[0..end];
    if (std.mem.lastIndexOfScalar(u8, host, '@')) |i| host = host[i + 1 ..];
    // A port is digits after the last colon; the colons of a bracketed IPv6 address are not.
    if (std.mem.lastIndexOfScalar(u8, host, ':')) |i| {
        if (std.mem.indexOfScalarPos(u8, host, i, ']') == null) host = host[0..i];
    }
    if (host.len == 0) return null;
    const lower = try std.ascii.allocLowerString(arena, host);
    var path = rest[end..];
    if (std.mem.indexOfAny(u8, path, "?#")) |i| path = path[0..i];
    return .{ .host = if (std.mem.startsWith(u8, lower, "www.")) lower[4..] else lower, .path = path };
}

/// Leading path segments that are the same.
fn common(a: []const u8, b: []const u8) usize {
    var x = std.mem.tokenizeScalar(u8, a, '/');
    var y = std.mem.tokenizeScalar(u8, b, '/');
    var n: usize = 0;
    while (x.next()) |p| {
        const q = y.next() orelse break;
        if (!std.mem.eql(u8, p, q)) break;
        n += 1;
    }
    return n;
}

const Start = struct { path: []const u8, dest: usize };
const Starts = std.StringHashMapUnmanaged(std.ArrayList(Start));

fn readStarts(arena: Allocator, dests: []const Destination) Allocator.Error!Starts {
    var map: Starts = .empty;
    for (dests, 0..) |d, i| {
        var lines = std.mem.splitScalar(u8, d.seeds, '\n');
        while (lines.next()) |raw| {
            var line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            if (std.ascii.startsWithIgnoreCase(line, "sitemap ")) line = std.mem.trim(u8, line[8..], " \t");
            if (std.mem.indexOfAny(u8, line, " \t")) |sp| line = line[0..sp];
            const a = try split(arena, line) orelse continue;
            const e = try map.getOrPutValue(arena, a.host, .empty);
            try e.value_ptr.append(arena, .{ .path = a.path, .dest = i });
        }
    }
    return map;
}

/// The destination for the page at `url`, or null when none lists its site.
fn choose(arena: Allocator, starts: *const Starts, url: []const u8) Allocator.Error!?usize {
    const a = try split(arena, url) orelse return null;
    const list = starts.get(a.host) orelse return null;
    var best: Start = list.items[0];
    var best_n = common(a.path, best.path);
    for (list.items[1..]) |s| {
        const n = common(a.path, s.path);
        if (n > best_n or (n == best_n and s.path.len < best.path.len)) {
            best = s;
            best_n = n;
        }
    }
    return best.dest;
}

const Move = struct {
    old: doc.Id,
    new: doc.Id,
    dest: usize,
};

/// Moves the documents of source `from`. With `apply` false, only counts them and writes nothing.
pub fn run(arena: Allocator, dbs: Databases, from: []const u8, dests: []const Destination, apply: bool, control: ?*connector.Control) !Result {
    const result_moved = try arena.alloc(u64, dests.len);
    @memset(result_moved, 0);
    var result: Result = .{ .moved = result_moved };
    const starts = try readStarts(arena, dests);

    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();
    // Where the last batch ended. Documents that stay behind are passed over by it.
    var after: std.ArrayList(u8) = .empty;
    while (true) {
        if (control) |ctl| if (ctl.cancelled.load(.acquire)) {
            result.complete = false;
            break;
        };
        _ = scratch.reset(.retain_capacity);
        const a = scratch.allocator();
        var moves: std.ArrayList(Move) = .empty;
        var looked: usize = 0;
        {
            const st = try Stmt.prepare(dbs.state, "SELECT id, source_id FROM documents WHERE connector = ?1 AND source_id > ?2 ORDER BY source_id LIMIT ?3");
            defer st.deinit();
            try st.text(1, from);
            try st.text(2, after.items);
            try st.int(3, batch_size);
            while (try st.step()) {
                const id = st.colBlob(0) orelse return error.Corrupt;
                const source_id = st.colText(1) orelse return error.Corrupt;
                if (id.len != @sizeOf(doc.Id)) return error.Corrupt;
                looked += 1;
                result.seen += 1;
                after.clearRetainingCapacity();
                try after.appendSlice(arena, source_id);
                const dest = try choose(a, &starts, source_id) orelse {
                    result.unmatched += 1;
                    continue;
                };
                const new = doc.idFromSource(dests[dest].name, source_id);
                if (try recorded(dbs.state, new)) {
                    result.duplicate += 1;
                    continue;
                }
                result.moved[dest] += 1;
                try moves.append(a, .{ .old = id[0..@sizeOf(doc.Id)].*, .new = new, .dest = dest });
            }
        }
        if (looked == 0) break;
        if (apply and moves.items.len > 0) try applyBatch(dbs, dests, moves.items);
    }
    return result;
}

fn recorded(db: *c.sqlite3, id: doc.Id) !bool {
    const st = try Stmt.prepare(db, "SELECT 1 FROM documents WHERE id = ?1");
    defer st.deinit();
    try st.blob(1, &id);
    return st.step();
}

/// One statement for every document of the batch, in one transaction. `?1` is the old id, `?2` the new one and,
/// when the statement names it, `?3` the destination.
fn each(db: *c.sqlite3, sql: [:0]const u8, dests: []const Destination, moves: []const Move) !void {
    try sqlite.execSql(db, "BEGIN IMMEDIATE");
    errdefer sqlite.execSql(db, "ROLLBACK") catch {};
    for (moves) |m| {
        const st = try Stmt.prepare(db, sql);
        defer st.deinit();
        try st.blob(1, &m.old);
        try st.blob(2, &m.new);
        if (c.sqlite3_bind_parameter_count(st.s) == 3) try st.text(3, dests[m.dest].name);
        _ = try st.step();
    }
    try sqlite.execSql(db, "COMMIT");
}

/// The records go last: they are what a repeated run reads to find what is left.
fn applyBatch(dbs: Databases, dests: []const Destination, moves: []const Move) !void {
    try each(dbs.content, "UPDATE OR REPLACE content SET id = ?2 WHERE id = ?1", dests, moves);
    try each(dbs.index, "UPDATE docs SET id = ?2, connector = ?3 WHERE id = ?1", dests, moves);
    try each(dbs.index, "UPDATE OR REPLACE image_hash SET id = ?2 WHERE id = ?1", dests, moves);
    if (dbs.vectors) |v| try each(v, "UPDATE OR REPLACE vectors SET id = ?2 WHERE id = ?1", dests, moves);
    try each(dbs.state, "UPDATE documents SET id = ?2, connector = ?3, meta = json_set(meta, '$.connector', ?3) WHERE id = ?1", dests, moves);
}

const testing = std.testing;
const state_sqlite = @import("state_sqlite.zig");
const content_sqlite = @import("content_sqlite.zig");
const index_sqlite = @import("index_sqlite.zig");
const pipeline = @import("pipeline.zig");

fn testNow() i64 {
    return 1_700_000_000;
}

const Fixture = struct {
    state: state_sqlite.SqliteStateStore,
    content: content_sqlite.SqliteContentStore,
    index: index_sqlite.SqliteIndex,
    pipe: pipeline.Pipeline = undefined,

    fn open(f: *Fixture) !void {
        f.state = try .open(testing.allocator, ":memory:", true);
        f.content = try .open(testing.allocator, ":memory:", true);
        f.index = try .open(":memory:", .{});
        f.pipe = .init(f.content.store(), f.state.documents(), f.index.indexer(), .{ .now = testNow });
    }

    fn close(f: *Fixture) void {
        f.index.close();
        f.content.close();
        f.state.close();
    }

    fn add(f: *Fixture, source: []const u8, url: []const u8, text: []const u8) !void {
        try f.pipe.submit(.{ .connector = source, .source_id = url, .canonical_url = url, .title = url, .text = text });
    }

    fn dbs(f: *Fixture) Databases {
        return .{ .state = f.state.db, .content = f.content.db, .index = f.index.db };
    }

    fn one(db: *c.sqlite3, sql: [:0]const u8, id: doc.Id) !bool {
        const st = try Stmt.prepare(db, sql);
        defer st.deinit();
        try st.blob(1, &id);
        return st.step();
    }

    /// The document is under `source` in every database, and gone from under `was`.
    fn expectMoved(f: *Fixture, was: []const u8, source: []const u8, url: []const u8) !void {
        const old = doc.idFromSource(was, url);
        const new = doc.idFromSource(source, url);
        for ([_]struct { *c.sqlite3, [:0]const u8 }{
            .{ f.state.db, "SELECT 1 FROM documents WHERE id = ?1" },
            .{ f.content.db, "SELECT 1 FROM content WHERE id = ?1" },
            .{ f.index.db, "SELECT 1 FROM docs WHERE id = ?1" },
        }) |q| {
            try testing.expect(!try one(q[0], q[1], old));
            try testing.expect(try one(q[0], q[1], new));
        }
        const rec = (try f.state.documents().find(new)).?;
        try testing.expectEqualStrings(source, rec.meta.connector);
        const st = try Stmt.prepare(f.index.db, "SELECT connector FROM docs WHERE id = ?1");
        defer st.deinit();
        try st.blob(1, &new);
        try testing.expect(try st.step());
        try testing.expectEqualStrings(source, st.colText(0).?);
    }
};

const test_dests = [_]Destination{
    .{ .name = "law", .seeds = "# comment\nhttps://courts.example/\nhttps://shared.example/law/\n" },
    .{ .name = "faith", .seeds = "sitemap https://www.Church.example/map.xml\nhttps://shared.example/faith/start\n" },
};

test "a page goes to the source with the closest starting address" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const starts = try readStarts(a, &test_dests);
    try testing.expectEqual(0, (try choose(a, &starts, "https://courts.example/opinions/1")).?);
    // "www." and capitals are the same site; so is another port or scheme.
    try testing.expectEqual(1, (try choose(a, &starts, "http://church.example:8080/psalms?x=1")).?);
    try testing.expectEqual(1, (try choose(a, &starts, "https://shared.example/faith/creed")).?);
    try testing.expectEqual(0, (try choose(a, &starts, "https://shared.example/law/code")).?);
    // Nothing in common: the shorter starting address.
    try testing.expectEqual(0, (try choose(a, &starts, "https://shared.example/other")).?);
    try testing.expect(try choose(a, &starts, "https://elsewhere.example/") == null);
    try testing.expect(try choose(a, &starts, "https://sub.courts.example/") == null);
    try testing.expect(try choose(a, &starts, "not an address") == null);
}

test "a dry run counts and changes nothing; a run moves everything that has a home" {
    var f: Fixture = undefined;
    try f.open();
    defer f.close();
    try f.add("web", "https://courts.example/one", "the appeals court ruled");
    try f.add("web", "https://church.example/two", "a psalm at vespers");
    try f.add("web", "https://elsewhere.example/three", "no list has this site");
    try f.add("other", "https://courts.example/four", "belongs to another source");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dry = try run(a, f.dbs(), "web", &test_dests, false, null);
    try testing.expectEqual(3, dry.seen);
    try testing.expectEqual(1, dry.moved[0]);
    try testing.expectEqual(1, dry.moved[1]);
    try testing.expectEqual(1, dry.unmatched);
    try testing.expectEqual(3, try f.state.documents().countOf("web"));

    const done = try run(a, f.dbs(), "web", &test_dests, true, null);
    try testing.expect(done.complete);
    try testing.expectEqual(1, done.moved[0]);
    try testing.expectEqual(1, done.moved[1]);
    try f.expectMoved("web", "law", "https://courts.example/one");
    try f.expectMoved("web", "faith", "https://church.example/two");
    try testing.expectEqual(1, try f.state.documents().countOf("web"));
    try testing.expectEqual(1, try f.state.documents().countOf("other"));

    // The next crawl of the destination finds the page unchanged instead of storing it twice.
    const unchanged = f.pipe.stats.unchanged;
    try f.add("law", "https://courts.example/one", "the appeals court ruled");
    try testing.expectEqual(unchanged + 1, f.pipe.stats.unchanged);

    // Running again finds nothing more to do.
    const again = try run(a, f.dbs(), "web", &test_dests, true, null);
    try testing.expectEqual(1, again.seen);
    try testing.expectEqual(0, again.moved[0] + again.moved[1]);
}

test "a run that stopped part-way is finished by the next; a page the destination has already stays" {
    var f: Fixture = undefined;
    try f.open();
    defer f.close();
    const url = "https://courts.example/one";
    try f.add("web", url, "first");
    try f.add("web", "https://courts.example/two", "old copy");
    try f.add("law", "https://courts.example/two", "new copy");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // As if the machine had stopped after the text and the index were moved, before the record was.
    const move = [_]Move{.{ .old = doc.idFromSource("web", url), .new = doc.idFromSource("law", url), .dest = 0 }};
    try each(f.content.db, "UPDATE OR REPLACE content SET id = ?2 WHERE id = ?1", &test_dests, &move);
    try each(f.index.db, "UPDATE docs SET id = ?2, connector = ?3 WHERE id = ?1", &test_dests, &move);

    const r = try run(arena.allocator(), f.dbs(), "web", &test_dests, true, null);
    try testing.expectEqual(1, r.moved[0]);
    try testing.expectEqual(1, r.duplicate);
    try f.expectMoved("web", "law", url);
    try testing.expectEqual(1, try f.state.documents().countOf("web"));
}
