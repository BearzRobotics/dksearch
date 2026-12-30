// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Laying out `<text>` (SVG 1.1 chapter 10; SVG 2 chapter 11): the characters of the element and what is in it,
//! where each goes, and the outlines to paint.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../dom.zig");
const Element = dom.Element;
const style_ = @import("../style.zig");
const Style = style_.Style;
const geometry = @import("../geometry.zig");
const Viewport = geometry.Viewport;
const path = @import("../value/path.zig");
const Outline = path.Outline;
const Point = path.Point;
const Box = path.Box;
const Matrix = path.Matrix;
const scan = @import("../value/scan.zig");
const Font = @import("../text/font.zig").Font;
const FontSet = @import("../text/fontset.zig").FontSet;
const bidi = @import("../text/bidi.zig");
const indic = @import("../text/indic.zig");
const SvgFont = @import("../text/svgfont.zig").SvgFont;
const wrap = @import("wrap.zig");
const basic_shape = @import("basic_shape.zig");

/// The glyphs of one element, to be painted with its style.
pub const Span = struct {
    element: *Element,
    style: *const Style,
    outline: Outline,
};

pub const Layout = struct {
    spans: []Span,
    /// The character cells, which is what `objectBoundingBox` means for text.
    box: Box,

    pub fn deinit(self: *Layout) void {
        for (self.spans) |*s| s.outline.deinit();
    }
};

/// Computes a child's style from its parent's.
pub const Styler = struct {
    context: *anyopaque,
    compute: *const fn (context: *anyopaque, element: *const Element, parent: *const Style) Allocator.Error!*const Style,
    /// The element a `#name` reference means.
    find: *const fn (context: *anyopaque, from: *const Element, href: []const u8) Allocator.Error!?*Element,
    /// The document's own font of this family name, if it defines one.
    svg_font: *const fn (context: *anyopaque, family: []const u8) Allocator.Error!?*const SvgFont,
    /// Adds the fonts a style sheet's `@font-face` gives this family, best first.
    web_fonts: *const fn (context: *anyopaque, family: []const u8, weight: u16, italic: bool, out: *std.ArrayList(*const Font)) Allocator.Error!void,
};

/// An installed font or one the document defines, seen the same way.
const Face = union(enum) {
    file: *const Font,
    svg: *const SvgFont,

    fn glyph(self: Face, c: u21) u16 {
        return switch (self) {
            inline else => |f| f.glyph(c),
        };
    }
    fn advance(self: Face, g: u16) f64 {
        return switch (self) {
            inline else => |f| f.advance(g),
        };
    }
    fn kerning(self: Face, a: u16, b: u16) f64 {
        return switch (self) {
            inline else => |f| f.kerning(a, b),
        };
    }
    fn outline(self: Face, gpa: Allocator, g: u16, m: Matrix, out: *Outline) Allocator.Error!void {
        return switch (self) {
            inline else => |f| f.outline(gpa, g, m, out),
        };
    }
    fn unitsPerEm(self: Face) f64 {
        return switch (self) {
            inline else => |f| f.units_per_em,
        };
    }
    fn ascender(self: Face) f64 {
        return switch (self) {
            inline else => |f| f.ascender,
        };
    }
    fn descender(self: Face) f64 {
        return switch (self) {
            inline else => |f| f.descender,
        };
    }
    fn xHeight(self: Face) f64 {
        return switch (self) {
            inline else => |f| f.x_height,
        };
    }
    fn isMark(self: Face, g: u16) bool {
        return switch (self) {
            .file => |f| f.isMark(g),
            .svg => false,
        };
    }
    fn markPosition(self: Face, base: u16, mark: u16, onto_mark: bool) ?Font.Position {
        return switch (self) {
            .file => |f| f.markPosition(base, mark, onto_mark),
            .svg => null,
        };
    }
};

/// The faces in play: numbers below `document_face` are the font set's.
const Faces = struct {
    set: ?*FontSet,
    own: std.ArrayList(*const SvgFont) = .empty,
    web: std.ArrayList(*const Font) = .empty,

    const document_face: u32 = 1 << 31;
    const web_face: u32 = 1 << 30;

    fn get(self: *const Faces, id: u32) Allocator.Error!?Face {
        if (id >= document_face) return .{ .svg = self.own.items[id - document_face] };
        if (id >= web_face) return .{ .file = self.web.items[id - web_face] };
        const set = self.set orelse return null;
        return .{ .file = (try set.load(id)) orelse return null };
    }
};

/// How many characters one `<text>` lays out; the rest are left.
const max_characters = 100_000;

const Char = struct {
    c: u21,
    span: u32,
    x: ?f64 = null,
    y: ?f64 = null,
    dx: f64 = 0,
    dy: f64 = 0,
    rotate: f64 = 0,
    preserve: bool,
    /// The `<textPath>` this is on.
    on_path: ?*Element = null,
};

const SpanInfo = struct { element: *Element, style: *const Style, shift: f64 };

/// A `textLength` over a run of characters.
const Fit = struct { start: usize, end: usize, length: f64, glyphs: bool };

const Collector = struct {
    arena: Allocator,
    styler: Styler,
    view: Viewport,
    chars: std.ArrayList(Char) = .empty,
    spans: std.ArrayList(SpanInfo) = .empty,
    fits: std.ArrayList(Fit) = .empty,
    /// The text goes into lines: positions of characters are not used and line ends may be kept.
    wrapping: bool = false,

    fn lengths(self: *Collector, e: *const Element, name: []const u8, axis: Viewport.Axis, font_size: f64) Allocator.Error![]const f64 {
        var out: std.ArrayList(f64) = .empty;
        var view = self.view;
        view.font_size = font_size;
        var it = std.mem.tokenizeAny(u8, e.get(name) orelse "", ", \t\r\n");
        while (it.next()) |t| {
            if (out.items.len == max_characters) break;
            try out.append(self.arena, view.resolve(t, axis) orelse break);
        }
        return out.items;
    }

    fn element(self: *Collector, e: *Element, style: *const Style, preserve_in: bool, on_path: ?*Element, shift_in: f64, depth: u8) Allocator.Error!void {
        if (depth > 32) return;
        var preserve = preserve_in;
        if (e.get("xml:space")) |s| preserve = std.mem.eql(u8, s, "preserve");
        const ws = style.get("white-space");
        if (std.mem.startsWith(u8, ws, "pre") or std.mem.eql(u8, ws, "break-spaces")) preserve = true;
        const shift = shift_in + baselineShift(style, self.view);
        const span: u32 = @intCast(self.spans.items.len);
        try self.spans.append(self.arena, .{ .element = e, .style = style, .shift = shift });
        const start = self.chars.items.len;

        if (e.tag() == .tref) {
            if (e.href()) |h| if (try self.styler.find(self.styler.context, e, h)) |target| {
                const content = try target.textContent(self.arena);
                try self.add(content, span, preserve, on_path);
            };
        } else for (e.children.items) |node| {
            switch (node) {
                .text => |t| try self.add(t, span, preserve, on_path),
                .cdata => |t| try self.add(t, span, preserve, on_path),
                .element => |child| {
                    const tag = child.tag();
                    const flowed = isFlow(child);
                    const paragraph = flowed and isParagraph(child);
                    if (!paragraph and !(flowed and std.mem.eql(u8, child.local(), "flowSpan")) and
                        (tag == null or (tag != .tspan and tag != .textPath and tag != .a and tag != .tref))) continue;
                    const s = try self.styler.compute(self.styler.context, child, style);
                    if (std.mem.eql(u8, s.get("display"), "none")) continue;
                    try self.element(child, s, preserve, if (tag == .textPath) child else on_path, shift, depth + 1);
                    if (paragraph and self.chars.items.len < max_characters) try self.chars.append(self.arena, .{ .c = '\n', .span = span, .preserve = preserve, .on_path = on_path });
                },
                else => {},
            }
        }

        // Positions given here are for the characters not already placed by something inside.
        const count = self.chars.items.len - start;
        const x = try self.lengths(e, "x", .x, style.font_size);
        const y = try self.lengths(e, "y", .y, style.font_size);
        const dx = try self.lengths(e, "dx", .x, style.font_size);
        const dy = try self.lengths(e, "dy", .y, style.font_size);
        for (self.chars.items[start..], 0..) |*c, i| {
            if (i < x.len and c.x == null) c.x = x[i];
            if (i < y.len and c.y == null) c.y = y[i];
            if (i < dx.len and c.dx == 0) c.dx = dx[i];
            if (i < dy.len and c.dy == 0) c.dy = dy[i];
        }
        if (e.get("rotate")) |list| {
            var n: scan.Numbers = .init(list);
            var last: f64 = 0;
            for (self.chars.items[start..]) |*c| {
                if (n.next()) |v| last = v;
                if (c.rotate == 0) c.rotate = last * std.math.pi / 180.0;
            }
        }
        if (self.view.resolve(e.get("textLength"), .x)) |length| if (length >= 0 and count > 0) {
            try self.fits.append(self.arena, .{
                .start = start,
                .end = self.chars.items.len,
                .length = length,
                .glyphs = if (e.get("lengthAdjust")) |m| std.mem.eql(u8, m, "spacingAndGlyphs") else false,
            });
        };
    }

    /// Adds text with white space handled: newlines and tabs become spaces and runs of space become one, unless
    /// preserved (SVG 1.1 section 10.15).
    fn add(self: *Collector, text: []const u8, span: u32, preserve: bool, on_path: ?*Element) Allocator.Error!void {
        const ws = self.spans.items[span].style.get("white-space");
        const keep_lines = self.wrapping and (std.mem.startsWith(u8, ws, "pre") or std.mem.eql(u8, ws, "break-spaces"));
        var view = std.unicode.Utf8View.init(text) catch return;
        var it = view.iterator();
        while (it.nextCodepoint()) |raw| {
            if (self.chars.items.len >= max_characters) return;
            var c = raw;
            if (c == '\n' and keep_lines) {
                // A line end stays.
            } else if (c == '\n' or c == '\t' or c == '\r') c = ' ';
            if (c == ' ' and !preserve) {
                const items = self.chars.items;
                if (items.len == 0 or items[items.len - 1].c == '\n' or (items[items.len - 1].c == ' ' and !items[items.len - 1].preserve)) continue;
            }
            try self.chars.append(self.arena, .{ .c = c, .span = span, .preserve = preserve, .on_path = on_path });
        }
    }
};

/// An element of Inkscape's `<flowRoot>`, which SVG itself does not define.
pub fn isFlow(e: *const Element) bool {
    return std.mem.startsWith(u8, e.local(), "flow") and (e.uri.len == 0 or std.mem.eql(u8, e.uri, dom.ns.svg));
}

fn isParagraph(e: *const Element) bool {
    const name = e.local();
    return std.mem.eql(u8, name, "flowPara") or std.mem.eql(u8, name, "flowDiv") or std.mem.eql(u8, name, "flowLine");
}

/// How many shapes one text flows into or around.
const max_shapes = 16;

/// The outlines an element of a region stands for.
fn contoursOf(arena: Allocator, styler: Styler, target: *Element, view: Viewport, list: *std.ArrayList(wrap.Contour)) Allocator.Error!void {
    var shape_element = target;
    var matrix = geometry.elementTransform(target, "transform");
    if (target.tag() == .use) {
        shape_element = (try styler.find(styler.context, target, target.href() orelse return)) orelse return;
        const at = Matrix.translate(view.attr(target, "x", .x, 0), view.attr(target, "y", .y, 0));
        matrix = matrix.mul(at).mul(geometry.elementTransform(shape_element, "transform"));
    }
    var outline = (try geometry.shape(arena, shape_element, &.{}, view)) orelse return;
    outline.transformBy(matrix);
    try wrap.flatten(arena, outline, list);
}

/// What `shape-inside` or `shape-subtract` names: references to shapes, and basic shapes laid in the viewport.
fn contoursNamed(arena: Allocator, styler: Styler, from: *const Element, value: []const u8, view: Viewport, list: *std.ArrayList(wrap.Contour)) Allocator.Error!void {
    var at: usize = 0;
    var shapes: usize = 0;
    while (std.mem.indexOfScalarPos(u8, value, at, '(')) |open| : (shapes += 1) {
        const close = std.mem.indexOfScalarPos(u8, value, open, ')') orelse return;
        if (shapes == max_shapes) return;
        var start = open;
        while (start > at and (std.ascii.isAlphabetic(value[start - 1]) or value[start - 1] == '-')) start -= 1;
        if (std.ascii.eqlIgnoreCase(value[start..open], "url")) {
            const href = std.mem.trim(u8, value[open + 1 .. close], " \t\r\n\"'");
            if (try styler.find(styler.context, from, href)) |target| try contoursOf(arena, styler, target, view, list);
        } else {
            var outline: Outline = .init(arena);
            const box: Box = .{ .x0 = 0, .y0 = 0, .x1 = view.width, .y1 = view.height };
            _ = try basic_shape.outline(arena, value[start .. close + 1], box, view, &outline);
            try wrap.flatten(arena, outline, list);
        }
        at = close + 1;
    }
}

/// Where the lines of `text` go, if it wraps.
fn regionOf(arena: Allocator, styler: Styler, text: *Element, style: *const Style, view: Viewport) Allocator.Error!?wrap.Region {
    var region: wrap.Region = .{};
    var inside: std.ArrayList(wrap.Contour) = .empty;
    var outside: std.ArrayList(wrap.Contour) = .empty;
    var at = view;
    at.font_size = style.font_size;
    if (isFlow(text)) {
        var children = text.childElements();
        while (children.next()) |child| {
            const list = if (std.mem.eql(u8, child.local(), "flowRegion")) &inside else if (std.mem.eql(u8, child.local(), "flowRegionExclude")) &outside else continue;
            var shapes = child.childElements();
            while (shapes.next()) |s| if (inside.items.len + outside.items.len < max_shapes) try contoursOf(arena, styler, s, view, list);
        }
        region.shaped = true;
    } else if (!std.mem.eql(u8, style.get("shape-inside"), "none")) {
        try contoursNamed(arena, styler, text, style.get("shape-inside"), view, &inside);
        // A shape that cannot be had leaves the text as it is written.
        if (inside.items.len == 0) return null;
        const subtract = style.get("shape-subtract");
        if (!std.mem.eql(u8, subtract, "none")) try contoursNamed(arena, styler, text, subtract, view, &outside);
        region.shaped = true;
    } else {
        const size = at.resolve(style.get("inline-size"), .x) orelse return null;
        if (!(size > 0)) return null;
        region.inline_size = size;
        var x = std.mem.tokenizeAny(u8, text.get("x") orelse "", ", \t\r\n");
        var y = std.mem.tokenizeAny(u8, text.get("y") orelse "", ", \t\r\n");
        region.origin = .{ .x = at.resolve(x.next(), .x) orelse 0, .y = at.resolve(y.next(), .y) orelse 0 };
    }
    region.inside = inside.items;
    region.outside = outside.items;
    region.padding = @max(0, at.resolve(style.get("shape-padding"), .other) orelse 0);
    region.margin = @max(0, at.resolve(style.get("shape-margin"), .other) orelse 0);
    return region;
}

fn alignOf(style: *const Style) wrap.Align {
    const a = style.get("text-align");
    const eq = std.mem.eql;
    const rtl = eq(u8, style.get("direction"), "rtl");
    if (eq(u8, a, "center")) return .middle;
    if (eq(u8, a, "justify")) return .justify;
    if (eq(u8, a, "end") or eq(u8, a, if (rtl) "left" else "right")) return .end;
    // `text-align` says nothing further: `text-anchor` does.
    const anchor = style.get("text-anchor");
    if (eq(u8, anchor, "middle")) return .middle;
    if (eq(u8, anchor, "end")) return .end;
    return .start;
}

/// What Inkscape keeps about a flowed text in `inkscape:layoutOptions`, for what CSS had no words for then.
fn inkscapeOption(text: *const Element, name: []const u8) ?[]const u8 {
    if (!isFlow(text)) return null;
    var parts = std.mem.splitScalar(u8, text.get("inkscape:layoutOptions") orelse return null, ';');
    while (parts.next()) |part| if (std.mem.startsWith(u8, part, name)) return std.mem.trim(u8, part[name.len..], " ");
    return null;
}

fn indentOf(style: *const Style, view: Viewport, region: wrap.Region) f64 {
    var at = view;
    at.font_size = style.font_size;
    // A percentage is of the line's room.
    if (!region.shaped) at.width = region.inline_size;
    return at.resolve(style.get("text-indent"), .x) orelse 0;
}

/// The height of a line of text in this style and face, parted above and below its baseline.
fn lineHeight(style: *const Style, font: Face, view: Viewport) struct { above: f64, below: f64 } {
    const scale = style.font_size / font.unitsPerEm();
    const up = font.ascender() * scale;
    const down = -font.descender() * scale;
    const value = style.get("line-height");
    var height = up + down;
    if (scan.number(value)) |factor| {
        height = factor * style.font_size;
    } else if (!std.mem.eql(u8, value, "normal")) {
        var at = view;
        at.font_size = style.font_size;
        at.width = style.font_size;
        at.height = style.font_size;
        height = at.resolve(value, .x) orelse height;
    }
    const half = (@max(0, height) - up - down) / 2;
    return .{ .above = up + half, .below = down + half };
}

fn isVertical(style: *const Style) bool {
    const mode = style.get("writing-mode");
    return std.mem.startsWith(u8, mode, "tb") or std.mem.startsWith(u8, mode, "vertical") or std.mem.startsWith(u8, mode, "sideways");
}

/// Whether a character of vertical text is upright rather than on its side (UAX #50, by the large blocks).
fn standsUpright(style: *const Style, c: u21) bool {
    if (std.mem.startsWith(u8, style.get("writing-mode"), "sideways")) return false;
    const orientation = style.get("text-orientation");
    const older = style.get("glyph-orientation-vertical");
    if (std.mem.eql(u8, orientation, "upright") or std.mem.eql(u8, older, "0") or std.mem.eql(u8, older, "0deg")) return true;
    if (std.mem.startsWith(u8, orientation, "sideways") or std.mem.startsWith(u8, older, "90")) return false;
    return (c >= 0x1100 and c <= 0x11ff) or (c >= 0x2e80 and c <= 0xa4cf) or (c >= 0xac00 and c <= 0xd7ff) or
        (c >= 0xf900 and c <= 0xfaff) or (c >= 0xfe10 and c <= 0xfe6f) or (c >= 0xff00 and c <= 0xff60) or
        (c >= 0x1f300 and c <= 0x1faff) or (c >= 0x20000 and c <= 0x3fffd);
}

fn baselineShift(style: *const Style, view: Viewport) f64 {
    const v = style.get("baseline-shift");
    if (std.mem.eql(u8, v, "baseline")) return 0;
    if (std.mem.eql(u8, v, "sub")) return style.font_size * 0.2;
    if (std.mem.eql(u8, v, "super")) return -style.font_size * 0.4;
    var at = view;
    at.font_size = style.font_size;
    at.width = style.font_size;
    at.height = style.font_size;
    // Upward is positive.
    return -(at.resolve(v, .x) orelse 0);
}

/// How far down from the alphabetic baseline the named one is.
fn baselineOffset(style: *const Style, font: Face) f64 {
    var name = style.get("alignment-baseline");
    if (std.mem.eql(u8, name, "auto") or std.mem.eql(u8, name, "baseline")) name = style.get("dominant-baseline");
    const scale = style.font_size / font.unitsPerEm();
    const eq = std.mem.eql;
    if (eq(u8, name, "middle")) return font.xHeight() / 2 * scale;
    if (eq(u8, name, "central")) return (font.ascender() + font.descender()) / 2 * scale;
    if (eq(u8, name, "hanging")) return font.ascender() * 0.8 * scale;
    if (eq(u8, name, "mathematical")) return font.ascender() * 0.5 * scale;
    if (eq(u8, name, "text-before-edge") or eq(u8, name, "text-top") or eq(u8, name, "before-edge")) return font.ascender() * scale;
    if (eq(u8, name, "text-after-edge") or eq(u8, name, "text-bottom") or eq(u8, name, "after-edge") or eq(u8, name, "ideographic")) return font.descender() * scale;
    return 0;
}

/// `font-kerning` is not among SVG's properties, so it is read as written.
fn kerningOf(e: *const Element) []const u8 {
    return e.get("font-kerning") orelse "auto";
}

fn weightOf(text: []const u8) u16 {
    if (std.mem.eql(u8, text, "bold") or std.mem.eql(u8, text, "bolder")) return 700;
    if (std.mem.eql(u8, text, "lighter")) return 300;
    return std.fmt.parseInt(u16, text, 10) catch 400;
}

/// A glyph, or a base with its marks, placed as one thing.
const Unit = struct {
    face: u32,
    glyph: u16,
    /// The characters it stands for.
    start: u32,
    len: u32 = 1,
    advance: f64 = 0,
    at: Point = .{ .x = 0, .y = 0 },
    angle: f64 = 0,
    stretch: f64 = 1,
    /// A mark, drawn at this offset from the unit before it.
    mark: ?Point = null,
    level: u8 = 0,
    hidden: bool = false,
    /// A later glyph of a shaped syllable: positions given to its characters are spent already.
    continued: bool = false,
    /// In vertical text, a glyph that stands upright: the width it has across the column. Its advance is downward.
    upright: ?f64 = null,
};

/// Sets a mark on what it belongs to: the mark before it, or the base under all of them.
fn attachMark(unit: *Unit, before_it: []const Unit, font: Face, scale: f64) void {
    var b = before_it.len - 1;
    const before = before_it[b];
    var offset: ?Font.Position = null;
    if (before.mark) |m| {
        if (before.face == unit.face) if (font.markPosition(before.glyph, unit.glyph, true)) |p| {
            offset = .{ .x = p.x * scale + m.x, .y = p.y * scale - m.y };
        };
    }
    while (b > 0 and before_it[b].mark != null) b -= 1;
    const base = before_it[b];
    if (offset == null and base.face == unit.face) if (font.markPosition(base.glyph, unit.glyph, false)) |p| {
        offset = .{ .x = p.x * scale, .y = p.y * scale };
    };
    // Without anchors: centred over the base for a mark drawn about its own origin.
    unit.mark = if (offset) |o| .{ .x = o.x, .y = -o.y } else .{ .x = if (unit.advance == 0) base.advance else (base.advance - unit.advance) / 2, .y = 0 };
    unit.advance = 0;
    unit.level = base.level;
}

pub fn layout(arena: Allocator, gpa: Allocator, set: ?*FontSet, styler: Styler, text: *Element, style: *const Style, view: Viewport) Allocator.Error!Layout {
    const vertical = isVertical(style);
    // Vertical text is not wrapped: it is drawn where it is written.
    const region = if (vertical) null else try regionOf(arena, styler, text, style, view);
    var col: Collector = .{ .arena = arena, .styler = styler, .view = view, .wrapping = region != null };
    try col.element(text, style, false, null, 0, 0);
    if (region != null) for (col.chars.items) |*c| {
        c.x = null;
        c.y = null;
        c.dx = 0;
        c.dy = 0;
        c.on_path = null;
    };
    // The space at the very end goes, unless it was asked to stay.
    while (col.chars.items.len > 0) {
        const last = col.chars.items[col.chars.items.len - 1];
        if (last.c != ' ' or last.preserve) break;
        _ = col.chars.pop();
    }
    const chars = col.chars.items;
    const empty: Layout = .{ .spans = &.{}, .box = .none };
    if (chars.len == 0) return empty;
    var fonts: Faces = .{ .set = set };

    // The faces each span asks for.
    const faces = try arena.alloc(std.ArrayList(u32), col.spans.items.len);
    for (col.spans.items, faces) |span, *list| {
        list.* = .empty;
        const s = span.style;
        const slant = s.get("font-style");
        // What the document brings comes before installed fonts, name by name.
        const weight = weightOf(s.get("font-weight"));
        const italic = std.mem.eql(u8, slant, "italic") or std.mem.eql(u8, slant, "oblique");
        var names = std.mem.splitScalar(u8, s.get("font-family"), ',');
        while (names.next()) |raw| {
            const name = std.mem.trim(u8, raw, " \t\r\n\"'");
            if (name.len == 0) continue;
            if (try styler.svg_font(styler.context, name)) |found| {
                try list.append(arena, Faces.document_face + @as(u32, @intCast(fonts.own.items.len)));
                try fonts.own.append(arena, found);
                continue;
            }
            var web: std.ArrayList(*const Font) = .empty;
            try styler.web_fonts(styler.context, name, weight, italic, &web);
            for (web.items) |font| {
                try list.append(arena, Faces.web_face + @as(u32, @intCast(fonts.web.items.len)));
                try fonts.web.append(arena, font);
            }
            if (web.items.len == 0) if (set) |f| try f.matchName(arena, name, weight, italic, list);
        }
        if (set) |f| try f.lastResort(arena, weight, italic, list);
        if (list.items.len == 0) return empty;
    }

    const codepoints = try arena.alloc(u21, chars.len);
    for (codepoints, chars) |*o, c| o.* = c.c;
    const levels = try arena.alloc(u8, chars.len);
    const rtl = std.mem.eql(u8, style.get("direction"), "rtl");
    bidi.levels(codepoints, rtl, levels);

    // Characters to glyphs.
    var units: std.ArrayList(Unit) = .empty;
    const glyphs = try arena.alloc(u16, chars.len);
    const face_of = try arena.alloc(u32, chars.len);
    for (chars, 0..) |c, i| {
        const list = faces[c.span].items;
        var face = list[0];
        var glyph: u16 = 0;
        const wanted = if (c.c == '\n') ' ' else if (levels[i] & 1 == 1) bidi.mirrored(c.c) else c.c;
        // A mark stays in its base's face when that face has it.
        if (bidi.class(wanted) == .mark and i > 0) {
            if (try fonts.get(face_of[i - 1])) |f| {
                glyph = f.glyph(wanted);
                face = face_of[i - 1];
            }
        }
        if (glyph == 0) for (list) |candidate| {
            const f = (try fonts.get(candidate)) orelse continue;
            glyph = f.glyph(wanted);
            face = candidate;
            if (glyph != 0) break;
        };
        if (glyph == 0) if (set) |s| if (try s.fallback(wanted)) |other| {
            face = other;
            glyph = (try s.load(other)).?.glyph(wanted);
        };
        face_of[i] = face;
        if (try fonts.get(face)) |f| if (bidi.form(codepoints, i)) |feature| {
            glyph = switch (f) {
                .file => |font| font.substitute(feature, glyph) orelse glyph,
                .svg => |font| font.formed(wanted, feature) orelse glyph,
            };
        };
        glyphs[i] = glyph;
    }

    var i: usize = 0;
    while (i < chars.len) {
        const font = (try fonts.get(face_of[i])) orelse {
            i += 1;
            continue;
        };
        const c = chars[i];
        const s = col.spans.items[c.span].style;
        const scale = s.font_size / font.unitsPerEm();
        // A run of an Indic script is shaped whole: its glyphs are not its characters one for one.
        if (indic.scriptOf(c.c)) |script| if (!vertical and font == .file) {
            var end = i + 1;
            while (end < chars.len and indic.inRun(script, chars[end].c) and face_of[end] == face_of[i] and chars[end].span == c.span and chars[end].x == null and chars[end].y == null and chars[end].dx == 0 and chars[end].dy == 0) end += 1;
            var shaped = try indic.shape(gpa, font.file, script, codepoints[i..end]);
            defer shaped.deinit(gpa);
            var cluster: ?u32 = null;
            for (shaped.items, 0..) |g, k| {
                var unit: Unit = .{ .face = face_of[i], .glyph = g.id, .start = @intCast(i + g.cluster), .level = levels[i], .continued = cluster == g.cluster };
                cluster = g.cluster;
                // The last glyph stands for the characters up to the end of the run, for line breaking.
                if (k + 1 == shaped.items.len) unit.len = @intCast(end - unit.start);
                unit.advance = font.advance(g.id) * scale;
                // Unlike a Latin mark, one of these with a width of its own keeps it.
                if (font.isMark(g.id) and unit.advance == 0 and units.items.len > 0) {
                    attachMark(&unit, units.items, font, scale);
                } else {
                    if (units.items.len > 0) {
                        const prev = &units.items[units.items.len - 1];
                        if (prev.mark == null and prev.face == unit.face) prev.advance += font.kerning(prev.glyph, unit.glyph) * scale;
                    }
                    if (!unit.continued) unit.advance += view.resolve(s.get("letter-spacing"), .x) orelse 0;
                }
                try units.append(arena, unit);
            }
            i = end;
            continue;
        };
        var unit: Unit = .{ .face = face_of[i], .glyph = glyphs[i], .start = @intCast(i), .level = levels[i] };
        // Ligatures, among characters that share a span and need no placing of their own.
        var end = i + 1;
        while (end < chars.len and end < i + 8 and chars[end].c != '\n' and c.c != '\n' and face_of[end] == face_of[i] and chars[end].span == c.span and chars[end].x == null and chars[end].y == null and chars[end].dx == 0 and chars[end].dy == 0) end += 1;
        const spaced = !std.mem.eql(u8, s.get("letter-spacing"), "normal") and (view.resolve(s.get("letter-spacing"), .x) orelse 0) != 0;
        const upright = vertical and standsUpright(s, c.c);
        switch (font) {
            .file => |f| if (!upright) for ([_]*const [4]u8{ "ccmp", "rlig", "liga" }) |feature| {
                if (spaced and feature[0] == 'l') continue;
                if (f.ligature(feature, glyphs[i..end])) |lig| {
                    unit.glyph = lig.glyph;
                    unit.len = @intCast(lig.len);
                    break;
                }
            },
            .svg => |f| if (!spaced) if (f.ligature(codepoints[i..end])) |lig| {
                unit.glyph = lig.glyph;
                unit.len = @intCast(lig.len);
            },
        }
        unit.advance = font.advance(unit.glyph) * scale;
        if (upright and unit.advance > 0) {
            unit.upright = unit.advance;
            unit.advance = s.font_size;
        }
        const is_mark = bidi.class(c.c) == .mark or font.isMark(unit.glyph);
        if (is_mark and units.items.len > 0 and c.x == null and c.y == null) {
            attachMark(&unit, units.items, font, scale);
        } else if (units.items.len > 0) {
            const prev = &units.items[units.items.len - 1];
            if (prev.mark == null and prev.upright == null and unit.upright == null and prev.face == unit.face and prev.level & 1 == 0 and unit.level & 1 == 0 and !std.mem.eql(u8, kerningOf(col.spans.items[c.span].element), "none"))
                prev.advance += font.kerning(prev.glyph, unit.glyph) * scale;
        }
        if (unit.mark == null) {
            unit.advance += view.resolve(s.get("letter-spacing"), .x) orelse 0;
            if (c.c == ' ') unit.advance += view.resolve(s.get("word-spacing"), .x) orelse 0;
        }
        try units.append(arena, unit);
        i += unit.len;
    }
    if (units.items.len == 0) return empty;

    // textLength spreads or squeezes the advances of its characters.
    for (col.fits.items) |fit| {
        var natural: f64 = 0;
        var count: usize = 0;
        for (units.items) |u| if (u.start >= fit.start and u.start < fit.end and u.mark == null) {
            natural += u.advance;
            count += 1;
        };
        if (count == 0 or !(natural > 0)) continue;
        for (units.items) |*u| if (u.start >= fit.start and u.start < fit.end and u.mark == null) {
            if (fit.glyphs) {
                u.stretch = fit.length / natural;
                u.advance *= u.stretch;
            } else u.advance += (fit.length - natural) / @as(f64, @floatFromInt(@max(1, count - 1)));
        };
    }

    if (region) |r| {
        const items = try arena.alloc(wrap.Item, units.items.len);
        var n: usize = 0;
        for (units.items) |u| {
            if (u.mark != null) continue;
            const span = col.spans.items[chars[u.start].span];
            const font = (try fonts.get(u.face)).?;
            const line = lineHeight(span.style, font, view);
            items[n] = .{
                .advance = u.advance,
                .first = chars[u.start].c,
                .last = chars[u.start + u.len - 1].c,
                .above = line.above,
                .below = line.below,
                .level = u.level,
                .alignment = if (inkscapeOption(text, "justification:")) |v| if (std.mem.eql(u8, v, "true")) .justify else alignOf(span.style) else alignOf(span.style),
                .indent = if (inkscapeOption(text, "par-indent:")) |v| scan.number(v) orelse 0 else indentOf(span.style, view, r),
            };
            n += 1;
        }
        try wrap.place(arena, items[0..n], r, rtl);
        n = 0;
        for (units.items) |*u| {
            if (u.mark != null) continue;
            const c = chars[u.start];
            const span = col.spans.items[c.span];
            const font = (try fonts.get(u.face)).?;
            u.at = .{ .x = items[n].at.x, .y = items[n].at.y + span.shift + baselineOffset(span.style, font) };
            u.angle = c.rotate;
            u.hidden = items[n].hidden;
            n += 1;
        }
    } else try place(arena, units.items, &col, &fonts, styler, style, view, rtl, vertical);

    // Outlines, one span at a time.
    var spans: std.ArrayList(Span) = .empty;
    errdefer for (spans.items) |*s| s.outline.deinit();
    for (col.spans.items) |info| try spans.append(arena, .{ .element = info.element, .style = info.style, .outline = .init(gpa) });
    var box: Box = .none;
    var last_base: Unit = undefined;
    for (units.items) |unit| {
        var u = unit;
        if (u.mark) |offset| {
            u.hidden = last_base.hidden;
            u.angle = last_base.angle;
            const cos = @cos(u.angle);
            const sin = @sin(u.angle);
            u.at = .{ .x = last_base.at.x + offset.x * cos - offset.y * sin, .y = last_base.at.y + offset.x * sin + offset.y * cos };
        } else last_base = u;
        if (u.hidden) continue;
        const span = chars[u.start].span;
        const font = (try fonts.get(u.face)).?;
        const scale = col.spans.items[span].style.font_size / font.unitsPerEm();
        const m = Matrix.translate(u.at.x, u.at.y).mul(.rotation(u.angle)).mul(.scaling(scale * u.stretch, -scale));
        try font.outline(gpa, u.glyph, m, &spans.items[span].outline);
        const cell = Matrix.translate(u.at.x, u.at.y).mul(.rotation(u.angle));
        const across = u.upright orelse u.advance;
        if (u.mark == null) for ([_]Point{
            .{ .x = 0, .y = -font.ascender() * scale },
            .{ .x = across, .y = -font.ascender() * scale },
            .{ .x = across, .y = -font.descender() * scale },
            .{ .x = 0, .y = -font.descender() * scale },
        }) |p| box.add(cell.apply(p));
        // Lines under, over and through, a glyph's width at a time.
        const decoration = col.spans.items[span].style.get("text-decoration");
        if (u.mark == null and u.upright == null and !std.mem.eql(u8, decoration, "none")) {
            const lines = [_]struct { []const u8, f64 }{ .{ "underline", 0.12 }, .{ "overline", -font.ascender() / font.unitsPerEm() }, .{ "line-through", -font.xHeight() / 2 / font.unitsPerEm() } };
            const size = col.spans.items[span].style.font_size;
            for (lines) |line| {
                if (std.mem.indexOf(u8, decoration, line[0]) == null) continue;
                const top = line[1] * size;
                const o = &spans.items[span].outline;
                try o.moveTo(cell.apply(.{ .x = 0, .y = top }));
                try o.lineTo(cell.apply(.{ .x = u.advance, .y = top }));
                try o.lineTo(cell.apply(.{ .x = u.advance, .y = top + size / 18 }));
                try o.lineTo(cell.apply(.{ .x = 0, .y = top + size / 18 }));
                try o.close();
            }
        }
    }
    return .{ .spans = spans.items, .box = box };
}

/// Where each unit goes: chunks that start at an absolute position, aligned by `text-anchor`, then paths.
fn place(arena: Allocator, units: []Unit, col: *Collector, fonts: *const Faces, styler: Styler, style: *const Style, view: Viewport, rtl: bool, vertical: bool) Allocator.Error!void {
    const chars = col.chars.items;
    var pen: Point = .{ .x = 0, .y = 0 };
    var start: usize = 0;
    var path_end: ?*Element = null;
    while (start < units.len) {
        var end = start + 1;
        const on_path = chars[units[start].start].on_path;
        while (end < units.len) : (end += 1) {
            const c = chars[units[end].start];
            if (units[end].mark == null and !units[end].continued and (c.x != null or c.y != null or c.on_path != on_path)) break;
        }
        const chunk = units[start..end];
        start = end;
        const first = chars[chunk[0].start];
        if (first.x) |x| pen.x = x;
        if (first.y) |y| pen.y = y;
        // After a path the pen starts from where the path left it unless told otherwise.
        if (on_path != null and on_path != path_end) pen = .{ .x = 0, .y = 0 };
        path_end = on_path;

        const order = try arena.alloc(u32, chunk.len);
        const level = try arena.alloc(u8, chunk.len);
        for (level, chunk) |*l, u| l.* = u.level;
        bidi.reorder(level, order);

        var width: f64 = 0;
        for (chunk) |u| width += u.advance + (if (u.mark != null) 0 else if (vertical) chars[u.start].dy else chars[u.start].dx);
        const anchor = col.spans.items[first.span].style.get("text-anchor");
        var shift: f64 = if (std.mem.eql(u8, anchor, "middle")) -width / 2 else if (std.mem.eql(u8, anchor, "end")) -width else 0;
        // Right to left text starts at its right end.
        if (rtl) shift = if (std.mem.eql(u8, anchor, "middle")) -width / 2 else if (std.mem.eql(u8, anchor, "end")) 0 else -width;

        var x = pen.x + if (vertical) 0 else shift;
        var y = pen.y + if (vertical) shift else 0;
        for (order) |k| {
            const u = &chunk[k];
            if (u.mark != null) continue;
            const c = chars[u.start];
            const span = col.spans.items[c.span];
            if (!u.continued) {
                x += c.dx;
                y += c.dy;
            }
            const font = (try fonts.get(u.face)).?;
            u.angle = c.rotate;
            if (!vertical) {
                u.at = .{ .x = x, .y = y + span.shift + baselineOffset(span.style, font) };
                x += u.advance;
                continue;
            }
            // A column is centred on x. What lies on its side turns a quarter, its top to the right.
            const scale = span.style.font_size / font.unitsPerEm();
            if (u.upright) |wide| {
                u.at = .{ .x = x - wide / 2 - span.shift, .y = y + span.style.font_size * 0.88 };
            } else {
                u.at = .{ .x = x - (font.ascender() + font.descender()) / 2 * scale - span.shift, .y = y };
                u.angle += std.math.pi / 2.0;
            }
            y += u.advance;
        }
        pen = .{ .x = x, .y = y };
        if (rtl) pen.x = pen.x - width;

        if (on_path) |element| try alongPath(arena, chunk, element, styler, style, view);
    }
}

/// Moves units laid out on a straight line onto the path of a `<textPath>`: the middle of each glyph is put at
/// that distance along it, turned to its direction (SVG 1.1 section 10.13).
fn alongPath(arena: Allocator, units: []Unit, element: *Element, styler: Styler, style: *const Style, view: Viewport) Allocator.Error!void {
    var outline: Outline = .init(arena);
    var transform_: Matrix = .identity;
    if (element.get("path")) |d| {
        outline = try .fromText(arena, d);
    } else if (element.href()) |h| if (try styler.find(styler.context, element, h)) |target| {
        if (try geometry.shape(arena, target, &.{}, view)) |o| outline = o;
        transform_ = geometry.elementTransform(target, "transform");
    };
    outline.transformBy(transform_);

    const Walk = struct {
        arena: Allocator,
        points: std.ArrayList(Point) = .empty,
        distances: std.ArrayList(f64) = .empty,
        at: Point = .{ .x = 0, .y = 0 },
        start: Point = .{ .x = 0, .y = 0 },
        total: f64 = 0,

        fn move(self: *@This(), p: Point) Allocator.Error!void {
            self.start = p;
            self.at = p;
            try self.push(p);
        }
        fn line(self: *@This(), p: Point) Allocator.Error!void {
            self.total += p.sub(self.at).length();
            self.at = p;
            try self.push(p);
        }
        fn close(self: *@This()) Allocator.Error!void {
            try self.line(self.start);
        }
        fn push(self: *@This(), p: Point) Allocator.Error!void {
            try self.points.append(self.arena, p);
            try self.distances.append(self.arena, self.total);
        }
    };
    var walk: Walk = .{ .arena = arena };
    try outline.flatten(0.05, &walk, Walk.move, Walk.line, Walk.close);

    var start: f64 = 0;
    if (element.get("startOffset")) |t| {
        var v = view;
        v.width = walk.total;
        v.font_size = style.font_size;
        start = v.resolve(t, .x) orelse 0;
    }
    for (units) |*u| {
        if (u.mark != null) continue;
        const half = u.advance / 2;
        const middle = start + u.at.x + half;
        if (walk.points.items.len < 2 or middle < 0 or middle > walk.total) {
            u.hidden = true;
            continue;
        }
        var lo: usize = 1;
        var hi: usize = walk.distances.items.len - 1;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (walk.distances.items[mid] < middle) lo = mid + 1 else hi = mid;
        }
        const a = walk.points.items[lo - 1];
        const b = walk.points.items[lo];
        const length = walk.distances.items[lo] - walk.distances.items[lo - 1];
        const t = if (length > 0) (middle - walk.distances.items[lo - 1]) / length else 0;
        const on = a.lerp(b, t);
        const d = b.sub(a);
        const angle = std.math.atan2(d.y, d.x);
        const down = u.at.y;
        u.at = .{ .x = on.x - half * @cos(angle) - down * @sin(angle), .y = on.y - half * @sin(angle) + down * @cos(angle) };
        u.angle += angle;
    }
}
