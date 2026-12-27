// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Synchronized playback of a publication with SMIL timing (SPEC §4.5,
//! decision 0005). Nothing here decodes or plays audio: the application does,
//! and tells the `Player` how far it has got.

const std = @import("std");
const mem = std.mem;

const diagnostics = @import("diagnostics.zig");
const Diagnostic = diagnostics.Diagnostic;
const Error = diagnostics.Error;
const smil = @import("smil.zig");
const package = @import("formats/epub/package.zig");
const publication = @import("publication.zig");
const Publication = publication.Publication;
const Target = publication.Target;

/// One thing to present: an audio clip, a piece of text, or both together.
pub const Segment = struct {
    /// Index into `Publication.sections`.
    section: u32,
    /// The text to show or highlight.
    text: ?Target,
    /// Index into `Publication.resources`.
    audio: ?u32,
    /// Position of the clip in its audio file. A null end means the end of
    /// the file.
    begin_us: u64,
    end_us: ?u64,
    /// Position in the whole book, counting clips of known length.
    start_us: u64,
    /// What this is part of (`pagenum`, `footnote`, a class name...), from the
    /// `par` and everything around it.
    tags: []const []const u8,
    /// First segment after the innermost table, list, note or similar that
    /// holds this one; null when it is in none.
    escape_to: ?u32,
    /// Ids in the SMIL file, which navigation targets refer to.
    ids: [2][]const u8,

    pub fn durationUs(s: Segment) ?u64 {
        const end = s.end_us orelse return null;
        return end -| s.begin_us;
    }

    pub fn hasTag(s: Segment, tag: []const u8) bool {
        for (s.tags) |t| if (mem.eql(u8, t, tag)) return true;
        return false;
    }
};

/// An id in a SMIL file that is not a `par` or `text` id, and the first
/// segment it covers.
pub const Anchor = struct {
    /// Index into `Publication.resources`: the SMIL file.
    overlay: u32,
    id: []const u8,
    segment: u32,
};

pub const Timeline = struct {
    arena: std.heap.ArenaAllocator,
    segments: []const Segment,
    /// Total of the clips of known length.
    duration_us: u64,
    /// False if some clip has no stated end, so times are lower bounds.
    complete: bool,
    /// DAISY 3 structures the book says not to play unless asked; a suitable
    /// initial `Player.skip`.
    default_skip: []const []const u8,
    /// The overlay resource of each section.
    overlays: []const ?u32,
    /// Ids of `seq` and `audio` elements, which navigation targets may name
    /// as well as a `par` or its text (Z39.86-2005 §8 lets a `content src`
    /// name either); `Segment.ids` holds the others. Bounded like segments.
    anchors: []const Anchor,

    /// Reads every SMIL file of the reading order. A publication without any
    /// gives an empty timeline.
    pub fn build(gpa: mem.Allocator, p: *Publication, diag: ?*Diagnostic) Error!Timeline {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        var b: Builder = .{ .a = arena.allocator(), .gpa = gpa, .p = p };

        for (p.resources, 0..) |r, i| {
            if (!r.local) continue;
            const lower = try std.ascii.allocLowerString(b.a, r.path);
            for ([_][]const u8{ r.path, lower }) |key| {
                const slot = try b.paths.getOrPut(b.a, key);
                if (!slot.found_existing) slot.value_ptr.* = @intCast(i);
            }
        }
        const overlays = try b.a.alloc(?u32, p.sections.len);
        var done: std.AutoHashMapUnmanaged(u32, void) = .empty;
        for (p.sections, overlays, 0..) |section, *overlay, i| {
            overlay.* = section.overlay;
            const index = section.overlay orelse continue;
            if ((try done.getOrPut(b.a, index)).found_existing) continue;
            // One damaged or missing overlay does not take the rest of the book
            // with it, as `Publication.open` does not. Running out of memory or
            // of the unpacking budget still stops everything.
            var local: Diagnostic = .{};
            b.section(@intCast(i), index, &local) catch |err| {
                if (err == error.OutOfMemory or (err == error.LimitExceeded and local.code == .limit_inflated_bytes)) {
                    if (diag) |d| d.* = local;
                    return err;
                }
                b.complete = false;
                if (diag) |d| {
                    if (d.code == null) d.* = local;
                }
            };
        }
        return .{
            .arena = arena,
            .segments = b.segments.items,
            .duration_us = b.time,
            .complete = b.complete,
            .default_skip = b.default_skip.items,
            .overlays = overlays,
            .anchors = b.anchors.items,
        };
    }

    pub fn deinit(t: *Timeline) void {
        t.arena.deinit();
        t.* = undefined;
    }

    /// The segment playing at `time_us` of book time.
    pub fn segmentAt(t: *const Timeline, time_us: u64) ?u32 {
        if (t.segments.len == 0 or time_us >= t.duration_us) return null;
        // The last segment that starts at or before the time and has a length.
        var low: usize = 0;
        var high: usize = t.segments.len;
        while (high - low > 1) {
            const mid = low + (high - low) / 2;
            if (t.segments[mid].start_us <= time_us) low = mid else high = mid;
        }
        return @intCast(low);
    }

    /// Where playback should start for a navigation entry or a place in the
    /// text. An unknown fragment gives the start of its section.
    pub fn segmentFor(t: *const Timeline, target: Target) ?u32 {
        var first: ?u32 = null;
        for (t.segments, 0..) |s, i| {
            const in_overlay = t.overlays[s.section] == target.resource;
            const in_text = if (s.text) |text| text.resource == target.resource else false;
            if (!in_overlay and !in_text) continue;
            if (first == null) first = @intCast(i);
            if (target.fragment.len == 0) break;
            if (in_text and mem.eql(u8, s.text.?.fragment, target.fragment)) return @intCast(i);
            if (in_overlay) for (s.ids) |id| if (mem.eql(u8, id, target.fragment)) return @intCast(i);
        }
        if (target.fragment.len != 0) for (t.anchors) |a| {
            if (a.overlay == target.resource and mem.eql(u8, a.id, target.fragment)) return a.segment;
        };
        if (first != null) return first;
        const section = target.section orelse return null;
        for (t.segments, 0..) |s, i| if (s.section == section) return @intCast(i);
        return null;
    }
};

const escapable = [_][]const u8{ "table", "table-row", "list", "list-item", "figure", "footnote", "endnote", "note", "annotation", "prodnote", "sidebar" };

/// Most tags of one segment, and most kinds of content skipped by default.
const max_tags = 32;
const Builder = struct {
    a: mem.Allocator,
    gpa: mem.Allocator,
    p: *Publication,
    paths: std.StringHashMapUnmanaged(u32) = .empty,
    segments: std.ArrayList(Segment) = .empty,
    anchors: std.ArrayList(Anchor) = .empty,
    default_skip: std.ArrayList([]const u8) = .empty,
    words: std.StringHashMapUnmanaged(void) = .empty,
    time: u64 = 0,
    complete: bool = true,
    /// Bytes of overlay read so far.
    spent: u64 = 0,

    const OOM = mem.Allocator.Error;

    fn resolve(b: *Builder, base: []const u8, href: []const u8) OOM!?u32 {
        // Called for every clip, so nothing is kept.
        var buffer: [package.max_path_bytes]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buffer);
        const path = switch (try package.resolveHref(fixed.allocator(), base, href)) {
            .archive => |path| path,
            .remote, .invalid => return null,
        };
        if (b.paths.get(path)) |r| return r;
        var lower: [package.max_path_bytes]u8 = undefined;
        return b.paths.get(std.ascii.lowerString(&lower, path));
    }

    fn addTags(b: *Builder, tags: *std.ArrayList([]const u8), values: []const []const u8) OOM!void {
        for (values) |value| {
            var words = mem.tokenizeAny(u8, value, " \t\r\n");
            while (words.next()) |word| {
                if (tags.items.len == max_tags) return;
                // Every segment of a container repeats its words; share them.
                const slot = try b.words.getOrPut(b.a, word);
                if (!slot.found_existing) slot.key_ptr.* = try b.a.dupe(u8, word);
                try tags.append(b.a, slot.key_ptr.*);
            }
        }
    }

    fn isEscapable(c: smil.Container) bool {
        if (c.endValues().escapable) return true;
        for ([_][]const u8{ c.class, c.type }) |value| {
            var words = mem.tokenizeAny(u8, value, " \t\r\n");
            while (words.next()) |word| for (escapable) |e| if (mem.eql(u8, word, e)) return true;
        }
        return false;
    }

    /// What a `par` takes from the containers it is in.
    const Inherited = struct {
        tags: []const []const u8,
        /// The innermost escapable container.
        group: ?u32,
    };

    /// Worked out once for each container, so that a long `class` costs the
    /// same however much is inside. Nesting is bounded by the XML depth.
    fn inherited(b: *Builder, containers: []const smil.Container, memo: []?Inherited, i: u32) OOM!Inherited {
        if (memo[i]) |known| return known;
        const c = containers[i];
        var tags: std.ArrayList([]const u8) = .empty;
        try b.addTags(&tags, &.{ c.class, c.type, c.custom_test });
        var out: Inherited = .{ .tags = &.{}, .group = if (isEscapable(c)) i else null };
        if (c.parent) |parent| {
            const outer = try b.inherited(containers, memo, parent);
            for (outer.tags) |tag| {
                if (tags.items.len == max_tags) break;
                try tags.append(b.a, tag);
            }
            if (out.group == null) out.group = outer.group;
        }
        out.tags = tags.items;
        memo[i] = out;
        return out;
    }

    fn section(b: *Builder, section_index: u32, overlay: u32, diag: ?*Diagnostic) Error!void {
        const bytes = try b.p.read(b.gpa, overlay, diag);
        defer b.gpa.free(bytes);
        const path = b.p.resources[overlay].path;
        const limits = b.p.openLimits();
        // Many resources may name one large file, so the total is bounded.
        b.spent +|= bytes.len;
        if (b.spent > limits.max_inflated_bytes) {
            Diagnostic.report(diag, .limit_inflated_bytes, path, null);
            return error.LimitExceeded;
        }
        var doc = try smil.parse(b.gpa, bytes, path, limits, diag);
        defer doc.deinit();
        const base = path[0 .. mem.lastIndexOfScalar(u8, path, '/') orelse 0];

        tests: for (doc.custom_tests) |t| {
            if (t.default_state) continue;
            if (b.default_skip.items.len == max_tags) break;
            for (b.default_skip.items) |known| if (mem.eql(u8, known, t.id)) continue :tests;
            try b.default_skip.append(b.a, try b.a.dupe(u8, t.id));
        }

        const memo = try b.gpa.alloc(?Inherited, doc.containers.len);
        defer b.gpa.free(memo);
        @memset(memo, null);

        const max_segments = limits.max_timeline_segments;
        const first = b.segments.items.len;
        // The container each segment of this file is in.
        var owners: std.ArrayList(?u32) = .empty;
        defer owners.deinit(b.gpa);
        for (doc.pars) |par| {
            if (b.segments.items.len >= max_segments) {
                b.complete = false;
                break;
            }
            var tags: std.ArrayList([]const u8) = .empty;
            try b.addTags(&tags, &.{ par.class, par.type, par.custom_test, par.system_required });
            var shared_tags: ?[]const []const u8 = null;
            if (par.container) |i| {
                const outer = try b.inherited(doc.containers, memo, i);
                // A `par` with none of its own shares the container's.
                if (tags.items.len == 0) {
                    shared_tags = outer.tags;
                } else for (outer.tags) |tag| {
                    if (tags.items.len == max_tags) break;
                    try tags.append(b.a, tag);
                }
            }
            var text: ?Target = null;
            if (par.text_src.len != 0) {
                if (try b.resolve(base, par.text_src)) |r| {
                    const hash = mem.indexOfScalar(u8, par.text_src, '#');
                    const fragment = if (hash) |h| par.text_src[h + 1 ..] else "";
                    text = .{ .resource = r, .fragment = try b.a.dupe(u8, fragment), .section = section_index };
                }
            }
            const ids = [2][]const u8{ try b.a.dupe(u8, par.id), try b.a.dupe(u8, par.text_id) };
            // One segment per clip; a par without audio is one segment.
            for (0..@min(@max(1, par.clips.len), max_segments - b.segments.items.len)) |n| {
                var s: Segment = .{
                    .section = section_index,
                    .text = text,
                    .audio = null,
                    .begin_us = 0,
                    .end_us = 0,
                    .start_us = b.time,
                    .tags = shared_tags orelse tags.items,
                    .escape_to = null,
                    .ids = ids,
                };
                if (par.clips.len != 0) {
                    const clip = par.clips[n];
                    s.audio = try b.resolve(base, clip.src);
                    s.begin_us = clip.begin_us orelse 0;
                    s.end_us = clip.end_us;
                    // Clock values that could not be read, or a clip that ends
                    // before it begins, make times lower bounds.
                    const reversed = if (clip.begin_us) |from| if (clip.end_us) |to| to < from else false else false;
                    if (clip.malformed or reversed) b.complete = false;
                    if (s.durationUs()) |d| b.time +|= d else b.complete = false;
                    if (clip.id.len != 0) try b.anchor(overlay, clip.id, @intCast(b.segments.items.len));
                }
                try b.segments.append(b.a, s);
                try owners.append(b.gpa, par.container);
            }
        }

        // For each container, in linear time: the first segment inside it
        // (forward) and the one after its last (backward), which is where
        // leaving it leads. Once a container is marked, so are its ancestors.
        const unset = std.math.maxInt(u32);
        const marks = try b.gpa.alloc(u32, doc.containers.len);
        defer b.gpa.free(marks);
        @memset(marks, unset);
        for (owners.items, first..) |owner, i| {
            var inside = owner;
            while (inside) |c| : (inside = doc.containers[c].parent) {
                if (marks[c] != unset) break;
                marks[c] = @intCast(i);
                if (doc.containers[c].id.len != 0) try b.anchor(overlay, doc.containers[c].id, @intCast(i));
            }
        }
        const ends = marks;
        @memset(ends, unset);
        var i = owners.items.len;
        while (i > 0) {
            i -= 1;
            var inside = owners.items[i];
            while (inside) |c| : (inside = doc.containers[c].parent) {
                if (ends[c] != unset) break;
                ends[c] = @intCast(first + i + 1);
            }
        }
        for (owners.items, b.segments.items[first..]) |owner, *s| {
            const group = (try b.inherited(doc.containers, memo, owner orelse continue)).group orelse continue;
            s.escape_to = ends[group];
        }
    }

    /// Records an id navigation may name. Past the segment bound, ids are
    /// dropped (their targets still lead to the start of their file).
    fn anchor(b: *Builder, overlay: u32, id: []const u8, segment: u32) OOM!void {
        if (b.anchors.items.len >= b.p.openLimits().max_timeline_segments) return;
        try b.anchors.append(b.a, .{ .overlay = overlay, .id = try b.a.dupe(u8, id), .segment = segment });
    }
};

pub const State = enum { stopped, playing, paused };

pub const Event = union(enum) {
    /// Present another segment.
    segment: struct {
        index: u32,
        /// False when the audio output is already in the right place.
        seek: bool,
        new_section: bool,
    },
    /// The end of the book; the state is now `stopped`.
    finished,
};

pub const Player = struct {
    timeline: *const Timeline,
    state: State = .stopped,
    index: u32 = 0,
    /// Position inside the current audio file.
    file_us: u64 = 0,
    /// Playing speed in thousandths, for the application to apply.
    rate_permille: u32 = 1000,
    /// Segments with any of these tags are passed over in sequential play.
    /// Borrowed; moving straight to one still presents it.
    skip: []const []const u8 = &.{},
    /// Nothing is left to play: the book has ended (`finished` was returned),
    /// or every segment is skipped. `play` does nothing until the player is
    /// moved (`seek`, `goTo`, `next`...) or stopped.
    at_end: bool = false,

    pub fn init(timeline: *const Timeline) Player {
        var p: Player = .{ .timeline = timeline, .skip = timeline.default_skip };
        p.rewind();
        return p;
    }

    /// To the first segment that is not skipped.
    fn rewind(p: *Player) void {
        if (p.timeline.segments.len == 0) return;
        if (p.playable(0)) |first| {
            p.index = first;
        } else p.at_end = true;
        p.file_us = p.timeline.segments[p.index].begin_us;
    }

    pub fn current(p: *const Player) ?Segment {
        if (p.index >= p.timeline.segments.len) return null;
        return p.timeline.segments[p.index];
    }

    pub fn play(p: *Player) void {
        if (p.timeline.segments.len != 0 and !p.at_end) p.state = .playing;
    }

    pub fn pause(p: *Player) void {
        if (p.state == .playing) p.state = .paused;
    }

    pub fn stop(p: *Player) void {
        p.* = .{ .timeline = p.timeline, .rate_permille = p.rate_permille, .skip = p.skip };
        p.rewind();
    }

    /// Position in book time.
    pub fn positionUs(p: *const Player) u64 {
        if (p.at_end) return p.timeline.duration_us;
        const s = p.current() orelse return 0;
        var into = p.file_us -| s.begin_us;
        if (s.durationUs()) |d| into = @min(into, d);
        return s.start_us +| into;
    }

    /// The application has played up to `file_us` in the current audio file.
    /// Returns an event when that passes the end of the current clip.
    pub fn update(p: *Player, file_us: u64) ?Event {
        if (p.state != .playing) return null;
        const s = p.current() orelse return null;
        p.file_us = file_us;
        const end = s.end_us orelse return null;
        if (s.audio == null or file_us < end) return null;
        return p.advance();
    }

    /// The current segment is over: its audio file ended, or the application
    /// has finished presenting a segment without audio.
    pub fn ended(p: *Player) ?Event {
        if (p.state != .playing or p.current() == null) return null;
        return p.advance();
    }

    /// Moves to the following segment, in any state.
    pub fn next(p: *Player) ?Event {
        const to = p.playable(p.index + 1) orelse return null;
        return p.moveTo(to);
    }

    pub fn previous(p: *Player) ?Event {
        var i = p.index;
        while (i > 0) {
            i -= 1;
            if (!p.skipped(p.timeline.segments[i])) return p.moveTo(i);
        }
        return null;
    }

    /// Leaves the table, list or note being read. At the end of the book that
    /// finishes it.
    pub fn escape(p: *Player) ?Event {
        const s = p.current() orelse return null;
        const to = p.playable(s.escape_to orelse return null) orelse return p.finish();
        return p.moveTo(to);
    }

    /// Goes to a navigation entry or a place in the text.
    pub fn goTo(p: *Player, target: Target) ?Event {
        return p.moveTo(p.timeline.segmentFor(target) orelse return null);
    }

    /// Goes to a position in book time.
    pub fn seek(p: *Player, time_us: u64) ?Event {
        const to = p.timeline.segmentAt(time_us) orelse return null;
        const event = p.moveTo(to);
        const s = p.timeline.segments[to];
        p.file_us = s.begin_us +| (time_us - s.start_us);
        return event;
    }

    fn skipped(p: *const Player, s: Segment) bool {
        for (p.skip) |tag| if (s.hasTag(tag)) return true;
        return false;
    }

    fn playable(p: *const Player, from: u32) ?u32 {
        var i = from;
        while (i < p.timeline.segments.len) : (i += 1) {
            if (!p.skipped(p.timeline.segments[i])) return i;
        }
        return null;
    }

    fn advance(p: *Player) Event {
        const to = p.playable(p.index + 1) orelse return p.finish();
        const from = p.timeline.segments[p.index];
        const s = p.timeline.segments[to];
        // A clip that carries straight on needs no seek.
        const contiguous = from.audio != null and s.audio == from.audio and from.end_us == s.begin_us;
        const event = p.moveTo(to);
        if (contiguous) return .{ .segment = .{ .index = to, .seek = false, .new_section = event.segment.new_section } };
        return event;
    }

    fn finish(p: *Player) Event {
        p.state = .stopped;
        p.at_end = true;
        return .finished;
    }

    fn moveTo(p: *Player, to: u32) Event {
        const old = p.timeline.segments[p.index].section;
        p.at_end = false;
        p.index = to;
        p.file_us = p.timeline.segments[to].begin_us;
        return .{ .segment = .{ .index = to, .seek = true, .new_section = p.timeline.segments[to].section != old } };
    }
};

const testing = std.testing;
const zip = @import("zip.zig");

fn testBook() ![]u8 {
    return zip.testArchive(&.{
        .{ .name = "ncc.html", .data = "<html xmlns='http://www.w3.org/1999/xhtml'><body><h1><a href='1.smil#t1'>One</a></h1><h1><a href='2.smil#p4'>Two</a></h1></body></html>" },
        .{ .name = "1.smil", .data =
        \\<smil><body><seq>
        \\<par id="p1"><text src="ncc.html#a" id="t1"/><audio src="a.mp3" clip-begin="0s" clip-end="2s"/><audio src="a.mp3" clip-begin="2s" clip-end="3s"/></par>
        \\<seq class="sidebar"><par id="p2"><audio src="a.mp3" clip-begin="3s" clip-end="4s"/></par><par id="p3" system-required="pagenumber-on"><audio src="a.mp3" clip-begin="4s" clip-end="5s"/></par></seq>
        \\</seq></body></smil>
        },
        .{ .name = "2.smil", .data = "<smil><body><seq><par id='p4'><audio src='B.mp3' clip-begin='10s' clip-end='12s'/></par></seq></body></smil>" },
        .{ .name = "a.mp3", .data = "ID3" },
        .{ .name = "b.mp3", .data = "ID3" },
    });
}

fn buildAndFree(gpa: mem.Allocator, file: []const u8) !void {
    var p = try Publication.open(gpa, file, .{}, null);
    defer p.deinit();
    var t = try Timeline.build(gpa, &p, null);
    t.deinit();
}

test "timeline, playing, skipping, escaping and navigation" {
    const file = try testBook();
    defer testing.allocator.free(file);
    var book = try Publication.open(testing.allocator, file, .{}, null);
    defer book.deinit();
    var t = try Timeline.build(testing.allocator, &book, null);
    defer t.deinit();

    try testing.expectEqual(5, t.segments.len);
    try testing.expectEqual(7_000_000, t.duration_us);
    try testing.expect(t.complete);
    try testing.expectEqual(4, t.segments[2].escape_to.?);
    try testing.expectEqual(null, t.segments[1].escape_to);
    try testing.expect(t.segments[4].audio != null); // case differs
    try testing.expectEqual(1, t.segmentAt(2_500_000).?);
    try testing.expectEqual(null, t.segmentAt(7_000_000));

    var p = Player.init(&t);
    try testing.expectEqual(null, p.update(9_000_000)); // not playing
    p.play();
    try testing.expectEqual(null, p.update(1_000_000));
    try testing.expectEqual(1_000_000, p.positionUs());
    const carried = p.update(2_000_000).?.segment;
    try testing.expect(!carried.seek and !carried.new_section);
    p.skip = &.{"pagenumber-on"};
    _ = p.update(3_000_000);
    const across = p.update(4_000_000).?.segment; // p3 is skipped
    try testing.expectEqual(4, across.index);
    try testing.expect(across.seek and across.new_section);
    try testing.expectEqual(.finished, p.update(12_000_000).?);
    try testing.expectEqual(.stopped, p.state);

    _ = p.seek(3_500_000);
    try testing.expectEqual(2, p.index);
    try testing.expectEqual(3_500_000, p.file_us);
    try testing.expectEqual(4, p.escape().?.segment.index);
    try testing.expectEqual(2, p.previous().?.segment.index);
    for (book.toc, [_]u32{ 0, 4 }) |entry, want| try testing.expectEqual(want, t.segmentFor(entry.target.?).?);
    p.stop();
    try testing.expectEqual(0, p.index);

    try testing.checkAllAllocationFailures(testing.allocator, buildAndFree, .{file});
}

const ncc_html = "<html xmlns='http://www.w3.org/1999/xhtml'><body><h1><a href='1.smil#t1'>One</a></h1></body></html>";

/// Nested structures, ids of every kind, gaps and an escape at the very end.
fn structureBook() ![]u8 {
    return zip.testArchive(&.{
        .{ .name = "ncc.html", .data = ncc_html },
        .{ .name = "1.smil", .data =
        \\<smil><body><seq id="top" class="all">
        \\<par id="p1"><text src="ncc.html#a" id="t1"/><audio id="au1" src="a.mp3" clip-begin="0s" clip-end="1s"/></par>
        \\<seq id="chap2" class="list">
        \\ <par id="p2"><audio id="au2" src="a.mp3" clip-begin="1s" clip-end="2s"/></par>
        \\ <seq id="plain"><seq id="tab" class="table"><par id="p3"><audio id="au3" src="a.mp3" clip-begin="5s" clip-end="6s"/></par></seq>
        \\ <par id="p4"><audio src="a.mp3" clip-begin="6s" clip-end="7s"/></par></seq>
        \\ <par id="p5"><audio src="a.mp3" clip-begin="7s" clip-end="8s"/></par>
        \\</seq>
        \\<seq id="spaced" end=" DTBuserEscape;p8.end"><par id="p8"><audio src="a.mp3" clip-begin="9s" clip-end="10s"/></par></seq>
        \\<seq id="swapped" end="DTBuserResume;p9.end;DTBuserEscape"><par id="p9"><audio src="a.mp3" clip-begin="10s" clip-end="11s"/></par></seq>
        \\</seq></body></smil>
        },
        .{ .name = "a.mp3", .data = "ID3" },
    });
}

fn resourceNamed(book: *const Publication, path: []const u8) u32 {
    for (book.resources, 0..) |r, i| if (mem.eql(u8, r.path, path)) return @intCast(i);
    unreachable;
}

test "structure: nested escape, ids of seq and audio, gaps, the end" {
    const file = try structureBook();
    defer testing.allocator.free(file);
    var book = try Publication.open(testing.allocator, file, .{}, null);
    defer book.deinit();
    var t = try Timeline.build(testing.allocator, &book, null);
    defer t.deinit();
    try testing.expectEqual(7, t.segments.len);
    try testing.expectEqual(7_000_000, t.duration_us);
    try testing.expect(t.complete);

    // Where leaving each structure leads: a table inside a plain seq inside a
    // list, a list, and `end` values written in another order or with spaces.
    const want = [_]?u32{ null, 5, 3, 5, 5, 6, 7 };
    for (want, t.segments) |w, s| try testing.expectEqual(w, s.escape_to);

    // Navigation to a par, its text, a seq or an audio element, in any depth.
    const smil_file = resourceNamed(&book, "1.smil");
    const targets = [_]struct { []const u8, u32 }{
        .{ "p1", 0 },     .{ "t1", 0 },      .{ "au1", 0 }, .{ "top", 0 },
        .{ "chap2", 1 },  .{ "au2", 1 },     .{ "p2", 1 },  .{ "plain", 2 },
        .{ "tab", 2 },    .{ "au3", 2 },     .{ "p4", 3 },  .{ "p5", 4 },
        .{ "spaced", 5 }, .{ "swapped", 6 }, .{ "p9", 6 },  .{ "unknown", 0 },
        .{ "", 0 },
    };
    for (targets) |c| {
        const target: Target = .{ .resource = smil_file, .fragment = c[0], .section = 0 };
        try testing.expectEqual(c[1], t.segmentFor(target).?);
    }
    // Text targets name the text, and the ids of two files do not mix.
    const text: Target = .{ .resource = resourceNamed(&book, "ncc.html"), .fragment = "a", .section = 0 };
    try testing.expectEqual(0, t.segmentFor(text).?);
    try testing.expectEqual(null, t.segmentFor(.{ .resource = resourceNamed(&book, "a.mp3"), .fragment = "chap2", .section = null }));

    var p = Player.init(&t);
    // A gap between clips of one file needs a seek; clips that follow on do not.
    _ = p.goTo(.{ .resource = smil_file, .fragment = "p2", .section = 0 });
    p.play();
    try testing.expect(p.update(2_000_000).?.segment.seek); // 2s to 5s
    try testing.expectEqual(2, p.index);
    try testing.expect(!p.update(6_000_000).?.segment.seek); // 6s to 6s
    try testing.expectEqual(3, p.index);
    try testing.expect(!p.update(7_000_000).?.segment.seek); // 7s to 7s
    try testing.expectEqual(4, p.index);
    try testing.expect(p.update(8_000_000).?.segment.seek); // 8s to 9s
    try testing.expect(!p.update(10_000_000).?.segment.seek); // 10s to 10s
    try testing.expectEqual(6, p.index);

    // Escaping from the table, from the list, and from the last structure.
    _ = p.goTo(.{ .resource = smil_file, .fragment = "tab", .section = 0 });
    try testing.expectEqual(3, p.escape().?.segment.index);
    try testing.expectEqual(5, p.escape().?.segment.index); // p4 is in the list
    try testing.expectEqual(6, p.escape().?.segment.index);
    p.play();
    try testing.expectEqual(.finished, p.escape().?); // nothing follows p9
    try testing.expectEqual(.stopped, p.state);
    try testing.expectEqual(t.duration_us, p.positionUs());
    // A finished player does not start the last clip again.
    p.play();
    try testing.expectEqual(.stopped, p.state);
    try testing.expectEqual(null, p.ended());
    p.stop();
    p.play();
    try testing.expectEqual(.playing, p.state);
    try testing.expectEqual(0, p.positionUs());

    // Everything skipped: there is nothing to start on.
    p.skip = &.{"all"};
    p.stop();
    p.play();
    try testing.expectEqual(.stopped, p.state);
    try testing.expectEqual(t.duration_us, p.positionUs());
    try testing.expectEqual(null, p.next());
    try testing.expect(p.goTo(.{ .resource = smil_file, .fragment = "p4", .section = 0 }) != null);
    try testing.expectEqual(3, p.index);
    try testing.expectEqual(3_000_000, p.positionUs());

    try testing.checkAllAllocationFailures(testing.allocator, buildAndFree, .{file});
}

test "a damaged overlay, unreadable clocks, reversed clips and a nested par" {
    const file = try zip.testArchive(&.{
        .{ .name = "ncc.html", .data = "<html xmlns='http://www.w3.org/1999/xhtml'><body><h1><a href='1.smil#a'>One</a></h1><h1><a href='2.smil#a'>Two</a></h1><h1><a href='3.smil#c'>Three</a></h1></body></html>" },
        .{ .name = "1.smil", .data =
        \\<smil><body><seq>
        \\<par id="outer"><text src="ncc.html#a" id="ta"/><seq><audio src="a.mp3" clip-begin="0s" clip-end="1s"/>
        \\<par id="inner"><text src="ncc.html#b" id="tb"/><audio src="a.mp3" clip-begin="1s" clip-end="60s"/></par>
        \\<audio src="a.mp3" clip-begin="60s" clip-end="61s"/></seq></par>
        \\</seq></body></smil>
        },
        .{ .name = "2.smil", .data = "<smil><body>" },
        .{ .name = "3.smil", .data = "<smil><body><seq><par id='c'><audio src='a.mp3' clip-begin='2s' clip-end='5s'/></par></seq></body></smil>" },
        .{ .name = "a.mp3", .data = "ID3" },
    });
    defer testing.allocator.free(file);
    var book = try Publication.open(testing.allocator, file, .{}, null);
    defer book.deinit();
    var diag: Diagnostic = .{};
    var t = try Timeline.build(testing.allocator, &book, &diag);
    defer t.deinit();
    // The readable files are played; the damaged one is said to be, and times
    // are lower bounds.
    try testing.expectEqual(4, t.segments.len);
    try testing.expectEqual(64_000_000, t.duration_us);
    try testing.expect(!t.complete);
    try testing.expectEqual(diagnostics.Code.xml_malformed, diag.code.?);
    try testing.expectEqualStrings("b", t.segments[1].text.?.fragment);
    try testing.expectEqualStrings("a", t.segments[2].text.?.fragment); // the rest of outer
    try testing.expectEqual(1_000_000, t.segments[1].start_us);
    try testing.expectEqual(60_000_000, t.segments[2].start_us);
    try testing.expectEqual(3, t.segmentFor(book.toc[2].target.?).?);
    try testing.expectEqual(0, t.segmentFor(book.toc[0].target.?).?);
    // The damaged file has no segment; its target leads nowhere in the timeline.
    try testing.expectEqual(null, t.segmentFor(book.toc[1].target.?));

    // A clip that ends before it starts, or with a clock that is not one.
    const bad = try zip.testArchive(&.{
        .{ .name = "ncc.html", .data = "<html xmlns='http://www.w3.org/1999/xhtml'><body><h1><a href='1.smil#a'>One</a></h1></body></html>" },
        .{ .name = "1.smil", .data = "<smil><body><seq><par id='a'><audio src='a.mp3' clip-begin='1s' clip-end='2s'/></par><par><audio src='a.mp3' clip-begin='9s' clip-end='2s'/></par></seq></body></smil>" },
        .{ .name = "a.mp3", .data = "ID3" },
    });
    defer testing.allocator.free(bad);
    const junk = try zip.testArchive(&.{
        .{ .name = "ncc.html", .data = "<html xmlns='http://www.w3.org/1999/xhtml'><body><h1><a href='1.smil#a'>One</a></h1></body></html>" },
        .{ .name = "1.smil", .data = "<smil><body><seq><par id='a'><audio src='a.mp3' clip-begin='junk' clip-end='2s'/></par></seq></body></smil>" },
        .{ .name = "a.mp3", .data = "ID3" },
    });
    defer testing.allocator.free(junk);
    for ([_][]const u8{ bad, junk }) |archive| {
        var b = try Publication.open(testing.allocator, archive, .{}, null);
        defer b.deinit();
        var u = try Timeline.build(testing.allocator, &b, null);
        defer u.deinit();
        try testing.expect(!u.complete);
    }
}

test "a timeline is bounded by Limits" {
    const file = try structureBook();
    defer testing.allocator.free(file);
    var book = try Publication.open(testing.allocator, file, .{ .max_timeline_segments = 3 }, null);
    defer book.deinit();
    var t = try Timeline.build(testing.allocator, &book, null);
    defer t.deinit();
    try testing.expectEqual(3, t.segments.len);
    try testing.expect(!t.complete);
    try testing.expect(t.anchors.len <= 3);
    try testing.expectEqual(3_000_000, t.duration_us);
}

test "deep nesting costs time in proportion to the segments" {
    // 200 levels of table around 3000 pars: the end of every table was once
    // worked out again for every segment.
    var small: std.ArrayList(u8) = .empty;
    defer small.deinit(testing.allocator);
    try small.appendSlice(testing.allocator, "<smil><body>");
    for (0..200) |_| try small.appendSlice(testing.allocator, "<seq class='table'>");
    for (0..3000) |_| try small.appendSlice(testing.allocator, "<par><audio src='a.mp3' clip-begin='0s' clip-end='1s'/></par>");
    for (0..200) |_| try small.appendSlice(testing.allocator, "</seq>");
    try small.appendSlice(testing.allocator, "<par id='z'><audio src='a.mp3' clip-begin='0s' clip-end='1s'/></par></body></smil>");
    const file = try zip.testArchive(&.{
        .{ .name = "ncc.html", .data = ncc_html },
        .{ .name = "1.smil", .data = small.items },
        .{ .name = "a.mp3", .data = "ID3" },
    });
    defer testing.allocator.free(file);
    var book = try Publication.open(testing.allocator, file, .{}, null);
    defer book.deinit();
    var t = try Timeline.build(testing.allocator, &book, null);
    defer t.deinit();
    try testing.expectEqual(3001, t.segments.len);
    for (t.segments[0..3000]) |s| try testing.expectEqual(3000, s.escape_to.?);
    try testing.expectEqual(null, t.segments[3000].escape_to);
    try testing.expectEqual(3_001_000_000, t.duration_us);
}

test "a book without timing" {
    const file = try zip.testArchive(&.{.{ .name = "ncc.html", .data = "<html xmlns='http://www.w3.org/1999/xhtml'/>" }});
    defer testing.allocator.free(file);
    var book = try Publication.open(testing.allocator, file, .{}, null);
    defer book.deinit();
    var t = try Timeline.build(testing.allocator, &book, null);
    defer t.deinit();
    var p = Player.init(&t);
    p.play();
    try testing.expectEqual(.stopped, p.state);
    try testing.expectEqual(null, p.current());
    try testing.expectEqual(null, p.ended());
    try testing.expectEqual(null, p.next());
    try testing.expectEqual(null, p.seek(0));
}
