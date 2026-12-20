//! The seed bank (docs/decisions/0089): the TOML seeds file of a crawl source, read and edited as a list of seeds
//! with a name, a category and limits. A category is a section of the file. Pure: text in, text out.
//!
//! Only the keys named here are ever copied from an imported collection, so importing one cannot switch on anything
//! else; and a seed's limits can only narrow the source's (the crawler takes the smaller).

const std = @import("std");
const Allocator = std.mem.Allocator;
const toml = @import("toml");

pub const max_seeds = 10_000;
pub const max_bytes = 4 * 1024 * 1024;
pub const max_depth = 10;
pub const max_pages = 1_000_000;

pub const Seed = struct {
    url: []const u8,
    /// The section it is in; empty for none.
    category: []const u8 = "",
    name: []const u8 = "",
    description: []const u8 = "",
    enabled: bool = true,
    sitemap: bool = false,
    /// Links followed from it, when fewer than the source's `max_depth`.
    depth: ?u32 = null,
    /// Requests to its site in one run, when fewer than the source's `max_pages_per_host`.
    max_pages: ?u32 = null,
    /// Higher is crawled first.
    priority: i32 = 0,
    /// How often it is worth visiting, as a note for people (`weekly`).
    schedule: []const u8 = "",
};

pub const Problem = error{
    /// Not TOML, or too large.
    BadFile,
    /// The address is not an http or https one.
    BadUrl,
    /// A category is 1-40 letters, digits, `-` or `_`.
    BadCategory,
    /// A text is too long or has control characters, or a number is out of range.
    BadValue,
    NotFound,
    Full,
    OutOfMemory,
};

pub fn validUrl(url: []const u8) bool {
    if (url.len > 2000) return false;
    const rest = if (std.mem.startsWith(u8, url, "http://")) url[7..] else if (std.mem.startsWith(u8, url, "https://")) url[8..] else return false;
    if (rest.len == 0 or rest[0] == '/') return false;
    for (url) |c| if (c <= ' ' or c == 0x7f or c == '"' or c == '<' or c == '>') return false;
    return std.unicode.utf8ValidateSlice(url);
}

fn validText(s: []const u8, max: usize) bool {
    if (s.len > max or !std.unicode.utf8ValidateSlice(s)) return false;
    for (s) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

fn validCategory(s: []const u8) bool {
    if (s.len > 40 or std.mem.eql(u8, s, "site")) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

fn check(s: Seed) Problem!void {
    if (!validUrl(s.url)) return error.BadUrl;
    if (!validCategory(s.category)) return error.BadCategory;
    if (!validText(s.name, 200) or !validText(s.description, 1000) or !validText(s.schedule, 40)) return error.BadValue;
    if (s.depth) |d| if (d > max_depth) return error.BadValue;
    if (s.max_pages) |p| if (p == 0 or p > max_pages) return error.BadValue;
    if (s.priority < -1000 or s.priority > 1000) return error.BadValue;
}

fn parse(gpa: Allocator, text: []const u8) Problem!toml.Document {
    if (text.len > max_bytes) return error.BadFile;
    var diag: toml.Diagnostic = .{};
    return toml.Document.parse(gpa, text, .{}, &diag) catch |e| if (e == error.OutOfMemory) error.OutOfMemory else error.BadFile;
}

/// The seed a `[[site]]` table describes, or null when it has no usable address. Values out of range are dropped.
pub fn fromTable(t: *const toml.Table, category: []const u8) ?Seed {
    const url = t.getString("url") orelse return null;
    if (!validUrl(url)) return null;
    var s: Seed = .{ .url = url, .category = category };
    if (t.getString("name")) |v| if (validText(v, 200)) {
        s.name = v;
    };
    if (t.getString("description")) |v| if (validText(v, 1000)) {
        s.description = v;
    };
    if (t.getString("schedule")) |v| if (validText(v, 40)) {
        s.schedule = v;
    };
    if (t.getBool("enabled")) |v| s.enabled = v;
    if (t.getBool("sitemap")) |v| s.sitemap = v;
    if (t.getInt("depth")) |v| if (v >= 0 and v <= max_depth) {
        s.depth = @intCast(v);
    };
    if (t.getInt("max_pages")) |v| if (v >= 1 and v <= max_pages) {
        s.max_pages = @intCast(v);
    };
    if (t.getInt("priority")) |v| if (v >= -1000 and v <= 1000) {
        s.priority = @intCast(v);
    };
    return s;
}

fn collect(a: Allocator, out: *std.ArrayList(Seed), array: *const toml.Array, category: []const u8) Allocator.Error!void {
    for (array.items.items) |item| {
        if (item != .table or out.items.len >= max_seeds) continue;
        if (fromTable(item.table, category)) |s| try out.append(a, s);
    }
}

/// Every seed of the file, in the order the crawler reads them before priorities. Allocated in `arena`.
pub fn list(arena: Allocator, text: []const u8) Problem![]const Seed {
    const doc = try parse(arena, text); // lives as long as the arena
    var out: std.ArrayList(Seed) = .empty;
    if (doc.root.getArray("site")) |arr| try collect(arena, &out, arr, "");
    for (doc.root.entries.keys(), doc.root.entries.values()) |name, value| {
        if (std.mem.eql(u8, name, "site") or value != .table) continue;
        if (value.table.getArray("site")) |arr| try collect(arena, &out, arr, name);
    }
    return out.items;
}

pub const Edit = union(enum) {
    /// Adds the seed, or replaces the one with the same address (which may move it to another category).
    save: Seed,
    delete: []const u8,
    set_enabled: struct { url: []const u8, enabled: bool },
};

const Place = struct { array: *toml.Array, index: usize, category: []const u8 };

fn findIn(array: *toml.Array, url: []const u8) ?usize {
    for (array.items.items, 0..) |item, i| {
        if (item != .table) continue;
        const u = item.table.getString("url") orelse continue;
        if (std.mem.eql(u8, u, url)) return i;
    }
    return null;
}

fn find(doc: *toml.Document, url: []const u8) ?Place {
    if (doc.root.getArray("site")) |arr| if (findIn(arr, url)) |i| return .{ .array = arr, .index = i, .category = "" };
    for (doc.root.entries.keys(), doc.root.entries.values()) |name, value| {
        if (std.mem.eql(u8, name, "site") or value != .table) continue;
        if (value.table.getArray("site")) |arr| if (findIn(arr, url)) |i| return .{ .array = arr, .index = i, .category = name };
    }
    return null;
}

/// The `[[site]]` array of `category`, made if there is none.
fn arrayFor(doc: *toml.Document, category: []const u8) Problem!*toml.Array {
    const a = doc.allocator();
    var table = doc.root;
    if (category.len > 0) {
        if (doc.root.getPtr(category)) |v| {
            if (v.* != .table) return error.BadCategory;
            table = v.table;
        } else {
            const t = try a.create(toml.Table);
            t.* = .{ .kind = .explicit };
            try doc.root.put(a, try doc.dupe(category), .{ .table = t });
            table = t;
        }
    }
    if (table.getPtr("site")) |v| {
        if (v.* != .array or !v.array.is_table_array) return error.BadFile;
        return v.array;
    }
    const arr = try a.create(toml.Array);
    arr.* = .{ .is_table_array = true };
    try table.put(a, try doc.dupe("site"), .{ .array = arr });
    return arr;
}

fn fill(doc: *toml.Document, t: *toml.Table, s: Seed) Allocator.Error!void {
    const a = doc.allocator();
    try t.put(a, "url", .{ .string = try doc.dupe(s.url) });
    const texts = [_]struct { []const u8, []const u8 }{ .{ "name", s.name }, .{ "description", s.description }, .{ "schedule", s.schedule } };
    for (texts) |f| {
        if (f[1].len > 0) try t.put(a, f[0], .{ .string = try doc.dupe(f[1]) }) else _ = t.remove(f[0]);
    }
    if (!s.enabled) try t.put(a, "enabled", .{ .boolean = false }) else _ = t.remove("enabled");
    if (s.sitemap) try t.put(a, "sitemap", .{ .boolean = true }) else _ = t.remove("sitemap");
    if (s.depth) |d| try t.put(a, "depth", .{ .integer = d }) else _ = t.remove("depth");
    if (s.max_pages) |p| try t.put(a, "max_pages", .{ .integer = p }) else _ = t.remove("max_pages");
    if (s.priority != 0) try t.put(a, "priority", .{ .integer = s.priority }) else _ = t.remove("priority");
}

fn change(doc: *toml.Document, edit: Edit) Problem!void {
    const a = doc.allocator();
    switch (edit) {
        .delete => |url| {
            const p = find(doc, url) orelse return error.NotFound;
            _ = p.array.items.orderedRemove(p.index);
        },
        .set_enabled => |e| {
            const p = find(doc, e.url) orelse return error.NotFound;
            const t = p.array.items.items[p.index].table;
            if (e.enabled) _ = t.remove("enabled") else try t.put(a, "enabled", .{ .boolean = false });
        },
        .save => |s| {
            try check(s);
            var table: ?*toml.Table = null;
            if (find(doc, s.url)) |p| {
                table = p.array.items.items[p.index].table;
                if (!std.mem.eql(u8, p.category, s.category)) _ = p.array.items.orderedRemove(p.index) else return fill(doc, table.?, s);
            }
            const arr = try arrayFor(doc, s.category);
            const t = table orelse blk: {
                const t = try a.create(toml.Table);
                t.* = .{ .kind = .explicit };
                break :blk t;
            };
            try fill(doc, t, s);
            try arr.items.append(a, .{ .table = t });
        },
    }
}

fn written(gpa: Allocator, doc: *const toml.Document) Problem![]u8 {
    const out = doc.toOwnedString(gpa) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadFile;
    errdefer gpa.free(out);
    if (out.len > max_bytes) return error.Full;
    return out;
}

/// The file after `edit`, comments kept. Caller frees.
pub fn apply(gpa: Allocator, text: []const u8, edit: Edit) Problem![]u8 {
    var doc = try parse(gpa, text);
    defer doc.deinit();
    try change(&doc, edit);
    return written(gpa, &doc);
}

/// A collection to give to another install: the seeds of `category` (all when null), known keys only.
pub fn exportText(gpa: Allocator, arena: Allocator, text: []const u8, category: ?[]const u8) Problem![]u8 {
    var doc = toml.Document.init(gpa) catch return error.OutOfMemory;
    defer doc.deinit();
    for (try list(arena, text)) |s| {
        if (category) |c| if (!std.mem.eql(u8, c, s.category)) continue;
        try change(&doc, .{ .save = s });
    }
    return written(gpa, &doc);
}

pub const Imported = struct { text: []u8, added: usize, updated: usize, skipped: usize };

/// Merges a collection into the file. A seed already there is replaced. Caller frees `text`.
pub fn importText(gpa: Allocator, arena: Allocator, text: []const u8, incoming: []const u8) Problem!Imported {
    // A plain list of addresses, one a line (as a seeds.txt is), is taken too.
    const theirs = list(arena, incoming) catch |e| switch (e) {
        error.BadFile => try lines(arena, incoming),
        else => return e,
    };
    var doc = try parse(gpa, text);
    defer doc.deinit();
    var r: Imported = .{ .text = &.{}, .added = 0, .updated = 0, .skipped = 0 };
    var total = (try list(arena, text)).len;
    for (theirs) |s| {
        const have = find(&doc, s.url) != null;
        if (!have and total >= max_seeds) return error.Full;
        change(&doc, .{ .save = s }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                r.skipped += 1;
                continue;
            },
        };
        if (have) r.updated += 1 else {
            r.added += 1;
            total += 1;
        }
    }
    r.text = try written(gpa, &doc);
    return r;
}

/// The seeds of a plain seeds file: an address a line, `sitemap ` before a sitemap, `#` comments. Anything else in it
/// means it is not such a list.
fn lines(arena: Allocator, text: []const u8) Problem![]const Seed {
    if (text.len > max_bytes) return error.BadFile;
    var out: std.ArrayList(Seed) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.indexOf(u8, line, " #")) |h| line = std.mem.trim(u8, line[0..h], " \t");
        if (line.len == 0 or line[0] == '#') continue;
        const sitemap = std.mem.startsWith(u8, line, "sitemap ");
        if (sitemap) line = std.mem.trim(u8, line[8..], " \t");
        if (!validUrl(line) or out.items.len >= max_seeds) return error.BadFile;
        try out.append(arena, .{ .url = line, .sitemap = sitemap });
    }
    return out.items;
}

const testing = std.testing;

test "seeds are added, changed, moved, switched off and removed, and comments stay" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: []const u8 = "# my seeds\n[[site]]\nurl = \"https://example.org/\"\n";
    const edits = [_]Edit{
        .{ .save = .{ .url = "https://example.net/", .category = "law", .name = "Law", .depth = 2, .priority = 5 } },
        .{ .save = .{ .url = "https://example.org/", .category = "law" } },
        .{ .set_enabled = .{ .url = "https://example.net/", .enabled = false } },
    };
    for (edits) |e| {
        const next = try apply(testing.allocator, text, e);
        defer testing.allocator.free(next);
        text = try a.dupe(u8, next);
    }
    try testing.expect(std.mem.indexOf(u8, text, "# my seeds") != null);
    const got = try list(a, text);
    try testing.expectEqual(@as(usize, 2), got.len);
    for (got) |s| try testing.expectEqualStrings("law", s.category);
    try testing.expectEqualStrings("https://example.net/", got[0].url);
    try testing.expect(!got[0].enabled);
    try testing.expectEqual(@as(?u32, 2), got[0].depth);
    const less = try apply(testing.allocator, text, .{ .delete = "https://example.net/" });
    defer testing.allocator.free(less);
    try testing.expectEqual(@as(usize, 1), (try list(a, less)).len);
    try testing.expectError(error.NotFound, apply(testing.allocator, text, .{ .delete = "https://nowhere/" }));
    try testing.expectError(error.BadUrl, apply(testing.allocator, text, .{ .save = .{ .url = "file:///etc/passwd" } }));
    try testing.expectError(error.BadCategory, apply(testing.allocator, text, .{ .save = .{ .url = "https://x.org/", .category = "a b" } }));
}

test "a collection moves to another install with the known keys only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mine = "[[law.site]]\nurl = \"https://a.org/\"\nname = \"A\"\nignore_robots = true\nallow_private_addresses = true\n[[site]]\nurl = \"https://b.org/\"\n";
    const out = try exportText(testing.allocator, a, mine, "law");
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "b.org") == null);
    try testing.expect(std.mem.indexOf(u8, out, "ignore_robots") == null);
    const theirs = try importText(testing.allocator, a, "", mine);
    defer testing.allocator.free(theirs.text);
    try testing.expectEqual(@as(usize, 2), theirs.added);
    try testing.expect(std.mem.indexOf(u8, theirs.text, "ignore_robots") == null);
    try testing.expect(std.mem.indexOf(u8, theirs.text, "private") == null);
    const again = try importText(testing.allocator, a, theirs.text, out);
    defer testing.allocator.free(again.text);
    try testing.expectEqual(@as(usize, 1), again.updated);
    try testing.expectEqual(@as(usize, 0), again.added);
    const plain = try importText(testing.allocator, a, "", "# list\nhttps://c.org/\nsitemap https://c.org/map.xml  # all\n");
    defer testing.allocator.free(plain.text);
    try testing.expectEqual(@as(usize, 2), plain.added);
    try testing.expectError(error.BadFile, importText(testing.allocator, a, "", "not a list"));
}
