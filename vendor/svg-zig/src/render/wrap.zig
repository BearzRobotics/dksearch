// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Text that wraps: `inline-size` and `shape-inside` of SVG 2 chapter 11, and the `<flowRoot>` that Inkscape writes
//! (from a draft of SVG 1.2 that was never finished).
//!
//! Lines break at spaces, after hyphens and between East Asian ideographs; this is not all of UAX #14. There is no
//! hyphenation.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Element = dom.Element;
const path = @import("../value/path.zig");
const Outline = path.Outline;
const Point = path.Point;
const geometry = @import("../geometry.zig");
const basic_shape = @import("basic_shape.zig");
const bidi = @import("../text/bidi.zig");

/// A closed run of points, the last joined to the first.
pub const Contour = []const Point;

pub const Region = struct {
    /// The width of each line when there is no shape.
    inline_size: f64 = 0,
    /// Where the first baseline and the anchored edge are when there is no shape.
    origin: Point = .{ .x = 0, .y = 0 },
    /// Shapes text goes into; empty for `inline-size`.
    inside: []const Contour = &.{},
    /// Shapes it keeps out of.
    outside: []const Contour = &.{},
    padding: f64 = 0,
    margin: f64 = 0,
    shaped: bool = false,
};

/// Adds the outline to a list of contours, flattened.
pub fn flatten(arena: Allocator, outline: Outline, list: *std.ArrayList(Contour)) Allocator.Error!void {
    const Walk = struct {
        arena: Allocator,
        list: *std.ArrayList(Contour),
        points: std.ArrayList(Point) = .empty,

        fn move(self: *@This(), p: Point) Allocator.Error!void {
            try self.finish();
            try self.points.append(self.arena, p);
        }
        fn line(self: *@This(), p: Point) Allocator.Error!void {
            try self.points.append(self.arena, p);
        }
        fn close(_: *@This()) Allocator.Error!void {}
        fn finish(self: *@This()) Allocator.Error!void {
            if (self.points.items.len > 2) try self.list.append(self.arena, try self.points.toOwnedSlice(self.arena));
            self.points.clearRetainingCapacity();
        }
    };
    var walk: Walk = .{ .arena = arena, .list = list };
    try outline.flatten(0.25, &walk, Walk.move, Walk.line, Walk.close);
    try walk.finish();
}

const Interval = struct { a: f64, b: f64 };

const Crossing = struct {
    x: f64,
    way: i8,

    fn before(_: void, p: Crossing, q: Crossing) bool {
        return p.x < q.x;
    }
};

/// The parts of the horizontal line at `y` that are inside the contours, by the nonzero rule.
fn across(arena: Allocator, contours: []const Contour, y: f64) Allocator.Error![]const Interval {
    var crossings: std.ArrayList(Crossing) = .empty;
    for (contours) |c| for (c, 0..) |p, i| {
        const q = c[(i + 1) % c.len];
        if ((p.y <= y) == (q.y <= y)) continue;
        try crossings.append(arena, .{ .x = p.x + (y - p.y) / (q.y - p.y) * (q.x - p.x), .way = if (q.y > p.y) 1 else -1 });
    };
    std.mem.sort(Crossing, crossings.items, {}, Crossing.before);
    var out: std.ArrayList(Interval) = .empty;
    var winding: i32 = 0;
    var start: f64 = 0;
    for (crossings.items) |c| {
        const was = winding;
        winding += c.way;
        if (was == 0 and winding != 0) start = c.x;
        if (was != 0 and winding == 0) try out.append(arena, .{ .a = start, .b = c.x });
    }
    return out.items;
}

fn intersect(arena: Allocator, p: []const Interval, q: []const Interval) Allocator.Error![]const Interval {
    var out: std.ArrayList(Interval) = .empty;
    for (p) |x| for (q) |y| {
        const a = @max(x.a, y.a);
        const b = @min(x.b, y.b);
        if (b > a) try out.append(arena, .{ .a = a, .b = b });
    };
    return out.items;
}

/// Where a line that occupies `top` to `bottom` may put text.
fn slots(arena: Allocator, region: Region, top: f64, bottom: f64) Allocator.Error![]const Interval {
    var free: ?[]const Interval = null;
    // Three heights stand for the whole band.
    for ([_]f64{ top + 0.01, (top + bottom) / 2, bottom - 0.01 }) |y| {
        var here = try across(arena, region.inside, y);
        for ([_]f64{ -region.padding, region.padding }) |d| {
            if (d != 0) here = try intersect(arena, here, try across(arena, region.inside, y + d));
        }
        free = if (free) |f| try intersect(arena, f, here) else here;
    }
    var out: std.ArrayList(Interval) = .empty;
    for (free.?) |i| if (i.b - i.a > 2 * region.padding) try out.append(arena, .{ .a = i.a + region.padding, .b = i.b - region.padding });
    for ([_]f64{ top - region.margin, (top + bottom) / 2, bottom + region.margin }) |y| {
        for (try across(arena, region.outside, y)) |hole| {
            var cut: std.ArrayList(Interval) = .empty;
            for (out.items) |i| {
                const a = hole.a - region.margin;
                const b = hole.b + region.margin;
                if (b <= i.a or a >= i.b) {
                    try cut.append(arena, i);
                    continue;
                }
                if (a > i.a) try cut.append(arena, .{ .a = i.a, .b = a });
                if (b < i.b) try cut.append(arena, .{ .a = b, .b = i.b });
            }
            out = cut;
        }
    }
    return out.items;
}

/// What the line needs of one glyph.
pub const Item = struct {
    advance: f64,
    /// The first character it stands for, and the one after its last.
    first: u21,
    last: u21,
    /// How far above and below the baseline its line reaches.
    above: f64,
    below: f64,
    level: u8,
    /// How the line it starts is set, and how far in if it starts a paragraph.
    alignment: Align = .start,
    indent: f64 = 0,
    /// Set by `place`: the left end and baseline, or hidden.
    at: Point = .{ .x = 0, .y = 0 },
    hidden: bool = false,
};

pub const Align = enum { start, middle, end, justify };

fn isIdeograph(c: u21) bool {
    return (c >= 0x2e80 and c <= 0x9fff) or (c >= 0xf900 and c <= 0xfaff) or (c >= 0x20000 and c <= 0x3fffd) or (c >= 0xff00 and c <= 0xff60);
}

fn isSpace(c: u21) bool {
    return c == ' ' or c == 0x3000;
}

fn breaksAfter(items: []const Item, i: usize) bool {
    if (items[i].first == '\n' or i + 1 == items.len) return true;
    const next = items[i + 1].first;
    if (next == '\n') return true;
    const last = items[i].last;
    if (isSpace(last)) return !isSpace(next);
    if (isSpace(next)) return false;
    return last == '-' or last == 0x2010 or last == 0x200b or isIdeograph(last) or isIdeograph(next);
}

const Line = struct {
    /// One past the last glyph taken.
    end: usize,
    /// Its width without the spaces at its end.
    width: f64,
    above: f64,
    below: f64,
    broken: bool,
};

/// The words from `start` that fit in `room`; with `force`, at least one.
fn fill(items: []const Item, start: usize, room: f64, force: bool) Line {
    var line: Line = .{ .end = start, .width = 0, .above = 0, .below = 0, .broken = false };
    var pen: f64 = 0;
    var inked: f64 = 0;
    var above: f64 = 0;
    var below: f64 = 0;
    var i = start;
    while (i < items.len) : (i += 1) {
        const item = items[i];
        above = @max(above, item.above);
        below = @max(below, item.below);
        if (item.first != '\n') {
            pen += item.advance;
            if (!isSpace(item.last)) inked = pen;
        }
        if (!breaksAfter(items, i)) continue;
        if (inked > room + 1e-6 and !(force and line.end == start)) break;
        line = .{ .end = i + 1, .width = inked, .above = above, .below = below, .broken = item.first == '\n' };
        if (line.broken or inked > room) break;
    }
    return line;
}

/// Bounds the lines of one text, and the steps down a shape while looking for room.
const max_steps = 20_000;

/// Puts `items` into lines. What does not fit in a shape is hidden.
pub fn place(arena: Allocator, items: []Item, region: Region, rtl: bool) Allocator.Error!void {
    if (items.len == 0) return;
    var top: f64 = region.origin.y - items[0].above;
    var bottom: f64 = 0;
    if (region.shaped) {
        top = std.math.inf(f64);
        bottom = -std.math.inf(f64);
        for (region.inside) |c| for (c) |p| {
            top = @min(top, p.y);
            bottom = @max(bottom, p.y);
        };
        top += region.padding;
    }
    var i: usize = 0;
    var steps: usize = 0;
    while (i < items.len and steps < max_steps) : (steps += 1) {
        const alignment = items[i].alignment;
        const indent = if (i == 0 or items[i - 1].first == '\n') items[i].indent else 0;
        var above = items[i].above;
        var below = items[i].below;
        const one = [_]Interval{switch (alignment) {
            .middle => .{ .a = region.origin.x - region.inline_size / 2, .b = region.origin.x + region.inline_size / 2 },
            .end => if (rtl) .{ .a = region.origin.x, .b = region.origin.x + region.inline_size } else .{ .a = region.origin.x - region.inline_size, .b = region.origin.x },
            else => if (rtl) .{ .a = region.origin.x - region.inline_size, .b = region.origin.x } else .{ .a = region.origin.x, .b = region.origin.x + region.inline_size },
        }};
        if (region.shaped) {
            if (!(top + above + below <= bottom + 0.5)) break;
        }
        var places: []const Interval = if (region.shaped) try slots(arena, region, top, top + above + below) else &one;
        // Taller glyphs further along make the line taller, which may narrow it: look again with their height.
        if (region.shaped and places.len > 0) {
            const trial = fill(items, i, places[0].b - places[0].a - indent, false);
            if (trial.end > i and (trial.above > above or trial.below > below)) {
                above = @max(above, trial.above);
                below = @max(below, trial.below);
                places = try slots(arena, region, top, top + above + below);
            }
        }
        var placed = false;
        var line_above = above;
        var line_below = below;
        for (places) |whole| {
            if (i >= items.len) break;
            var slot = whole;
            if (!placed) {
                if (rtl) slot.b -= indent else slot.a += indent;
            }
            const line = fill(items, i, slot.b - slot.a, !region.shaped);
            if (line.end == i) continue;
            line_above = @max(line_above, line.above);
            line_below = @max(line_below, line.below);
            try put(arena, items[i..line.end], slot, line, top + above, alignment, rtl, line.broken or line.end == items.len);
            i = line.end;
            placed = true;
            if (line.broken) break;
        }
        if (!placed) {
            if (!region.shaped) break;
            top += @max(1, (above + below) / 4);
            continue;
        }
        top += line_above + line_below;
    }
    for (items[i..]) |*item| item.hidden = true;
}

fn put(arena: Allocator, items: []Item, slot: Interval, line: Line, baseline: f64, alignment: Align, rtl: bool, last: bool) Allocator.Error!void {
    var count = items.len;
    while (count > 0 and (isSpace(items[count - 1].last) or items[count - 1].first == '\n')) count -= 1;
    for (items[count..]) |*item| item.hidden = true;
    const shown = items[0..count];
    const order = try arena.alloc(u32, shown.len);
    const levels = try arena.alloc(u8, shown.len);
    for (levels, shown) |*l, item| l.* = item.level;
    bidi.reorder(levels, order);

    const room = slot.b - slot.a;
    var extra: f64 = 0;
    if (alignment == .justify and !last) {
        var spaces: usize = 0;
        for (shown) |item| if (isSpace(item.last)) {
            spaces += 1;
        };
        if (spaces > 0) extra = @max(0, room - line.width) / @as(f64, @floatFromInt(spaces));
    }
    const slack = room - line.width;
    var x = slot.a + switch (alignment) {
        .middle => slack / 2,
        .end => if (rtl) 0 else slack,
        else => if (rtl) slack else 0,
    };
    for (order) |k| {
        const item = &shown[k];
        item.at = .{ .x = x, .y = baseline };
        x += item.advance + (if (isSpace(item.last)) extra else 0);
    }
}

fn testItems(arena: Allocator, text: []const u8) ![]Item {
    const items = try arena.alloc(Item, text.len);
    for (items, text) |*item, c| item.* = .{ .advance = 10, .first = c, .last = c, .above = 8, .below = 2, .level = 0 };
    return items;
}

test "lines break at spaces and forced breaks, and shapes bound them" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();

    const lines = try testItems(a, "aa bb cc\nd");
    try place(a, lines, .{ .inline_size = 55, .origin = .{ .x = 100, .y = 20 } }, false);
    try t.expectEqual(Point{ .x = 100, .y = 20 }, lines[0].at);
    try t.expectEqual(Point{ .x = 130, .y = 20 }, lines[3].at);
    try t.expectEqual(Point{ .x = 100, .y = 30 }, lines[6].at);
    try t.expectEqual(Point{ .x = 100, .y = 40 }, lines[9].at);

    const centred = try testItems(a, "aa bb");
    for (centred) |*item| item.alignment = .middle;
    try place(a, centred, .{ .inline_size = 30, .origin = .{ .x = 100, .y = 0 } }, false);
    try t.expectEqual(@as(f64, 90), centred[0].at.x);
    try t.expectEqual(@as(f64, 10), centred[3].at.y);

    // Two lines fit in the box; a word wider than it, and what follows, are not shown.
    const box = [_]Point{ .{ .x = 0, .y = 0 }, .{ .x = 40, .y = 0 }, .{ .x = 40, .y = 25 }, .{ .x = 0, .y = 25 } };
    const boxed = try testItems(a, "aa bbbbb cc");
    try place(a, boxed, .{ .inside = &.{&box}, .shaped = true }, false);
    try t.expectEqual(Point{ .x = 0, .y = 8 }, boxed[0].at);
    try t.expect(!boxed[1].hidden and boxed[3].hidden and boxed[10].hidden);
}
