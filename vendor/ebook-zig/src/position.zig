// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! A place in a publication that can be saved and found again, also after the
//! library has changed how it turns a book into text (decision 0010).
//!
//! A byte offset into `Blocks.text` holds only until the next version. A
//! `Point` also keeps the words on both sides of it, after the idea of the Web
//! Annotation `TextQuoteSelector` (w3.org/TR/annotation-model), and `resolve`
//! looks for them. White space and soft hyphens are left out of the
//! comparison, so a change in how blocks are joined or text is spaced does not
//! lose the place.
//!
//! A highlight is two points: its start with `.forward`, its end with
//! `.backward`.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("diagnostics.zig");
const Error = diagnostics.Error;
const block_list = @import("blocks.zig");
const publication = @import("publication.zig");
const Publication = publication.Publication;
const Format = @import("detect.zig").Format;

const OOM = mem.Allocator.Error;

/// Characters kept on each side.
const context_characters = 32;
/// A single side shorter than this, in bytes, is too common to search for.
const least_partial = 8;
/// Longest saved form `parse` accepts.
pub const max_encoded = 16 * 1024;
/// A search for a place that has moved reads no more documents, and no more
/// text, than this.
const max_documents = 4096;
const max_searched = 256 << 20;

/// How far `resolveWithin` may search.
pub const SearchLimits = struct {
    /// Documents read.
    documents: usize = max_documents,
    /// Bytes of text, after which no further document is read.
    searched: u64 = max_searched,
};

/// Which side the point holds to if the two come apart.
pub const Lean = enum {
    /// The text after it: a reading position, or where a highlight begins.
    forward,
    /// The text before it: where a highlight ends.
    backward,
};

pub const Point = struct {
    /// The path of the document, or of a comic's page picture.
    path: []const u8,
    /// Its index in `Publication.resources` when the point was made.
    resource: u32,
    /// The offset in that document's text, and the length of that text.
    offset: u32,
    length: u32,
    lean: Lean,
    /// The text on each side, without white space and soft hyphens.
    before: []const u8,
    after: []const u8,

    pub fn deinit(p: *Point, gpa: mem.Allocator) void {
        gpa.free(p.path);
        gpa.free(p.before);
        gpa.free(p.after);
        p.* = undefined;
    }

    /// The saved form: one line of text without spaces. Fields that a later
    /// version adds are ignored by `parse`.
    pub fn write(p: Point, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("ebz1;r={d};o={d};n={d};l={c};p=", .{ p.resource, p.offset, p.length, @as(u8, if (p.lean == .forward) 'f' else 'b') });
        try escape(w, p.path);
        try w.writeAll(";b=");
        try escape(w, p.before);
        try w.writeAll(";a=");
        try escape(w, p.after);
    }

    /// `write` into new memory, which the caller frees.
    pub fn encode(p: Point, gpa: mem.Allocator) OOM![]u8 {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        p.write(&out.writer) catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }

    /// Reads the saved form. The result is freed with `deinit`.
    pub fn parse(gpa: mem.Allocator, saved: []const u8) (OOM || error{InvalidPosition})!Point {
        if (saved.len > max_encoded) return error.InvalidPosition;
        var fields = mem.splitScalar(u8, saved, ';');
        if (!mem.eql(u8, fields.first(), "ebz1")) return error.InvalidPosition;
        var resource: ?u32 = null;
        var offset: ?u32 = null;
        var length: ?u32 = null;
        var lean: Lean = .forward;
        var strings: [3][]const u8 = @splat("");
        while (fields.next()) |field| {
            if (field.len < 2 or field[1] != '=') continue;
            const value = field[2..];
            switch (field[0]) {
                'r' => resource = std.fmt.parseInt(u32, value, 10) catch return error.InvalidPosition,
                'o' => offset = std.fmt.parseInt(u32, value, 10) catch return error.InvalidPosition,
                'n' => length = std.fmt.parseInt(u32, value, 10) catch return error.InvalidPosition,
                'l' => lean = if (mem.eql(u8, value, "b")) .backward else .forward,
                'p' => strings[0] = value,
                'b' => strings[1] = value,
                'a' => strings[2] = value,
                else => {},
            }
        }
        if (resource == null or offset == null or length == null) return error.InvalidPosition;
        const path = try unescape(gpa, strings[0]);
        errdefer gpa.free(path);
        const before = try unescape(gpa, strings[1]);
        errdefer gpa.free(before);
        const after = try unescape(gpa, strings[2]);
        errdefer gpa.free(after);
        if (!std.unicode.utf8ValidateSlice(before) or !std.unicode.utf8ValidateSlice(after)) return error.InvalidPosition;
        return .{ .path = path, .resource = resource.?, .offset = offset.?, .length = length.?, .lean = lean, .before = before, .after = after };
    }
};

fn escape(w: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    for (bytes) |c| {
        if (c <= ' ' or c == 0x7f or c == '%' or c == ';' or c == '=') {
            try w.print("%{X:0>2}", .{c});
        } else try w.writeByte(c);
    }
}

fn unescape(gpa: mem.Allocator, value: []const u8) (OOM || error{InvalidPosition})![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < value.len) : (i += 1) {
        if (value[i] != '%') {
            try out.append(gpa, value[i]);
            continue;
        }
        if (value.len - i < 3) return error.InvalidPosition;
        try out.append(gpa, std.fmt.parseInt(u8, value[i + 1 .. i + 3], 16) catch return error.InvalidPosition);
        i += 2;
    }
    return out.toOwnedSlice(gpa);
}

/// A text with white space and soft hyphens taken out.
const Squeezed = struct {
    text: []const u8,
    /// Where each byte of `text` was.
    from: []const u32,
    /// What was allocated, which `text` and `from` begin.
    text_buffer: []u8,
    from_buffer: []u32,

    /// What `doc` says in the book's own words: white space, soft hyphens and
    /// what style sheets add are left out.
    fn init(gpa: mem.Allocator, doc: *const block_list.Blocks) OOM!Squeezed {
        const original = doc.text;
        // The runs, in the order of the text.
        var block: usize = 0;
        var run: usize = 0;
        const text = try gpa.alloc(u8, original.len);
        errdefer gpa.free(text);
        const from = try gpa.alloc(u32, original.len);
        var n: usize = 0;
        var i: usize = 0;
        while (i < original.len) : (i += 1) {
            const c = original[i];
            while (block < doc.blocks.len) {
                const runs = doc.blocks[block].runs;
                if (run >= runs.len) {
                    block += 1;
                    run = 0;
                } else if (runs[run].end <= i) {
                    run += 1;
                } else break;
            }
            if (block < doc.blocks.len) {
                const here = doc.blocks[block].runs[run];
                if (here.generated and i >= here.start) continue;
            }
            if (std.ascii.isWhitespace(c)) continue;
            if (c == 0xc2 and i + 1 < original.len and original[i + 1] == 0xad) {
                i += 1;
                continue;
            }
            text[n] = c;
            from[n] = @intCast(i);
            n += 1;
        }
        return .{ .text = text[0..n], .from = from[0..n], .text_buffer = text, .from_buffer = from };
    }

    fn deinit(s: *Squeezed, gpa: mem.Allocator) void {
        gpa.free(s.text_buffer);
        gpa.free(s.from_buffer);
    }

    /// The first byte of `text` that was at or after `offset`.
    fn index(s: Squeezed, offset: u32) usize {
        var low: usize = 0;
        var high: usize = s.from.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (s.from[middle] < offset) low = middle + 1 else high = middle;
        }
        return low;
    }
};

/// The point at byte `offset` of `doc`, which is `p.blocks` of `resource`.
/// The caller frees it with `Point.deinit`.
pub fn capture(gpa: mem.Allocator, p: *const Publication, resource: u32, doc: *const block_list.Blocks, offset: u32, lean: Lean) OOM!Point {
    var squeezed: Squeezed = try .init(gpa, doc);
    defer squeezed.deinit(gpa);
    // A comic's page holds only its number: the picture's name is the place.
    if (isComic(p.format)) squeezed.text = squeezed.text[0..0];
    const at = @min(squeezed.index(offset), squeezed.text.len);

    var start = at;
    var characters: usize = 0;
    while (start > 0 and characters < context_characters) {
        start -= 1;
        // Counted at the first byte of each.
        if (squeezed.text[start] & 0xc0 != 0x80) characters += 1;
    }
    var end = at;
    // Inside a character, for an offset that was.
    while (end < squeezed.text.len and squeezed.text[end] & 0xc0 == 0x80) end += 1;
    const from = end;
    characters = 0;
    while (end < squeezed.text.len) : (end += 1) {
        if (squeezed.text[end] & 0xc0 != 0x80) {
            if (characters == context_characters) break;
            characters += 1;
        }
    }

    const path = try gpa.dupe(u8, savedPath(p, resource));
    errdefer gpa.free(path);
    const before = try gpa.dupe(u8, squeezed.text[start..from]);
    errdefer gpa.free(before);
    const after = try gpa.dupe(u8, squeezed.text[from..end]);
    return .{
        .path = path,
        .resource = resource,
        .offset = @intCast(@min(offset, doc.text.len)),
        .length = @intCast(doc.text.len),
        .lean = lean,
        .before = before,
        .after = after,
    };
}

fn isComic(format: Format) bool {
    return switch (format) {
        .cbz, .cbr, .cb7, .cbt => true,
        else => false,
    };
}

/// A comic's page documents are named by their place; the pictures keep the
/// archive's names.
fn savedPath(p: *const Publication, resource: u32) []const u8 {
    if (p.section_of.len > resource) if (p.section_of[resource]) |section| {
        if (p.pageImage(section)) |picture| return p.resources[picture].path;
    };
    return if (resource < p.resources.len) p.resources[resource].path else "";
}

pub const Quality = enum {
    /// Both sides were found together.
    exact,
    /// Only the side the point leans to, or only the other, was found.
    partial,
    /// Neither: the same fraction of the way through the same document, or
    /// failing that, through the one at the same index.
    approximate,
};

pub const Resolved = struct {
    resource: u32,
    /// In the reading order, if the document is in it.
    section: ?u32,
    /// Into the text of `p.blocks` of `resource`.
    offset: u32,
    quality: Quality,
};

fn isDocument(p: *const Publication, resource: usize) bool {
    const t = p.resources[resource].media_type;
    return mem.eql(u8, t, "application/xhtml+xml") or mem.eql(u8, t, "application/x-dtbook+xml") or mem.eql(u8, t, "text/html");
}

/// `offset` of `length` as the same fraction of `now`.
fn scaled(offset: u32, length: u32, now: usize) u32 {
    if (length == 0) return 0;
    return @intCast(@min(@as(u64, offset) * now / length, now));
}

const Found = struct { offset: u32, quality: Quality };

/// The occurrence of `needle` whose `skip`th byte is nearest to `wanted`.
fn nearest(squeezed: Squeezed, needle: []const u8, skip: usize, wanted: u32) ?usize {
    var best: ?usize = null;
    var best_distance: u64 = 0;
    var from: usize = 0;
    while (mem.indexOfPos(u8, squeezed.text, from, needle)) |found| : (from = found + 1) {
        const at = found + skip;
        const place: u32 = if (at < squeezed.from.len) squeezed.from[at] else squeezed.from[squeezed.from.len - 1];
        const distance = @abs(@as(i64, place) - wanted);
        if (best == null or distance < best_distance) {
            best = at;
            best_distance = distance;
        } else if (place > wanted) break; // Only farther from here on.
    }
    return best;
}

/// The offset in `text` of the squeezed position `at`, held to the side the
/// point leans to.
fn offsetOf(squeezed: Squeezed, at: usize, lean: Lean, length: usize) u32 {
    if (lean == .backward and at > 0) return squeezed.from[at - 1] + 1;
    return if (at < squeezed.from.len) squeezed.from[at] else @intCast(length);
}

fn find(gpa: mem.Allocator, doc: *const block_list.Blocks, point: Point) OOM!?Found {
    const text = doc.text;
    if (point.before.len == 0 and point.after.len == 0) return null;
    var squeezed: Squeezed = try .init(gpa, doc);
    defer squeezed.deinit(gpa);
    if (squeezed.text.len == 0) return null;
    const wanted = scaled(point.offset, point.length, text.len);

    const both = try mem.concat(gpa, u8, &.{ point.before, point.after });
    defer gpa.free(both);
    if (nearest(squeezed, both, point.before.len, wanted)) |at| {
        return .{ .offset = offsetOf(squeezed, at, point.lean, text.len), .quality = .exact };
    }
    const sides: [2]Lean = if (point.lean == .forward) .{ .forward, .backward } else .{ .backward, .forward };
    for (sides) |side| {
        const needle = if (side == .forward) point.after else point.before;
        if (needle.len < least_partial) continue;
        const skip = if (side == .forward) 0 else needle.len;
        if (nearest(squeezed, needle, skip, wanted)) |at| {
            // Held to the text that was found.
            return .{ .offset = offsetOf(squeezed, at, side, text.len), .quality = .partial };
        }
    }
    return null;
}

/// A passage as other readers save one: the `TextQuoteSelector` of the W3C Web
/// Annotation Data Model (§4.2.4). The strings are the book's text, without
/// what style sheets add; writing them as JSON is the caller's.
pub const Quote = struct {
    prefix: []const u8,
    exact: []const u8,
    suffix: []const u8,

    pub fn deinit(q: *Quote, gpa: mem.Allocator) void {
        gpa.free(q.prefix);
        gpa.free(q.exact);
        gpa.free(q.suffix);
        q.* = undefined;
    }
};

/// Longest `prefix`, `exact` and `suffix` together that `fromQuote` takes.
pub const max_quote = 64 * 1024;

/// The bytes of `doc.text` from `start` to `end` without generated runs.
fn own(gpa: mem.Allocator, doc: *const block_list.Blocks, start: usize, end: usize) OOM![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var done = start;
    for (doc.blocks) |block| for (block.runs) |run| {
        if (!run.generated or run.end <= done or run.start >= end) continue;
        try out.appendSlice(gpa, doc.text[done..@max(done, run.start)]);
        done = @min(run.end, end);
    };
    try out.appendSlice(gpa, doc.text[done..end]);
    return out.toOwnedSlice(gpa);
}

/// The quote of `doc.text[start..end]` with up to 32 characters on each side.
/// Offsets inside a character move back to its first byte. The caller frees it
/// with `Quote.deinit`.
pub fn quote(gpa: mem.Allocator, doc: *const block_list.Blocks, start: u32, end: u32) OOM!Quote {
    const text = doc.text;
    var from: usize = @min(start, text.len);
    var to: usize = @min(@max(end, start), text.len);
    while (from > 0 and from < text.len and text[from] & 0xc0 == 0x80) from -= 1;
    while (to > from and to < text.len and text[to] & 0xc0 == 0x80) to -= 1;

    var first = from;
    var characters: usize = 0;
    while (first > 0 and characters < context_characters) {
        first -= 1;
        if (text[first] & 0xc0 != 0x80) characters += 1;
    }
    var last = to;
    characters = 0;
    while (last < text.len) : (last += 1) {
        if (text[last] & 0xc0 != 0x80) {
            if (characters == context_characters) break;
            characters += 1;
        }
    }

    const prefix = try own(gpa, doc, first, from);
    errdefer gpa.free(prefix);
    const exact = try own(gpa, doc, from, to);
    errdefer gpa.free(exact);
    const suffix = try own(gpa, doc, to, last);
    return .{ .prefix = prefix, .exact = exact, .suffix = suffix };
}

pub const Passage = struct { start: Resolved, end: Resolved };

/// Where another reader's quote is in `p`. `path` is the document it was in,
/// as `Publication.resources` names it, or "" if unknown. The comparison is
/// that of `resolve`: white space and soft hyphens do not count. Null if the
/// words are not found; nothing approximate is given, since a quote holds no
/// offset. The quoted words must be there: the text before and after only
/// chooses between places, and with neither found the passage is null. Where
/// the words occur twice, the first is taken. Comics have none.
pub fn fromQuote(gpa: mem.Allocator, p: *Publication, path: []const u8, q: Quote) (Error || error{InvalidPosition})!?Passage {
    if (q.prefix.len > max_quote or q.exact.len > max_quote or q.suffix.len > max_quote or
        q.prefix.len + q.exact.len + q.suffix.len > max_quote) return error.InvalidPosition;
    if (isComic(p.format)) return null;
    const all = try mem.concat(gpa, u8, &.{ q.prefix, q.exact, q.suffix });
    defer gpa.free(all);
    if (!std.unicode.utf8ValidateSlice(all)) return error.InvalidPosition;
    const before = try squeeze(gpa, q.prefix);
    defer gpa.free(before);
    const exact = try squeeze(gpa, q.exact);
    defer gpa.free(exact);
    const after = try squeeze(gpa, q.suffix);
    defer gpa.free(after);
    if (exact.len == 0) return null;
    const rest = try mem.concat(gpa, u8, &.{ exact, after });
    defer gpa.free(rest);

    const resource: u32 = for (p.resources, 0..) |_, i| {
        if (mem.eql(u8, savedPath(p, @intCast(i)), path)) break @intCast(i);
    } else 0;
    const at: Point = .{ .path = path, .resource = resource, .offset = 0, .length = 0, .lean = .forward, .before = before, .after = rest };
    const start = try resolve(gpa, p, at) orelse return null;
    if (start.quality == .approximate) return null;

    // The words themselves must be there: the context only chooses between
    // places, so a start found by one side of it is no start unless the quoted
    // words follow. The end is where those words end, in the document that has
    // the start.
    var doc = p.blocks(gpa, start.resource, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return err,
    };
    defer doc.deinit();
    var squeezed: Squeezed = try .init(gpa, &doc);
    defer squeezed.deinit(gpa);
    const first = squeezed.index(start.offset);
    const last = first + exact.len;
    if (last > squeezed.text.len or !mem.eql(u8, squeezed.text[first..last], exact)) return null;
    // From the first of the words, not from where a search by the text before
    // left the place.
    var from_start = start;
    from_start.offset = squeezed.from[first];
    var end = start;
    end.offset = squeezed.from[last - 1] + 1;
    // Both sides of the context were found only if the words after are there too.
    if (!mem.startsWith(u8, squeezed.text[last..], after)) end.quality = .partial;
    return .{ .start = from_start, .end = end };
}

/// `bytes` without white space and soft hyphens.
fn squeeze(gpa: mem.Allocator, bytes: []const u8) OOM![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        if (std.ascii.isWhitespace(bytes[i])) continue;
        if (bytes[i] == 0xc2 and i + 1 < bytes.len and bytes[i + 1] == 0xad) {
            i += 1;
            continue;
        }
        try out.append(gpa, bytes[i]);
    }
    return out.toOwnedSlice(gpa);
}

/// The page with the same picture, else the one at the same place.
fn comicPage(p: *const Publication, point: Point) ?Resolved {
    if (p.sections.len == 0) return null;
    // The pictures come first among the resources, the pages' documents after.
    var section: usize = @min(point.resource -| p.sections.len, p.sections.len - 1);
    var quality: Quality = .approximate;
    for (0..p.sections.len) |i| {
        if (!mem.eql(u8, p.resources[p.pageImage(@intCast(i)).?].path, point.path)) continue;
        section = i;
        quality = .exact;
        break;
    }
    return .{ .resource = p.sections[section].document.?, .section = @intCast(section), .offset = 0, .quality = quality };
}

/// Where `point` is in `p`, which need not be the same file or have been read
/// by the same version of the library. The document it was in is searched
/// first, then the others, nearest first. Null only for a publication without
/// text documents. Several threads may call it at once, as `p.blocks`.
pub fn resolve(gpa: mem.Allocator, p: *Publication, point: Point) Error!?Resolved {
    return resolveWithin(gpa, p, point, .{});
}

/// `resolve`, reading no more than `limits` allows: a place not found within
/// them is given as `approximate`.
pub fn resolveWithin(gpa: mem.Allocator, p: *Publication, point: Point, limits: SearchLimits) Error!?Resolved {
    const count = p.resources.len;
    if (isComic(p.format)) return comicPage(p, point);
    // The document that had the point: by path, else by index.
    var home: ?usize = null;
    var by_path = false;
    for (p.resources, 0..) |_, i| {
        if (!isDocument(p, i) or !mem.eql(u8, savedPath(p, @intCast(i)), point.path)) continue;
        home = i;
        by_path = true;
        break;
    }
    const middle: usize = home orelse @min(point.resource, count -| 1);

    var partial: ?Resolved = null;
    var documents: usize = 0;
    var searched: u64 = 0;
    // Where the point would be if nothing is found.
    var fallback: ?Resolved = null;
    var distance: usize = 0;
    search: while (distance <= count) : (distance += 1) {
        // After the home document, then before it.
        for ([_]?usize{
            if (middle + distance < count) middle + distance else null,
            if (distance != 0 and distance <= middle) middle - distance else null,
        }) |candidate| {
            const i = candidate orelse continue;
            if (!isDocument(p, i)) continue;
            if (documents == limits.documents or searched > limits.searched) break :search;
            documents += 1;
            var doc = p.blocks(gpa, @intCast(i), null) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer doc.deinit();
            searched += doc.text.len;
            const here: Resolved = .{
                .resource = @intCast(i),
                .section = p.section_of[i],
                .offset = scaled(point.offset, point.length, doc.text.len),
                .quality = .approximate,
            };
            if (fallback == null) fallback = here;
            // A document without text, such as a cover, is found by its name.
            if (by_path and i == middle and point.before.len == 0 and point.after.len == 0) {
                var same = here;
                same.quality = .exact;
                return same;
            }
            if (try find(gpa, &doc, point)) |found| {
                var result = here;
                result.offset = found.offset;
                result.quality = found.quality;
                if (found.quality == .exact) return result;
                if (partial == null) partial = result;
            }
        }
    }
    var result = partial orelse fallback orelse return null;
    // Not inside a character.
    if (result.quality == .approximate and result.offset != 0) {
        var doc = p.blocks(gpa, result.resource, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return result,
        };
        defer doc.deinit();
        while (result.offset > 0 and result.offset < doc.text.len and doc.text[result.offset] & 0xc0 == 0x80) result.offset -= 1;
    }
    return result;
}
