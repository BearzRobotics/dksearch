//! StarDict dictionaries, read where they are: a headword's definition, exactly, without importing anything
//! (docs/decisions/0145). `.ifo`, `.idx` and `.dict` or `.dict.dz` (dictzip, read a chunk at a time). The files are
//! untrusted: every offset and size is checked.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

pub const Dictionary = struct {
    name: []const u8,
    /// The path without `.ifo`.
    base: []const u8,
    /// `sametypesequence`: `x` XDXF, `h` HTML, `m` text; 0 when each entry says its own.
    kind: u8,
    compressed: bool,
};

const max_dictionaries = 64;
const max_depth = 3;
const max_index = 96 * 1024 * 1024;
const max_definition = 1024 * 1024;
/// Homographs of one word.
const max_entries = 8;

/// The dictionaries under `dir`, by name. A second copy of one is passed over.
pub fn find(arena: Allocator, io: Io, dir_path: []const u8) Allocator.Error![]const Dictionary {
    var out: std.ArrayList(Dictionary) = .empty;
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return out.items;
    defer dir.close(io);
    var walker = dir.walkSelectively(arena) catch return error.OutOfMemory;
    var seen: usize = 0;
    while (walker.next(io) catch null) |entry| {
        seen += 1;
        if (seen > 20_000 or out.items.len >= max_dictionaries) break;
        if (entry.basename.len == 0 or entry.basename[0] == '.') continue;
        if (entry.kind == .directory) {
            if (std.mem.count(u8, entry.path, "/") < max_depth) walker.enter(io, entry) catch {};
            continue;
        }
        if (!std.mem.endsWith(u8, entry.basename, ".ifo")) continue;
        const base = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir_path, entry.path[0 .. entry.path.len - 4] });
        const info = Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(arena, "{s}.ifo", .{base}), arena, .limited(64 * 1024)) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            continue;
        };
        var name: []const u8 = "";
        var kind: u8 = 0;
        var wide = false;
        var lines = std.mem.splitScalar(u8, info, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (std.mem.startsWith(u8, line, "bookname=")) name = line["bookname=".len..];
            if (std.mem.startsWith(u8, line, "sametypesequence=") and line.len > "sametypesequence=".len) kind = line["sametypesequence=".len];
            if (std.mem.eql(u8, line, "idxoffsetbits=64")) wide = true;
        }
        if (name.len == 0 or wide or !std.unicode.utf8ValidateSlice(name)) continue;
        for (out.items) |have| {
            if (std.mem.eql(u8, have.name, name)) break;
        } else {
            const compressed = exists(io, try std.fmt.allocPrint(arena, "{s}.dict.dz", .{base}));
            if (!compressed and !exists(io, try std.fmt.allocPrint(arena, "{s}.dict", .{base}))) continue;
            if (!exists(io, try std.fmt.allocPrint(arena, "{s}.idx", .{base}))) continue;
            try out.append(arena, .{ .name = name, .base = base, .kind = kind, .compressed = compressed });
        }
    }
    std.mem.sort(Dictionary, out.items, {}, struct {
        fn less(_: void, a: Dictionary, b: Dictionary) bool {
            return std.ascii.lessThanIgnoreCase(a.name, b.name);
        }
    }.less);
    return out.items;
}

fn exists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// A dictionary's name without the part number of one split in two (`... 2nd Ed. P1`).
pub fn title(name: []const u8) []const u8 {
    var end = name.len;
    while (end > 0 and std.ascii.isDigit(name[end - 1])) end -= 1;
    if (end == name.len or !std.mem.endsWith(u8, name[0..end], " P")) return name;
    return name[0 .. end - 2];
}

/// The definitions under `word` (case ignored), as written; null when it has none or cannot be read.
pub fn lookup(arena: Allocator, io: Io, d: Dictionary, word: []const u8) Allocator.Error!?[]const u8 {
    const index = Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(arena, "{s}.idx", .{d.base}), arena, .limited(max_index)) catch |e| {
        return if (e == error.OutOfMemory) error.OutOfMemory else null;
    };
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var found: usize = 0;
    while (std.mem.findScalarPos(u8, index, i, 0)) |end| {
        if (end + 9 > index.len) break;
        const head = index[i..end];
        i = end + 9;
        if (!std.ascii.eqlIgnoreCase(head, word)) continue;
        const offset = std.mem.readInt(u32, index[end + 1 ..][0..4], .big);
        const size = std.mem.readInt(u32, index[end + 5 ..][0..4], .big);
        if (size == 0 or size > max_definition or out.items.len + size > max_definition) continue;
        var text = read(arena, io, d, offset, size) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        // Without one kind for all, each entry begins with its own.
        if (d.kind == 0 and text.len > 0) text = std.mem.sliceTo(text[1..], 0);
        if (out.items.len > 0) try out.appendSlice(arena, "\n\n");
        try out.appendSlice(arena, text);
        found += 1;
        if (found == max_entries) break;
    }
    return if (out.items.len > 0) out.items else null;
}

fn read(arena: Allocator, io: Io, d: Dictionary, offset: u64, size: u32) ![]const u8 {
    const path = try std.fmt.allocPrint(arena, "{s}.dict{s}", .{ d.base, if (d.compressed) ".dz" else "" });
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const out = try arena.alloc(u8, size);
    if (!d.compressed) {
        if (try file.readPositionalAll(io, out, offset) != size) return error.Corrupt;
        return out;
    }
    var head: [12]u8 = undefined;
    if (try file.readPositionalAll(io, &head, 0) != head.len or head[0] != 0x1f or head[1] != 0x8b or head[2] != 8 or head[3] & 4 == 0) return error.Corrupt;
    const flags = head[3];
    const extra = try arena.alloc(u8, std.mem.readInt(u16, head[10..12], .little));
    if (try file.readPositionalAll(io, extra, head.len) != extra.len) return error.Corrupt;
    // The `RA` field: the size a chunk unpacks to, and each chunk's size packed.
    var at: usize = 0;
    const table = while (at + 4 <= extra.len) {
        const len = std.mem.readInt(u16, extra[at + 2 ..][0..2], .little);
        if (at + 4 + len > extra.len) return error.Corrupt;
        if (extra[at] == 'R' and extra[at + 1] == 'A') break extra[at + 4 ..][0..len];
        at += 4 + @as(usize, len);
    } else return error.Corrupt;
    if (table.len < 6) return error.Corrupt;
    const chunk: u64 = std.mem.readInt(u16, table[2..4], .little);
    const count: usize = std.mem.readInt(u16, table[4..6], .little);
    if (chunk == 0 or table.len < 6 + 2 * count) return error.Corrupt;
    // The name and comment of a gzip file stand between the header and the data.
    var data: u64 = head.len + extra.len;
    for ([_]u8{ 8, 16 }) |flag| {
        if (flags & flag == 0) continue;
        var byte: [1]u8 = undefined;
        while (true) {
            if (data > 1 << 20 or try file.readPositionalAll(io, &byte, data) != 1) return error.Corrupt;
            data += 1;
            if (byte[0] == 0) break;
        }
    }
    if (flags & 2 != 0) data += 2;

    const window = try arena.alloc(u8, flate.max_window_len);
    const unpacked = try arena.alloc(u8, chunk);
    var packed_at = data;
    var done: usize = 0;
    for (0..count) |n| {
        const packed_len = std.mem.readInt(u16, table[6 + 2 * n ..][0..2], .little);
        defer packed_at += packed_len;
        const start = n * chunk;
        if (start + chunk <= offset) continue;
        const bytes = try arena.alloc(u8, packed_len);
        if (try file.readPositionalAll(io, bytes, packed_at) != bytes.len) return error.Corrupt;
        var in: Io.Reader = .fixed(bytes);
        var stream = flate.Decompress.init(&in, .raw, window);
        // No more is asked for than is needed: a chunk does not end its stream.
        const need: usize = @intCast(@min(chunk, offset + size - start));
        try stream.reader.readSliceAll(unpacked[0..need]);
        const from: usize = @intCast(offset -| start);
        @memcpy(out[done..][0 .. need - from], unpacked[from..need]);
        done += need - from;
        if (done == size) return out;
    }
    return error.Corrupt;
}

/// A definition's words alone, for a model to read: no markup, at most `max` bytes.
pub fn plain(arena: Allocator, kind: u8, raw: []const u8, max: usize) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (!std.unicode.utf8ValidateSlice(raw)) return out.items;
    const marked = kind == 'x' or kind == 'h' or kind == 'g';
    var i: usize = 0;
    while (i < raw.len and out.items.len < max) {
        var c = raw[i];
        if (marked and c == '<') {
            i = 1 + (std.mem.findScalarPos(u8, raw, i, '>') orelse break);
            continue;
        }
        if (marked and c == '&') {
            for ([_]struct { []const u8, u8 }{ .{ "&amp;", '&' }, .{ "&lt;", '<' }, .{ "&gt;", '>' }, .{ "&quot;", '"' }, .{ "&apos;", '\'' } }) |e| {
                if (!std.mem.startsWith(u8, raw[i..], e[0])) continue;
                c = e[1];
                i += e[0].len;
                break;
            } else i += 1;
        } else i += 1;
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(arena, ' ');
        } else try out.append(arena, c);
    }
    // Cut between characters.
    var end = @min(out.items.len, max);
    while (end > 0 and end < out.items.len and (out.items[end] & 0xC0) == 0x80) end -= 1;
    while (end > 0 and !std.unicode.utf8ValidateSlice(out.items[0..end])) end -= 1;
    return out.items[0..end];
}

/// A definition as HTML that is safe to show: words escaped, and of the markup only bold, italic, lines and
/// indentation kept.
pub fn html(arena: Allocator, kind: u8, raw: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (!std.unicode.utf8ValidateSlice(raw)) return out.items;
    const marked = kind == 'x' or kind == 'h' or kind == 'g';
    var open: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (marked and c == '<') {
            const close = std.mem.findScalarPos(u8, raw, i, '>') orelse break;
            var tag = raw[i + 1 .. close];
            i = close + 1;
            const ending = std.mem.startsWith(u8, tag, "/");
            if (ending) tag = tag[1..];
            const name = tag[0 .. std.mem.indexOfAny(u8, tag, " /\t\r\n") orelse tag.len];
            const as: []const u8 = if (eqlAny(name, &.{ "b", "k" })) "b" else if (eqlAny(name, &.{ "i", "em" })) "i" else if (eqlAny(name, &.{ "blockquote", "div", "p" })) "div" else "";
            if (std.ascii.eqlIgnoreCase(name, "br") or std.ascii.eqlIgnoreCase(name, "li") and !ending) try out.appendSlice(arena, "<br>");
            if (as.len == 0 or std.mem.endsWith(u8, tag, "/")) continue;
            if (!ending) {
                if (open.items.len >= 32) continue;
                try open.append(arena, as);
                try out.print(arena, "<{s}>", .{as});
            } else {
                // Only what was opened here is closed, and in its order.
                var n = open.items.len;
                while (n > 0 and !std.mem.eql(u8, open.items[n - 1], as)) n -= 1;
                if (n == 0) continue;
                while (open.items.len >= n) try out.print(arena, "</{s}>", .{open.pop().?});
            }
            continue;
        }
        if (marked and c == '&') if (std.mem.findScalarPos(u8, raw, i, ';')) |semi| if (semi - i <= 10) {
            // An entity is kept as it is: it cannot make markup.
            const name = raw[i + 1 .. semi];
            for (name) |x| {
                if (!std.ascii.isAlphanumeric(x) and x != '#') break;
            } else {
                try out.appendSlice(arena, raw[i .. semi + 1]);
                i = semi + 1;
                continue;
            }
        };
        switch (c) {
            '&' => try out.appendSlice(arena, "&amp;"),
            '<' => try out.appendSlice(arena, "&lt;"),
            '>' => try out.appendSlice(arena, "&gt;"),
            '"' => try out.appendSlice(arena, "&quot;"),
            '\n' => if (!std.mem.endsWith(u8, out.items, "</div>")) try out.appendSlice(arena, "<br>"),
            else => try out.append(arena, c),
        }
        i += 1;
    }
    while (open.pop()) |as| try out.print(arena, "</{s}>", .{as});
    return out.items;
}

fn eqlAny(name: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.ascii.eqlIgnoreCase(name, x)) return true;
    return false;
}

const testing = std.testing;

/// A dictzip of `text` in chunks of `chunk` bytes, each a stored block ended as a flush ends it.
fn dictzip(a: Allocator, text: []const u8, chunk: u16) ![]const u8 {
    const count = (text.len + chunk - 1) / chunk;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, &.{ 0x1f, 0x8b, 8, 4 | 8, 0, 0, 0, 0, 0, 3 });
    var word: [2]u8 = undefined;
    const put = struct {
        fn le(list: *std.ArrayList(u8), al: Allocator, w: *[2]u8, v: usize) !void {
            std.mem.writeInt(u16, w, @intCast(v), .little);
            try list.appendSlice(al, w);
        }
    }.le;
    try put(&out, a, &word, 10 + 2 * count);
    try out.appendSlice(a, "RA");
    try put(&out, a, &word, 6 + 2 * count);
    try put(&out, a, &word, 1);
    try put(&out, a, &word, chunk);
    try put(&out, a, &word, count);
    for (0..count) |n| try put(&out, a, &word, @min(chunk, text.len - n * chunk) + 10);
    try out.appendSlice(a, "name\x00");
    for (0..count) |n| {
        const part = text[n * chunk ..][0..@min(chunk, text.len - n * chunk)];
        try out.append(a, 0);
        try put(&out, a, &word, part.len);
        try put(&out, a, &word, 0xffff - part.len);
        try out.appendSlice(a, part);
        try out.appendSlice(a, &.{ 0, 0, 0, 0xff, 0xff });
    }
    return out.items;
}

test "a word is found in a compressed dictionary, across chunks, and shown without its markup's harm" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = "<k>lamp</k>\nA light.";
    const second = "<k>Lantern</k>\n<blockquote>A <i>cased</i> light &amp; more <script>x</script></blockquote>";
    const text = first ++ second;
    var idx: std.ArrayList(u8) = .empty;
    for ([_]struct { []const u8, u32, u32 }{ .{ "lamp", 0, first.len }, .{ "Lantern", first.len, second.len } }) |e| {
        try idx.appendSlice(a, e[0]);
        try idx.append(a, 0);
        var n: [8]u8 = undefined;
        std.mem.writeInt(u32, n[0..4], e[1], .big);
        std.mem.writeInt(u32, n[4..8], e[2], .big);
        try idx.appendSlice(a, &n);
    }
    try tmp.dir.createDirPath(testing.io, "one");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "one/d.ifo", .data = "StarDict's dict ifo file\nbookname=Invented Dictionary P1\nsametypesequence=x\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "one/d.idx", .data = idx.items });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "one/d.dict.dz", .data = try dictzip(a, text, 16) });
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const all = try find(a, testing.io, root);
    try testing.expectEqual(@as(usize, 1), all.len);
    try testing.expectEqualStrings("Invented Dictionary", title(all[0].name));
    const raw = (try lookup(a, testing.io, all[0], "lantern")).?;
    try testing.expectEqualStrings(second, raw);
    try testing.expect(try lookup(a, testing.io, all[0], "lamps") == null);
    const shown = try html(a, all[0].kind, raw);
    try testing.expect(std.mem.indexOf(u8, shown, "<div>A <i>cased</i> light &amp; more x</div>") != null);
    try testing.expect(std.mem.indexOf(u8, shown, "script") == null);
}
