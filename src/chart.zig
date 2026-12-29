//! A project's relation chart (docs/decisions/0120): a box for each source that has a relation, an arrow for each
//! relation, drawn by dksearch as an SVG that opens cleanly in Inkscape. A box moved there keeps its place when the
//! moved drawing's positions are read back. Several starting sources each make a tree with its own colour and
//! number, on layers of their own (docs/decisions/0125).

const std = @import("std");
const Allocator = std.mem.Allocator;
const projects = @import("projects.zig");

pub const box_width: i32 = 260;
const line_height: i32 = 16;
const gap_x: i32 = 40;
const gap_y: i32 = 90;
const margin: i32 = 30;
const chars_per_line = 36;
pub const max_trees = 8;
/// A tree's colour, by its place among those chosen; its number is drawn too, so colour is never the only mark.
const tree_colors = [max_trees][]const u8{ "#257de0", "#f47230", "#00b894", "#f2a600", "#ee7fac", "#008a17", "#6a4ce2", "#ec4647" };
/// How arrows of different kinds are told apart, by colour and by line. Kinds past these are all drawn as the last.
const Line = struct { color: []const u8, dash: []const u8 };
const kind_lines = [_]Line{
    .{ .color = "#333333", .dash = "" },
    .{ .color = "#257de0", .dash = "7 4" },
    .{ .color = "#ec4647", .dash = "2 3" },
    .{ .color = "#008a17", .dash = "9 3 2 3" },
    .{ .color = "#6a4ce2", .dash = "4 2" },
    .{ .color = "#999999", .dash = "" },
};

/// What part of the project is drawn.
pub const Part = struct {
    /// Only sources of this group and the groups inside it; 0 for all.
    group: u32 = 0,
    /// Sources that each start a tree: only what they lead to is drawn. Empty for all; the first `max_trees` count.
    trees: []const u32 = &.{},
    /// Trees not to be shown. They keep their places, and can be shown again in Inkscape.
    hidden: []const u32 = &.{},
};

const Box = struct { source: projects.Source, lines: []const []const u8, height: i32, level: u32 = 0, x: i32 = 0, y: i32 = 0, trees: u8 = 0 };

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

pub fn caseName(title: []const u8) bool {
    for ([_][]const u8{ " v. ", " v ", " vs. " }) |v| if (std.mem.indexOf(u8, title, v) != null) return true;
    return std.mem.startsWith(u8, title, "In re ") or std.mem.startsWith(u8, title, "Ex parte ");
}

/// Whether so many arrows say the same thing that writing it on each would only hide the chart.
fn repeated(relations: []const projects.Relation) bool {
    if (relations.len <= 10) return false;
    for (relations[1..]) |r| if (!std.mem.eql(u8, r.label, relations[0].label)) return false;
    return true;
}

/// The trees each source is in, a bit for each.
const Reach = std.AutoHashMapUnmanaged(u32, u8);

fn reached(arena: Allocator, p: projects.Project, trees: []const u32) Allocator.Error!Reach {
    var reach: Reach = .empty;
    for (trees, 0..) |root, i| {
        const bit = @as(u8, 1) << @intCast(i);
        var next: std.ArrayList(u32) = .empty;
        try next.append(arena, root);
        while (next.pop()) |id| {
            const entry = try reach.getOrPutValue(arena, id, 0);
            if (entry.value_ptr.* & bit != 0) continue;
            entry.value_ptr.* |= bit;
            for (p.relations) |r| if (r.from == id) try next.append(arena, r.to);
        }
    }
    return reach;
}

fn boxes(arena: Allocator, p: projects.Project, part: Part) Allocator.Error![]Box {
    const trees = part.trees[0..@min(part.trees.len, max_trees)];
    const reach = try reached(arena, p, trees);
    var out: std.ArrayList(Box) = .empty;
    for (p.sources) |s| {
        const related = for (p.relations) |r| {
            if (r.from == s.id or r.to == s.id) break true;
        } else false;
        if (!related) continue;
        if (part.group != 0 and !inGroup(p, s.group, part.group)) continue;
        const in = reach.get(s.id) orelse 0;
        if (trees.len > 0 and in == 0) continue;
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
        // Room for the words, or for a numbered mark for each tree.
        const height = @max(@as(i32, @intCast(lines.items.len)) * line_height + 18, @as(i32, @popCount(in)) * 14 + 8);
        try out.append(arena, .{ .source = s, .lines = lines.items, .height = height, .trees = in });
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
    var d: Drawing = .{ .p = p, .all = all, .index = index, .trees = part.trees[0..@min(part.trees.len, max_trees)] };
    for (d.trees, 0..) |root, i| {
        if (std.mem.indexOfScalar(u32, part.hidden, root) != null) d.hidden |= @as(u8, 1) << @intCast(i);
    }
    // The kinds are taken from every relation, so that drawing a part never changes what a colour means.
    for (p.relations) |r| {
        if (d.kind(r.label) == null and d.kinds.items.len < kind_lines.len) try d.kinds.append(arena, r.label);
    }
    for (all) |b| {
        d.width = @max(d.width, b.x + box_width + margin);
        d.height = @max(d.height, b.y + b.height + margin);
    }
    for (d.trees, 0..) |root, i| {
        var name: std.ArrayList([]const u8) = .empty;
        if (p.source(root)) |s| try wrap(arena, &name, if (s.title.len > 0) s.title else s.cite, 1);
        d.names[i] = if (name.items.len > 0) name.items[0] else "";
    }
    var aw: std.Io.Writer.Allocating = .init(arena);
    d.write(&aw.writer) catch return error.OutOfMemory;
    return aw.written();
}

const Drawing = struct {
    p: projects.Project,
    all: []const Box,
    index: Index,
    trees: []const u32,
    names: [max_trees][]const u8 = @splat(""),
    hidden: u8 = 0,
    kinds: std.ArrayList([]const u8) = .empty,
    width: i32 = 0,
    height: i32 = 0,

    fn kind(d: Drawing, label: []const u8) ?usize {
        for (d.kinds.items, 0..) |k, i| if (std.ascii.eqlIgnoreCase(k, label)) return i;
        return null;
    }

    /// Which line an arrow is drawn with: all alike when there is only one kind.
    fn lineOf(d: Drawing, label: []const u8) usize {
        return if (d.kinds.items.len < 2) 0 else d.kind(label) orelse kind_lines.len - 1;
    }

    /// Whether something in these trees is shown.
    fn shown(d: Drawing, trees: u8) bool {
        return trees == 0 or trees & ~d.hidden != 0;
    }

    fn write(d: Drawing, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const keyed = d.kinds.items.len > 1;
        var legend_rows: i32 = 0;
        for (d.trees, 0..) |_, i| {
            if (d.shown(@as(u8, 1) << @intCast(i))) legend_rows += 1;
        }
        if (keyed) legend_rows += @intCast(d.kinds.items.len);
        const height = d.height + if (legend_rows > 0) legend_rows * 20 + margin else 0;
        const width = if (legend_rows > 0) @max(d.width, 340) else d.width;
        try w.print(
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<svg xmlns="http://www.w3.org/2000/svg" xmlns:inkscape="http://www.inkscape.org/namespaces/inkscape" width="{d}" height="{d}" viewBox="0 0 {d} {d}" font-family="'EB Garamond', Georgia, serif" font-size="13">
            \\<title>
        , .{ width, height, width, height });
        try escape(w, d.p.title);
        try w.writeAll("</title>\n<defs>");
        for (kind_lines[0..if (keyed) kind_lines.len else 1], 0..) |line, i| {
            try w.print("<marker id=\"arrow{d}\" viewBox=\"0 0 10 10\" refX=\"9\" refY=\"5\" markerWidth=\"8\" markerHeight=\"8\" orient=\"auto\"><path d=\"M0 0L10 5L0 10z\" fill=\"{s}\"/></marker>", .{ i, line.color });
        }
        try w.writeAll("</defs>\n");

        // Every arrow lies under every box.
        if (d.trees.len == 0) {
            try w.writeAll("<g id=\"arrows\">\n");
            for (d.p.relations) |r| try d.arrow(w, r);
            try w.writeAll("</g>\n<g id=\"boxes\">\n");
            for (d.all) |b| try d.box(w, b);
            try w.writeAll("</g>\n");
        } else {
            for (0..d.trees.len + 1) |layer| {
                try d.openLayer(w, "arrows", "Arrows", layer);
                for (d.p.relations) |r| {
                    const at = d.index.get(r.from) orelse continue;
                    if (d.layerOf(d.all[at].trees) == layer) try d.arrow(w, r);
                }
                try w.writeAll("</g>\n");
            }
            for (0..d.trees.len + 1) |layer| {
                try d.openLayer(w, "boxes", "Boxes", layer);
                for (d.all) |b| if (d.layerOf(b.trees) == layer) try d.box(w, b);
                try w.writeAll("</g>\n");
            }
        }
        if (legend_rows > 0) try d.legend(w, d.height);
        try w.writeAll("</svg>\n");
    }

    /// The layer of what is in these trees: the one tree's, or after them all the shared one.
    fn layerOf(d: Drawing, trees: u8) usize {
        return if (@popCount(trees) == 1) @ctz(trees) else d.trees.len;
    }

    fn openLayer(d: Drawing, w: *std.Io.Writer, id: []const u8, what: []const u8, layer: usize) std.Io.Writer.Error!void {
        try w.print("<g id=\"dk-layer-{s}-{d}\" inkscape:groupmode=\"layer\" inkscape:label=\"{s}: ", .{ id, layer + 1, what });
        if (layer == d.trees.len) try w.writeAll("shared\"") else {
            try w.print("{d} ", .{layer + 1});
            try escape(w, d.names[layer]);
            try w.writeByte('"');
            if (!d.shown(@as(u8, 1) << @intCast(layer))) try w.writeAll(" style=\"display:none\"");
        }
        try w.writeAll(">\n");
    }

    fn arrow(d: Drawing, w: *std.Io.Writer, r: projects.Relation) std.Io.Writer.Error!void {
        const a = d.all[d.index.get(r.from) orelse return];
        const b = d.all[d.index.get(r.to) orelse return];
        const from = edge(a, b);
        const to = edge(b, a);
        const n = d.lineOf(r.label);
        // In a tree's own layer the layer hides it; in the shared one it goes when all its trees have.
        const gone: []const u8 = if (@popCount(a.trees) > 1 and !d.shown(a.trees)) " display=\"none\"" else "";
        try w.print("<path d=\"M{d} {d}L{d} {d}\" fill=\"none\" stroke=\"{s}\" stroke-width=\"1.4\"", .{ from.x, from.y, to.x, to.y, kind_lines[n].color });
        if (kind_lines[n].dash.len > 0) try w.print(" stroke-dasharray=\"{s}\"", .{kind_lines[n].dash});
        try w.print(" marker-end=\"url(#arrow{d})\"{s}/>\n", .{ n, gone });
        // Words are left off where they would all be the same, or where the key below says it for a crowded chart.
        const quiet = repeated(d.p.relations) or (d.kinds.items.len > 1 and d.kinds.items.len < kind_lines.len and d.p.relations.len > 10);
        if (r.label.len > 0 and !quiet) {
            try w.print("<text x=\"{d}\" y=\"{d}\" text-anchor=\"middle\" fill=\"#555\" font-size=\"11\"{s}>", .{ @divTrunc(from.x + to.x, 2), @divTrunc(from.y + to.y, 2) - 3, gone });
            try escape(w, r.label);
            try w.writeAll("</text>\n");
        }
    }

    /// A numbered square of a tree's colour.
    fn mark(w: *std.Io.Writer, tree: usize, x: i32, y: i32, width: i32, height: i32) std.Io.Writer.Error!void {
        const middle = y + @divTrunc(height, 2);
        const centre = x + @divTrunc(width, 2);
        try w.print("<rect x=\"{d}\" y=\"{d}\" width=\"{d}\" height=\"{d}\" fill=\"{s}\"/><circle cx=\"{d}\" cy=\"{d}\" r=\"5.5\" fill=\"#ffffff\"/><text x=\"{d}\" y=\"{d}\" text-anchor=\"middle\" font-size=\"10\">{d}</text>\n", .{ x, y, width, height, tree_colors[tree], centre, middle, centre, middle + 3, tree + 1 });
    }

    fn box(d: Drawing, w: *std.Io.Writer, b: Box) std.Io.Writer.Error!void {
        try w.print("<g id=\"dk-box-{d}\" transform=\"translate({d},{d})\"{s}>\n<rect width=\"{d}\" height=\"{d}\" rx=\"4\" fill=\"#ffffff\" stroke=\"#222\"/>\n", .{ b.source.id, b.x, b.y, if (@popCount(b.trees) > 1 and !d.shown(b.trees)) " display=\"none\"" else "", box_width, b.height });
        // A stripe down the side, shared out among the trees that reach this box.
        const count: i32 = @popCount(b.trees);
        var made: i32 = 0;
        for (0..d.trees.len) |i| {
            if (b.trees & (@as(u8, 1) << @intCast(i)) == 0) continue;
            const top = @divTrunc(b.height * made, count);
            made += 1;
            try mark(w, i, 0, top, 14, @divTrunc(b.height * made, count) - top);
        }
        for (b.lines, 0..) |line, i| {
            try w.print("<text x=\"{d}\" y=\"{d}\"{s}>", .{ @as(i32, if (b.trees != 0) 20 else 10), 20 + @as(i32, @intCast(i)) * line_height, if (i == 0) " font-weight=\"bold\"" else "" });
            try escape(w, line);
            try w.writeAll("</text>\n");
        }
        try w.writeAll("</g>\n");
    }

    fn legend(d: Drawing, w: *std.Io.Writer, top: i32) std.Io.Writer.Error!void {
        try w.writeAll("<g id=\"dk-legend\" inkscape:groupmode=\"layer\" inkscape:label=\"Key\">\n");
        var y = top;
        for (0..d.trees.len) |i| {
            if (!d.shown(@as(u8, 1) << @intCast(i))) continue;
            try mark(w, i, margin, y, 36, 15);
            try w.print("<text x=\"{d}\" y=\"{d}\">", .{ margin + 46, y + 11 });
            try escape(w, d.names[i]);
            try w.writeAll("</text>\n");
            y += 20;
        }
        if (d.kinds.items.len > 1) for (d.kinds.items, 0..) |label, i| {
            try w.print("<path d=\"M{d} {d}h36\" stroke=\"{s}\" stroke-width=\"1.4\"", .{ margin, y + 7, kind_lines[i].color });
            if (kind_lines[i].dash.len > 0) try w.print(" stroke-dasharray=\"{s}\"", .{kind_lines[i].dash});
            try w.print(" marker-end=\"url(#arrow{d})\"/>\n<text x=\"{d}\" y=\"{d}\">", .{ i, margin + 46, y + 11 });
            // The last line stands for every kind past the others.
            try escape(w, if (i == kind_lines.len - 1) "other" else if (label.len > 0) label else "(no words)");
            try w.writeAll("</text>\n");
            y += 20;
        };
        try w.writeAll("</g>\n");
    }
};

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

test "each starting source makes a numbered tree on layers of its own, and hiding one moves nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p: projects.Project = .{
        .title = "t",
        .sources = &.{ .{ .id = 1, .title = "Ash" }, .{ .id = 2, .title = "Birch & co" }, .{ .id = 3, .title = "Common" }, .{ .id = 4, .title = "Apart" }, .{ .id = 5, .title = "Else" } },
        .relations = &.{ .{ .from = 1, .to = 3, .label = "relies on" }, .{ .from = 2, .to = 3, .label = "Distinguishes" }, .{ .from = 4, .to = 5, .label = "relies on" } },
    };
    const drawn = (try svg(a, p, .{ .trees = &.{ 1, 2 } })).?;
    const has = struct {
        fn f(text: []const u8, part: []const u8) bool {
            return std.mem.indexOf(u8, text, part) != null;
        }
    }.f;
    try testing.expect(has(drawn, "inkscape:label=\"Boxes: 2 Birch &amp; co\">") and has(drawn, "inkscape:label=\"Boxes: shared\""));
    try testing.expect(has(drawn, tree_colors[0]) and has(drawn, tree_colors[1]) and !has(drawn, "Apart"));
    // Two kinds of relation: two lines, and a key that names them.
    try testing.expect(has(drawn, "stroke-dasharray=\"7 4\"") and has(drawn, ">Distinguishes</text>\n</g>"));
    const places_shown = try places(a, drawn);
    try testing.expectEqual(@as(usize, 3), places_shown.len);
    const one = (try svg(a, p, .{ .trees = &.{ 1, 2 }, .hidden = &.{2} })).?;
    try testing.expect(has(one, "Birch &amp; co\" style=\"display:none\">") and !has(one, "display=\"none\""));
    try testing.expectEqualDeep(places_shown, try places(a, one));
    const none = (try svg(a, p, .{ .trees = &.{ 1, 2 }, .hidden = &.{ 1, 2 } })).?;
    try testing.expect(has(none, "display=\"none\""));
    // A circle ends, and a tree that starts nowhere draws nothing.
    try testing.expect((try svg(a, p, .{ .trees = &.{99} })) == null);
}
