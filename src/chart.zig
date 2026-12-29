//! A project's relation chart (docs/decisions/0120): a box for each source that has a relation, an arrow for each
//! relation, drawn by dksearch as an SVG that opens cleanly in Inkscape. A box moved there keeps its place when the
//! moved drawing's positions are read back.

const std = @import("std");
const Allocator = std.mem.Allocator;
const projects = @import("projects.zig");

pub const box_width: i32 = 260;
const line_height: i32 = 16;
const gap_x: i32 = 40;
const gap_y: i32 = 90;
const margin: i32 = 30;
const chars_per_line = 36;

/// What part of the project is drawn.
pub const Part = struct {
    /// Only sources of this group and the groups inside it; 0 for all.
    group: u32 = 0,
    /// Only what this source leads to; 0 for all.
    from: u32 = 0,
};

const Box = struct { source: projects.Source, lines: []const []const u8, height: i32, level: u32 = 0, x: i32 = 0, y: i32 = 0 };

fn inGroup(p: projects.Project, group: u32, wanted: u32) bool {
    var g = group;
    var steps: usize = 0;
    while (steps <= p.groups.len) : (steps += 1) {
        if (g == wanted) return true;
        g = (p.group(g) orelse return false).parent;
    }
    return false;
}

/// `text` in lines of about a box's width, `max` lines at most.
fn wrap(arena: Allocator, out: *std.ArrayList([]const u8), text: []const u8, max: usize) Allocator.Error!void {
    var line: std.ArrayList(u8) = .empty;
    var made: usize = 0;
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (words.next()) |word| {
        if (line.items.len > 0 and line.items.len + 1 + word.len > chars_per_line) {
            try out.append(arena, line.items);
            line = .empty;
            made += 1;
            if (made == max) {
                // More was left out, and the box says so.
                out.items[out.items.len - 1] = try std.fmt.allocPrint(arena, "{s} \u{2026}", .{line.items});
                return;
            }
        }
        if (line.items.len > 0) try line.append(arena, ' ');
        try line.appendSlice(arena, word);
    }
    if (line.items.len > 0) try out.append(arena, line.items);
}

fn caseName(title: []const u8) bool {
    for ([_][]const u8{ " v. ", " v ", " vs. " }) |v| if (std.mem.indexOf(u8, title, v) != null) return true;
    return std.mem.startsWith(u8, title, "In re ") or std.mem.startsWith(u8, title, "Ex parte ");
}

/// Whether so many arrows say the same thing that writing it on each would only hide the chart.
fn repeated(relations: []const projects.Relation) bool {
    if (relations.len <= 10) return false;
    for (relations[1..]) |r| if (!std.mem.eql(u8, r.label, relations[0].label)) return false;
    return true;
}

fn boxes(arena: Allocator, p: projects.Project, part: Part) Allocator.Error![]Box {
    var reach: std.AutoHashMapUnmanaged(u32, void) = .empty;
    if (part.from != 0) {
        try reach.put(arena, part.from, {});
        var grew = true;
        while (grew) {
            grew = false;
            for (p.relations) |r| {
                if (reach.contains(r.from) and !reach.contains(r.to)) {
                    try reach.put(arena, r.to, {});
                    grew = true;
                }
            }
        }
    }
    var out: std.ArrayList(Box) = .empty;
    for (p.sources) |s| {
        const related = for (p.relations) |r| {
            if (r.from == s.id or r.to == s.id) break true;
        } else false;
        if (!related) continue;
        if (part.group != 0 and !inGroup(p, s.group, part.group)) continue;
        if (part.from != 0 and !reach.contains(s.id)) continue;
        var lines: std.ArrayList([]const u8) = .empty;
        const both = s.cite.len > 0 and s.title.len > 0 and !std.mem.eql(u8, s.cite, s.title);
        // A case is known by its name, so that leads; anything else is known by where it is.
        if (both and caseName(s.title)) {
            try wrap(arena, &lines, s.title, 2);
            try wrap(arena, &lines, s.cite, 3);
        } else {
            try wrap(arena, &lines, if (s.cite.len > 0) s.cite else s.title, 3);
            if (both) try wrap(arena, &lines, s.title, 2);
        }
        try out.append(arena, .{ .source = s, .lines = lines.items, .height = @as(i32, @intCast(lines.items.len)) * line_height + 18 });
    }
    return out.items;
}

/// Where each drawn source stands in the list of boxes, by its id.
const Index = std.AutoHashMapUnmanaged(u32, usize);

/// Each box a level below what relies on it, boxes of a level ordered under what they hang from, then any place a
/// person gave a box.
fn layout(arena: Allocator, p: projects.Project, all: []Box, index: Index) Allocator.Error!void {
    // Longest path, bounded so that a circle of relations, or a very long chain, ends.
    var round: usize = 0;
    while (round < @min(all.len, 100)) : (round += 1) {
        var moved = false;
        for (p.relations) |r| {
            const a = index.get(r.from) orelse continue;
            const b = index.get(r.to) orelse continue;
            if (all[b].level <= all[a].level and all[a].level + 1 < all.len) {
                all[b].level = all[a].level + 1;
                moved = true;
            }
        }
        if (!moved) break;
    }
    var deepest: u32 = 0;
    for (all) |b| deepest = @max(deepest, b.level);
    var y: i32 = margin;
    var level: u32 = 0;
    while (level <= deepest) : (level += 1) {
        const Placed = struct { index: usize, weight: i64 };
        var row: std.ArrayList(Placed) = .empty;
        for (all, 0..) |b, i| {
            if (b.level != level) continue;
            var sum: i64 = 0;
            var n: i64 = 0;
            for (p.relations) |r| {
                if (r.to != b.source.id) continue;
                const above = index.get(r.from) orelse continue;
                if (all[above].level >= level) continue;
                sum += all[above].x;
                n += 1;
            }
            try row.append(arena, .{ .index = i, .weight = if (n > 0) @divTrunc(sum, n) else @as(i64, @intCast(i)) * (box_width + gap_x) });
        }
        std.mem.sort(Placed, row.items, {}, struct {
            fn less(_: void, a: Placed, b: Placed) bool {
                return a.weight < b.weight;
            }
        }.less);
        var x: i32 = margin;
        var tallest: i32 = 0;
        for (row.items) |r| {
            all[r.index].x = x;
            all[r.index].y = y;
            x += box_width + gap_x;
            tallest = @max(tallest, all[r.index].height);
        }
        y += tallest + gap_y;
    }
    for (all) |*b| {
        if (b.source.x) |x| b.x = x;
        if (b.source.y) |v| b.y = v;
    }
}

fn escape(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    for (s) |c| switch (c) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        0...8, 11, 12, 14...31 => {},
        else => try w.writeByte(c),
    };
}

/// Where the line from `a`'s middle toward `b`'s leaves `a`.
fn edge(a: Box, b: Box) struct { x: i32, y: i32 } {
    const ax = a.x + @divTrunc(box_width, 2);
    const ay = a.y + @divTrunc(a.height, 2);
    const by = b.y + @divTrunc(b.height, 2);
    if (b.y >= a.y + a.height) return .{ .x = ax, .y = a.y + a.height };
    if (a.y >= b.y + b.height) return .{ .x = ax, .y = a.y };
    const right = b.x > a.x;
    return .{ .x = if (right) a.x + box_width else a.x, .y = if (@abs(by - ay) < a.height) ay else a.y };
}

/// The chart, or null when nothing in that part is related to anything.
pub fn svg(arena: Allocator, p: projects.Project, part: Part) Allocator.Error!?[]const u8 {
    const all = try boxes(arena, p, part);
    if (all.len == 0) return null;
    var index: Index = .empty;
    for (all, 0..) |b, i| try index.put(arena, b.source.id, i);
    try layout(arena, p, all, index);
    var width: i32 = 0;
    var height: i32 = 0;
    for (all) |b| {
        width = @max(width, b.x + box_width + margin);
        height = @max(height, b.y + b.height + margin);
    }
    var aw: std.Io.Writer.Allocating = .init(arena);
    write(&aw.writer, p, all, index, width, height) catch return error.OutOfMemory;
    return aw.written();
}

fn write(w: *std.Io.Writer, p: projects.Project, all: []const Box, index: Index, width: i32, height: i32) std.Io.Writer.Error!void {
    try w.print(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<svg xmlns="http://www.w3.org/2000/svg" width="{d}" height="{d}" viewBox="0 0 {d} {d}" font-family="'EB Garamond', Georgia, serif" font-size="13">
        \\<title>
    , .{ width, height, width, height });
    try escape(w, p.title);
    try w.writeAll("</title>\n<defs><marker id=\"arrow\" viewBox=\"0 0 10 10\" refX=\"9\" refY=\"5\" markerWidth=\"8\" markerHeight=\"8\" orient=\"auto\"><path d=\"M0 0L10 5L0 10z\"/></marker></defs>\n<g id=\"arrows\" stroke=\"#333\" stroke-width=\"1.2\" fill=\"none\">\n");
    const quiet = repeated(p.relations);
    for (p.relations) |r| {
        const a = all[index.get(r.from) orelse continue];
        const b = all[index.get(r.to) orelse continue];
        const from = edge(a, b);
        const to = edge(b, a);
        try w.print("<path d=\"M{d} {d}L{d} {d}\" marker-end=\"url(#arrow)\"/>\n", .{ from.x, from.y, to.x, to.y });
        if (r.label.len > 0 and !quiet) {
            try w.print("<text x=\"{d}\" y=\"{d}\" text-anchor=\"middle\" stroke=\"none\" fill=\"#555\" font-size=\"11\">", .{ @divTrunc(from.x + to.x, 2), @divTrunc(from.y + to.y, 2) - 3 });
            try escape(w, r.label);
            try w.writeAll("</text>\n");
        }
    }
    try w.writeAll("</g>\n<g id=\"boxes\">\n");
    for (all) |b| {
        try w.print("<g id=\"dk-box-{d}\" transform=\"translate({d},{d})\">\n<rect width=\"{d}\" height=\"{d}\" rx=\"4\" fill=\"#ffffff\" stroke=\"#222\"/>\n", .{ b.source.id, b.x, b.y, box_width, b.height });
        for (b.lines, 0..) |line, i| {
            try w.print("<text x=\"10\" y=\"{d}\"{s}>", .{ 20 + @as(i32, @intCast(i)) * line_height, if (i == 0) " font-weight=\"bold\"" else "" });
            try escape(w, line);
            try w.writeAll("</text>\n");
        }
        try w.writeAll("</g>\n");
    }
    try w.writeAll("</g>\n</svg>\n");
}

pub const Place = struct { source: u32, x: i32, y: i32 };

fn numbers(text: []const u8, out: []f64) usize {
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, text, " ,");
    while (it.next()) |word| {
        if (n == out.len) return n + 1;
        out[n] = std.fmt.parseFloat(f64, word) catch return 0;
        if (!std.math.isFinite(out[n]) or @abs(out[n]) > 1_000_000) return 0;
        n += 1;
    }
    return n;
}

/// Where each box stands in a drawing made by `svg` and since moved about: Inkscape records a move as the box's
/// `translate` or `matrix`.
pub fn places(arena: Allocator, drawing: []const u8) Allocator.Error![]const Place {
    var out: std.ArrayList(Place) = .empty;
    var at: usize = 0;
    var seen: usize = 0;
    while (std.mem.indexOfPos(u8, drawing, at, "id=\"dk-box-")) |found| {
        seen += 1;
        if (seen > 2 * projects.max_sources) break;
        at = found + 11;
        var end = at;
        while (end < drawing.len and std.ascii.isDigit(drawing[end])) end += 1;
        const id = std.fmt.parseInt(u32, drawing[at..end], 10) catch continue;
        // The tag is near its id: looking further would let a hostile file make this slow.
        const near = found -| 4096;
        const open = near + (std.mem.lastIndexOfScalar(u8, drawing[near..found], '<') orelse continue);
        const close = std.mem.indexOfScalarPos(u8, drawing[0..@min(drawing.len, found + 4096)], found, '>') orelse continue;
        const element = drawing[open..close];
        const t = std.mem.indexOf(u8, element, "transform=\"") orelse continue;
        const value_end = std.mem.indexOfScalarPos(u8, element, t + 11, '"') orelse continue;
        const value = element[t + 11 .. value_end];
        const paren = std.mem.indexOfScalar(u8, value, '(') orelse continue;
        if (!std.mem.endsWith(u8, value, ")")) continue;
        var nums: [6]f64 = undefined;
        const count = numbers(value[paren + 1 .. value.len - 1], &nums);
        const x: f64, const y: f64 = if (std.mem.startsWith(u8, value, "translate") and count == 2)
            .{ nums[0], nums[1] }
        else if (std.mem.startsWith(u8, value, "translate") and count == 1)
            .{ nums[0], 0 }
        else if (std.mem.startsWith(u8, value, "matrix") and count == 6)
            .{ nums[4], nums[5] }
        else
            continue;
        if (out.items.len < 2000) try out.append(arena, .{ .source = id, .x = @intFromFloat(@round(x)), .y = @intFromFloat(@round(y)) });
    }
    return out.items;
}

const testing = std.testing;

test "a chart puts what is relied on below, keeps a moved box where it was put, and ends on a circle" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: projects.Project = .{
        .title = "Travel <rights>",
        .sources = &.{ .{ .id = 1, .title = "A v B", .cite = "1 U.S. 1" }, .{ .id = 2, .title = "Crandall & Nevada" }, .{ .id = 3, .title = "Unrelated" } },
        .relations = &.{.{ .from = 1, .to = 2, .label = "relies on" }},
    };
    const drawn = (try svg(a, p, .{})).?;
    try testing.expect(std.mem.indexOf(u8, drawn, "Crandall &amp; Nevada") != null and std.mem.indexOf(u8, drawn, "Unrelated") == null);
    try testing.expect(std.mem.indexOf(u8, drawn, "Travel &lt;rights&gt;") != null);
    const at = try places(a, drawn);
    try testing.expectEqual(@as(usize, 2), at.len);
    try testing.expect(at[1].y > at[0].y);
    const moved = try places(a, "<g\n id=\"dk-box-2\"\n transform=\"matrix(1,0,0,1,500.4,7)\">");
    try testing.expectEqualDeep(Place{ .source = 2, .x = 500, .y = 7 }, moved[0]);
    p.relations = &.{ .{ .from = 1, .to = 2 }, .{ .from = 2, .to = 1 } };
    try testing.expect((try svg(a, p, .{})) != null);
    try testing.expect((try svg(a, p, .{ .group = 9 })) == null);
}

test "a case is headed by its name, and words every arrow repeats are left off" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var relations: [11]projects.Relation = undefined;
    for (&relations) |*r| r.* = .{ .from = 1, .to = 2, .label = "relies on" };
    var p: projects.Project = .{
        .title = "t",
        .sources = &.{ .{ .id = 1, .title = "Ash v. Elm", .cite = "1 U.S. 1" }, .{ .id = 2, .title = "A sermon", .cite = "John 3:16" } },
        .relations = &relations,
    };
    const drawn = (try svg(a, p, .{})).?;
    try testing.expect(std.mem.indexOf(u8, drawn, "font-weight=\"bold\">Ash v. Elm<") != null);
    try testing.expect(std.mem.indexOf(u8, drawn, "font-weight=\"bold\">John 3:16<") != null);
    try testing.expect(std.mem.indexOf(u8, drawn, "relies on") == null);
    p.relations = relations[0..2];
    try testing.expect(std.mem.indexOf(u8, (try svg(a, p, .{})).?, "relies on") != null);
}
