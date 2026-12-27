//! Retrieval for RAG: split stored document text into section-aware chunks and rank the chunks of a few
//! candidate documents against a query. Pure functions over text; the HTTP layer finds the candidate
//! documents and reads their stored text (docs/decisions/0030).
//!
//! Chunks are cut at paragraph boundaries and never span a heading unless the section is tiny; a block
//! larger than the chunk size is split at line or sentence ends. Neighbouring chunks overlap by whole blocks
//! (up to `overlap` characters). Every chunk records the heading path above it, its byte span in the stored
//! text (so a citation can point at an exact place), and a page number when the text carries page breaks
//! (a form feed, or the line `<!-- page break -->`, as Docling can write with its page-break option).
//! Inline images (`![alt](data:...)`) are dropped: they are megabytes of base64 and never help a reader.

const std = @import("std");
const queryparse = @import("queryparse.zig");
const answer = @import("answer.zig");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// Target size of a chunk in bytes of text.
    chunk_chars: u32 = 1200,
    /// Whole blocks from the end of the previous chunk repeated at the start of the next, up to this many bytes.
    overlap: u32 = 150,
};

/// The chunking the chunk index is built with: the chunks it names are re-made with these when a passage is read.
pub const index_chunk_options: Options = .{ .chunk_chars = 1200, .overlap = 150 };

pub const min_chunk_chars = 200;
pub const max_chunk_chars = 8000;

pub const Chunk = struct {
    /// Position among the document's chunks, from 0.
    index: u32,
    /// Byte span in the stored text (a chunk that repeats overlap starts earlier than the previous one ends).
    start: usize,
    end: usize,
    /// Headings above the chunk, outermost first (text without the `#` marks).
    heading: []const []const u8,
    /// Page of the chunk's start when the text has page breaks.
    page: ?u32,
    /// The text, without inline images.
    text: []const u8,
    /// Pictures that sit in this chunk's span, as numbers for `nthInlineImage` (from `dkimg:N` references).
    images: []const u32 = &.{},
    /// Entry names in the chunk: bold terms that open a paragraph (`**MUNINN:**`), at most eight. Encyclopedias
    /// converted to Markdown often have these and no headings, so this says what a passage is about.
    entries: []const []const u8 = &.{},
};

/// The bold term a paragraph opens with, without its colon or full stop, or null.
fn leadingLabel(text: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, "**")) return null;
    const close = std.mem.indexOfPos(u8, text, 2, "**") orelse return null;
    if (close > 102 or std.mem.indexOfScalar(u8, text[2..close], '\n') != null) return null;
    const label = std.mem.trim(u8, text[2..close], " \t:.;,");
    return if (label.len == 0) null else label;
}

const Block = struct {
    start: usize,
    end: usize,
    kind: enum { text, heading, image, page_break },
    level: u8 = 0,
    /// For a heading: its text. For text: the block's kept text (images cut out).
    text: []const u8 = "",
    /// Pictures of the original file placed in this block (`dkimg:N` references).
    images: []const u32 = &.{},
    /// A block that opens with a bold term (`**MUNINN:** ...`, how encyclopedias converted to Markdown mark entries).
    label: ?[]const u8 = null,
    page: ?u32 = null,
    /// The heading path in force for this block (shared slices).
    path: []const []const u8 = &.{},
};

fn isDataImage(block: []const u8) bool {
    const t = std.mem.trim(u8, block, " \t\r\n");
    return std.mem.startsWith(u8, t, "![") and std.mem.indexOf(u8, t, "](data:") != null;
}

fn withoutFormFeeds(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, s, 0x0c) == null) return s;
    var out: std.ArrayList(u8) = .empty;
    for (s) |b| if (b != 0x0c) try out.append(arena, b);
    return std.mem.trim(u8, out.items, " \t\r\n");
}

/// One inline data image: `![alt](data:MIME;base64,DATA)`.
const DataImage = struct { start: usize, end: usize, mime: []const u8, data: []const u8 };

/// The first inline data image at or after `from`.
fn nextDataImage(s: []const u8, from: usize) ?DataImage {
    var i = from;
    while (std.mem.indexOfPos(u8, s, i, "![")) |at| {
        i = at + 2;
        // An image's alt text ends at the first `](`; it is an inline data image if what follows is `data:`.
        const close = std.mem.indexOfPos(u8, s, at + 2, "](") orelse return null;
        if (!std.mem.startsWith(u8, s[close..], "](data:")) continue;
        if (std.mem.indexOfScalar(u8, s[at..close], '\n') != null) continue;
        const paren = std.mem.indexOfScalarPos(u8, s, close, ')') orelse return null;
        const body = s[close + "](data:".len .. paren];
        const semi = std.mem.indexOfScalar(u8, body, ';') orelse continue;
        const comma = std.mem.indexOfScalar(u8, body, ',') orelse continue;
        if (comma < semi) continue;
        return .{ .start = at, .end = paren + 1, .mime = body[0..semi], .data = body[comma + 1 ..] };
    }
    return null;
}

/// Replaces each inline data image with `![](dkimg:N)`, N counting from 0 in the order they occur, so the text stays
/// small and the picture can still be fetched from the original file (see `nthInlineImage`).
pub fn replaceInlineImages(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    var n: usize = 0;
    while (nextDataImage(s, pos)) |img| {
        try out.appendSlice(arena, s[pos..img.start]);
        try out.print(arena, "![](dkimg:{d})", .{n});
        n += 1;
        pos = img.end;
    }
    if (n == 0) return s;
    try out.appendSlice(arena, s[pos..]);
    return out.items;
}

pub const Image = struct { mime: []const u8, bytes: []const u8 };

/// Where one inline data image (the whole `![..](data:..)`) sits in a file.
pub const Span = struct { start: usize, len: usize };

/// The places of all inline data images, in the order `replaceInlineImages` numbers them.
pub fn inlineImageSpans(gpa: Allocator, s: []const u8) Allocator.Error![]Span {
    var out: std.ArrayList(Span) = .empty;
    errdefer out.deinit(gpa);
    var pos: usize = 0;
    while (nextDataImage(s, pos)) |img| {
        try out.append(gpa, .{ .start = img.start, .len = img.end - img.start });
        pos = img.end;
    }
    return out.toOwnedSlice(gpa);
}

/// The `n`th inline data image of a file's text (numbered as in `replaceInlineImages`), decoded. Only picture types
/// that cannot carry script are returned.
pub fn nthInlineImage(arena: Allocator, s: []const u8, n: usize) Allocator.Error!?Image {
    var pos: usize = 0;
    var k: usize = 0;
    while (nextDataImage(s, pos)) |img| : (k += 1) {
        pos = img.end;
        if (k != n) continue;
        const allowed = [_][]const u8{ "image/png", "image/jpeg", "image/gif", "image/webp" };
        var ok = false;
        for (allowed) |m| if (std.mem.eql(u8, m, img.mime)) {
            ok = true;
        };
        if (!ok) return null;
        const dec = std.base64.standard.decoderWithIgnore(" \t\r\n");
        const size = dec.calcSizeUpperBound(img.data.len);
        const buf = try arena.alloc(u8, size);
        const got = dec.decode(buf, img.data) catch return null;
        return .{ .mime = img.mime, .bytes = buf[0..got] };
    }
    return null;
}

/// The number in `dkimg:N` references of a text (`![](dkimg:3)`, any alt text), found in order, and the text without them.
fn takeImageRefs(arena: Allocator, s: []const u8, refs: *std.ArrayList(u32)) Allocator.Error![]const u8 {
    if (std.mem.indexOf(u8, s, "](dkimg:") == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, s, pos, "![")) |at| {
        const close = std.mem.indexOfPos(u8, s, at + 2, "](") orelse break;
        if (!std.mem.startsWith(u8, s[close..], "](dkimg:") or std.mem.indexOfScalar(u8, s[at..close], '\n') != null) {
            try out.appendSlice(arena, s[pos .. at + 2]);
            pos = at + 2;
            continue;
        }
        const paren = std.mem.indexOfScalarPos(u8, s, close, ')') orelse break;
        const num = std.fmt.parseInt(u32, s[close + "](dkimg:".len .. paren], 10) catch {
            try out.appendSlice(arena, s[pos .. at + 2]);
            pos = at + 2;
            continue;
        };
        try refs.append(arena, num);
        try out.appendSlice(arena, s[pos..at]);
        pos = paren + 1;
    }
    try out.appendSlice(arena, s[pos..]);
    return std.mem.trim(u8, out.items, " \t\r\n");
}

/// Removes `![alt](data:...)` images from text (returns `s` itself when there are none).
pub fn withoutInlineImages(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOf(u8, s, "](data:") == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '!' and i + 1 < s.len and s[i + 1] == '[') {
            // An image's alt text ends at the first `](`; it is an inline data image if what follows is `data:`.
            if (std.mem.indexOfPos(u8, s, i + 2, "](")) |close| {
                if (std.mem.startsWith(u8, s[close..], "](data:") and std.mem.indexOfScalar(u8, s[i..close], '\n') == null) {
                    if (std.mem.indexOfScalarPos(u8, s, close, ')')) |paren| {
                        i = paren + 1;
                        continue;
                    }
                }
            }
        }
        try out.append(arena, s[i]);
        i += 1;
    }
    return out.items;
}

fn pageMarker(line: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, line, "<!-- page ") or !std.mem.endsWith(u8, line, " -->")) return null;
    return std.fmt.parseInt(u32, line["<!-- page ".len .. line.len - " -->".len], 10) catch null;
}

fn headingOf(line: []const u8) ?struct { level: u8, text: []const u8 } {
    var n: usize = 0;
    while (n < line.len and line[n] == '#') n += 1;
    if (n == 0 or n > 6 or n >= line.len or line[n] != ' ') return null;
    return .{ .level = @intCast(n), .text = std.mem.trim(u8, line[n..], " \t#") };
}

/// Splits `text` into blocks (separated by blank lines) with heading paths and pages.
fn blocks(arena: Allocator, text: []const u8) Allocator.Error![]Block {
    var out: std.ArrayList(Block) = .empty;
    var stack: std.ArrayList(struct { level: u8, text: []const u8 }) = .empty;
    var page: u32 = 1;
    var saw_pages = false;
    var pos: usize = 0;
    while (pos < text.len) {
        // Skip blank lines.
        while (pos < text.len and (text[pos] == '\n' or text[pos] == '\r')) pos += 1;
        if (pos >= text.len) break;
        var end = pos;
        while (end < text.len) {
            const nl = std.mem.indexOfScalarPos(u8, text, end, '\n') orelse {
                end = text.len;
                break;
            };
            // A blank line (possibly with spaces) ends the block.
            var j = nl + 1;
            while (j < text.len and (text[j] == ' ' or text[j] == '\t' or text[j] == '\r')) j += 1;
            if (j >= text.len or text[j] == '\n') {
                end = nl;
                break;
            }
            end = nl + 1;
        }
        const raw = text[pos..end];
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        var b: Block = .{ .start = pos, .end = end, .kind = .text };
        // The page of a block that has text ahead of its page break.
        var before_break: ?u32 = null;
        if (pageMarker(trimmed)) |n| {
            // `<!-- page N -->`: what follows is on printed page N (0: not known).
            saw_pages = true;
            page = n;
            b.kind = .page_break;
            try out.append(arena, b);
            pos = end;
            continue;
        }
        if (std.mem.eql(u8, trimmed, "<!-- page break -->") or std.mem.indexOfScalar(u8, raw, 0x0c) != null) {
            // A form feed or the marker: the next text is on the next page. Text sharing the block with a
            // form feed is kept.
            saw_pages = true;
            if (std.mem.indexOfScalar(u8, raw, 0x0c)) |ff| {
                if (std.mem.trim(u8, raw[0..ff], " \t\r\n").len > 0) before_break = page;
            }
            page += @intCast(std.mem.count(u8, raw, "\x0c") + @intFromBool(std.mem.eql(u8, trimmed, "<!-- page break -->")));
            if (std.mem.eql(u8, trimmed, "<!-- page break -->")) {
                b.kind = .page_break;
                try out.append(arena, b);
                pos = end;
                continue;
            }
        }
        if (isDataImage(raw)) {
            b.kind = .image;
        } else if (headingOf(trimmed)) |h| {
            while (stack.items.len > 0 and stack.items[stack.items.len - 1].level >= h.level) _ = stack.pop();
            try stack.append(arena, .{ .level = h.level, .text = h.text });
            b.kind = .heading;
            b.level = h.level;
            b.text = h.text;
        } else {
            var refs: std.ArrayList(u32) = .empty;
            b.text = try withoutFormFeeds(arena, try takeImageRefs(arena, try withoutInlineImages(arena, trimmed), &refs));
            b.images = refs.items;
            b.label = leadingLabel(b.text);
        }
        b.page = before_break orelse if (saw_pages) page else null;
        const path = try arena.alloc([]const u8, stack.items.len);
        for (stack.items, path) |s, *p| p.* = s.text;
        b.path = path;
        try out.append(arena, b);
        pos = end;
    }
    // Page numbers before the first break were recorded as null; once breaks exist, the first pages are 1.
    if (saw_pages) for (out.items) |*b| {
        if (b.page == null) b.page = 1;
    };
    // Page 0 stands for "not known".
    for (out.items) |*b| if (b.page) |p| {
        if (p == 0) b.page = null;
    };
    return out.items;
}

/// Splits a block longer than `max` at line ends, then sentence ends, then anywhere on a space.
fn splitLong(arena: Allocator, text: []const u8, max: usize, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    var rest = text;
    while (rest.len > max) {
        var cut = max;
        // Back up to a line end, a sentence end or a space, within the last third of the window.
        const floor = max * 2 / 3;
        var found: ?usize = null;
        var k = max;
        while (k > floor) : (k -= 1) {
            if (rest[k - 1] == '\n') {
                found = k;
                break;
            }
        }
        if (found == null) {
            k = max;
            while (k > floor) : (k -= 1) {
                if ((rest[k - 1] == '.' or rest[k - 1] == '!' or rest[k - 1] == '?') and (k == rest.len or rest[k] == ' ' or rest[k] == '\n')) {
                    found = k;
                    break;
                }
            }
        }
        if (found == null) {
            k = max;
            while (k > floor) : (k -= 1) {
                if (rest[k - 1] == ' ') {
                    found = k;
                    break;
                }
            }
        }
        cut = found orelse max;
        // Never cut inside a UTF-8 sequence.
        while (cut > 0 and cut < rest.len and (rest[cut] & 0xC0) == 0x80) cut -= 1;
        if (cut == 0) cut = max;
        try out.append(arena, std.mem.trim(u8, rest[0..cut], " \t\r\n"));
        rest = std.mem.trimStart(u8, rest[cut..], " \t\r\n");
    }
    if (rest.len > 0) try out.append(arena, rest);
}

const Piece = struct { start: usize, end: usize, text: []const u8, page: ?u32, path: []const []const u8, heading: bool, images: []const u32 = &.{}, label: ?[]const u8 = null };

/// Chunks `text`. Everything is allocated from `arena`.
pub fn chunk(arena: Allocator, text: []const u8, options: Options) Allocator.Error![]const Chunk {
    const max: usize = std.math.clamp(options.chunk_chars, min_chunk_chars, max_chunk_chars);
    const bl = try blocks(arena, text);

    // Pieces: text blocks (long ones split), with headings kept as pieces so that sections can start a chunk.
    var pieces: std.ArrayList(Piece) = .empty;
    for (bl) |b| switch (b.kind) {
        .image, .page_break => {},
        .heading => try pieces.append(arena, .{ .start = b.start, .end = b.end, .text = text[b.start..b.end], .page = b.page, .path = b.path, .heading = true }),
        .text => {
            if (b.text.len == 0 and b.images.len == 0) continue;
            if (b.text.len <= max) {
                try pieces.append(arena, .{ .start = b.start, .end = b.end, .text = b.text, .page = b.page, .path = b.path, .heading = false, .images = b.images, .label = b.label });
            } else {
                var parts: std.ArrayList([]const u8) = .empty;
                try splitLong(arena, b.text, max, &parts);
                for (parts.items, 0..) |p, part_no| {
                    // The span of a part is found in the original block; images cut out make it approximate,
                    // so fall back to the whole block's span.
                    const at = std.mem.indexOf(u8, text[b.start..b.end], p[0..@min(p.len, 40)]);
                    const s = if (at) |a| b.start + a else b.start;
                    try pieces.append(arena, .{ .start = s, .end = @min(s + p.len, b.end), .text = p, .page = b.page, .path = b.path, .heading = false, .images = if (part_no == 0) b.images else &.{}, .label = if (part_no == 0) b.label else null });
                }
            }
        },
    };

    // In a court case a passage never runs from one kind of writing into another (majority, dissent, headnotes):
    // its label says what all of it is.
    const standingOf = struct {
        fn of(arena_: Allocator, p: Piece) Allocator.Error!answer.Standing {
            return answer.standing(try std.mem.join(arena_, " / ", p.path));
        }
    }.of;
    const kinds = try arena.alloc(answer.Standing, pieces.items.len);
    for (pieces.items, kinds) |p, *s| s.* = try standingOf(arena, p);

    var chunks: std.ArrayList(Chunk) = .empty;
    var i: usize = 0;
    while (i < pieces.items.len) {
        var j = i;
        var size: usize = 0;
        while (j < pieces.items.len) {
            const p = pieces.items[j];
            const add = if (p.text.len == 0) 0 else p.text.len + 2;
            if (j > i) {
                if (kinds[j] != kinds[i]) break;
                if (size + add > max) break;
                // A new section starts a new chunk once this one has enough in it.
                if (p.heading and size >= max / 3) break;
            }
            size += add;
            j += 1;
        }
        // The chunk is pieces[i..j]; its text joins them with blank lines.
        var buf: std.ArrayList(u8) = .empty;
        var first_text: ?usize = null;
        var imgs: std.ArrayList(u32) = .empty;
        var entries: std.ArrayList([]const u8) = .empty;
        for (pieces.items[i..j], i..) |p, k| {
            try imgs.appendSlice(arena, p.images);
            if (p.label) |l| if (entries.items.len < 8) try entries.append(arena, l);
            if (p.text.len == 0) continue;
            if (buf.items.len > 0) try buf.appendSlice(arena, "\n\n");
            try buf.appendSlice(arena, p.text);
            if (first_text == null and !p.heading) first_text = k;
        }
        const head = pieces.items[first_text orelse i];
        try chunks.append(arena, .{
            .index = @intCast(chunks.items.len),
            .start = pieces.items[i].start,
            .end = pieces.items[j - 1].end,
            .heading = head.path,
            .page = head.page,
            .text = buf.items,
            .images = imgs.items,
            .entries = entries.items,
        });
        if (j >= pieces.items.len) break;
        // The next chunk starts with whole pieces from the end of this one, within the overlap budget, but
        // always moves forward.
        var next = j;
        var budget: usize = options.overlap;
        while (next > i + 1 and kinds[next - 1] == kinds[j] and !pieces.items[next - 1].heading and pieces.items[next - 1].text.len <= budget) {
            budget -= pieces.items[next - 1].text.len;
            next -= 1;
        }
        i = next;
    }
    return chunks.items;
}

// ------------------------------------------------------------------ pages from a twin

/// Page numbers for a text that has none (Markdown made from a PDF), taken from the PDF's own text where page breaks
/// (form feeds) survive: every run of four words of the PDF is remembered with its page, and a passage is placed on the
/// page most of its four-word runs are found on. Formatting differences (line breaks, bold marks, hyphenation) do not
/// matter, only the words; the result is a good guess, not a proof.
pub const PageIndex = struct {
    map: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    pages: u32 = 0,

    const shingle = 4;

    fn isWordByte(b: u8) bool {
        return std.ascii.isAlphanumeric(b) or b >= 0x80;
    }

    /// Calls `f(ctx, hash, page)` for the hash of each run of four words of `text`; page counts form feeds from 1.
    fn scan(text: []const u8, ctx: anytype, comptime f: fn (@TypeOf(ctx), u64, u32) void) u32 {
        var ring: [shingle]u64 = @splat(0);
        var count: usize = 0;
        var page: u32 = 1;
        var i: usize = 0;
        while (i < text.len) {
            const b = text[i];
            if (b == 0x0c) {
                page += 1;
                i += 1;
                continue;
            }
            if (!isWordByte(b)) {
                i += 1;
                continue;
            }
            var h = std.hash.Wyhash.init(0);
            while (i < text.len and isWordByte(text[i])) : (i += 1) {
                const lc = std.ascii.toLower(text[i]);
                h.update(&.{lc});
            }
            ring[count % shingle] = h.final();
            count += 1;
            if (count >= shingle) {
                var run = std.hash.Wyhash.init(1);
                for (0..shingle) |k| run.update(std.mem.asBytes(&ring[(count - shingle + k) % shingle]));
                f(ctx, run.final(), page);
            }
        }
        return page;
    }

    const Builder = struct {
        arena: Allocator,
        map: *std.AutoHashMapUnmanaged(u64, u32),
        failed: bool = false,
    };

    fn add(b: *Builder, hash: u64, page: u32) void {
        const gop = b.map.getOrPut(b.arena, hash) catch {
            b.failed = true;
            return;
        };
        if (!gop.found_existing) gop.value_ptr.* = page; // a repeated phrase keeps its first page
    }

    /// Null when the text has no page breaks (nothing to place a passage on) or is too large to index.
    pub fn build(arena: Allocator, pdf_text: []const u8) Allocator.Error!?PageIndex {
        if (std.mem.indexOfScalar(u8, pdf_text, 0x0c) == null or pdf_text.len > 32 * 1024 * 1024) return null;
        var out: PageIndex = .{};
        var b: Builder = .{ .arena = arena, .map = &out.map };
        out.pages = scan(pdf_text, &b, add);
        if (b.failed) return error.OutOfMemory;
        return out;
    }

    const Voter = struct { idx: *const PageIndex, votes: std.AutoHashMapUnmanaged(u32, u32) = .empty, arena: Allocator, failed: bool = false };

    fn vote(v: *Voter, hash: u64, _: u32) void {
        const page = v.idx.map.get(hash) orelse return;
        const gop = v.votes.getOrPut(v.arena, page) catch {
            v.failed = true;
            return;
        };
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
    }

    /// The page most of `passage`'s word runs are on, or null if too few are found (a passage of fewer than ten
    /// words, or text that is not in the PDF).
    pub fn pageOf(self: *const PageIndex, arena: Allocator, passage: []const u8) Allocator.Error!?u32 {
        var v: Voter = .{ .idx = self, .arena = arena };
        _ = scan(passage, &v, vote);
        if (v.failed) return error.OutOfMemory;
        var best: ?u32 = null;
        var best_votes: u32 = 0;
        var total: u32 = 0;
        var it = v.votes.iterator();
        while (it.next()) |e| {
            total += e.value_ptr.*;
            if (e.value_ptr.* > best_votes or (e.value_ptr.* == best_votes and best != null and e.key_ptr.* < best.?)) {
                best = e.key_ptr.*;
                best_votes = e.value_ptr.*;
            }
        }
        // At least three runs agree, and they are a good part of those found.
        if (best_votes < 3 or best_votes * 2 < total) return null;
        return best;
    }
};

// ------------------------------------------------------------------ ranking

pub const Scored = struct {
    /// Index into the candidate chunks given to `rank`.
    at: usize,
    score: f64,
};

/// The words of a query that should be found in a chunk: its plain words and phrase words, lowercased,
/// without operators, conditions (`ext:pdf`), excluded words and regular-expression tokens.
pub fn queryTerms(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (it.next()) |raw| {
        var tok = raw;
        if (tok[0] == '-') continue; // excluded
        if (std.mem.startsWith(u8, tok, "re:")) continue;
        if (std.mem.eql(u8, tok, "OR") or std.mem.eql(u8, tok, "AND") or std.mem.eql(u8, tok, "NOT")) continue;
        // `field:value` conditions (but a word after `title:` or `body:` counts).
        if (std.mem.indexOfScalar(u8, tok, ':')) |c| {
            const key = tok[0..c];
            if (std.mem.eql(u8, key, "title") or std.mem.eql(u8, key, "body")) tok = tok[c + 1 ..] else continue;
        }
        var w = std.mem.tokenizeAny(u8, tok, "\"()+*~.,;!?'`[]{}<>=/\\|&^%$#@_");
        while (w.next()) |word| {
            if (word.len == 0) continue;
            const low = try arena.alloc(u8, word.len);
            _ = std.ascii.lowerString(low, word);
            var seen = false;
            for (out.items) |x| if (std.mem.eql(u8, x, low)) {
                seen = true;
            };
            if (!seen) try out.append(arena, low);
        }
    }
    return out.items;
}

fn countWord(haystack_lower: []const u8, word: []const u8) u32 {
    var n: u32 = 0;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, haystack_lower, from, word)) |at| {
        const before_ok = at == 0 or !std.ascii.isAlphanumeric(haystack_lower[at - 1]);
        const after = at + word.len;
        const after_ok = after >= haystack_lower.len or !std.ascii.isAlphanumeric(haystack_lower[after]);
        if (before_ok and after_ok) n += 1;
        from = at + word.len;
    }
    return n;
}

/// BM25 of every chunk against `terms` (idf computed over these chunks, a heading match counting double);
/// returns the chunks with a nonzero score, best first, ties by position. `heading_text[i]` is chunk i's
/// headings joined.
pub fn rank(arena: Allocator, terms: []const []const u8, texts: []const []const u8, heading_text: []const []const u8) Allocator.Error![]const Scored {
    const n = texts.len;
    if (n == 0 or terms.len == 0) return &.{};
    const lowered = try arena.alloc([]u8, n);
    const lengths = try arena.alloc(f64, n);
    var total_len: f64 = 0;
    for (texts, lowered, lengths) |t, *l, *len| {
        l.* = try arena.alloc(u8, t.len);
        _ = std.ascii.lowerString(l.*, t);
        len.* = @floatFromInt(@max(t.len, 1));
        total_len += len.*;
    }
    const avg = total_len / @as(f64, @floatFromInt(n));
    const head_lower = try arena.alloc([]u8, n);
    for (heading_text, head_lower) |h, *l| {
        l.* = try arena.alloc(u8, h.len);
        _ = std.ascii.lowerString(l.*, h);
    }
    const scores = try arena.alloc(f64, n);
    @memset(scores, 0);
    const k1: f64 = 1.2;
    const bb: f64 = 0.75;
    for (terms) |term| {
        var df: f64 = 0;
        const tf = try arena.alloc(f64, n);
        for (0..n) |i| {
            const c = countWord(lowered[i], term) + 2 * countWord(head_lower[i], term);
            tf[i] = @floatFromInt(c);
            if (c > 0) df += 1;
        }
        if (df == 0) continue;
        const nf: f64 = @floatFromInt(n);
        const idf = @log(1.0 + (nf - df + 0.5) / (df + 0.5));
        for (0..n) |i| {
            if (tf[i] == 0) continue;
            scores[i] += idf * (tf[i] * (k1 + 1.0)) / (tf[i] + k1 * (1.0 - bb + bb * lengths[i] / avg));
        }
    }
    var out: std.ArrayList(Scored) = .empty;
    for (scores, 0..) |s, i| if (s > 0) try out.append(arena, .{ .at = i, .score = s });
    std.mem.sort(Scored, out.items, {}, struct {
        fn lt(_: void, a: Scored, b: Scored) bool {
            if (a.score != b.score) return a.score > b.score;
            return a.at < b.at;
        }
    }.lt);
    return out.items;
}

/// Whether a passage is from the index at the back of a book: entries each ending in a page number or `ib.`.
fn isIndexList(text: []const u8) bool {
    var words: usize = 0;
    var refs: usize = 0;
    var after_comma = false;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (it.next()) |w| {
        words += 1;
        const bare = std.mem.trimEnd(u8, w, ".,;:");
        const number = bare.len > 0 and bare.len <= 5 and for (bare) |c| {
            if (!std.ascii.isDigit(c)) break false;
        } else true;
        if (std.ascii.eqlIgnoreCase(bare, "ib") or (number and after_comma)) refs += 1;
        after_comma = w[w.len - 1] == ',';
    }
    return refs >= 5 and refs * 14 >= words;
}

/// The runs of five words of a passage, hashed; to tell the same text in two editions or copies.
fn shingles(arena: Allocator, text: []const u8) Allocator.Error!std.AutoHashMapUnmanaged(u64, void) {
    var out: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var last: [5]u64 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n.,;:!?\"'()[]*_#-");
    var lower: [64]u8 = undefined;
    while (it.next()) |w| {
        last[n % 5] = std.hash.Wyhash.hash(0, std.ascii.lowerString(&lower, w[0..@min(w.len, lower.len)]));
        n += 1;
        if (n < 5) continue;
        var ordered: [5]u64 = undefined;
        for (&ordered, 0..) |*o, i| o.* = last[(n + i) % 5];
        try out.put(arena, std.hash.Wyhash.hash(0, std.mem.asBytes(&ordered)), {});
    }
    return out;
}

/// Whether two passages say mostly the same: half or more of the shorter one's runs of words are in the other.
pub fn sameWords(arena: Allocator, a: []const u8, b: []const u8) Allocator.Error!bool {
    var x = try shingles(arena, a);
    var y = try shingles(arena, b);
    if (x.count() > y.count()) std.mem.swap(@TypeOf(x), &x, &y);
    if (x.count() < 8) return false;
    var shared: usize = 0;
    var keys = x.keyIterator();
    while (keys.next()) |k| {
        if (y.contains(k.*)) shared += 1;
    }
    return shared * 2 >= x.count();
}

/// Whether a passage is mostly footnotes or a bibliography. Such a list repeats the words of a question many times and
/// says nothing about them.
pub fn isReferenceList(text: []const u8) bool {
    if (isIndexList(text)) return true;
    var marks: usize = 0;
    for ([_][]const u8{ "supra", "infra", "Id. at", "Ibid", "L. Rev", "L.J.", "F.2d", "F.3d", "F. Supp", " U.S. " }) |m| {
        marks += std.mem.count(u8, text, m);
    }
    // A year in brackets, as ends a citation: "(1972)".
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, i, ')')) |at| : (i = at + 1) {
        if (at < 4) continue;
        const year = text[at - 4 .. at];
        if ((std.mem.startsWith(u8, year, "1") or std.mem.startsWith(u8, year, "2")) and std.ascii.isDigit(year[1]) and std.ascii.isDigit(year[2]) and std.ascii.isDigit(year[3])) marks += 1;
    }
    var words: usize = 0;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    var numbered = false;
    while (it.next()) |w| {
        // "94." opening the passage: a note's number.
        if (words == 0 and w.len >= 2 and w.len <= 5 and w[w.len - 1] == '.') {
            numbered = for (w[0 .. w.len - 1]) |ch| {
                if (!std.ascii.isDigit(ch)) break false;
            } else true;
        }
        words += 1;
    }
    // Running text that cites now and then stays; a list is a citation every couple of dozen words.
    if (numbered) return marks >= 1 and marks * 60 >= words;
    return marks >= 3 and marks * 25 >= words;
}

/// The order passages are given out in: `order` (best first) with footnote lists and the editors' head matter of court
/// cases (`headings[i]` says which) moved behind everything else, and no document
/// taking more than `per_document` of the first `n` while others have something to say. `document[i]` is the
/// document of candidate `i`. Returns at most `n`.
pub fn arrange(arena: Allocator, order: []const Scored, texts: []const []const u8, headings: []const []const u8, document: []const u32, per_document: usize, n: usize) Allocator.Error![]const Scored {
    return arrangeWith(arena, order, texts, headings, document, &.{}, per_document, n);
}

/// Whether a title or a heading path names a preface or notes: matter about a work, not the work.
pub fn isFrontOrBackMatter(title: []const u8, heading_path: []const u8) bool {
    const names = [_][]const u8{ "preface", "foreword", "endnotes", "footnotes", "translator's preface", "editor's preface" };
    var parts = std.mem.splitSequence(u8, heading_path, " / ");
    while (parts.next()) |part| {
        const p = std.mem.trim(u8, part, " .:*_");
        for (names) |name| if (std.ascii.eqlIgnoreCase(p, name)) return true;
    }
    for (names) |name| {
        if (!std.ascii.startsWithIgnoreCase(title, name)) continue;
        if (title.len == name.len or std.mem.startsWith(u8, title[name.len..], " (")) return true;
    }
    return false;
}

/// `arrange`, with the passages marked in `editorial` (by place in the texts; empty: none) also moved behind.
pub fn arrangeWith(arena: Allocator, order: []const Scored, texts: []const []const u8, headings: []const []const u8, document: []const u32, editorial: []const bool, per_document: usize, n: usize) Allocator.Error![]const Scored {
    var out: std.ArrayList(Scored) = .empty;
    const taken = try arena.alloc(bool, order.len);
    @memset(taken, false);
    const notes = try arena.alloc(bool, order.len);
    for (order, notes) |s, *flag| flag.* = isReferenceList(texts[s.at]) or answer.standing(headings[s.at]) == .headnotes or (s.at < editorial.len and editorial[s.at]);
    // First round: real text within each document's share. Then the rest of the real text, then the lists.
    for (0..3) |round| {
        for (order, 0..) |s, i| {
            if (out.items.len >= n) return out.items;
            if (taken[i] or (notes[i] and round < 2)) continue;
            // What another edition or copy already gave is not given again.
            const repeated = for (out.items) |o| {
                if (try sameWords(arena, texts[o.at], texts[s.at])) break true;
            } else false;
            if (repeated) continue;
            if (round == 0) {
                var have: usize = 0;
                for (out.items) |o| if (document[o.at] == document[s.at]) {
                    have += 1;
                };
                if (have >= per_document) continue;
            }
            taken[i] = true;
            try out.append(arena, s);
        }
    }
    return out.items;
}

/// `ranked` with up to `most` of the passages marked in `first` (by their place in the texts) moved ahead, each
/// group keeping its order.
pub fn putFirst(arena: Allocator, ranked: []const Scored, first: []const bool, most: usize) Allocator.Error![]const Scored {
    var out: std.ArrayList(Scored) = .empty;
    var rest: std.ArrayList(Scored) = .empty;
    for (ranked) |s| {
        if (first[s.at] and out.items.len < most) try out.append(arena, s) else try rest.append(arena, s);
    }
    try out.appendSlice(arena, rest.items);
    return out.items;
}

test "putFirst moves marked passages ahead, no more than asked" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const ranked = [_]Scored{ .{ .at = 0, .score = 4 }, .{ .at = 1, .score = 3 }, .{ .at = 2, .score = 2 }, .{ .at = 3, .score = 1 } };
    const got = try putFirst(ar.allocator(), &ranked, &.{ false, true, true, true }, 2);
    for (got, [_]usize{ 1, 2, 0, 3 }) |s, at| try std.testing.expectEqual(at, s.at);
}

/// At most `per_document` of each document and `total` in all, keeping `ranked`'s order: the passages worth comparing
/// by meaning.
pub fn pool(arena: Allocator, ranked: []const Scored, document: []const u32, per_document: usize, total: usize) Allocator.Error![]const Scored {
    var out: std.ArrayList(Scored) = .empty;
    var counts: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    for (ranked) |s| {
        if (out.items.len >= total) break;
        const c = try counts.getOrPutValue(arena, document[s.at], 0);
        if (c.value_ptr.* >= per_document) continue;
        c.value_ptr.* += 1;
        try out.append(arena, s);
    }
    return out.items;
}

/// Merges the word ranking `ranked` with the likeness of each of its passages to the question (`likeness[i]` belongs
/// to `ranked[i]`) by reciprocal rank.
pub fn fuseMeaning(arena: Allocator, ranked: []const Scored, likeness: []const f32) Allocator.Error![]const Scored {
    const by_meaning = try arena.alloc(usize, ranked.len);
    for (by_meaning, 0..) |*b, i| b.* = i;
    std.mem.sort(usize, by_meaning, likeness, struct {
        fn lt(l: []const f32, a: usize, b: usize) bool {
            if (l[a] != l[b]) return l[a] > l[b];
            return a < b;
        }
    }.lt);
    const out = try arena.dupe(Scored, ranked);
    for (out, 0..) |*o, i| o.score = 1.0 / (60.0 + @as(f64, @floatFromInt(i + 1)));
    for (by_meaning, 0..) |i, place| out[i].score += 1.0 / (60.0 + @as(f64, @floatFromInt(place + 1)));
    std.mem.sort(Scored, out, {}, struct {
        fn lt(_: void, a: Scored, b: Scored) bool {
            if (a.score != b.score) return a.score > b.score;
            return a.at < b.at;
        }
    }.lt);
    return out;
}

/// Common English words that carry no meaning for finding a passage; used only to shape a question into a search.
const question_stop_words = [_][]const u8{
    "a", "about", "after", "all", "also", "am", "an", "and", "any", "are", "as", "at", "be", "been", "before", "being", "but", "by", "can", "could", "did", "do", "does", "doing", "done", "each", "for", "from", "had", "has", "have", "he", "her", "him", "his", "how", "i", "if", "in", "into", "is", "it", "its", "me", "my", "no", "not", "of", "on", "or", "our", "she", "should", "so", "some", "such", "than", "that", "the", "their", "them", "then", "there", "these", "they", "this", "those", "to", "us", "was", "we", "were", "what", "when", "where", "which", "who", "whom", "why", "will", "with", "would", "you", "your",
    // What a question asks a writer or a page to have done: the subject is what finds the passage.
    "describe", "explain", "happen", "happened", "happens", "say", "said", "says", "taught", "teach", "teaches", "tell", "write", "writes", "written", "wrote",
};

pub fn isQuestionStopWord(word: []const u8) bool {
    return isQuestionStop(word);
}

fn isQuestionStop(word: []const u8) bool {
    var buf: [16]u8 = undefined;
    if (word.len > buf.len) return false;
    const low = std.ascii.lowerString(&buf, word);
    for (question_stop_words) |s| if (std.mem.eql(u8, s, low)) return true;
    return false;
}

/// The search used to find candidate documents for a question. A question in plain words ("What did the ravens of
/// Odin do each day?") is turned into its meaningful words joined by OR, so that a document need not contain every
/// word of the question; ranking then favours those with more of the rarer ones. A query that already uses the
/// query language (quotes, OR, NOT, a minus, parentheses, a `field:`) is left as written, and so is one that would
/// be left with no words.
pub fn candidateQuery(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // Citations are taken out first and kept whole: split into words they would be lost.
    var words: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (i == 0 or text[i - 1] == ' ') {
            if (try queryparse.statuteAt(arena, text[i..])) |found| {
                if (out.items.len > 0) try out.appendSlice(arena, " OR ");
                try out.appendSlice(arena, found[0]);
                i += found[1];
                continue;
            }
            if (try queryparse.referenceAt(arena, text[i..])) |found| {
                if (out.items.len > 0) try out.appendSlice(arena, " OR ");
                try out.appendSlice(arena, found.names);
                i += found.len;
                continue;
            }
        }
        try words.append(arena, text[i]);
        i += 1;
    }
    // A hyphen inside a word (`self-defense`) is not the query language; a minus before a word is.
    if (std.mem.indexOfAny(u8, words.items, "\"():*~+") != null) return text;
    if (std.mem.startsWith(u8, words.items, "-") or std.mem.indexOf(u8, words.items, " -") != null) return text;
    var seen_words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, words.items, " \t\r\n,.;!?'`[]{}<>=/\\|&^%$#@_");
    while (it.next()) |w| {
        if (std.mem.eql(u8, w, "OR") or std.mem.eql(u8, w, "AND") or std.mem.eql(u8, w, "NOT")) return text;
        if (w.len < 2 or isQuestionStop(w)) continue;
        var dup = false;
        for (seen_words.items) |x| if (std.ascii.eqlIgnoreCase(x, w)) {
            dup = true;
        };
        if (dup) continue;
        if (seen_words.items.len >= 24) break;
        try seen_words.append(arena, w);
        if (out.items.len > 0) try out.appendSlice(arena, " OR ");
        try out.appendSlice(arena, w);
    }
    if (out.items.len == 0) return text;
    return out.items;
}

/// How much more a passage counts when its document is named for what was asked: up to twice, by the share of the
/// title's meaningful words that are words of the question. "Bowline" for "how do I tie a bowline" counts twice,
/// "Portuguese bowline" half as much again. A long title is a sentence, not a name, and counts as it is.
pub fn titleBoost(terms: []const []const u8, title: []const u8) f64 {
    var words: u32 = 0;
    var found: u32 = 0;
    var it = std.mem.tokenizeAny(u8, title, " \t,.;:!?'\"()[]-_/");
    while (it.next()) |w| {
        if (w.len < 2 or isQuestionStop(w)) continue;
        words += 1;
        for (terms) |t| if (std.ascii.eqlIgnoreCase(t, w)) {
            found += 1;
            break;
        };
    }
    if (words == 0 or words > 6) return 1.0;
    return 1.0 + @as(f64, @floatFromInt(found)) / @as(f64, @floatFromInt(words));
}

/// Whether a wiki page is a copy in another language, which its title says at the end: "Pacman (Magyar)".
pub fn isTranslation(title: []const u8) bool {
    if (!std.mem.endsWith(u8, title, ")")) return false;
    const open = std.mem.lastIndexOfScalar(u8, title, '(') orelse return false;
    const inside = title[open + 1 .. title.len - 1];
    for ([_][]const u8{ "Bahasa Indonesia", "Bosanski", "Čeština", "Dansk", "Deutsch", "Español", "Français", "Hrvatski", "Italiano", "Lietuvių", "Magyar", "Nederlands", "Polski", "Português", "Română", "Slovenčina", "Slovenský", "Suomi", "Svenska", "Tiếng Việt", "Türkçe", "Ελληνικά", "Български", "Русский", "Српски", "Українська", "עברית", "العربية", "فارسی", "हिन्दी", "বাংলা", "ไทย", "ქართული", "日本語", "简体中文", "正體中文", "한국어" }) |name| if (std.mem.eql(u8, inside, name)) return true;
    return false;
}

/// A file's address without its extension: the same work in several file formats has the same stem. Only a plain
/// file in a known format has one. Any other address is its own: a web address often differs from its neighbours only
/// after a dot (`section-1910.134`, `view.xhtml?req=...`), and `#page=` names one work inside a book.
pub fn stemOf(url: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, url, "file://") or std.mem.indexOfAny(u8, url, "?#") != null or formatRank(url) >= 8) return url;
    const slash = std.mem.lastIndexOfScalar(u8, url, '/') orelse 0;
    const dot = std.mem.lastIndexOfScalar(u8, url, '.') orelse return url;
    return if (dot > slash) url[0..dot] else url;
}

/// How well a format keeps a work's structure; lower is better. Used to keep one copy of a work that exists in
/// several formats.
pub fn formatRank(url: []const u8) u8 {
    const dot = std.mem.lastIndexOfScalar(u8, url, '.') orelse return 9;
    const ext = url[dot + 1 ..];
    const order = [_][]const u8{ "md", "html", "htm", "epub", "docx", "odt", "txt", "pdf" };
    for (order, 0..) |o, i| if (std.ascii.eqlIgnoreCase(ext, o)) return @intCast(i);
    return 8;
}

const testing = std.testing;

test "a page named for the question counts for more, and translated copies are told by their titles" {
    const terms = [_][]const u8{ "tie", "bowline" };
    try testing.expectEqual(@as(f64, 2.0), titleBoost(&terms, "Bowline"));
    try testing.expectEqual(@as(f64, 1.5), titleBoost(&terms, "Portuguese bowline"));
    try testing.expectEqual(@as(f64, 1.0), titleBoost(&terms, "Sheet bend"));
    try testing.expectEqual(@as(f64, 1.0), titleBoost(&terms, "one two three four five six bowline"));
    try testing.expect(isTranslation("Pacman (Magyar)") and isTranslation("Pacman (हिन्दी)"));
    try testing.expect(!isTranslation("Pacman") and !isTranslation("Mercury (element)"));
}

fn textsOf(arena: Allocator, cs: []const Chunk) ![]const []const u8 {
    const out = try arena.alloc([]const u8, cs.len);
    for (cs, out) |c, *o| o.* = c.text;
    return out;
}

test "inline pictures become numbered references, can be fetched by number, and travel with their chunk" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = "# Folk\n\nIntro.\n\n![Image](data:image/png;base64,iVBORw0KGgo=)\n\nCaption of the first picture.\n\n## More\n\n![](data:image/jpeg;base64,/9j/4AAQ)\n\nEnd.";
    const slim = try replaceInlineImages(a, file);
    try testing.expectEqualStrings("# Folk\n\nIntro.\n\n![](dkimg:0)\n\nCaption of the first picture.\n\n## More\n\n![](dkimg:1)\n\nEnd.", slim);
    try testing.expectEqual(slim.ptr, (try replaceInlineImages(a, slim)).ptr); // nothing left to replace
    const first = (try nthInlineImage(a, file, 0)).?;
    try testing.expectEqualStrings("image/png", first.mime);
    try testing.expectEqualStrings("\x89PNG\r\n\x1a\n", first.bytes);
    try testing.expectEqualStrings("image/jpeg", (try nthInlineImage(a, file, 1)).?.mime);
    try testing.expect((try nthInlineImage(a, file, 2)) == null);
    try testing.expect((try nthInlineImage(a, "![](data:image/svg+xml;base64,PHN2Zz4=)", 0)) == null); // not a type to serve
    // The chunk holding the first picture lists it, and its text has no markup.
    const cs = try chunk(a, slim, .{ .chunk_chars = 200, .overlap = 0 });
    var found0 = false;
    var found1 = false;
    for (cs) |c| {
        try testing.expect(std.mem.indexOf(u8, c.text, "dkimg") == null);
        for (c.images) |n| {
            if (n == 0) {
                found0 = true;
                try testing.expect(std.mem.indexOf(u8, c.text, "Intro") != null or std.mem.indexOf(u8, c.text, "Caption") != null);
            }
            if (n == 1) found1 = true;
        }
    }
    try testing.expect(found0 and found1);
}

test "bold terms that open paragraphs are entry names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cs = try chunk(a, "# Book\n\n**MUNINN (\"Memory\"):** One of Odin's two ravens.\n\n**MUNDILFARI:** Father of the moon.\n\nPlain paragraph.", .{ .chunk_chars = 400, .overlap = 0 });
    try testing.expectEqual(@as(usize, 1), cs.len);
    try testing.expectEqual(@as(usize, 2), cs[0].entries.len);
    try testing.expectEqualStrings("MUNINN (\"Memory\")", cs[0].entries[0]);
    try testing.expectEqualStrings("MUNDILFARI", cs[0].entries[1]);
    try testing.expectEqual(@as(?[]const u8, null), leadingLabel("no bold here"));
    try testing.expectEqual(@as(?[]const u8, null), leadingLabel("**unterminated"));
}

test "a passage without page breaks is placed on the page of its twin with them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pdf = "The first page tells of rivers and mountains in the old north country.\n\n\x0c\n\nOn the second page Odin sends Huginn and Muninn out over the whole world every morning.\n\n\x0c\n\nThe third page is about wolves, moons and the end of all things at Ragnarok.";
    const idx = (try PageIndex.build(a, pdf)).?;
    try testing.expectEqual(@as(u32, 3), idx.pages);
    // The Markdown version: other line breaks, bold marks, different case.
    try testing.expectEqual(@as(?u32, 2), try idx.pageOf(a, "**On the second page** Odin sends\nHuginn and MUNINN out over the whole world every morning."));
    try testing.expectEqual(@as(?u32, 3), try idx.pageOf(a, "The third page is about wolves, moons and the end of all things at Ragnarok"));
    // Too short, or not in the PDF at all.
    try testing.expectEqual(@as(?u32, null), try idx.pageOf(a, "second page"));
    try testing.expectEqual(@as(?u32, null), try idx.pageOf(a, "a completely different sentence that appears nowhere in the book at all"));
    // A twin without page breaks gives nothing to go by.
    try testing.expect((try PageIndex.build(a, "no form feeds here")) == null);
}

test "a question becomes its meaningful words joined by OR; query-language queries are left alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("ravens OR Odin OR day", try candidateQuery(a, "What did the ravens of Odin do each day?"));
    try testing.expectEqualStrings("ravens", try candidateQuery(a, "ravens ravens the"));
    try testing.expectEqualStrings("\"two words\" more", try candidateQuery(a, "\"two words\" more"));
    try testing.expectEqualStrings("a OR b", try candidateQuery(a, "a OR b"));
    try testing.expectEqualStrings("odin -thor", try candidateQuery(a, "odin -thor"));
    try testing.expectEqualStrings("title:odin ravens", try candidateQuery(a, "title:odin ravens"));
    try testing.expectEqualStrings("the of", try candidateQuery(a, "the of")); // nothing meaningful: as typed
    try testing.expectEqualStrings("file:///b/Book", stemOf("file:///b/Book.pdf"));
    try testing.expectEqualStrings("https://x.org/a.b/c", stemOf("https://x.org/a.b/c"));
    for ([_][]const u8{ "https://ecfr.gov/current/title-29/section-1910.134", "https://uscode.house.gov/view.xhtml?req=a", "file:///r/court-rules.pdf#page=4", "file:///b/St._Louis" }) |u| try testing.expectEqualStrings(u, stemOf(u));
    try testing.expect(formatRank("x.md") < formatRank("x.epub") and formatRank("x.epub") < formatRank("x.pdf") and formatRank("x.pdf") < formatRank("x.zzz"));
}

test "form feeds count pages and are not part of the chunk text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cs = try chunk(a, "Page one text.\n\n\x0c\n\nPage two text.\n\n\x0c\n\nPage three.", .{ .chunk_chars = 200, .overlap = 0 });
    try testing.expect(cs.len >= 1);
    for (cs) |c| try testing.expect(std.mem.indexOfScalar(u8, c.text, 0x0c) == null);
    try testing.expectEqual(@as(?u32, 1), cs[0].page);
}

test "inline data images are removed from the middle of text, other images and links are kept" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("before  after", try withoutInlineImages(a, "before ![Image](data:image/png;base64,AAAA==) after"));
    try testing.expectEqualStrings("![pic](a.png) and [link](data:x)", try withoutInlineImages(a, "![pic](a.png) and [link](data:x)"));
    const same = "no images here";
    try testing.expectEqual(same.ptr, (try withoutInlineImages(a, same)).ptr);
    // An unterminated one is left alone rather than eating the rest.
    try testing.expectEqualStrings("x ![a](data:AAAA", try withoutInlineImages(a, "x ![a](data:AAAA"));
}

test "chunks follow sections, keep heading paths and exact spans, and drop inline images" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc =
        "# Book\n\nIntro paragraph about trolls.\n\n![Image](data:image/png;base64,AAAA)\n\n" ++
        "## Norse\n\nOdin had two ravens.\n\n### Ravens\n\nHuginn and Muninn flew over the world each day.\n\n" ++
        "## Greek\n\nZeus ruled from Olympus.";
    const cs = try chunk(a, doc, .{ .chunk_chars = 200, .overlap = 0 });
    try testing.expect(cs.len >= 1);
    // Nothing of the image is in any chunk.
    for (cs) |c| try testing.expect(std.mem.indexOf(u8, c.text, "base64") == null);
    // Spans lie inside the document and cover the text of the chunk.
    for (cs) |c| {
        try testing.expect(c.end <= doc.len and c.start < c.end);
        try testing.expectEqual(@as(u32, @intCast(c.index)), c.index);
    }
    // Everything said is in some chunk.
    const all = try std.mem.join(a, "\n", try textsOf(a, cs));
    for ([_][]const u8{ "trolls", "Odin", "Huginn", "Zeus" }) |w| try testing.expect(std.mem.indexOf(u8, all, w) != null);
}

test "a long section is split into chunks of about the asked size, with overlap and moving forward" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc: std.ArrayList(u8) = .empty;
    try doc.appendSlice(a, "## Long\n\n");
    for (0..40) |i| try doc.print(a, "Paragraph number {d} says something about wolves and the moon.\n\n", .{i});
    const cs = try chunk(a, doc.items, .{ .chunk_chars = 400, .overlap = 130 });
    try testing.expect(cs.len > 4);
    for (cs) |c| try testing.expect(c.text.len <= 400 + 2);
    // Overlap: the second chunk repeats the end of the first; starts always advance.
    try testing.expect(cs[1].start < cs[0].end);
    for (cs[1..], 0..) |c, i| try testing.expect(c.start > cs[i].start);
    try testing.expectEqualStrings("Long", cs[0].heading[0]);
    // No overlap: no repeats.
    const plain = try chunk(a, doc.items, .{ .chunk_chars = 400, .overlap = 0 });
    for (plain[1..], 0..) |c, i| try testing.expect(c.start >= plain[i].end);
}

test "one huge paragraph is split on line, sentence or space ends, never inside a character" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc: std.ArrayList(u8) = .empty;
    for (0..300) |_| try doc.appendSlice(a, "Ünïcode wörds without any full stop at all ");
    const cs = try chunk(a, doc.items, .{ .chunk_chars = 500, .overlap = 0 });
    try testing.expect(cs.len > 10);
    for (cs) |c| {
        try testing.expect(c.text.len <= 502);
        try testing.expect(std.unicode.utf8ValidateSlice(c.text));
    }
}

test "page breaks give page numbers; without them there are none" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const paged = try chunk(a, "First page text.\n\n<!-- page break -->\n\nSecond page text.\n\n<!-- page break -->\n\nThird page text.", .{ .chunk_chars = 200, .overlap = 0 });
    try testing.expect(paged.len >= 1);
    try testing.expectEqual(@as(?u32, 1), paged[0].page);
    const ff = try chunk(a, "One.\n\n\x0cTwo.", .{});
    try testing.expectEqual(@as(?u32, 1), ff[0].page);
    const none = try chunk(a, "No pages here.\n\nAt all.", .{});
    try testing.expectEqual(@as(?u32, null), none[0].page);
    try testing.expectEqual(@as(usize, 0), (try chunk(a, "", .{})).len);
}

test "query terms drop operators and conditions; ranking prefers rare words and headings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const terms = try queryTerms(a, "ravens OR \"Odin's wolves\" -dragon ext:md title:Norse re:/x/ NOT");
    try testing.expectEqual(@as(usize, 5), terms.len); // ravens odin s wolves norse
    try testing.expectEqualStrings("ravens", terms[0]);
    for (terms) |t| try testing.expect(!std.mem.eql(u8, t, "dragon") and !std.mem.eql(u8, t, "ext"));

    const t = [_][]const u8{ "The ravens of Odin were Huginn and Muninn.", "Ravens are black birds.", "Wolves hunt in packs.", "Nothing relevant at all." };
    const h = [_][]const u8{ "Norse", "Birds", "Animals", "" };
    const r = try rank(a, &.{ "odin", "ravens" }, &t, &h);
    try testing.expectEqual(@as(usize, 2), r.len); // only chunks with a match
    try testing.expectEqual(@as(usize, 0), r[0].at); // has both, and the rarer word
    try testing.expectEqual(@as(usize, 1), r[1].at);
    // A heading match counts.
    const r2 = try rank(a, &.{"birds"}, &t, &h);
    try testing.expectEqual(@as(usize, 1), r2[0].at);
    try testing.expectEqual(@as(usize, 0), (try rank(a, &.{"zebra"}, &t, &h)).len);
}

test "footnote lists go to the back and one document does not take every place" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const note = "94. Alan Scheflin, Jury Nullification: The Right To Say No, 45 S. Cal. L. Rev. 168 (1972).";
    const text = "When jurors decide not to enforce the written law and to do justice instead, we say that they have nullified it.";
    try testing.expect(isReferenceList(note));
    try testing.expect(isReferenceList("86. Adams, supra note 85, 50-51. 87. Id. at 51. 88. Id. at 45. 89. 469 U.S. 412 (1985)."));
    try testing.expect(!isReferenceList(text));
    try testing.expect(!isReferenceList("The court held in 1895 that the jury takes the law from the judge, Sparf v. United States, 156 U.S. 51 (1895), and it has not since gone back on it, though writers still argue the point at length today."));

    const texts = [_][]const u8{ note, text, "A judge instructs the panel that the law is taken from the bench.", "Some states once told jurors they were judges of both law and fact.", "An acquittal cannot be appealed by the government, whatever moved those who gave it." };
    const document = [_]u32{ 0, 0, 0, 0, 1 };
    var order: [5]Scored = undefined;
    for (&order, 0..) |*o, i| o.* = .{ .at = i, .score = 1 };
    const headings: [5][]const u8 = @splat("");
    const got = try arrange(a, &order, &texts, &headings, &document, 2, 4);
    try testing.expectEqual(@as(usize, 4), got.len);
    for ([_]usize{ 1, 2, 4, 3 }, got) |want, s| try testing.expectEqual(want, s.at);
    try testing.expectEqual(@as(usize, 3), (try pool(a, &order, &document, 2, 9)).len);
    // The same words from a second copy are not given again.
    const twice = [_][]const u8{ text, text };
    try testing.expectEqual(@as(usize, 1), (try arrange(a, order[0..2], &twice, headings[0..2], document[0..2], 2, 2)).len);
    // Editors' head matter waits for the opinions, however well it matched.
    const cased = [_][]const u8{ "", "Court / Head matter (the editors' words, not the court's)", "Court / Majority opinion (A)", "", "" };
    const opinions = try arrange(a, order[1..3], &texts, &cased, &document, 2, 2);
    try testing.expectEqual(@as(usize, 2), opinions[0].at);
    try testing.expectEqual(@as(usize, 1), opinions[1].at);
    // Likeness can lift what the words ranked low.
    const fused = try fuseMeaning(a, order[0..3], &.{ 0.1, 0.2, 0.9 });
    try testing.expectEqual(@as(usize, 0), fused[0].at);
    try testing.expectEqual(@as(usize, 2), fused[1].at);
}

test "a numbered page marker sets the page, and page 0 takes it away" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const got = try blocks(ar.allocator(), "<!-- page 37 -->\n\none\n\n<!-- page 40 -->\n\ntwo\n\n<!-- page 0 -->\n\nnote\n");
    var pages: [3]?u32 = undefined;
    var n: usize = 0;
    for (got) |b| if (b.kind == .text) {
        pages[n] = b.page;
        n += 1;
    };
    try testing.expectEqualSlices(?u32, &.{ 37, 40, null }, &pages);
}

test "a passage does not run from a court's opinion into a dissent" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const got = try chunk(ar.allocator(), "# Court\n\nDoe and Roe.\n\n## Head matter (the editors' words, not the court's)\n\nSummary.\n\n## Majority opinion (A)\n\nWe hold so.\n\n## Dissent: not the holding of the court (B)\n\nI disagree.\n", .{});
    try testing.expectEqual(@as(usize, 4), got.len);
    for (got, [_][]const u8{ "Doe and Roe.", "Summary.", "We hold so.", "I disagree." }) |c, want| {
        try testing.expect(std.mem.indexOf(u8, c.text, want) != null);
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, c.text, "."));
    }
}

test "candidateQuery keeps citations whole and allows hyphens" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("\"42 u s c 1983\" OR allow", try candidateQuery(a, "what does 42 USC 1983 allow?"));
    try testing.expectEqualStrings("\"sec 5\" OR \"section 5\" OR quorum", try candidateQuery(a, "quorum \u{a7} 5"));
    try testing.expectEqualStrings("self-defense OR law", try candidateQuery(a, "what is the self-defense law"));
    try testing.expectEqualStrings("river -stone", try candidateQuery(a, "river -stone"));
}

test "index pages are set aside, and the same text twice is told" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    try testing.expect(isReferenceList("difference between naturalization and, ib. has no retrospective operation, ib. ## DENIZEN, construction of, 41. defects in, 137. several liability, 82. notice to carrier, 90."));
    try testing.expect(!isReferenceList("The act of 1790, 1795, and 1802 each required five years, and the court in 1824 said so in plain words to the applicant."));
    const one = "The government may take private property for public use only when it pays just compensation to the owner of the land taken.";
    try testing.expect(try sameWords(a, one, "## 1384 AMENDMENT 5\n\n" ++ one ++ " 67"));
    try testing.expect(!try sameWords(a, one, "A bailee who keeps goods without reward is liable only for gross neglect of the property left in his care."));
}
