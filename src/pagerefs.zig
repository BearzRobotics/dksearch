//! Links the page references of a numbered set of books ("5 Sophocles: Antigone 136c-137d": volume 5,
//! page 136) to those pages of the volumes' PDFs (docs/decisions/0152).
//!
//! What to link is described by `pagerefs.json` in the data directory, made by whoever prepared the set;
//! without that file nothing changes. A volume's printed page numbers are given as runs of PDF pages that
//! share an offset, since scans carry front matter and sometimes miss pages.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const file_name = "pagerefs.json";
/// Largest description read.
const max_bytes = 1 << 20;
/// How far outside a run a printed page may fall and still be placed by it (plates, blank pages).
const slack = 15;

pub const Volume = struct {
    number: u32,
    /// The volume's document id, 32 hex digits.
    doc: []const u8,
    /// `[first PDF page, last PDF page, PDF page minus printed page]`.
    runs: []const [3]i64,

    /// The PDF page that carries printed page `printed`, if a run places it.
    pub fn pdfPage(self: Volume, printed: i64) ?i64 {
        var near: ?i64 = null;
        for (self.runs) |r| {
            const page = printed + r[2];
            if (page >= r[0] and page <= r[1]) return page;
            if (page >= r[0] - slack and page <= r[1] + slack and page > 0) near = near orelse page;
        }
        return near;
    }
};

/// Where a document that is part of one volume begins.
pub const Start = struct { doc: []const u8, volume: u32, page: u32 };

pub const Map = struct {
    /// Sources whose documents hold references.
    sources: []const []const u8 = &.{},
    volumes: []const Volume = &.{},
    starts: []const Start = &.{},

    pub fn volume(self: Map, number: u32) ?Volume {
        for (self.volumes) |v| if (v.number == number and isId(v.doc)) return v;
        return null;
    }

    pub fn covers(self: Map, source: []const u8) bool {
        for (self.sources) |s| if (std.mem.eql(u8, s, source)) return true;
        return false;
    }
};

fn isId(s: []const u8) bool {
    if (s.len != 32) return false;
    for (s) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

/// The description in `data_dir`; null if there is none or it cannot be understood.
pub fn load(arena: Allocator, io: std.Io, data_dir: []const u8) Allocator.Error!?Map {
    const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ data_dir, file_name });
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_bytes)) catch return null;
    return std.json.parseFromSliceLeaky(Map, arena, bytes, .{ .ignore_unknown_fields = true }) catch null;
}

/// `rendered` (HTML this program made from Markdown) with each page reference linked. A reference list
/// entry begins with the volume's number and an author ("7 Plato:"); an entry that begins with a page
/// continues the one before it, and any other ends it.
pub fn link(arena: Allocator, rendered: []const u8, map: Map) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var current: ?Volume = null;
    var in_anchor = false;
    var i: usize = 0;
    while (i < rendered.len) {
        if (rendered[i] == '<') {
            const end = std.mem.indexOfScalarPos(u8, rendered, i, '>') orelse rendered.len - 1;
            const tag = rendered[i .. end + 1];
            if (std.mem.startsWith(u8, tag, "<a ")) in_anchor = true;
            if (std.mem.eql(u8, tag, "</a>")) in_anchor = false;
            try out.appendSlice(arena, tag);
            i = end + 1;
            continue;
        }
        const end = std.mem.indexOfScalarPos(u8, rendered, i, '<') orelse rendered.len;
        const text = rendered[i..end];
        i = end;
        const lead = std.mem.trimStart(u8, text, " \r\n-");
        if (lead.len > 0 and !in_anchor) {
            if (entryVolume(lead)) |n| {
                current = map.volume(n);
            } else if (!continues(lead)) current = null;
        }
        const v = if (in_anchor) null else current;
        if (v) |volume| try linkPages(arena, &out, text, volume) else try out.appendSlice(arena, text);
    }
    return out.items;
}

/// The volume number of "7 Plato: ...".
fn entryVolume(s: []const u8) ?u32 {
    var n: usize = 0;
    while (n < s.len and n < 3 and std.ascii.isDigit(s[n])) n += 1;
    if (n == 0 or n + 2 >= s.len or s[n] != ' ' or !std.ascii.isUpper(s[n + 1])) return null;
    // The author's name and its colon follow closely.
    if (std.mem.indexOfScalar(u8, s[n..@min(s.len, n + 48)], ':') == null) return null;
    return std.fmt.parseInt(u32, s[0..n], 10) catch null;
}

/// The length of a page such as "136c" at the start of `s`, or 0.
fn pageLen(s: []const u8) usize {
    var n: usize = 0;
    while (n < s.len and n < 5 and std.ascii.isDigit(s[n])) n += 1;
    if (n == 0 or n > 4 or n >= s.len or s[n] < 'a' or s[n] > 'd') return 0;
    if (n + 1 < s.len and std.ascii.isAlphabetic(s[n + 1])) return 0;
    return n + 1;
}

/// Whether text goes on with the pages of the entry before it ("28a-b; ...", not the heading "1b. Justice").
fn continues(s: []const u8) bool {
    const n = pageLen(s);
    return n > 0 and (n == s.len or s[n] != '.');
}

fn linkPages(arena: Allocator, out: *std.ArrayList(u8), text: []const u8, volume: Volume) Allocator.Error!void {
    var depth: u32 = 0;
    var i: usize = 0;
    while (i < text.len) {
        const ch = text[i];
        if (ch == '[') depth += 1;
        if (ch == ']') depth -|= 1;
        // Line numbers in brackets are not pages; nor is the tail of a longer word or number.
        const starts = depth == 0 and std.ascii.isDigit(ch) and (i == 0 or !std.ascii.isDigit(text[i - 1])) and
            (i == 0 or !std.ascii.isAlphabetic(text[i - 1]) or pageBefore(text[0..i]));
        const n = if (starts) pageLen(text[i..]) else 0;
        if (n > 0) {
            const printed = std.fmt.parseInt(i64, text[i .. i + n - 1], 10) catch unreachable; // 1-4 digits
            if (volume.pdfPage(printed)) |page| {
                try out.print(arena, "<a href=\"/doc/{s}/pdf#page={d}\">{s}</a>", .{ volume.doc, page, text[i .. i + n] });
                i += n;
                continue;
            }
        }
        try out.append(arena, ch);
        i += 1;
    }
}

/// Whether `s` ends in a page ("504c508a" lost its dash in scanning).
fn pageBefore(s: []const u8) bool {
    return s.len >= 2 and s[s.len - 1] >= 'a' and s[s.len - 1] <= 'd' and std.ascii.isDigit(s[s.len - 2]);
}

const testing = std.testing;

test "references in a list are linked to the volume's PDF pages; other numbers are left alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = "0123456789abcdef0123456789abcdef";
    const map: Map = .{ .volumes = &.{.{ .number = 7, .doc = id, .runs = &.{ .{ 20, 100, 12 }, .{ 110, 200, 14 } } }} };
    const out = try link(a, "<ul><li>7 Plato: Laws [12a-b] 40c-41d, 88a96b</li><li>28a; ch 3</li><li>1b. Justice 30a</li><li>9 Nobody: 30a</li></ul><p>In 30a</p>", map);
    for ([_][]const u8{ "#page=52\">40c</a>-", "#page=53\">41d</a>,", "#page=100\">88a</a>", "#page=110\">96b</a>", "#page=40\">28a</a>;" }) |want| try testing.expect(std.mem.indexOf(u8, out, want) != null);
    try testing.expect(std.mem.indexOf(u8, out, "[12a-b]") != null);
    try testing.expect(std.mem.indexOf(u8, out, "<li>1b. Justice 30a</li>") != null);
    try testing.expect(std.mem.indexOf(u8, out, "<li>9 Nobody: 30a</li>") != null);
    try testing.expect(std.mem.indexOf(u8, out, "<p>In 30a</p>") != null);
}
