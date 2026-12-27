// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Kindle Format 8 (AZW3). The text is a run of "flows" (`FDST`): the first
//! holds the XHTML cut into skeletons and fragments, the others style sheets
//! and SVG. This puts the XHTML files back together, turns `kindle:` links
//! into relative ones, and reads the table of contents and guide.
//!
//! There is no specification; this follows what KindleUnpack and calibre
//! document and was checked against real files (docs/standards.md).
//!
//! Not read: the KF8 part of a combined MOBI+KF8 file (its MOBI part is read),
//! page-map and `RESC` records, and resources outside the book's own records.

const std = @import("std");
const mem = std.mem;
const flate = std.compress.flate;

const diagnostics = @import("../../diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const Limits = @import("../../limits.zig").Limits;
const index = @import("index.zig");
const Mobi = @import("mobi.zig").Mobi;
const markup = @import("markup.zig");

pub const File = struct {
    /// The name links use: `part0000.xhtml`, `flow0001.css`.
    name: []const u8,
    media_type: []const u8,
    bytes: []const u8,
};

/// A picture or font record. `number` is what `Mobi.image` takes.
pub const Embed = struct {
    name: []const u8,
    media_type: []const u8,
    number: u32,
};

pub const Place = struct {
    /// Index into `Book.parts`.
    part: u32,
    /// The id to go to; "" for the top of the part.
    fragment: []const u8,
};

pub const Entry = struct {
    label: []const u8,
    /// 0 for the outermost.
    level: u32,
    /// Index of the enclosing entry.
    parent: ?u32,
    place: ?Place,
};

pub const Book = struct {
    arena: std.heap.ArenaAllocator,
    /// The XHTML documents, in reading order.
    parts: []const File,
    flows: []const File,
    embeds: []const Embed,
    toc: []const Entry,
    landmarks: []const Entry,
    /// The table of contents or guide could not be read.
    index_damaged: bool,

    pub fn deinit(b: *Book) void {
        b.arena.deinit();
        b.* = undefined;
    }
};

/// How much the labels of one table of contents may add up to, each entry
/// counted for itself. Entries can point into one string record at many
/// places, each a label of its own; without a bound a file of a megabyte
/// would make hundreds of megabytes of labels.
pub const LabelBudget = struct {
    limit: usize = 8 << 20,
    used: usize = 0,
    /// A label was left out.
    cut: bool = false,

    /// Whether a label of `len` bytes may still be shown; if not, remembers it.
    pub fn allows(b: *LabelBudget, len: usize) bool {
        if (len > b.limit -| b.used) {
            b.cut = true;
            return false;
        }
        return true;
    }
};

const Skeleton = struct { fragments: u32, start: u32, length: u32 };
const Fragment = struct { insert: u32, length: u32 };

/// Byte range of a part in the text before it was cut apart.
const Span = struct { start: u64, length: u64 };

/// Bytes that insertions may move, so a hostile fragment table cannot make
/// assembly quadratic.
const max_moved = 1 << 32;

pub fn read(gpa: mem.Allocator, m: *const Mobi, diag: ?*Diagnostic) Error!Book {
    const text = try m.text(gpa, diag);
    defer gpa.free(text);

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    var b: Builder = .{ .a = arena.allocator(), .gpa = gpa, .m = m, .diag = diag };

    const flows = try b.flowRanges(text);
    try b.assemble(flows[0]);
    b.tags = try b.a.alloc(?[]const Tag, b.raw_parts.len);
    @memset(b.tags, null);
    try b.listEmbeds();
    const damaged = try b.navigation();

    // Anchors that links need are found before any part is rewritten.
    for (b.raw_parts) |part| try b.findLinks(part);
    for (flows[1..]) |flow| try b.findLinks(flow);

    var order: std.ArrayList(u64) = .empty;
    var keys = b.added.keyIterator();
    while (keys.next()) |key| try order.append(b.a, key.*);
    mem.sort(u64, order.items, {}, std.sort.asc(u64));
    b.order = order.items;

    const cp1252 = m.encoding == .cp1252;
    const parts = try b.a.alloc(File, b.raw_parts.len);
    for (b.raw_parts, parts, 0..) |raw, *file, i| file.* = .{
        .name = try partName(b.a, i),
        .media_type = "application/xhtml+xml",
        .bytes = try utf8Of(b.a, try xmlDoctype(b.a, try b.rewrite(raw, @intCast(i), flows)), cp1252),
    };
    const other = try b.a.alloc(File, flows.len - 1);
    for (flows[1..], other, 1..) |raw, *file, i| {
        const svg = mem.indexOf(u8, raw[0..@min(raw.len, 1024)], "<svg") != null;
        file.* = .{
            .name = try flowName(b.a, i, svg),
            .media_type = if (svg) "image/svg+xml" else "text/css",
            .bytes = try utf8Of(b.a, try b.rewrite(raw, null, flows), cp1252),
        };
    }
    return .{
        .arena = arena,
        .parts = parts,
        .flows = other,
        .embeds = b.embeds.items,
        .toc = b.toc.items,
        .landmarks = b.landmarks.items,
        .index_damaged = damaged,
    };
}

/// The parts are served as UTF-8. KindleGen writes it whatever the header says;
/// text that is not valid UTF-8 in a book that declares windows-1252 is taken
/// to be that, as MOBI text is.
fn utf8Of(a: mem.Allocator, bytes: []const u8, cp1252: bool) mem.Allocator.Error![]const u8 {
    if (!cp1252 or std.unicode.utf8ValidateSlice(bytes)) return bytes;
    return markup.decodeString(a, bytes, true);
}

/// A part is served as XHTML, and some are written with HTML's `<!doctype`,
/// which XML does not allow. Only the case changes, so no position moves.
fn xmlDoctype(a: mem.Allocator, part: []const u8) mem.Allocator.Error![]const u8 {
    // The declaration comes before the root element.
    const at = mem.indexOf(u8, part[0..@min(part.len, 256)], "<!doctype") orelse return part;
    const out = try a.dupe(u8, part);
    @memcpy(out[at..][0..9], "<!DOCTYPE");
    return out;
}

fn partName(a: mem.Allocator, i: usize) ![]const u8 {
    return std.fmt.allocPrint(a, "part{d:0>4}.xhtml", .{i});
}

fn flowName(a: mem.Allocator, i: usize, svg: bool) ![]const u8 {
    return std.fmt.allocPrint(a, "flow{d:0>4}.{s}", .{ i, if (svg) "svg" else "css" });
}

const Anchor = struct { at: usize, id: []const u8 };

/// Longest element id a link keeps.
const max_id = 128;

const Tag = struct {
    start: usize,
    end: usize,
    name_end: usize,
    /// `html` or `body`: the part itself.
    root: bool,
    /// A `<style>`, whose text may hold `kindle:` references.
    style: bool = false,
    id: ?[]const u8,
    aid: ?[]const u8,
    /// This or the nearest tag before it that has an id or is the root.
    anchorable: ?u32,
};

fn lowerBound(sorted: []const u64, value: u64) usize {
    var low: usize = 0;
    var high: usize = sorted.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (sorted[middle] < value) low = middle + 1 else high = middle;
    }
    return low;
}

const Builder = struct {
    a: mem.Allocator,
    gpa: mem.Allocator,
    m: *const Mobi,
    diag: ?*Diagnostic,
    raw_parts: []const []const u8 = &.{},
    spans: []const Span = &.{},
    fragments: []const Fragment = &.{},
    /// By part and tag position: ids to give to elements that have none.
    added: std.AutoHashMapUnmanaged(u64, Anchor) = .empty,
    /// The keys of `added`, sorted.
    order: []const u64 = &.{},
    /// By part; filled by `tagsOf`.
    tags: []?[]const Tag = &.{},
    embeds: std.ArrayList(Embed) = .empty,
    /// The ids given to elements, so that none is given twice.
    used: std.StringHashMapUnmanaged(void) = .empty,
    budget: LabelBudget = .{},
    /// Decoded contents labels, by where the text is.
    labels: std.AutoHashMapUnmanaged(usize, []const u8) = .empty,
    toc: std.ArrayList(Entry) = .empty,
    landmarks: std.ArrayList(Entry) = .empty,

    const OOM = mem.Allocator.Error;

    fn corrupt(b: *Builder) Error {
        Diagnostic.report(b.diag, .mobi_index_invalid, "", null);
        return error.CorruptEntry;
    }

    fn readIndex(b: *Builder, first: u32) Error!index.Index {
        return index.read(b.gpa, &b.m.db, b.m.recordAt(first) orelse return b.corrupt()) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Corrupt, error.TooManyEntries => b.corrupt(),
        };
    }

    fn flowRanges(b: *Builder, text: []const u8) Error![]const []const u8 {
        const record = b.m.fdst_index orelse {
            const one = try b.a.alloc([]const u8, 1);
            one[0] = text;
            return one;
        };
        const data = b.m.db.record(b.m.recordAt(record) orelse return b.corrupt());
        if (data.len < 12 or !mem.startsWith(u8, data, "FDST")) return b.corrupt();
        const count = mem.readInt(u32, data[8..12], .big);
        if (count == 0 or count > (data.len - 12) / 8) return b.corrupt();
        const flows = try b.a.alloc([]const u8, count);
        // Flows follow one another; overlapping ones would multiply the text.
        var previous: u32 = 0;
        for (flows, 0..) |*flow, i| {
            const start = mem.readInt(u32, data[12 + i * 8 ..][0..4], .big);
            const end = mem.readInt(u32, data[16 + i * 8 ..][0..4], .big);
            if (start < previous or start > end or end > text.len) return b.corrupt();
            previous = end;
            flow.* = text[start..end];
        }
        return flows;
    }

    fn assemble(b: *Builder, flow: []const u8) Error!void {
        const skeleton_record = b.m.skeleton_index orelse {
            // No skeletons: the flow is one document.
            const parts = try b.a.alloc([]const u8, 1);
            parts[0] = try b.a.dupe(u8, flow);
            const spans = try b.a.alloc(Span, 1);
            spans[0] = .{ .start = 0, .length = flow.len };
            b.raw_parts = parts;
            b.spans = spans;
            return;
        };
        var skeletons = try b.readIndex(skeleton_record);
        defer skeletons.deinit();
        var fragments: []Fragment = &.{};
        if (b.m.fragment_index) |record| {
            var found = try b.readIndex(record);
            defer found.deinit();
            fragments = try b.a.alloc(Fragment, found.entries.len);
            for (found.entries, fragments) |e, *f| f.* = .{
                .insert = std.fmt.parseInt(u32, e.name, 10) catch return b.corrupt(),
                .length = e.get(6, 1) orelse return b.corrupt(),
            };
        }
        b.fragments = fragments;

        const parts = try b.a.alloc([]const u8, skeletons.entries.len);
        const spans = try b.a.alloc(Span, skeletons.entries.len);
        var next: usize = 0;
        var covered: u64 = 0;
        var total: u64 = 0;
        var moved: u64 = 0;
        for (skeletons.entries, parts, spans) |e, *part, *span| {
            const s: Skeleton = .{
                .fragments = e.get(1, 0) orelse return b.corrupt(),
                .start = e.get(6, 0) orelse return b.corrupt(),
                .length = e.get(6, 1) orelse return b.corrupt(),
            };
            var from: u64 = @as(u64, s.start) + s.length;
            if (from > flow.len or s.fragments > fragments.len - next or s.start < covered) return b.corrupt();
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(b.a, flow[s.start..@intCast(from)]);
            for (fragments[next..][0..s.fragments]) |f| {
                if (f.length > flow.len - from or f.insert < s.start or f.insert - s.start > out.items.len) return b.corrupt();
                const at = f.insert - s.start;
                moved += out.items.len - at;
                if (moved > max_moved) return b.corrupt();
                try out.insertSlice(b.a, at, flow[@intCast(from)..][0..f.length]);
                from += f.length;
            }
            next += s.fragments;
            total += out.items.len;
            // Real parts do not overlap, so together they fit the flow.
            if (total > flow.len) return b.corrupt();
            part.* = out.items;
            span.* = .{ .start = s.start, .length = out.items.len };
            covered = @as(u64, s.start) + out.items.len;
        }
        b.raw_parts = parts;
        b.spans = spans;
    }

    fn listEmbeds(b: *Builder) OOM!void {
        const first = b.m.first_image_record;
        // In a combined file they end where the KF8 half begins.
        const end = b.m.mediaEnd();
        if (first == 0 or first >= end) return;
        for (first..end, 1..) |record, number| {
            const data = b.m.db.record(record);
            const is_font = mem.startsWith(u8, data, "FONT");
            const media_type = if (is_font) "font/sfnt" else markup.imageType(data) orelse continue;
            try b.embeds.append(b.a, .{
                .name = try std.fmt.allocPrint(b.a, "{s}/{d}", .{ if (is_font) "fonts" else "images", number }),
                .media_type = media_type,
                .number = @intCast(number),
            });
        }
    }

    /// The table of contents and guide. True if either is damaged.
    fn navigation(b: *Builder) Error!bool {
        var damaged = false;
        if (b.m.ncx_index) |record| {
            if (b.readIndex(record)) |opened| {
                var ncx = opened;
                defer ncx.deinit();
                for (ncx.entries, 0..) |e, i| {
                    var place: ?Place = null;
                    if (e.get(6, 0)) |fid| {
                        if (fid < b.fragments.len) place = try b.placeAt(@as(u64, b.fragments[fid].insert) + (e.get(6, 1) orelse 0));
                    } else if (e.get(1, 0)) |position| place = try b.placeAt(position);
                    const parent = e.get(21, 0);
                    try b.toc.append(b.a, .{
                        .label = try b.label(&ncx, e.get(3, 0)),
                        .level = e.get(4, 0) orelse 0,
                        // A parent comes before its children, so this cannot loop.
                        .parent = if (parent) |p| (if (p < i) p else null) else null,
                        .place = place,
                    });
                }
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => damaged = true,
            }
        }
        if (b.m.guide_index) |record| {
            if (b.readIndex(record)) |opened| {
                var guide = opened;
                defer guide.deinit();
                for (guide.entries) |e| {
                    const fid = e.get(6, 0) orelse e.get(3, 0) orelse continue;
                    if (fid >= b.fragments.len) continue;
                    var title = try b.label(&guide, e.get(1, 0));
                    if (title.len == 0) title = try b.a.dupe(u8, e.name);
                    try b.landmarks.append(b.a, .{ .label = title, .level = 0, .parent = null, .place = try b.placeAt(b.fragments[fid].insert) });
                }
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => damaged = true,
            }
        }
        return damaged or b.budget.cut;
    }

    fn label(b: *Builder, from: *const index.Index, offset: ?u32) OOM![]const u8 {
        const raw = from.string(offset orelse return "") orelse return "";
        if (raw.len == 0) return "";
        if (!b.budget.allows(raw.len)) return "";
        const slot = try b.labels.getOrPut(b.a, @intFromPtr(raw.ptr));
        if (!slot.found_existing) slot.value_ptr.* = try markup.decodeString(b.a, raw, b.m.encoding == .cp1252);
        b.budget.used += slot.value_ptr.len;
        return slot.value_ptr.*;
    }

    /// The element at `position` of the uncut text.
    fn placeAt(b: *Builder, position: u64) OOM!?Place {
        // The last part that starts at or before it.
        var low: usize = 0;
        var high: usize = b.spans.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (b.spans[middle].start <= position) low = middle + 1 else high = middle;
        }
        if (low == 0) return null;
        const i = low - 1;
        const span = b.spans[i];
        if (position - span.start >= span.length) return null;
        return .{ .part = @intCast(i), .fragment = try b.anchor(@intCast(i), @intCast(position - span.start), position) };
    }

    /// The start tags of a part, read once: many links lead into one part.
    fn tagsOf(b: *Builder, part_index: u32) OOM![]const Tag {
        if (b.tags[part_index]) |known| return known;
        const part = b.raw_parts[part_index];
        var tags: std.ArrayList(Tag) = .empty;
        var at: usize = 0;
        var anchorable: ?u32 = null;
        while (mem.indexOfScalarPos(u8, part, at, '<')) |lt| {
            at = lt + 1;
            if (mem.startsWith(u8, part[lt..], "<!--")) {
                // A tag in a comment is not an element: it gets no id.
                at = if (mem.indexOfPos(u8, part, lt + 4, "-->")) |e| e + 3 else part.len;
                continue;
            }
            if (lt + 1 >= part.len or !std.ascii.isAlphabetic(part[lt + 1])) continue;
            const close = tagEnd(part, lt);
            at = close;
            const text = part[lt..close];
            var name_end: usize = 1;
            while (name_end < text.len and !std.ascii.isWhitespace(text[name_end]) and text[name_end] != '/' and text[name_end] != '>') name_end += 1;
            const name = text[1..name_end];
            var tag: Tag = .{
                .start = lt,
                .end = close,
                .name_end = lt + name_end,
                .root = mem.eql(u8, name, "body") or mem.eql(u8, name, "html"),
                .style = mem.eql(u8, name, "style"),
                .id = attribute(text, "id"),
                .aid = attribute(text, "aid"),
                .anchorable = null,
            };
            // Real ids are a few bytes; every link to one repeats it.
            if (tag.aid) |v| if (v.len > max_id) {
                tag.aid = null;
            };
            if (tag.root or tag.id != null or tag.aid != null) anchorable = @intCast(tags.items.len);
            tag.anchorable = anchorable;
            try tags.append(b.a, tag);
        }
        b.tags[part_index] = tags.items;
        return tags.items;
    }

    /// The id of the element that starts at or contains `offset`, giving it
    /// one if needed; else of the nearest element before it that has one.
    fn anchor(b: *Builder, part_index: u32, offset: usize, position: u64) OOM![]const u8 {
        const tags = try b.tagsOf(part_index);
        var low: usize = 0;
        var high: usize = tags.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (tags[middle].start <= offset) low = middle + 1 else high = middle;
        }
        if (low == 0) return "";
        var tag = tags[low - 1];
        const inside = tag.end > offset;
        if (!inside) tag = tags[tag.anchorable orelse return ""];
        if (tag.root) return "";
        if (tag.id) |id| return if (id.len > max_id) "" else id;
        const slot = try b.added.getOrPut(b.a, (@as(u64, part_index) << 32) | tag.name_end);
        if (!slot.found_existing) {
            // The id is written between quotes, so it takes only plain
            // characters; two elements with one aid do not share an id.
            var id: []const u8 = "";
            if (tag.aid) |v| if (safeId(v)) {
                id = try std.fmt.allocPrint(b.a, "aid-{s}", .{v});
            };
            if (id.len == 0 or b.used.contains(id)) id = try std.fmt.allocPrint(b.a, "kf8-{d}", .{position});
            if (b.used.contains(id)) id = try std.fmt.allocPrint(b.a, "kf8-{d}-{d}-{d}", .{ position, part_index, tag.name_end });
            try b.used.put(b.a, id, {});
            slot.value_ptr.* = .{ .at = tag.name_end, .id = id };
        }
        return slot.value_ptr.id;
    }

    /// Whether `Tag.aid` can go into an id as written.
    fn safeId(v: []const u8) bool {
        if (v.len == 0) return false;
        for (v) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return false;
        return true;
    }

    /// Whether `pos` of a part is where a `kindle:` reference means something:
    /// inside a tag, or in the text of a `<style>`. In prose or a comment it is
    /// only characters.
    fn inMarkup(b: *Builder, part_index: u32, pos: usize) OOM!bool {
        const tags = try b.tagsOf(part_index);
        var low: usize = 0;
        var high: usize = tags.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (tags[middle].start <= pos) low = middle + 1 else high = middle;
        }
        if (low == 0) return false;
        const tag = tags[low - 1];
        if (pos < tag.end) return true;
        return tag.style and mem.indexOf(u8, b.raw_parts[part_index][tag.end..pos], "</style") == null;
    }

    fn findLinks(b: *Builder, data: []const u8) OOM!void {
        var at: usize = 0;
        while (mem.indexOfPos(u8, data, at, "kindle:pos:fid:")) |start| {
            at = start + 1;
            _ = try b.linkPlace(data[start..]);
        }
    }

    /// For `kindle:pos:fid:FFFF:off:OOOOOOOOOO`.
    fn linkPlace(b: *Builder, link: []const u8) OOM!?Place {
        const prefix = "kindle:pos:fid:";
        if (link.len < prefix.len + 4 + 5 + 10 or !mem.eql(u8, link[prefix.len + 4 ..][0..5], ":off:")) return null;
        const fid = base32(link[prefix.len..][0..4]) orelse return null;
        const offset = base32(link[prefix.len + 9 ..][0..10]) orelse return null;
        if (fid >= b.fragments.len) return null;
        return b.placeAt(@as(u64, b.fragments[@intCast(fid)].insert) +| offset);
    }

    /// Adds the ids and replaces `kindle:` links.
    fn rewrite(b: *Builder, data: []const u8, part: ?u32, flows: []const []const u8) OOM![]const u8 {
        var anchors: []const u64 = &.{};
        if (part) |p| {
            const from = lowerBound(b.order, @as(u64, p) << 32);
            const to = lowerBound(b.order, (@as(u64, p) + 1) << 32);
            anchors = b.order[from..to];
        }
        var out: std.ArrayList(u8) = .empty;
        var copied: usize = 0;
        // A link may become longer than it was; past this they stay as written.
        var growth: usize = data.len / 2 + 65536;
        var next_anchor: usize = 0;
        var search: usize = 0;
        while (true) {
            const link = mem.indexOfPos(u8, data, search, "kindle:") orelse data.len;
            while (next_anchor < anchors.len and b.added.get(anchors[next_anchor]).?.at <= link) : (next_anchor += 1) {
                const add = b.added.get(anchors[next_anchor]).?;
                if (add.at < copied) continue;
                try out.appendSlice(b.a, data[copied..add.at]);
                try out.print(b.a, " id=\"{s}\"", .{add.id});
                copied = add.at;
            }
            if (link == data.len) break;
            var end = link;
            while (end < data.len and mem.indexOfScalar(u8, "\"' )<>\t\r\n", data[end]) == null) end += 1;
            search = @max(end, link + 1);
            if (growth == 0) continue;
            if (part) |p| if (!try b.inMarkup(p, link)) continue;
            const replacement = try b.relative(data[link..end], flows) orelse continue;
            try out.appendSlice(b.a, data[copied..link]);
            try out.appendSlice(b.a, replacement);
            growth -|= replacement.len -| (end - link);
            copied = end;
        }
        try out.appendSlice(b.a, data[copied..]);
        return out.items;
    }

    /// The relative reference for a `kindle:` URL; null leaves it as it is.
    fn relative(b: *Builder, url: []const u8, flows: []const []const u8) OOM!?[]const u8 {
        if (mem.startsWith(u8, url, "kindle:pos:fid:")) {
            const place = try b.linkPlace(url) orelse return null;
            const name = try partName(b.a, place.part);
            if (place.fragment.len == 0) return name;
            return try std.fmt.allocPrint(b.a, "{s}#{s}", .{ name, place.fragment });
        }
        inline for (.{ "kindle:flow:", "kindle:embed:" }) |prefix| {
            if (mem.startsWith(u8, url, prefix) and url.len >= prefix.len + 4) {
                const n = base32(url[prefix.len..][0..4]) orelse return null;
                if (comptime mem.eql(u8, prefix, "kindle:flow:")) {
                    if (n == 0 or n >= flows.len) return null;
                    const flow = flows[@intCast(n)];
                    return try flowName(b.a, @intCast(n), mem.indexOf(u8, flow[0..@min(flow.len, 1024)], "<svg") != null);
                }
                // Listed in the order of their numbers.
                var low: usize = 0;
                var high: usize = b.embeds.items.len;
                while (low < high) {
                    const middle = low + (high - low) / 2;
                    if (b.embeds.items[middle].number < n) low = middle + 1 else high = middle;
                }
                if (low == b.embeds.items.len or b.embeds.items[low].number != n) return null;
                return b.embeds.items[low].name;
            }
        }
        return null;
    }
};

/// KF8's base 32: digits then `A` to `V`.
fn base32(text: []const u8) ?u64 {
    return std.fmt.parseInt(u64, text, 32) catch null;
}

/// The index just past the `>` that ends the tag at `start`.
fn tagEnd(data: []const u8, start: usize) usize {
    var quote: u8 = 0;
    for (data[start..], start..) |c, i| {
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '>') return i + 1;
    }
    return data.len;
}

/// The value of attribute `name` in a start tag.
fn attribute(tag: []const u8, name: []const u8) ?[]const u8 {
    var at: usize = 0;
    while (mem.indexOfPos(u8, tag, at, name)) |i| {
        at = i + 1;
        const rest = tag[i + name.len ..];
        if (i == 0 or !std.ascii.isWhitespace(tag[i - 1]) or rest.len < 2 or rest[0] != '=') continue;
        if (rest[1] != '"' and rest[1] != '\'') continue;
        const end = mem.indexOfScalarPos(u8, rest, 2, rest[1]) orelse return null;
        return rest[2..end];
    }
    return null;
}

/// Decodes a `FONT` record: obfuscation (an XOR over its first 1040 bytes,
/// which is not an access control) and zlib compression. The caller frees it.
pub fn font(gpa: mem.Allocator, record: []const u8, limits: Limits, diag: ?*Diagnostic) Error![]u8 {
    if (record.len < 24 or !mem.startsWith(u8, record, "FONT")) return badFont(diag);
    const size = mem.readInt(u32, record[4..8], .big);
    const flags = mem.readInt(u32, record[8..12], .big);
    const data_start = mem.readInt(u32, record[12..16], .big);
    const key_length = mem.readInt(u32, record[16..20], .big);
    const key_start = mem.readInt(u32, record[20..24], .big);
    if (data_start > record.len) return badFont(diag);
    if (size > limits.max_entry_bytes) {
        Diagnostic.report(diag, .limit_entry_bytes, "", null);
        return error.LimitExceeded;
    }
    const data = try gpa.dupe(u8, record[data_start..]);
    errdefer gpa.free(data);
    if (flags & 2 != 0) {
        if (key_length == 0 or @as(u64, key_start) + key_length > record.len) return badFont(diag);
        const key = record[key_start..][0..key_length];
        for (data[0..@min(data.len, 1040)], 0..) |*byte, i| byte.* ^= key[i % key.len];
    }
    if (flags & 1 == 0) {
        if (data.len != size) return badFont(diag);
        return data;
    }
    // Deflate cannot expand further than this, whatever the header claims.
    if (size > @as(u64, data.len) * 1032 + 64) return badFont(diag);
    const out = try gpa.alloc(u8, size);
    errdefer gpa.free(out);
    var in: std.Io.Reader = .fixed(data);
    var window: [flate.max_window_len]u8 = undefined;
    var decompress: flate.Decompress = .init(&in, .zlib, &window);
    decompress.reader.readSliceAll(out) catch return badFont(diag);
    gpa.free(data);
    return out;
}

fn badFont(diag: ?*Diagnostic) Error {
    Diagnostic.report(diag, .mobi_font_invalid, "", null);
    return error.CorruptEntry;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const xml = @import("xml");
const palmdb = @import("palmdb.zig");

const skeleton_text = "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><link rel=\"stylesheet\" href=\"kindle:flow:0001?mime=text/css\"/></head><body aid=\"0\"></body></html>";
const fragment_text = "<h1 aid=\"1\">One</h1><p><a href=\"kindle:pos:fid:0000:off:0000000000\">up</a><img src=\"kindle:embed:0001?mime=image/png\"/></p>";
const css_text = "@font-face{src:url(kindle:embed:0002)}";

/// A one-part KF8 book with a style sheet, a picture, a font and a table of
/// contents.
pub fn testBook(gpa: mem.Allocator) ![]u8 {
    return testBookWith(gpa, .{});
}

const TestOptions = struct {
    /// What goes inside the body of the one part.
    fragment: []const u8 = fragment_text,
    encoding: u32 = 65001,
    /// The PalmDOC header's encryption type.
    encryption: u16 = 0,
};

fn testBookWith(gpa: mem.Allocator, options: TestOptions) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const fragment = options.fragment;
    const text = try mem.concat(a, u8, &.{ skeleton_text, fragment, css_text });
    const insert = mem.indexOf(u8, skeleton_text, "</body>").?;
    var name: [16]u8 = undefined;
    const skeletons = try index.TestIndex.records(a, &.{ 1, 6 }, &.{.{ .name = "SKEL0", .values = &.{ &.{1}, &.{ 0, skeleton_text.len } } }}, &.{});
    const fragments = try index.TestIndex.records(a, &.{6}, &.{.{ .name = try std.fmt.bufPrint(&name, "{d}", .{insert}), .values = &.{&.{ 0, @intCast(fragment.len) }} }}, &.{});
    const ncx = try index.TestIndex.records(a, &.{ 3, 6, 4 }, &.{.{ .name = "0", .values = &.{ &.{0}, &.{ 0, 0 }, &.{0} } }}, &.{"Chapter"});

    var fdst: std.ArrayList(u8) = .empty;
    try fdst.appendSlice(a, "FDST");
    const flow_end: u32 = @intCast(skeleton_text.len + fragment.len);
    for ([_]u32{ 12, 2, 0, flow_end, flow_end, @intCast(text.len) }) |v| try fdst.appendSlice(a, &mem.toBytes(mem.nativeToBig(u32, v)));

    // An obfuscated, uncompressed font.
    var face = "OTTO-font".*;
    for (&face, 0..) |*c, i| c.* ^= "key"[i % 3];
    var font_record: std.ArrayList(u8) = .empty;
    try font_record.appendSlice(a, "FONT");
    for ([_]u32{ face.len, 2, 27, 3, 24 }) |v| try font_record.appendSlice(a, &mem.toBytes(mem.nativeToBig(u32, v)));
    try font_record.appendSlice(a, "key");
    try font_record.appendSlice(a, &face);

    const header_length = 264;
    var r0 = try a.alloc(u8, 16 + header_length);
    @memset(r0, 0);
    const put = struct {
        fn at(record: []u8, offset: usize, v: u32) void {
            mem.writeInt(u32, record[offset..][0..4], v, .big);
        }
    }.at;
    mem.writeInt(u16, r0[0..2], 1, .big); // not compressed
    put(r0, 4, @intCast(text.len));
    mem.writeInt(u16, r0[8..10], 1, .big);
    mem.writeInt(u16, r0[10..12], 4096, .big);
    mem.writeInt(u16, r0[12..14], options.encryption, .big);
    @memcpy(r0[16..20], "MOBI");
    put(r0, 20, header_length);
    put(r0, 24, 2);
    put(r0, 28, options.encoding);
    put(r0, 36, 8);
    // Records: 0 header, 1 text, then the indexes.
    const skeleton_at = 2;
    const fragment_at = skeleton_at + 2;
    const ncx_at = fragment_at + 2;
    const fdst_at = ncx_at + 3;
    const image_at = fdst_at + 1;
    put(r0, 108, image_at);
    put(r0, 192, fdst_at);
    put(r0, 196, 2); // flows
    put(r0, 244, ncx_at);
    put(r0, 248, fragment_at);
    put(r0, 252, skeleton_at);
    put(r0, 260, 0xffff_ffff);

    var records: std.ArrayList([]const u8) = .empty;
    try records.appendSlice(a, &.{ r0, text });
    try records.appendSlice(a, skeletons);
    try records.appendSlice(a, fragments);
    try records.appendSlice(a, ncx);
    try records.appendSlice(a, &.{ fdst.items, "\x89PNG\r\n\x1a\nxx", font_record.items });
    return palmdb.testDatabase(gpa, "BOOKMOBI", records.items);
}

fn readAndFree(gpa: mem.Allocator, bytes: []const u8) !void {
    var m = try Mobi.open(gpa, bytes, .{}, null);
    defer m.deinit();
    var book = try read(gpa, &m, null);
    book.deinit();
}

test "assemble, rewrite links, contents and font" {
    const file = try testBook(testing.allocator);
    defer testing.allocator.free(file);
    var m = try Mobi.open(testing.allocator, file, .{}, null);
    defer m.deinit();
    var book = try read(testing.allocator, &m, null);
    defer book.deinit();

    try testing.expectEqualStrings(
        "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><link rel=\"stylesheet\" href=\"flow0001.css\"/></head><body aid=\"0\">" ++
            "<h1 id=\"aid-1\" aid=\"1\">One</h1><p><a href=\"part0000.xhtml#aid-1\">up</a><img src=\"images/1\"/></p></body></html>",
        book.parts[0].bytes,
    );
    try testing.expectEqualStrings("@font-face{src:url(fonts/2)}", book.flows[0].bytes);
    try testing.expectEqualStrings("Chapter", book.toc[0].label);
    try testing.expectEqualStrings("aid-1", book.toc[0].place.?.fragment);
    try testing.expect(!book.index_damaged);
    try testing.expectEqual(2, book.embeds.len);

    const face = try font(testing.allocator, m.image(book.embeds[1].number).?, .{}, null);
    defer testing.allocator.free(face);
    try testing.expectEqualStrings("OTTO-font", face);
    try testing.expectError(error.CorruptEntry, font(testing.allocator, "FONT", .{}, null));

    try testing.checkAllAllocationFailures(testing.allocator, readAndFree, .{file});
}

test "a flow table number is ignored when the count says one flow" {
    const file = try testBook(testing.allocator);
    defer testing.allocator.free(file);
    // Record 0 starts after the list of records; its offset is the first entry.
    const r0 = mem.readInt(u32, file[palmdb.header_len..][0..4], .big);
    mem.writeInt(u32, file[r0 + 192 ..][0..4], 0x0001_0027, .big);
    mem.writeInt(u32, file[r0 + 196 ..][0..4], 1, .big);
    var m = try Mobi.open(testing.allocator, file, .{}, null);
    defer m.deinit();
    var book = try read(testing.allocator, &m, null);
    defer book.deinit();
    try testing.expectEqual(0, book.flows.len);
}

test "damage anywhere is an error or a result, never a crash" {
    const file = try testBook(testing.allocator);
    defer testing.allocator.free(file);
    for (file[palmdb.header_len..]) |*byte| {
        const old = byte.*;
        defer byte.* = old;
        for ([_]u8{ 0, '9', 0xff }) |bad| {
            byte.* = bad;
            readAndFree(testing.allocator, file) catch {};
        }
    }
}

test "damage to the picture and font records changes nothing else" {
    const gpa = testing.allocator;
    const good = try testBook(gpa);
    defer gpa.free(good);
    var reference = try Mobi.open(gpa, good, .{}, null);
    defer reference.deinit();
    var expected = try read(gpa, &reference, null);
    defer expected.deinit();

    const work = try gpa.dupe(u8, good);
    defer gpa.free(work);
    // The picture and the font are the last two records, at the end of the file.
    // Their first bytes say what they are, which the book does use.
    const picture = mem.indexOf(u8, good, "\x89PNG").? + 8;
    const face = mem.indexOf(u8, good, "FONT").? + 4;
    for (picture..work.len) |at| {
        if (at >= picture + 2 and at < face) continue;
        @memcpy(work, good);
        for ([_]u8{ 0, 0xff }) |bad| {
            work[at] = bad;
            var m = try Mobi.open(gpa, work, .{}, null);
            defer m.deinit();
            var book = try read(gpa, &m, null);
            defer book.deinit();
            try testing.expectEqualStrings(expected.parts[0].bytes, book.parts[0].bytes);
            try testing.expectEqualStrings(expected.flows[0].bytes, book.flows[0].bytes);
            try testing.expectEqual(expected.toc.len, book.toc.len);
            try testing.expectEqualStrings(expected.toc[0].label, book.toc[0].label);
            try testing.expect(!book.index_damaged);
        }
    }
}

test "damage to a table that the book needs is reported, not hidden" {
    const gpa = testing.allocator;
    const good = try testBook(gpa);
    defer gpa.free(good);
    // The first flow ends past the text.
    {
        const file = try gpa.dupe(u8, good);
        defer gpa.free(file);
        const fdst = mem.indexOf(u8, file, "FDST").?;
        mem.writeInt(u32, file[fdst + 16 ..][0..4], 0x00ff_ffff, .big);
        var m = try Mobi.open(gpa, file, .{}, null);
        defer m.deinit();
        try testing.expectError(error.CorruptEntry, read(gpa, &m, null));
    }
    // The flow table is not one.
    {
        const file = try gpa.dupe(u8, good);
        defer gpa.free(file);
        const fdst = mem.indexOf(u8, file, "FDST").?;
        file[fdst] = 'X';
        var m = try Mobi.open(gpa, file, .{}, null);
        defer m.deinit();
        var d: Diagnostic = .{};
        try testing.expectError(error.CorruptEntry, read(gpa, &m, &d));
        try testing.expectEqual(diagnostics.Code.mobi_index_invalid, d.code.?);
    }
    // A table of contents that cannot be read leaves the book readable, and says so.
    {
        const file = try gpa.dupe(u8, good);
        defer gpa.free(file);
        const toc = mem.lastIndexOf(u8, file[0..mem.indexOf(u8, file, "FDST").?], "INDX").?;
        file[toc] = 'X';
        var m = try Mobi.open(gpa, file, .{}, null);
        defer m.deinit();
        var book = try read(gpa, &m, null);
        defer book.deinit();
        try testing.expect(book.index_damaged);
        try testing.expectEqual(0, book.toc.len);
        try testing.expect(mem.indexOf(u8, book.parts[0].bytes, "<h1 id=\"aid-1\"") != null);
    }
}

test "a lowercase doctype becomes the XML one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("<!DOCTYPE html><html/>", try xmlDoctype(arena.allocator(), "<!doctype html><html/>"));
    try testing.expectEqualStrings("<html/>", try xmlDoctype(arena.allocator(), "<html/>"));
}

test "base 32 and attributes" {
    try testing.expectEqual(32 + 31, base32("001V").?);
    try testing.expectEqualStrings("b", attribute("<p aid=\"a\" id='b'>", "id").?);
    try testing.expectEqual(null, attribute("<p data-id=\"a\">", "id"));
    try testing.expectEqual(12, tagEnd("<a x=\"1>2\" >z", 0));
}

/// A combined file: a MOBI book, the shared picture and font, a boundary, and
/// the test book as its KF8 half.
fn combinedBook(gpa: mem.Allocator, boundary: []const u8) ![]u8 {
    const alone = try testBook(gpa);
    defer gpa.free(alone);
    var db = try palmdb.Database.open(gpa, alone, .{}, null);
    defer db.deinit();

    const text = "<html><body><p>old half</p></body></html>";
    var r0: [16 + 232 + 24]u8 = @splat(0);
    mem.writeInt(u16, r0[0..2], 1, .big);
    mem.writeInt(u32, r0[4..8], text.len, .big);
    mem.writeInt(u16, r0[8..10], 1, .big);
    @memcpy(r0[16..20], "MOBI");
    mem.writeInt(u32, r0[20..24], 232, .big);
    mem.writeInt(u32, r0[28..32], 65001, .big);
    mem.writeInt(u32, r0[36..40], 6, .big);
    mem.writeInt(u32, r0[108..112], 2, .big); // first picture
    mem.writeInt(u32, r0[128..132], 0x40, .big); // has EXTH
    const exth = r0[16 + 232 ..];
    @memcpy(exth[0..4], "EXTH");
    mem.writeInt(u32, exth[4..8], 24, .big);
    mem.writeInt(u32, exth[8..12], 1, .big);
    mem.writeInt(u32, exth[12..16], 121, .big);
    mem.writeInt(u32, exth[16..20], 12, .big);
    mem.writeInt(u32, exth[20..24], 5, .big); // the KF8 header record

    const count = db.recordCount();
    var records: std.ArrayList([]const u8) = .empty;
    defer records.deinit(gpa);
    try records.appendSlice(gpa, &.{ &r0, text, db.record(count - 2), db.record(count - 1), boundary });
    // As Amazon's tool writes it: the length counts only the first flow.
    const header = try gpa.dupe(u8, db.record(0));
    defer gpa.free(header);
    const fdst = db.record(count - 3);
    @memcpy(header[4..8], fdst[16..20]);
    try records.append(gpa, header);
    for (1..count) |i| try records.append(gpa, db.record(i));
    return palmdb.testDatabase(gpa, "BOOKMOBI", records.items);
}

test "the KF8 half of a combined file" {
    const gpa = testing.allocator;
    const Publication = @import("../../publication.zig").Publication;
    {
        const file = try combinedBook(gpa, "BOUNDARY");
        defer gpa.free(file);
        var p = try Publication.open(gpa, file, .{}, null);
        defer p.deinit();
        try testing.expectEqual(.mobi, p.format);
        try testing.expect(p.problem == null);
        try testing.expectEqualStrings("Chapter", p.toc[0].label);
        var found: usize = 0;
        for (p.resources, 0..) |r, i| {
            if (!mem.startsWith(u8, r.path, "fonts/")) continue;
            const face = try p.read(gpa, @intCast(i), null);
            defer gpa.free(face);
            try testing.expectEqualStrings("OTTO-font", face);
            found += 1;
        }
        try testing.expectEqual(1, found);
    }
    // Without the boundary record it is an ordinary MOBI book.
    const file = try combinedBook(gpa, "x");
    defer gpa.free(file);
    var p = try Publication.open(gpa, file, .{}, null);
    defer p.deinit();
    try testing.expectEqual(0, p.toc.len);
    const body = try p.read(gpa, 0, null);
    defer gpa.free(body);
    try testing.expect(mem.indexOf(u8, body, "old half") != null);
}

/// `kindle:pos:fid:0000:off:` and the ten base 32 digits of `offset`.
fn posLink(buf: *[40]u8, offset: usize) []const u8 {
    const digits = "0123456789abcdefghijklmnopqrstuv";
    var n = offset;
    var tail: [10]u8 = undefined;
    var i: usize = 10;
    while (i > 0) {
        i -= 1;
        tail[i] = digits[n % 32];
        n /= 32;
    }
    return std.fmt.bufPrint(buf, "kindle:pos:fid:0000:off:{s}", .{tail[0..]}) catch unreachable;
}

test "kindle: references change in markup, not in prose or comments" {
    const gpa = testing.allocator;
    const mid = "<h1 aid=\"1\">One</h1><p>kindle:flow:0001 and kindle:embed:0001 in prose <!-- ";
    const comment = "<a aid=\"9\">c</a> kindle:flow:0001 -->";
    var link: [40]u8 = undefined;
    // The link leads into the comment, where no element is.
    const fragment = try std.fmt.allocPrint(gpa, "{s}{s}<a aid=\"7\" href=\"{s}\">up</a></p><style>p{{background:url(kindle:embed:0001)}}</style>", .{ mid, comment, posLink(&link, mid.len) });
    defer gpa.free(fragment);
    const file = try testBookWith(gpa, .{ .fragment = fragment });
    defer gpa.free(file);
    var m = try Mobi.open(gpa, file, .{}, null);
    defer m.deinit();
    var book = try read(gpa, &m, null);
    defer book.deinit();
    const part = book.parts[0].bytes;
    try testing.expect(mem.indexOf(u8, part, "<p>kindle:flow:0001 and kindle:embed:0001 in prose <!-- <a aid=\"9\">c</a> kindle:flow:0001 --><a aid=\"7\"") != null);
    // The link is read, and its target is the element before the comment; the comment has no id.
    try testing.expect(mem.indexOf(u8, part, "href=\"part0000.xhtml#aid-1\"") != null);
    try testing.expect(mem.indexOf(u8, part, "aid-9") == null);
    // A style sheet inside the part is markup too.
    try testing.expect(mem.indexOf(u8, part, "<style>p{background:url(images/1)}</style>") != null);
    // Style sheets of their own are all references.
    try testing.expectEqualStrings("@font-face{src:url(fonts/2)}", book.flows[0].bytes);
}

test "an aid that is not a plain id is not written as one, and two of one are told apart" {
    const gpa = testing.allocator;
    const head = "<h1 aid='x\"y'>One</h1><p aid=\"d\">a</p>";
    const second = "<p aid=\"d\">b</p>";
    var l1: [40]u8 = undefined;
    var l2: [40]u8 = undefined;
    var l3: [40]u8 = undefined;
    const fragment = try std.fmt.allocPrint(gpa, "{s}{s}<a href=\"{s}\">1</a><a href=\"{s}\">2</a><a href=\"{s}\">3</a>", .{
        head, second, posLink(&l1, 0), posLink(&l2, mem.indexOf(u8, head, "<p").?), posLink(&l3, head.len),
    });
    defer gpa.free(fragment);
    const file = try testBookWith(gpa, .{ .fragment = fragment });
    defer gpa.free(file);
    var m = try Mobi.open(gpa, file, .{}, null);
    defer m.deinit();
    var book = try read(gpa, &m, null);
    defer book.deinit();
    // The part is still XML (an id of `aid-x"y` would end its own quotes).
    var doc = try xml.Document.parse(gpa, book.parts[0].bytes, .{}, null);
    doc.deinit();
    // Three links, to three places with three ids.
    var seen: [3][]const u8 = undefined;
    var at: usize = 0;
    for (&seen) |*s| {
        const start = mem.indexOfPos(u8, book.parts[0].bytes, at, "href=\"part0000.xhtml#").? + "href=\"part0000.xhtml#".len;
        const end = mem.indexOfScalarPos(u8, book.parts[0].bytes, start, '"').?;
        s.* = book.parts[0].bytes[start..end];
        at = end;
    }
    try testing.expect(!mem.eql(u8, seen[0], seen[1]));
    try testing.expect(!mem.eql(u8, seen[1], seen[2]));
    try testing.expect(!mem.eql(u8, seen[0], seen[2]));
    for (seen) |id| {
        var needle: [160]u8 = undefined;
        const attr = try std.fmt.bufPrint(&needle, " id=\"{s}\"", .{id});
        try testing.expectEqual(1, mem.count(u8, book.parts[0].bytes, attr));
    }
}

test "a windows-1252 book's parts are served as UTF-8" {
    const gpa = testing.allocator;
    const file = try testBookWith(gpa, .{ .fragment = "<p>caf\xe9 \x93q\x94</p>", .encoding = 1252 });
    defer gpa.free(file);
    var m = try Mobi.open(gpa, file, .{}, null);
    defer m.deinit();
    var book = try read(gpa, &m, null);
    defer book.deinit();
    try testing.expect(std.unicode.utf8ValidateSlice(book.parts[0].bytes));
    try testing.expect(mem.indexOf(u8, book.parts[0].bytes, ">caf\u{e9} \u{201c}q\u{201d}</p>") != null);

    // Text that is valid UTF-8 already is not taken for windows-1252.
    const utf8 = try testBookWith(gpa, .{ .fragment = "<p>caf\xc3\xa9</p>", .encoding = 1252 });
    defer gpa.free(utf8);
    var m3 = try Mobi.open(gpa, utf8, .{}, null);
    defer m3.deinit();
    var book3 = try read(gpa, &m3, null);
    defer book3.deinit();
    try testing.expect(mem.indexOf(u8, book3.parts[0].bytes, ">caf\u{e9}</p>") != null);

    const only = try testBookWith(gpa, .{ .fragment = "<p>caf\xe9 \x93q\x94</p>", .encoding = 1252 });
    defer gpa.free(only);
    var m2 = try Mobi.open(gpa, only, .{}, null);
    defer m2.deinit();
    var book2 = try read(gpa, &m2, null);
    defer book2.deinit();
    try testing.expect(mem.indexOf(u8, book2.parts[0].bytes, ">caf\u{e9} \u{201c}q\u{201d}</p>") != null);
    const Publication = @import("../../publication.zig").Publication;
    var p = try Publication.open(gpa, only, .{}, null);
    defer p.deinit();
    var blocks = try p.blocks(gpa, 0, null);
    defer blocks.deinit();
    try testing.expect(mem.indexOf(u8, blocks.text, "caf\u{e9}") != null);
}

test "labels that add up to too much are left out and reported" {
    var budget: LabelBudget = .{ .limit = 10 };
    try testing.expect(budget.allows(6));
    budget.used += 6;
    try testing.expect(!budget.cut);
    try testing.expect(!budget.allows(5));
    try testing.expect(budget.cut);
    try testing.expect(budget.allows(4));

    // The same through the table of contents: the second label does not fit.
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const records = try index.TestIndex.records(arena.allocator(), &.{3}, &.{.{ .name = "0", .values = &.{&.{0}} }}, &.{ "Label", "Other" });
    const book = try palmdb.testDatabase(gpa, "BOOKMOBI", records);
    defer gpa.free(book);
    var db = try palmdb.Database.open(gpa, book, .{}, null);
    defer db.deinit();
    var found = try index.read(gpa, &db, 0);
    defer found.deinit();
    const file = try testBook(gpa);
    defer gpa.free(file);
    var m = try Mobi.open(gpa, file, .{}, null);
    defer m.deinit();
    var b: Builder = .{ .a = arena.allocator(), .gpa = gpa, .m = &m, .diag = null, .budget = .{ .limit = 8 } };
    defer b.labels.deinit(arena.allocator());
    try testing.expectEqualStrings("Label", try b.label(&found, 0));
    try testing.expect(!b.budget.cut);
    try testing.expectEqualStrings("", try b.label(&found, 6)); // 5 more would be 10 of 8
    try testing.expect(b.budget.cut);
}

test "compressed and obfuscated fonts" {
    const gpa = testing.allocator;
    const face_bytes = blk: {
        var buf: [304]u8 = undefined;
        @memcpy(buf[0..4], "OTTO");
        for (0..30) |i| @memcpy(buf[4 + i * 10 ..][0..10], "abcdefghij");
        break :blk buf;
    };
    const face: []const u8 = &face_bytes;
    const zlib_face = [_]u8{ 0x78, 0xda, 0xf3, 0x0f, 0x09, 0xf1, 0x4f, 0x4c, 0x4a, 0x4e, 0x49, 0x4d, 0x4b, 0xcf, 0xc8, 0xcc, 0x1a, 0x65, 0x11, 0x62, 0x01, 0x00, 0x6a, 0x2a, 0x78, 0x39 };

    // Compressed: flag 1.
    const compressed = try fontRecord(gpa, face.len, 1, &zlib_face, "");
    defer gpa.free(compressed);
    const out = try font(gpa, compressed, .{}, null);
    defer gpa.free(out);
    try testing.expectEqualStrings(face, out);

    // Compressed, then obfuscated: flags 1 and 2; the key undoes the XOR first.
    var hidden = zlib_face;
    for (&hidden, 0..) |*byte, i| byte.* ^= "k3y"[i % 3];
    const both = try fontRecord(gpa, face.len, 3, &hidden, "k3y");
    defer gpa.free(both);
    const out2 = try font(gpa, both, .{}, null);
    defer gpa.free(out2);
    try testing.expectEqualStrings(face, out2);

    // Without the key it is not a font.
    const nokey = try fontRecord(gpa, face.len, 3, &hidden, "");
    defer gpa.free(nokey);
    try testing.expectError(error.CorruptEntry, font(gpa, nokey, .{}, null));
    // The size in the header must be what comes out.
    const wrong = try fontRecord(gpa, face.len + 1, 1, &zlib_face, "");
    defer gpa.free(wrong);
    try testing.expectError(error.CorruptEntry, font(gpa, wrong, .{}, null));
    // A size no stream of that length can have is refused before anything is allocated.
    const huge = try fontRecord(gpa, 30000, 1, &zlib_face, "");
    defer gpa.free(huge);
    try testing.expectError(error.CorruptEntry, font(gpa, huge, .{}, null));
    try testing.expectError(error.LimitExceeded, font(gpa, huge, .{ .max_entry_bytes = 1000 }, null));
    // A stream that is cut short.
    const cut = try fontRecord(gpa, face.len, 1, zlib_face[0..16], "");
    defer gpa.free(cut);
    try testing.expectError(error.CorruptEntry, font(gpa, cut, .{}, null));
    // Not a stream at all.
    const junk = try fontRecord(gpa, face.len, 1, "not zlib data at all", "");
    defer gpa.free(junk);
    try testing.expectError(error.CorruptEntry, font(gpa, junk, .{}, null));
    // Allocation failure frees what was taken.
    try testing.checkAllAllocationFailures(gpa, struct {
        fn run(a: mem.Allocator, record: []const u8) !void {
            const f = try font(a, record, .{}, null);
            a.free(f);
        }
    }.run, .{both});
}

fn fontRecord(gpa: mem.Allocator, size: usize, flags: u32, data: []const u8, key: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "FONT");
    const data_start: u32 = @intCast(24 + key.len);
    for ([_]u32{ @intCast(size), flags, data_start, @intCast(key.len), 24 }) |v| try out.appendSlice(gpa, &mem.toBytes(mem.nativeToBig(u32, v)));
    try out.appendSlice(gpa, key);
    try out.appendSlice(gpa, data);
    return out.toOwnedSlice(gpa);
}

test "an encrypted AZW3 is reported, and its pictures are still listed" {
    const gpa = testing.allocator;
    const Publication = @import("../../publication.zig").Publication;
    const file = try testBookWith(gpa, .{ .encryption = 2 });
    defer gpa.free(file);
    var p = try Publication.open(gpa, file, .{}, null);
    defer p.deinit();
    try testing.expect(p.problem != null);
    try testing.expectEqual(diagnostics.Code.mobi_encrypted, p.problem.?.code.?);
    // Nothing is decrypted: the book has no text, and reading says why.
    try testing.expectEqual(0, p.toc.len);
    var d: Diagnostic = .{};
    try testing.expectError(error.Unsupported, p.read(gpa, 0, &d));
    try testing.expectEqual(diagnostics.Code.mobi_encrypted, d.code.?);
    var pictures: usize = 0;
    for (p.resources) |r| {
        if (mem.startsWith(u8, r.media_type, "image/png")) pictures += 1;
    }
    try testing.expectEqual(1, pictures);
}

test "a combined file whose KF8 half cannot be put together is read as the MOBI book" {
    const gpa = testing.allocator;
    const Publication = @import("../../publication.zig").Publication;
    const file = try combinedBook(gpa, "BOUNDARY");
    defer gpa.free(file);
    // Damage the half's flow table, which is the second to last of its records.
    const fdst = mem.lastIndexOf(u8, file, "FDST").?;
    file[fdst] = 'X';
    var p = try Publication.open(gpa, file, .{}, null);
    defer p.deinit();
    try testing.expectEqual(.mobi, p.format);
    // Why the better half was not used.
    try testing.expect(p.problem != null);
    try testing.expectEqual(diagnostics.Code.mobi_index_invalid, p.problem.?.code.?);
    const body = try p.read(gpa, 0, null);
    defer gpa.free(body);
    try testing.expect(mem.indexOf(u8, body, "old half") != null);
    // The picture is listed once: the half's own records are not pictures.
    var pictures: usize = 0;
    for (p.resources) |r| {
        if (mem.startsWith(u8, r.path, "images/")) pictures += 1;
    }
    try testing.expectEqual(1, pictures);
}

test "combined file under allocation failure" {
    const file = try combinedBook(testing.allocator, "BOUNDARY");
    defer testing.allocator.free(file);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: mem.Allocator, bytes: []const u8) !void {
            var p = try @import("../../publication.zig").Publication.open(gpa, bytes, .{}, null);
            p.deinit();
        }
    }.run, .{file});
}
