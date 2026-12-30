// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The value every style property has on an element (CSS 2.1 section 6; SVG 1.1 section 6.4): presentation
//! attributes rank below every style sheet rule, then rules by specificity and order, then the `style` attribute,
//! with `!important` above the normal ones. What nothing sets is inherited or takes its initial value.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tables = @import("tables.zig");
const css = @import("css.zig");
const dom = @import("dom.zig");
const calc = @import("value/calc.zig");

pub const count = tables.properties.len;

/// The position of a property in `tables.properties`.
pub fn index(name: []const u8) ?usize {
    return std.sort.binarySearch(tables.Property, &tables.properties, name, struct {
        fn order(wanted: []const u8, item: tables.Property) std.math.Order {
            return std.mem.order(u8, wanted, item.name);
        }
    }.order);
}

fn id(comptime name: []const u8) usize {
    @setEvalBranchQuota(20000);
    return comptime blk: {
        for (tables.properties, 0..) |p, i| if (std.mem.eql(u8, p.name, name)) break :blk i;
        @compileError("no property " ++ name);
    };
}

/// The geometry properties of SVG 2 chapter 7 and `d`, as CSS sets them.
pub const Geometry = struct {
    x: ?[]const u8 = null,
    y: ?[]const u8 = null,
    cx: ?[]const u8 = null,
    cy: ?[]const u8 = null,
    r: ?[]const u8 = null,
    rx: ?[]const u8 = null,
    ry: ?[]const u8 = null,
    width: ?[]const u8 = null,
    height: ?[]const u8 = null,
    d: ?[]const u8 = null,

    /// The property if CSS gives it, else the attribute of that name.
    pub fn of(self: *const Geometry, e: *const dom.Element, comptime name: []const u8) ?[]const u8 {
        return @field(self, name) orelse e.get(name);
    }
};

/// A `--name` property (CSS Custom Properties).
pub const Custom = struct {
    name: []const u8,
    value: []const u8,
    next: ?*const Custom,
};

fn lookup(custom: ?*const Custom, name: []const u8) ?[]const u8 {
    var at = custom;
    while (at) |c| : (at = c.next) if (std.mem.eql(u8, c.name, name)) return c.value;
    return null;
}

const max_substituted = 64 * 1024;

/// `value` with each `var(--name, fallback)` replaced; null when a name has neither value nor fallback, or the
/// references go too deep.
fn substitute(arena: Allocator, value: []const u8, custom: ?*const Custom, depth: u8) Allocator.Error!?[]const u8 {
    const start = std.ascii.findIgnoreCase(value, "var(") orelse return value;
    if (depth >= 8) return null;
    var open: usize = 1;
    var comma: ?usize = null;
    var at = start + 4;
    while (at < value.len) : (at += 1) switch (value[at]) {
        '(' => open += 1,
        ')' => {
            open -= 1;
            if (open == 0) break;
        },
        ',' => if (open == 1 and comma == null) {
            comma = at;
        },
        else => {},
    };
    if (open != 0) return null;
    const spaces = " \t\r\n";
    const name = std.mem.trim(u8, value[start + 4 .. comma orelse at], spaces);
    var found: ?[]const u8 = null;
    if (lookup(custom, name)) |v| found = try substitute(arena, v, custom, depth + 1);
    if (found == null) {
        const fallback = value[(comma orelse return null) + 1 .. at];
        found = (try substitute(arena, std.mem.trim(u8, fallback, spaces), custom, depth + 1)) orelse return null;
    }
    const rest = (try substitute(arena, value[at + 1 ..], custom, depth + 1)) orelse return null;
    if (start + found.?.len + rest.len > max_substituted) return null;
    return try std.mem.concat(arena, u8, &.{ value[0..start], found.?, rest });
}

/// The computed style of one element. Values are strings as CSS writes them, except `font_size`, which is in user
/// units because everything inside is measured against it. They borrow from the document and the cascade's arena.
pub const Style = struct {
    values: [count][]const u8,
    font_size: f64 = 16,
    /// What style sheets and `style` say about this element's shape; presentation attributes are not here.
    geometry: Geometry = .{},
    /// Custom properties, this element's before those it inherits.
    custom: ?*const Custom = null,

    pub fn get(self: *const Style, comptime name: []const u8) []const u8 {
        return self.values[comptime id(name)];
    }

    /// By a name known only at run time; null if it is not a property.
    pub fn getByName(self: *const Style, name: []const u8) ?[]const u8 {
        return self.values[index(name) orelse return null];
    }

    /// The style an element has when nothing says otherwise.
    pub fn initial() Style {
        var values: [count][]const u8 = undefined;
        for (tables.properties, &values) |p, *v| v.* = p.initial;
        // Initial values the index gives in words.
        values[id("color")] = "black";
        values[id("font-family")] = "serif";
        values[id("font")] = "";
        values[id("marker")] = "";
        values[id("overflow")] = "visible";
        values[id("alignment-baseline")] = "auto";
        return .{ .values = values };
    }
};

/// The style sheets of a document, ready to compute element styles from.
pub const Cascade = struct {
    arena: Allocator,
    sheet: css.Sheet = .{},

    /// Reads every `<style>` element. All memory, the styles' strings included, comes from `arena`.
    pub fn init(arena: Allocator, document: *dom.Document) Allocator.Error!Cascade {
        var self: Cascade = .{ .arena = arena };
        var walker = document.root.walk(arena);
        while (try walker.next()) |e| {
            if (e.tag() != .style) continue;
            const kind = e.get("type") orelse "text/css";
            if (kind.len > 0 and !std.ascii.eqlIgnoreCase(kind, "text/css")) continue;
            try self.sheet.add(arena, try e.textContent(arena));
        }
        return self;
    }

    const Winner = struct {
        value: []const u8 = "",
        /// Zero when nothing has set the property. Higher wins; equal ranks go to the later one.
        rank: u64 = 0,
    };

    fn offer(winners: *[count]Winner, i: usize, value: []const u8, rank: u64) void {
        if (rank >= winners[i].rank) winners[i] = .{ .value = value, .rank = rank };
    }

    fn declare(winners: *[count]Winner, name: []const u8, value: []const u8, rank: u64) void {
        if (std.mem.eql(u8, name, "marker")) {
            for ([_][]const u8{ "marker-start", "marker-mid", "marker-end" }) |part| offer(winners, index(part).?, value, rank);
        } else if (std.mem.eql(u8, name, "font")) {
            const f = parseFont(value) orelse return;
            offer(winners, id("font-style"), f.style, rank);
            offer(winners, id("font-variant"), f.variant, rank);
            offer(winners, id("font-weight"), f.weight, rank);
            offer(winners, id("font-size"), f.size, rank);
            offer(winners, id("line-height"), f.line_height, rank);
            offer(winners, id("font-family"), f.family, rank);
        } else if (index(name)) |i| offer(winners, i, value, rank);
    }

    const geometry_names = [_][]const u8{ "x", "y", "cx", "cy", "r", "rx", "ry", "width", "height", "d" };

    fn declareGeometry(shaped: *[geometry_names.len]Winner, name: []const u8, value: []const u8, rank: u64) void {
        inline for (geometry_names, 0..) |n, i| if (std.mem.eql(u8, name, n)) {
            // `auto` asks for what there would be without the property.
            if (!std.ascii.eqlIgnoreCase(value, "auto") and rank >= shaped[i].rank) shaped[i] = .{ .value = value, .rank = rank };
        };
    }

    fn sheetRank(rule: css.Rule, order: usize, d: css.Declaration) u64 {
        const base = @as(u64, rule.selector.specificity) << 24 | @min(order, 0xffffff);
        return base + 2 + (if (d.important) @as(u64, 1) << 61 else 0);
    }

    fn inlineRank(d: css.Declaration) u64 {
        return if (d.important) @as(u64, 1) << 62 else @as(u64, 1) << 60;
    }

    const Ranked = struct { name: []const u8, value: []const u8, rank: u64 };

    /// How many custom properties one element may set.
    const max_custom = 256;

    fn keepCustom(arena: Allocator, list: *std.ArrayList(Ranked), d: css.Declaration, rank: u64) Allocator.Error!void {
        for (list.items) |*item| if (std.mem.eql(u8, item.name, d.name)) {
            if (rank >= item.rank) item.* = .{ .name = d.name, .value = d.value, .rank = rank };
            return;
        };
        if (list.items.len < max_custom) try list.append(arena, .{ .name = d.name, .value = d.value, .rank = rank });
    }

    /// The style of `element`, given that of its parent (null for the root).
    pub fn compute(self: *const Cascade, element: *const dom.Element, parent: ?*const Style) Allocator.Error!Style {
        var winners: [count]Winner = @splat(.{});
        var shaped: [geometry_names.len]Winner = @splat(.{});
        const inline_style: []const css.Declaration = if (element.get("style")) |text| try css.declarations(self.arena, text) else &.{};

        // Custom properties first, since any other value may name them.
        var mine: std.ArrayList(Ranked) = .empty;
        for (self.sheet.rules.items, 0..) |rule, order| {
            if (!rule.selector.matches(element)) continue;
            for (rule.declarations) |d| if (std.mem.startsWith(u8, d.name, "--")) try keepCustom(self.arena, &mine, d, sheetRank(rule, order, d));
        }
        for (inline_style) |d| if (std.mem.startsWith(u8, d.name, "--")) try keepCustom(self.arena, &mine, d, inlineRank(d));
        var custom: ?*const Custom = if (parent) |p| p.custom else null;
        for (mine.items) |m| {
            const c = try self.arena.create(Custom);
            c.* = .{ .name = m.name, .value = m.value, .next = custom };
            custom = c;
        }

        // Presentation attributes: rank 1.
        for (element.attributes.items) |a| {
            const i = index(a.name) orelse continue;
            const value = std.mem.trim(u8, a.value, " \t\r\n");
            // These names are geometry on some elements, not style.
            if (value.len == 0 or !isPresentation(element.tag(), a.name)) continue;
            offer(&winners, i, (try substitute(self.arena, value, custom, 0)) orelse continue, 1);
        }
        // Sheet rules: above, by specificity then order.
        for (self.sheet.rules.items, 0..) |rule, order| {
            if (!rule.selector.matches(element)) continue;
            for (rule.declarations) |d| {
                const value = (try substitute(self.arena, d.value, custom, 0)) orelse continue;
                const rank = sheetRank(rule, order, d);
                declare(&winners, d.name, value, rank);
                declareGeometry(&shaped, d.name, value, rank);
            }
        }
        for (inline_style) |d| {
            const value = (try substitute(self.arena, d.value, custom, 0)) orelse continue;
            declare(&winners, d.name, value, inlineRank(d));
            declareGeometry(&shaped, d.name, value, inlineRank(d));
        }

        const start = Style.initial();
        const from = parent orelse &start;
        var out: Style = .{ .values = start.values, .font_size = from.font_size, .custom = custom };
        inline for (geometry_names, shaped) |name, winner| {
            if (winner.rank > 0) @field(out.geometry, name) = winner.value;
        }
        for (tables.properties, 0..) |property, i| {
            var value = winners[i].value;
            const set = winners[i].rank > 0;
            const inherit = std.ascii.eqlIgnoreCase(value, "inherit") or (property.inherited and (!set or std.ascii.eqlIgnoreCase(value, "unset")));
            if (inherit) {
                value = from.values[i];
            } else if (!set or std.ascii.eqlIgnoreCase(value, "initial") or std.ascii.eqlIgnoreCase(value, "unset")) value = start.values[i];
            out.values[i] = value;
        }
        const size = winners[id("font-size")];
        if (size.rank > 0) out.font_size = fontSize(size.value, from.font_size);
        return out;
    }

    /// `x`, `y`, `r` and the like are properties in SVG 2, but as attributes they belong to particular elements and
    /// are read as geometry there; `transform` likewise.
    fn isPresentation(tag: ?tables.Tag, name: []const u8) bool {
        const geometry = [_][]const u8{ "x", "y", "cx", "cy", "r", "rx", "ry", "width", "height", "d", "transform" };
        for (geometry) |g| if (std.mem.eql(u8, g, name)) return false;
        // `overflow` and `color` and the rest are presentation attributes on any SVG element.
        return tag != null;
    }
};

/// The computed font size in user units (CSS Fonts, section 3.5 for the keywords).
fn fontSize(value: []const u8, parent: f64) f64 {
    const keywords = [_]struct { []const u8, f64 }{
        .{ "xx-small", 9 }, .{ "x-small", 10 }, .{ "small", 13 },    .{ "medium", 16 },
        .{ "large", 18 },   .{ "x-large", 24 }, .{ "xx-large", 32 }, .{ "xxx-large", 48 },
    };
    for (keywords) |k| if (std.ascii.eqlIgnoreCase(value, k[0])) return k[1];
    if (std.ascii.eqlIgnoreCase(value, "larger")) return parent * 1.2;
    if (std.ascii.eqlIgnoreCase(value, "smaller")) return parent / 1.2;
    const size = calc.resolve(value, .{ .font_size = parent, .percent_of = parent }) orelse return parent;
    return if (size >= 0) size else parent;
}

const Font = struct { style: []const u8, variant: []const u8, weight: []const u8, size: []const u8, line_height: []const u8, family: []const u8 };

/// The `font` shorthand: optional style, variant and weight, then size, optional `/line-height`, and family.
fn parseFont(value: []const u8) ?Font {
    var f: Font = .{ .style = "normal", .variant = "normal", .weight = "normal", .size = "medium", .line_height = "normal", .family = "serif" };
    var at: usize = 0;
    const spaces = " \t\r\n";
    while (true) {
        while (at < value.len and std.mem.indexOfScalar(u8, spaces, value[at]) != null) at += 1;
        const start = at;
        while (at < value.len and std.mem.indexOfScalar(u8, spaces, value[at]) == null) at += 1;
        var word = value[start..at];
        if (word.len == 0) return null;
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(word, "normal")) continue;
        if (eq(word, "italic") or eq(word, "oblique")) {
            f.style = word;
        } else if (eq(word, "small-caps")) {
            f.variant = word;
        } else if (eq(word, "bold") or eq(word, "bolder") or eq(word, "lighter") or (word.len == 3 and std.mem.endsWith(u8, word, "00"))) {
            f.weight = word;
        } else {
            if (std.mem.indexOfScalar(u8, word, '/')) |slash| {
                f.line_height = word[slash + 1 ..];
                word = word[0..slash];
            }
            f.size = word;
            f.family = std.mem.trim(u8, value[at..], spaces);
            return if (f.family.len == 0) null else f;
        }
    }
}

const testing = std.testing;

test "attribute, sheet, style attribute and inheritance in their order" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const doc = try dom.Document.parse(testing.allocator,
        \\<svg xmlns="http://www.w3.org/2000/svg" font-size="10">
        \\  <style>rect { fill: green; stroke: blue } .hot { fill: red } #one { stroke: black !important }</style>
        \\  <g fill="yellow" opacity="0.5" style="font-size: 2em">
        \\    <rect id="one" class="hot" fill="purple" style="stroke: white; stroke-width: 3; marker: url(#m)"/>
        \\    <path stroke="inherit" style="font: italic bold 50% Gentium, serif"/>
        \\  </g>
        \\</svg>
    , .{}, null);
    defer doc.destroy();
    const cascade = try Cascade.init(a, doc);
    const root = try cascade.compute(doc.root, null);
    const g_element = doc.root.childNamed("g").?;
    const g = try cascade.compute(g_element, &root);
    const rect = try cascade.compute(g_element.childNamed("rect").?, &g);
    const path = try cascade.compute(g_element.childNamed("path").?, &g);
    try testing.expectEqualStrings("red", rect.get("fill"));
    try testing.expectEqualStrings("black", rect.get("stroke"));
    try testing.expectEqualStrings("3", rect.get("stroke-width"));
    try testing.expectEqualStrings("url(#m)", rect.get("marker-mid"));
    // Opacity is not inherited; fill is.
    try testing.expectEqualStrings("1", rect.get("opacity"));
    try testing.expectEqualStrings("yellow", path.get("fill"));
    try testing.expectEqualStrings("none", path.get("stroke"));
    try testing.expectEqual(@as(f64, 20), g.font_size);
    try testing.expectEqual(@as(f64, 20), rect.font_size);
    try testing.expectEqual(@as(f64, 10), path.font_size);
    try testing.expectEqualStrings("italic", path.get("font-style"));
    try testing.expectEqualStrings("Gentium, serif", path.get("font-family"));
}
