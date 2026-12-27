//! Two collections that have no single listing (`dksearch download church-texts` and `state-codes`, ADR 0097).
//!
//! Church texts: a catalogue of works (`assets/church_texts.json`), each found by a title and author search of the
//! Internet Archive, or named at CCEL, Project Gutenberg or Wikimedia Commons. Only public scans of editions dated
//! 1930 or earlier are taken. State codes: the official codes Public.Resource.Org put on the Internet Archive, their
//! text files only. Both say which files to fetch; `legaldl.fetch` fetches them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const catalogue_json = @embedFile("assets/church_texts.json");

/// The last year of an edition that is taken.
const cutoff = 1930;
/// The most works taken from one author's search, and from one of the optional wider searches.
const multi_cap = 60;
const discovery_cap = 30;
/// Search results read for one work, 100 a page.
const max_pages = 6;

const ia = "https://archive.org";

pub const Work = struct {
    key: []const u8,
    /// The top folder, then the shelf under it.
    group: []const u8,
    shelf: []const u8,
    title: []const u8,
    kind: []const u8 = "",
    tradition: []const u8 = "",
    earliest: u16 = 1400,
    query: []const u8 = "",
    /// Volumes of a series; 0 for one work.
    expected: u16 = 0,
    ccel: []const u8 = "",
    ids: []const []const u8 = &.{},
    /// Names one of which the item's author must hold.
    by: []const []const u8 = &.{},
    /// Volume and file name of chosen Wikimedia Commons scans.
    commons: ?Value = null,
    multi: bool = false,
    discovery: bool = false,
    gutenberg: u32 = 0,
    verify: bool = false,
    deep: bool = false,
};

pub const File = struct {
    url: []const u8,
    /// Where it goes, under the collection's folder.
    path: []const u8,
    title: []const u8,
    source: []const u8,
    /// The item's page at its publisher.
    page: []const u8 = "",
    date: []const u8 = "",
    rights: []const u8 = "",
};

/// How a text is read from the web: `get(context, arena, url)`. Tests give their own.
pub const Get = struct {
    context: *anyopaque,
    get: *const fn (context: *anyopaque, arena: Allocator, url: []const u8) Error![]const u8,

    fn text(g: Get, arena: Allocator, url: []const u8) Error![]const u8 {
        return g.get(g.context, arena, url);
    }

    fn json(g: Get, arena: Allocator, url: []const u8) Error!Value {
        const body = try g.text(arena, url);
        return std.json.parseFromSliceLeaky(Value, arena, body, .{}) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.BadListing,
        };
    }
};

pub const Error = error{ Network, Refused, BadListing, OutOfMemory };

pub fn catalogue(arena: Allocator) Allocator.Error![]const Work {
    return std.json.parseFromSliceLeaky([]const Work, arena, catalogue_json, .{ .ignore_unknown_fields = true }) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        // The catalogue is built into the program and a test reads it.
        else => unreachable,
    };
}

/// `*` stands for any run of characters.
pub fn matches(pattern: []const u8, key: []const u8) bool {
    const star = std.mem.indexOfScalar(u8, pattern, '*') orelse return std.mem.eql(u8, pattern, key);
    if (!std.mem.startsWith(u8, key, pattern[0..star])) return false;
    const rest = pattern[star + 1 ..];
    var at = star;
    while (at <= key.len) : (at += 1) if (matches(rest, key[at..])) return true;
    return false;
}

fn field(object: Value, name: []const u8) ?Value {
    return if (object == .object) object.object.get(name) else null;
}

/// A metadata value as text: the archive gives a string, a number or a list of them.
fn textOf(arena: Allocator, v: ?Value) Allocator.Error![]const u8 {
    return switch (v orelse return "") {
        .string => |s| s,
        .integer => |n| std.fmt.allocPrint(arena, "{d}", .{n}),
        .bool => |b| if (b) "true" else "false",
        .array => |a| blk: {
            var out: std.ArrayList(u8) = .empty;
            for (a.items) |item| if (item == .string) {
                if (out.items.len > 0) try out.appendSlice(arena, "; ");
                try out.appendSlice(arena, item.string);
            };
            break :blk out.items;
        },
        else => "",
    };
}

fn truth(s: []const u8) bool {
    for ([_][]const u8{ "true", "1", "yes" }) |t| if (std.ascii.eqlIgnoreCase(s, t)) return true;
    return false;
}

/// Lent, dark or marked as under copyright.
fn restricted(arena: Allocator, meta: Value) Allocator.Error!bool {
    if (truth(try textOf(arena, field(meta, "access-restricted-item"))) or truth(try textOf(arena, field(meta, "is_dark")))) return true;
    const colls = try textOf(arena, field(meta, "collection"));
    if (std.ascii.findIgnoreCase(colls, "printdisabled") != null or std.ascii.findIgnoreCase(colls, "inlibrary") != null) return true;
    for ([_][]const u8{ "rights", "licenseurl", "copyright", "usage" }) |name| {
        const said = try textOf(arena, field(meta, name));
        for ([_][]const u8{ "all rights reserved", "copyrighted", "in copyright", "permission required", "no download" }) |no|
            if (std.ascii.findIgnoreCase(said, no) != null) return true;
    }
    return false;
}

/// The year of an edition's own date (`1887`, `[1887?]`); null when it has none.
pub fn yearOf(date: []const u8) ?u16 {
    var s = std.mem.trim(u8, date, " \t");
    if (s.len > 0 and s[0] == '[') s = s[1..];
    if (s.len < 4 or (s.len > 4 and std.ascii.isDigit(s[4]))) return null;
    return std.fmt.parseInt(u16, s[0..4], 10) catch null;
}

fn roman(s: []const u8) ?u32 {
    if (s.len == 0 or s.len > 12) return null;
    var total: i32 = 0;
    for (s, 0..) |c, i| {
        const value = digit(c) orelse return null;
        const next: i32 = if (i + 1 < s.len) digit(s[i + 1]) orelse return null else 0;
        total += if (value < next) -value else value;
    }
    return if (total > 0) @intCast(total) else null;
}

fn digit(c: u8) ?i32 {
    return switch (std.ascii.toUpper(c)) {
        'I' => 1,
        'V' => 5,
        'X' => 10,
        'L' => 50,
        'C' => 100,
        'D' => 500,
        'M' => 1000,
        else => null,
    };
}

const Volume = struct { n: u32, part: u32 = 0 };

/// A number (or Roman numeral) at the start of `s`, then perhaps `-2` or `.2`.
fn volumeAt(s: []const u8) ?struct { v: Volume, len: usize } {
    var end: usize = 0;
    while (end < s.len and std.ascii.isDigit(s[end])) end += 1;
    var v: Volume = undefined;
    if (end > 0) {
        v = .{ .n = std.fmt.parseInt(u32, s[0..end], 10) catch return null };
    } else {
        while (end < s.len and digit(s[end]) != null) end += 1;
        if (end < s.len and std.ascii.isAlphabetic(s[end])) return null;
        v = .{ .n = roman(s[0..end]) orelse return null };
    }
    var at = end;
    while (at < s.len and s[at] == ' ') at += 1;
    if (at < s.len and std.mem.indexOfScalar(u8, ":./-", s[at]) != null) {
        at += 1;
        while (at < s.len and s[at] == ' ') at += 1;
        var stop = at;
        while (stop < s.len and std.ascii.isDigit(s[stop])) stop += 1;
        if (stop > at) {
            v.part = std.fmt.parseInt(u32, s[at..stop], 10) catch 0;
            end = stop;
        }
    }
    return .{ .v = v, .len = end };
}

/// The volume an item says it is, by its volume field or its title. Identifiers are not guessed from.
fn volumeOf(volume: []const u8, title: []const u8) ?Volume {
    var v = std.mem.trim(u8, volume, " ");
    if (v.len > 0) {
        for ([_][]const u8{ "volume", "vol.", "vol", "t." }) |lead| if (std.ascii.startsWithIgnoreCase(v, lead)) {
            v = std.mem.trimStart(u8, v[lead.len..], " ");
            break;
        };
        if (volumeAt(v)) |got| if (got.len == v.len) return got.v;
    }
    var i: usize = 0;
    while (i < title.len) : (i += 1) {
        if (i > 0 and std.ascii.isAlphabetic(title[i - 1])) continue;
        for ([_][]const u8{ "volumen", "volume", "vols", "vol", "tomus", "tome", "tomo", "band" }) |word| {
            if (!std.ascii.startsWithIgnoreCase(title[i..], word)) continue;
            var at = i + word.len;
            if (at < title.len and std.ascii.isAlphabetic(title[at])) continue;
            while (at < title.len and std.mem.indexOfScalar(u8, " .:", title[at]) != null) at += 1;
            if (volumeAt(title[at..])) |got| return got.v;
        }
    }
    return null;
}

/// Lower case, the common accents taken off, everything but letters and digits made one space.
fn folded(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var gap = false;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (i + len > s.len) break;
        var cp: u21 = if (len == 1) s[i] else std.unicode.utf8Decode(s[i .. i + len]) catch ' ';
        i += len;
        cp = switch (cp) {
            'A'...'Z', 0x391...0x3A9, 0x410...0x42F => cp + 32,
            0xC0...0xC5, 0xE0...0xE5 => 'a',
            0xC7, 0xE7 => 'c',
            0xC8...0xCB, 0xE8...0xEB => 'e',
            0xCC...0xCF, 0xEC...0xEF => 'i',
            0xD1, 0xF1 => 'n',
            0xD2...0xD6, 0xD8, 0xF2...0xF6, 0xF8 => 'o',
            0xD9...0xDC, 0xF9...0xFC => 'u',
            else => cp,
        };
        // Combining accents vanish; spaces, punctuation and dashes part the words.
        if (cp >= 0x300 and cp <= 0x36F) continue;
        if ((cp < 128 and !std.ascii.isAlphanumeric(@intCast(cp))) or (cp >= 0x80 and cp < 0xC0) or (cp >= 0x2000 and cp < 0x2070)) {
            gap = out.items.len > 0;
            continue;
        }
        if (gap) try out.append(arena, ' ');
        gap = false;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch continue;
        try out.appendSlice(arena, buf[0..n]);
    }
    return out.items;
}

fn hasWord(words: []const u8, word: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, words, ' ');
    while (it.next()) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

/// Whether one of the names in `by` is wholly among the words of the item's author.
fn writtenBy(arena: Allocator, creator: []const u8, by: []const []const u8) Allocator.Error!bool {
    if (by.len == 0) return true;
    const have = try folded(arena, creator);
    for (by) |alias| {
        var words = std.mem.tokenizeScalar(u8, try folded(arena, alias), ' ');
        var any = false;
        while (words.next()) |w| {
            if (!hasWord(have, w)) break;
            any = true;
        } else if (any) return true;
    }
    return false;
}

/// A name fit for a file: letters, digits and `.()+-`, the rest `_`, at most `max` bytes.
fn safeName(arena: Allocator, s: []const u8, max: usize) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (c >= 0x80 or std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "._()+-", c) != null) {
            try out.append(arena, c);
        } else if (out.items.len > 0 and out.items[out.items.len - 1] != '_') try out.append(arena, '_');
    }
    var end = @min(out.items.len, max);
    while (end > 0 and end < out.items.len and (out.items[end] & 0xC0) == 0x80) end -= 1;
    const name = std.mem.trim(u8, out.items[0..end], "._");
    return if (name.len == 0) "untitled" else name;
}

fn encode(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_.~", c) != null) {
            try out.append(arena, c);
        } else try out.print(arena, "%{X:0>2}", .{c});
    }
    return out.items;
}

/// Where a file of `work` goes. A search that takes many editions names each by its own identifier.
fn pathOf(arena: Allocator, work: Work, identifier: []const u8, title: []const u8, volume: ?Volume, ext: []const u8) Allocator.Error![]const u8 {
    var name: std.ArrayList(u8) = .empty;
    if (work.multi) {
        try name.print(arena, "{s}__{s}_{x:0>10}", .{ try safeName(arena, title, 90), try safeName(arena, identifier, 70), std.hash.Wyhash.hash(0, identifier) & 0xff_ffff_ffff });
    } else try name.appendSlice(arena, try safeName(arena, work.key, 95));
    if (volume) |v| {
        try name.print(arena, "_vol_{d}", .{v.n});
        if (v.part > 0) try name.print(arena, "_part_{d}", .{v.part});
    }
    return std.fmt.allocPrint(arena, "{s}/{s}/{s}.{s}", .{ work.group, work.shelf, name.items, ext });
}

const Picked = struct { name: []const u8 };

/// The one file of an archive item worth keeping in the form `ext`: a PDF with a text layer before any other, then the
/// larger.
fn pickFile(arena: Allocator, meta: Value, ext: []const u8) Allocator.Error!?Picked {
    const files = field(meta, "files") orelse return null;
    if (files != .array) return null;
    var best: ?Picked = null;
    var best_score: [3]u64 = @splat(0);
    for (files.array.items) |f| {
        const name = try textOf(arena, field(f, "name"));
        const size = std.fmt.parseInt(u64, try textOf(arena, field(f, "size")), 10) catch 0;
        if (name.len == 0 or size == 0 or std.mem.indexOfAny(u8, name, "/\\") != null or truth(try textOf(arena, field(f, "private")))) continue;
        if (std.mem.eql(u8, ext, "pdf")) {
            if (!std.ascii.endsWithIgnoreCase(name, ".pdf")) continue;
            for ([_][]const u8{ "cover.pdf", "thumb.pdf", "sample.pdf", "preview.pdf" }) |no| if (std.ascii.endsWithIgnoreCase(name, no)) break;
        } else if (!std.ascii.endsWithIgnoreCase(name, "_djvu.txt") and !std.ascii.endsWithIgnoreCase(name, "_text.txt")) continue;
        if (std.ascii.endsWithIgnoreCase(name, "cover.pdf") or std.ascii.endsWithIgnoreCase(name, "thumb.pdf")) continue;
        const score = [3]u64{
            @intFromBool(std.ascii.findIgnoreCase(try textOf(arena, field(f, "format")), "text pdf") != null),
            @intFromBool(std.ascii.endsWithIgnoreCase(name, "_text.pdf")),
            size,
        };
        if (best == null or std.mem.order(u64, &score, &best_score) == .gt) {
            best = .{ .name = name };
            best_score = score;
        }
    }
    return best;
}

/// PDF first, or the text first when asked: text is far smaller.
fn forms(text_first: bool) [2][]const u8 {
    return if (text_first) .{ "txt", "pdf" } else .{ "pdf", "txt" };
}

/// The file of one archive item for `work`; null when it is restricted, by someone else, undated, too late, not the
/// volume asked for, or has nothing readable.
fn inspect(get: Get, arena: Allocator, work: Work, identifier: []const u8, volume: ?Volume, text_first: bool) Error!?File {
    const whole = try get.json(arena, try std.fmt.allocPrint(arena, ia ++ "/metadata/{s}", .{try encode(arena, identifier)}));
    const meta = field(whole, "metadata") orelse return null;
    if (try restricted(arena, meta) or !try writtenBy(arena, try textOf(arena, field(meta, "creator")), work.by)) return null;
    const date = try textOf(arena, field(meta, "date"));
    const year = yearOf(date) orelse return null;
    if (year < work.earliest or year > cutoff) return null;
    const title = try textOf(arena, field(meta, "title"));
    if (work.expected > 0) if (volume) |want| {
        const is = volumeOf(try textOf(arena, field(meta, "volume")), title) orelse return null;
        if (is.n != want.n or is.part != want.part) return null;
    };
    for (forms(text_first)) |ext| {
        const picked = try pickFile(arena, whole, ext) orelse continue;
        return .{
            .url = try std.fmt.allocPrint(arena, ia ++ "/download/{s}/{s}", .{ try encode(arena, identifier), try encode(arena, picked.name) }),
            .path = try pathOf(arena, work, identifier, title, volume, ext),
            .title = if (title.len > 0) title else work.title,
            .source = "Internet Archive",
            .page = try std.fmt.allocPrint(arena, ia ++ "/details/{s}", .{try encode(arena, identifier)}),
            .date = date,
            .rights = "Edition dated 1930 or earlier by the archive's record; check the title page.",
        };
    }
    return null;
}

const Found = struct { id: []const u8, title: []const u8, volume: ?Volume, exact: bool, institutional: bool, downloads: i64 };

fn better(_: void, a: Found, b: Found) bool {
    if (a.exact != b.exact) return a.exact;
    if (a.institutional != b.institutional) return a.institutional;
    if (a.downloads != b.downloads) return a.downloads > b.downloads;
    return std.mem.order(u8, a.id, b.id) == .lt;
}

/// The items a work's search finds that may be taken, the likeliest first.
fn search(get: Get, arena: Allocator, work: Work) Error![]const Found {
    const q = try std.fmt.allocPrint(arena, "mediatype:texts AND ({s}) AND date:[{d} TO {d}] AND NOT collection:printdisabled AND NOT collection:inlibrary", .{ work.query, work.earliest, cutoff });
    // The words of the title the search asks for.
    const phrase = if (std.mem.indexOf(u8, work.query, "title:\"")) |at| std.mem.sliceTo(work.query[at + 7 ..], '"') else "";
    var out: std.ArrayList(Found) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var page: u32 = 1;
    while (page <= max_pages) : (page += 1) {
        const url = try std.fmt.allocPrint(arena, ia ++ "/advancedsearch.php?q={s}&output=json&rows=100&page={d}&sort%5B%5D=downloads+desc" ++
            "&fl%5B%5D=identifier&fl%5B%5D=title&fl%5B%5D=creator&fl%5B%5D=date&fl%5B%5D=volume&fl%5B%5D=collection&fl%5B%5D=downloads&fl%5B%5D=rights&fl%5B%5D=licenseurl", .{ try encode(arena, q), page });
        const response = field(try get.json(arena, url), "response") orelse return error.BadListing;
        const docs = field(response, "docs") orelse return error.BadListing;
        if (docs != .array) return error.BadListing;
        for (docs.array.items) |d| {
            const id = try textOf(arena, field(d, "identifier"));
            if (id.len == 0 or (try seen.getOrPut(arena, id)).found_existing) continue;
            if (try restricted(arena, d) or !try writtenBy(arena, try textOf(arena, field(d, "creator")), work.by)) continue;
            const year = yearOf(try textOf(arena, field(d, "date"))) orelse continue;
            if (year < work.earliest or year > cutoff) continue;
            const title = try textOf(arena, field(d, "title"));
            const plain = if (std.ascii.startsWithIgnoreCase(title, "the ")) title[4..] else title;
            const colls = try textOf(arena, field(d, "collection"));
            try out.append(arena, .{
                .id = id,
                .title = title,
                .volume = volumeOf(try textOf(arena, field(d, "volume")), title),
                .exact = phrase.len > 0 and (std.ascii.startsWithIgnoreCase(title, phrase) or std.ascii.startsWithIgnoreCase(plain, phrase)),
                .institutional = for ([_][]const u8{ "americana", "toronto", "library_of_congress", "europeanlibraries", "robarts", "harvard", "princeton", "cornell", "pimslibrary" }) |lib| {
                    if (std.ascii.findIgnoreCase(colls, lib) != null) break true;
                } else false,
                .downloads = std.fmt.parseInt(i64, try textOf(arena, field(d, "downloads")), 10) catch 0,
            });
        }
        const total: i64 = if (field(response, "numFound")) |n| (if (n == .integer) n.integer else 0) else 0;
        if (@as(i64, page) * 100 >= total or docs.array.items.len == 0) break;
    }
    std.mem.sort(Found, out.items, {}, better);
    return out.items;
}

fn secondary(title: []const u8) bool {
    for ([_][]const u8{ "life of", "life and times of", "biography of", "letters to", "study of", "essays on", "memoir of", "vie de", "leben des", "vita di" }) |s|
        if (std.ascii.findIgnoreCase(title, s) != null) return true;
    return false;
}

/// An item that cannot be read is passed over: the next candidate may do.
fn tryInspect(get: Get, arena: Allocator, work: Work, id: []const u8, volume: ?Volume, text_first: bool) Allocator.Error!?File {
    return inspect(get, arena, work, id, volume, text_first) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn resolveArchive(get: Get, arena: Allocator, work: Work, text_first: bool, out: *std.ArrayList(File)) Error!void {
    if (work.expected == 0 and !work.multi) for (work.ids) |id| if (try tryInspect(get, arena, work, id, null, text_first)) |f| return out.append(arena, f);
    if (work.query.len == 0) return;
    const found = try search(get, arena, work);
    if (work.multi) {
        // One scan of each distinct title and volume.
        var done: std.StringHashMapUnmanaged(u8) = .empty;
        var taken: u32 = 0;
        const cap: u32 = if (work.discovery) discovery_cap else multi_cap;
        for (found) |d| {
            if (taken >= cap) break;
            if (d.title.len == 0 or (work.discovery and secondary(d.title))) continue;
            const v: Volume = d.volume orelse .{ .n = 0 };
            const key = try std.fmt.allocPrint(arena, "{s}\t{d}.{d}", .{ try folded(arena, d.title), v.n, v.part });
            const tried = try done.getOrPutValue(arena, key, 0);
            if (tried.value_ptr.* >= 5) continue;
            tried.value_ptr.* += 1;
            const f = try tryInspect(get, arena, work, d.id, d.volume, text_first) orelse continue;
            tried.value_ptr.* = 5;
            taken += 1;
            try out.append(arena, f);
        }
        return;
    }
    if (work.expected > 0) {
        var n: u32 = 1;
        while (n <= work.expected) : (n += 1) {
            // Each part of the volume there is, each from the first candidate that will do.
            var parts: std.StringHashMapUnmanaged(u8) = .empty;
            for (found) |d| {
                const v = d.volume orelse continue;
                if (v.n != n) continue;
                const tried = try parts.getOrPutValue(arena, try std.fmt.allocPrint(arena, "{d}", .{v.part}), 0);
                if (tried.value_ptr.* >= 10) continue;
                tried.value_ptr.* += 1;
                const f = try tryInspect(get, arena, work, d.id, v, text_first) orelse continue;
                tried.value_ptr.* = 10;
                try out.append(arena, f);
            }
        }
        return;
    }
    // One work, not every printing: a whole one before a numbered part.
    var whole = false;
    for (found) |d| whole = whole or d.volume == null;
    var tried: u32 = 0;
    for (found) |d| {
        if (whole and d.volume != null) continue;
        if (tried == 10) break;
        tried += 1;
        if (try tryInspect(get, arena, work, d.id, null, text_first)) |f| return out.append(arena, f);
    }
}

fn publicDomain(license: []const u8) bool {
    return std.ascii.findIgnoreCase(license, "public domain") != null or std.ascii.eqlIgnoreCase(license, "cc0") or std.ascii.eqlIgnoreCase(license, "pdm");
}

const Commons = struct { url: []const u8, page: []const u8, ext: []const u8, license: []const u8, date: []const u8 };

/// A page of a Commons answer, if its file is public domain, a PDF and dated no later than the cutoff.
fn commonsFile(arena: Allocator, page: Value) Allocator.Error!?Commons {
    const infos = field(page, "imageinfo") orelse return null;
    if (infos != .array or infos.array.items.len == 0) return null;
    const info = infos.array.items[0];
    const meta = field(info, "extmetadata") orelse return null;
    const license = try textOf(arena, if (field(meta, "LicenseShortName")) |v| field(v, "value") else null);
    const url = try textOf(arena, field(info, "url"));
    if (!publicDomain(license) or !std.mem.startsWith(u8, url, "https://upload.wikimedia.org/") or !std.ascii.endsWithIgnoreCase(url, ".pdf")) return null;
    const date = try textOf(arena, if (field(meta, "DateTimeOriginal")) |v| field(v, "value") else null);
    var i: usize = 0;
    while (i + 4 <= date.len) : (i += 1) {
        const year = std.fmt.parseInt(u16, date[i .. i + 4], 10) catch continue;
        if (year >= 1500 and year < 2100) {
            if (year > cutoff) return null;
            break;
        }
    }
    return .{ .url = url, .page = try textOf(arena, field(info, "descriptionurl")), .ext = "pdf", .license = license, .date = date };
}

const commons_api = "https://commons.wikimedia.org/w/api.php?action=query&format=json&prop=imageinfo&iiprop=url%7Csize%7Cmime%7Cextmetadata&iiextmetadatafilter=LicenseShortName%7CDateTimeOriginal";

fn resolveCommons(get: Get, arena: Allocator, work: Work, out: *std.ArrayList(File)) Error!void {
    const chosen = work.commons.?;
    if (chosen != .object) return;
    var it = chosen.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .string) continue;
        const title = try std.fmt.allocPrint(arena, "File:{s}", .{entry.value_ptr.string});
        const whole = try get.json(arena, try std.fmt.allocPrint(arena, commons_api ++ "&titles={s}", .{try encode(arena, title)}));
        const query = field(whole, "query") orelse continue;
        const pages = field(query, "pages") orelse continue;
        if (pages != .object) continue;
        for (pages.object.values()) |page| {
            const f = try commonsFile(arena, page) orelse continue;
            const n = std.fmt.parseInt(u32, entry.key_ptr.*, 10) catch 0;
            try out.append(arena, .{
                .url = f.url,
                .path = try pathOf(arena, work, title, work.title, if (n > 0) .{ .n = n } else null, f.ext),
                .title = work.title,
                .source = "Wikimedia Commons",
                .page = f.page,
                .date = f.date,
                .rights = f.license,
            });
        }
    }
}

/// Migne's two Patrologiae, volume by volume, from Wikimedia Commons; gaps in the Greek from an archive item.
fn resolveMigne(get: Get, arena: Allocator, work: Work, out: *std.ArrayList(File)) Error!void {
    const greek = std.mem.eql(u8, work.key, "migne-pg");
    const name = if (greek) "Patrologia Graeca" else "Patrologia Latina";
    const prefix = if (greek) name ++ " Vol. " else name ++ " ";
    var have: std.StringHashMapUnmanaged(void) = .empty;
    const got = try arena.alloc(bool, work.expected + 1);
    @memset(got, false);
    var more: []const u8 = "";
    var rounds: u32 = 0;
    while (rounds < 50) : (rounds += 1) {
        const whole = try get.json(arena, try std.fmt.allocPrint(arena, commons_api ++ "&generator=allpages&gapnamespace=6&gaplimit=100&gapprefix={s}{s}", .{ try encode(arena, prefix), more }));
        if (field(whole, "query")) |query| if (field(query, "pages")) |pages| if (pages == .object) for (pages.object.values()) |page| {
            var title = try textOf(arena, field(page, "title"));
            if (!std.mem.startsWith(u8, title, "File:" ++ "Patrologia ")) continue;
            title = title["File:".len..];
            if (!std.mem.startsWith(u8, title, name ++ " ")) continue;
            var rest = title[name.len + 1 ..];
            if (std.mem.startsWith(u8, rest, "Vol. ")) rest = rest["Vol. ".len..];
            const at = volumeAt(rest) orelse continue;
            if (at.v.n == 0 or at.v.n > work.expected) continue;
            const f = try commonsFile(arena, page) orelse continue;
            const path = try pathOf(arena, work, title, title, at.v, f.ext);
            if ((try have.getOrPut(arena, path)).found_existing) continue;
            got[at.v.n] = true;
            try out.append(arena, .{ .url = f.url, .path = path, .title = title, .source = "Wikimedia Commons", .page = f.page, .date = f.date, .rights = f.license });
        };
        const next = if (field(whole, "continue")) |c| c else break;
        if (next != .object) break;
        var params: std.ArrayList(u8) = .empty;
        for (next.object.keys(), next.object.values()) |k, v| try params.print(arena, "&{s}={s}", .{ try encode(arena, k), try encode(arena, try textOf(arena, v)) });
        more = params.items;
    }
    if (!greek) return;
    const item = try get.json(arena, ia ++ "/metadata/patrologia-volumes");
    const meta = field(item, "metadata") orelse return;
    if (try restricted(arena, meta)) return;
    const files = field(item, "files") orelse return;
    if (files != .array) return;
    for (files.array.items) |f| {
        const file = try textOf(arena, field(f, "name"));
        // `012.pdf`, `012a.pdf`
        if (file.len < 7 or !std.ascii.endsWithIgnoreCase(file, ".pdf") or truth(try textOf(arena, field(f, "private")))) continue;
        const n = std.fmt.parseInt(u32, file[0..3], 10) catch continue;
        if (n == 0 or n > work.expected or got[n]) continue;
        const rest = file[3 .. file.len - 4];
        if (rest.len > 1 or (rest.len == 1 and !std.ascii.isLower(rest[0]))) continue;
        const v: Volume = .{ .n = n, .part = if (rest.len == 1) rest[0] - 'a' + 1 else 0 };
        try out.append(arena, .{
            .url = try std.fmt.allocPrint(arena, ia ++ "/download/patrologia-volumes/{s}", .{try encode(arena, file)}),
            .path = try pathOf(arena, work, file, work.title, v, "pdf"),
            .title = try std.fmt.allocPrint(arena, "Patrologia Graeca vol. {d}", .{n}),
            .source = "Internet Archive",
            .page = ia ++ "/details/patrologia-volumes",
            .rights = "Scan of Migne's edition of 1857-1866; the archive gives it no date of its own. Check the title page.",
        });
    }
}

/// The files that make up `work`, found now. Empty when nothing that may be taken was found.
pub fn resolve(get: Get, arena: Allocator, work: Work, text_first: bool) Error![]const File {
    var out: std.ArrayList(File) = .empty;
    if (work.commons != null) {
        try resolveCommons(get, arena, work, &out);
        return out.items;
    }
    if (!work.multi) {
        if (work.gutenberg > 0 and (text_first or work.query.len == 0 or !work.verify)) {
            const page = try std.fmt.allocPrint(arena, "https://www.gutenberg.org/ebooks/{d}", .{work.gutenberg});
            const stated = !work.verify or std.ascii.findIgnoreCase(try get.text(arena, page), "public domain in the usa") != null;
            if (stated) {
                try out.append(arena, .{
                    .url = try std.fmt.allocPrint(arena, "https://www.gutenberg.org/cache/epub/{d}/pg{d}.txt", .{ work.gutenberg, work.gutenberg }),
                    .path = try pathOf(arena, work, "", work.title, null, "txt"),
                    .title = work.title,
                    .source = "Project Gutenberg",
                    .page = page,
                    .rights = "Public domain in the United States; keep Project Gutenberg's notices.",
                });
                return out.items;
            }
        }
        if (work.ccel.len > 0) {
            const at = if (std.mem.indexOfScalar(u8, work.ccel, '/') != null) work.ccel else try std.fmt.allocPrint(arena, "s/schaff/{s}", .{work.ccel});
            const slug = at[std.mem.lastIndexOfScalar(u8, at, '/').? + 1 ..];
            const ext = forms(text_first)[0];
            try out.append(arena, .{
                .url = try std.fmt.allocPrint(arena, "https://ccel.org/ccel/{s}/cache/{s}.{s}", .{ at, slug, ext }),
                .path = try pathOf(arena, work, slug, work.title, null, ext),
                .title = work.title,
                .source = "CCEL",
                .page = try std.fmt.allocPrint(arena, "https://ccel.org/ccel/{s}.html", .{at[std.mem.indexOfScalar(u8, at, '/').? + 1 ..]}),
                .rights = "An old translation in CCEL's electronic edition, for personal, educational or non-profit use.",
            });
            return out.items;
        }
        if (std.mem.startsWith(u8, work.key, "migne-")) {
            try resolveMigne(get, arena, work, &out);
            return out.items;
        }
    }
    try resolveArchive(get, arena, work, text_first, &out);
    return out.items;
}

/// The states whose codes the collection holds, by how its items are named.
const state_prefixes = [_]struct { []const u8, []const u8 }{
    .{ "mississippi", "ms" },      .{ "mscode", "ms" },  .{ "arkansas", "ar" },  .{ "arcode", "ar" },         .{ "arcodein", "ar" },
    .{ "officialcodeofge", "ga" }, .{ "idaho", "id" },   .{ "ogvlawid", "id" },  .{ "gov.law.id", "id" },     .{ "tenn", "tn" },
    .{ "tncode", "tn" },           .{ "tnrules", "tn" }, .{ "newmexico", "nm" }, .{ "westslouisiana", "la" },
};

/// The state an item of the state codes collection is about; null for one that names none.
pub fn stateOf(identifier: []const u8) ?[]const u8 {
    for (state_prefixes) |p| if (std.mem.startsWith(u8, identifier, p[0])) return p[1];
    for ([_][]const u8{ "govlaw", "gov." }) |lead| {
        if (!std.mem.startsWith(u8, identifier, lead) or identifier.len < lead.len + 2) continue;
        const code = identifier[lead.len..][0..2];
        if (std.mem.eql(u8, code, "ad")) return null;
        return code;
    }
    return null;
}

/// The identifiers of the collection's items for `states` (all of them when empty).
pub fn stateItems(get: Get, arena: Allocator, states: []const []const u8) Error![]const []const u8 {
    const whole = try get.json(arena, ia ++ "/advancedsearch.php?q=collection%3Agovlaw&fl%5B%5D=identifier&rows=5000&output=json&sort%5B%5D=identifier+asc");
    const response = field(whole, "response") orelse return error.BadListing;
    const docs = field(response, "docs") orelse return error.BadListing;
    if (docs != .array) return error.BadListing;
    var out: std.ArrayList([]const u8) = .empty;
    for (docs.array.items) |d| {
        const id = try textOf(arena, field(d, "identifier"));
        if (id.len == 0) continue;
        if (states.len > 0) {
            const state = stateOf(id) orelse continue;
            for (states) |want| {
                if (std.ascii.eqlIgnoreCase(want, state)) break;
            } else continue;
        }
        try out.append(arena, id);
    }
    return out.items;
}

const text_forms = [_][]const u8{ ".html", ".htm", ".odt", ".epub", "_djvu.txt", ".txt" };

/// The readable files of one item: of each work in it, the best form of its text, and with `pdf` its PDF too. Page
/// images are left.
pub fn stateFiles(get: Get, arena: Allocator, identifier: []const u8, pdf: bool) Error![]const File {
    const whole = try get.json(arena, try std.fmt.allocPrint(arena, ia ++ "/metadata/{s}", .{try encode(arena, identifier)}));
    const meta = field(whole, "metadata") orelse return &.{};
    if (truth(try textOf(arena, field(meta, "access-restricted-item")))) return &.{};
    const files = field(whole, "files") orelse return &.{};
    if (files != .array) return &.{};
    const title = try textOf(arena, field(meta, "title"));
    const Best = struct { name: []const u8, rank: usize };
    var best: std.StringArrayHashMapUnmanaged(Best) = .empty;
    var pdfs: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    for (files.array.items) |f| {
        const name = try textOf(arena, field(f, "name"));
        if (name.len == 0 or name[0] == '/' or std.mem.indexOf(u8, name, "..") != null or std.mem.indexOfScalar(u8, name, '\\') != null) continue;
        if (truth(try textOf(arena, field(f, "private")))) continue;
        // What the archive makes from a scan besides its text.
        for ([_][]const u8{ "_hocr_searchtext.txt", "_hocr.html", "_chocr.html", "_meta.txt" }) |made| {
            if (std.ascii.endsWithIgnoreCase(name, made)) break;
        } else {
            if (pdf and std.ascii.endsWithIgnoreCase(name, ".pdf")) {
                // Of a scan's PDF and the same with its text, the one with text.
                var stem = name[0 .. name.len - ".pdf".len];
                const with_text = std.ascii.endsWithIgnoreCase(stem, "_text");
                if (with_text) stem = stem[0 .. stem.len - "_text".len];
                const slot = try pdfs.getOrPut(arena, stem);
                if (!slot.found_existing or with_text) slot.value_ptr.* = name;
                continue;
            }
            const rank = for (text_forms, 0..) |end, i| {
                if (std.ascii.endsWithIgnoreCase(name, end)) break i;
            } else continue;
            const stem = name[0 .. name.len - text_forms[rank].len];
            const slot = try best.getOrPut(arena, stem);
            if (!slot.found_existing or rank < slot.value_ptr.rank) slot.value_ptr.* = .{ .name = name, .rank = rank };
        }
    }
    var names: std.ArrayList([]const u8) = .empty;
    for (best.values()) |b| try names.append(arena, b.name);
    try names.appendSlice(arena, pdfs.values());
    var out: std.ArrayList(File) = .empty;
    for (names.items) |chosen| {
        var address: std.ArrayList(u8) = .empty;
        var path: std.ArrayList(u8) = .empty;
        var parts = std.mem.splitScalar(u8, chosen, '/');
        while (parts.next()) |part| {
            try address.print(arena, "/{s}", .{try encode(arena, part)});
            try path.print(arena, "/{s}", .{try safeName(arena, part, 180)});
        }
        try out.append(arena, .{
            .url = try std.fmt.allocPrint(arena, ia ++ "/download/{s}{s}", .{ try encode(arena, identifier), address.items }),
            .path = try std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ stateOf(identifier) orelse "other", try safeName(arena, identifier, 100), path.items }),
            .title = title,
            .source = "Internet Archive (Public.Resource.Org)",
            .page = try std.fmt.allocPrint(arena, ia ++ "/details/{s}", .{try encode(arena, identifier)}),
            .date = try textOf(arena, field(meta, "date")),
        });
    }
    return out.items;
}

const testing = std.testing;

/// Answers for the addresses that hold a marker.
const Canned = struct {
    answers: []const [2][]const u8,

    fn get(context: *anyopaque, _: Allocator, url: []const u8) Error![]const u8 {
        const self: *Canned = @ptrCast(@alignCast(context));
        for (self.answers) |a| if (std.mem.indexOf(u8, url, a[0]) != null) return a[1];
        return error.Refused;
    }

    fn reader(self: *Canned) Get {
        return .{ .context = self, .get = get };
    }
};

test "the built-in catalogue is read and its keys and names are usable" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const works = try catalogue(ar.allocator());
    try testing.expect(works.len > 1000);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (works) |w| {
        try testing.expect(!(try seen.getOrPut(ar.allocator(), w.key)).found_existing);
        try testing.expect(w.query.len > 0 or w.ccel.len > 0 or w.gutenberg > 0 or w.commons != null or std.mem.startsWith(u8, w.key, "migne-"));
        try testing.expect(std.mem.indexOf(u8, w.group, "..") == null and std.mem.indexOf(u8, w.shelf, "..") == null);
    }
    try testing.expect(matches("anf-*", "anf-01") and matches("*", "x") and !matches("anf-*", "npnf1-01") and !matches("anf", "anf-01"));
}

test "dates, volumes, authors and names are read as the catalogue means them" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expectEqual(@as(?u16, 1887), yearOf("[1887?]"));
    try testing.expectEqual(@as(?u16, 1887), yearOf("1887-01-01"));
    try testing.expect(yearOf("18870") == null and yearOf("c. 1887") == null and yearOf("") == null);
    try testing.expectEqual(Volume{ .n = 3 }, volumeOf("vol. III", "x").?);
    try testing.expectEqual(Volume{ .n = 2, .part = 1 }, volumeOf("2-1", "x").?);
    try testing.expectEqual(Volume{ .n = 4 }, volumeOf("", "Summa theologica, Vol. 4").?);
    try testing.expectEqual(Volume{ .n = 2 }, volumeOf("", "Opera, tomus II").?);
    try testing.expect(volumeOf("", "A husband volunteers") == null);
    try testing.expect(try writtenBy(a, "Aquinas, Thomas, Saint, 1225?-1274", &.{"Thomas Aquinas"}));
    try testing.expect(!try writtenBy(a, "Thomas, John", &.{"Thomas Aquinas"}));
    try testing.expect(try writtenBy(a, "Solovyév, Vladimir", &.{"solovyev"}));
    try testing.expectEqualStrings("St._John_(Chrysostom)", try safeName(a, " St. John (Chrysostom)/?", 95));
    try testing.expectEqualStrings("untitled", try safeName(a, "../..", 95));
}

test "a search takes the public, dated, best-matching scan and prefers PDF unless text is asked for" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var canned: Canned = .{ .answers = &.{
        .{
            "advancedsearch",
            \\{"response":{"numFound":3,"docs":[
            \\{"identifier":"lent","title":"Creeds of Christendom","date":"1877","collection":["inlibrary"]},
            \\{"identifier":"late","title":"Creeds of Christendom","date":"1990"},
            \\{"identifier":"good","title":"The creeds of Christendom","date":"1877","collection":["americana"],"downloads":5}]}}
        },
        .{
            "metadata/good",
            \\{"metadata":{"title":"The creeds of Christendom","date":"1877"},"files":[
            \\{"name":"good_bw.pdf","size":"900"},{"name":"good.pdf","size":"500","format":"Text PDF"},
            \\{"name":"good_djvu.txt","size":"10"},{"name":"secret.pdf","size":"9999","private":"true"}]}
        },
    } };
    const work: Work = .{ .key = "creeds", .group = "02", .shelf = "03", .title = "Creeds", .earliest = 1800, .query = "title:\"creeds of christendom\"" };
    const got = try resolve(canned.reader(), a, work, false);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("https://archive.org/download/good/good.pdf", got[0].url);
    try testing.expectEqualStrings("02/03/creeds.pdf", got[0].path);
    const text = try resolve(canned.reader(), a, work, true);
    try testing.expectEqualStrings("02/03/creeds.txt", text[0].path);
}

test "a work named at CCEL needs no search" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    var canned: Canned = .{ .answers = &.{} };
    const got = try resolve(canned.reader(), ar.allocator(), .{ .key = "anf-01", .group = "01", .shelf = "01", .title = "t", .ccel = "anf01" }, false);
    try testing.expectEqualStrings("https://ccel.org/ccel/s/schaff/anf01/cache/anf01.pdf", got[0].url);
    try testing.expectEqualStrings("https://ccel.org/ccel/schaff/anf01.html", got[0].page);
}

test "state codes: items by state, and the best text of each work without its page images" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expectEqualStrings("ga", stateOf("govlawgacode422009").?);
    try testing.expectEqualStrings("tn", stateOf("gov.tn.tca").?);
    try testing.expectEqualStrings("id", stateOf("gov.law.id.code.39").?);
    try testing.expectEqualStrings("ms", stateOf("mscodevol100unse").?);
    try testing.expect(stateOf("state.regulations.bulk") == null and stateOf("govlawadvance2013leg01") == null);
    var canned: Canned = .{ .answers = &.{
        .{
            "advancedsearch",
            \\{"response":{"docs":[{"identifier":"gov.tn.tca"},{"identifier":"govlawgacode422009"}]}}
        },
        .{
            "metadata/gov.tn.tca",
            \\{"metadata":{"title":"Tennessee Code"},"files":[
            \\{"name":"t01/a.rtf"},{"name":"t01/a.odt"},{"name":"t01/a.html"},{"name":"scan_jp2.zip"},
            \\{"name":"b_djvu.txt"},{"name":"b_hocr_searchtext.txt"},{"name":"b_hocr.html"},{"name":"b.pdf_meta.txt"},{"name":"b.pdf"},{"name":"../x.html"}]}
        },
    } };
    try testing.expectEqual(@as(usize, 1), (try stateItems(canned.reader(), a, &.{"tn"})).len);
    const files = try stateFiles(canned.reader(), a, "gov.tn.tca", false);
    try testing.expectEqual(@as(usize, 2), files.len);
    try testing.expectEqualStrings("tn/gov.tn.tca/t01/a.html", files[0].path);
    try testing.expectEqualStrings("https://archive.org/download/gov.tn.tca/b_djvu.txt", files[1].url);
    const with_pdf = try stateFiles(canned.reader(), a, "gov.tn.tca", true);
    try testing.expectEqual(@as(usize, 3), with_pdf.len);
    try testing.expectEqualStrings("tn/gov.tn.tca/b.pdf", with_pdf[2].path);
}
