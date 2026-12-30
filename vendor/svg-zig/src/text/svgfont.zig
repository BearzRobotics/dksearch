// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! SVG fonts (SVG 1.1 chapter 20): glyphs written as paths inside a document. SVG 2 dropped them; SVG 1.1 files,
//! the W3C test suite among them, still carry them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Element = @import("../dom.zig").Element;
const scan = @import("../value/scan.zig");
const path = @import("../value/path.zig");

const Glyph = struct {
    /// The characters it stands for; more than one for a ligature.
    text: []const u21,
    d: []const u8,
    advance: f64,
    form: []const u8,
    name: []const u8,
};

const Kern = struct { u1_: []const u8, u2_: []const u8, g1: []const u8, g2: []const u8, k: f64 };

/// One `<font>` element. Everything is copied, so the document it came from may go.
pub const SvgFont = struct {
    family: []const u8,
    units_per_em: f64,
    ascender: f64,
    descender: f64,
    x_height: f64,
    missing: Glyph,
    glyphs: []const Glyph,
    kerns: []const Kern,
    /// The first glyph of each single character.
    by_char: std.AutoHashMapUnmanaged(u21, u16),

    fn number(e: *const Element, name: []const u8, default: f64) f64 {
        return scan.number(e.get(name) orelse return default) orelse default;
    }

    fn decode(arena: Allocator, text: []const u8) Allocator.Error![]const u21 {
        var out: std.ArrayList(u21) = .empty;
        var view = std.unicode.Utf8View.init(text) catch return out.items;
        var it = view.iterator();
        while (it.nextCodepoint()) |c| try out.append(arena, c);
        return out.items;
    }

    fn glyphOf(arena: Allocator, e: *const Element, width: f64) Allocator.Error!Glyph {
        return .{
            .text = try decode(arena, e.get("unicode") orelse ""),
            .d = try arena.dupe(u8, e.get("d") orelse ""),
            .advance = number(e, "horiz-adv-x", width),
            .form = try arena.dupe(u8, e.get("arabic-form") orelse ""),
            .name = try arena.dupe(u8, e.get("glyph-name") orelse ""),
        };
    }

    /// Reads a `<font>` element; null if it has no `<font-face>` to name it by. Allocate from an arena.
    pub fn parse(arena: Allocator, font: *const Element) Allocator.Error!?SvgFont {
        const face = font.childNamed("font-face") orelse return null;
        const width = number(font, "horiz-adv-x", 0);
        const em = number(face, "units-per-em", 1000);
        if (!(em > 0)) return null;
        var self: SvgFont = .{
            .family = try arena.dupe(u8, std.mem.trim(u8, face.get("font-family") orelse "", " \t\r\n\"'")),
            .units_per_em = em,
            .ascender = number(face, "ascent", em * 0.8),
            .descender = -@abs(number(face, "descent", em * 0.2)),
            .x_height = number(face, "x-height", em / 2),
            .missing = .{ .text = &.{}, .d = "", .advance = width, .form = "", .name = "" },
            .glyphs = &.{},
            .kerns = &.{},
            .by_char = .empty,
        };
        var glyphs: std.ArrayList(Glyph) = .empty;
        var kerns: std.ArrayList(Kern) = .empty;
        var it = font.childElements();
        while (it.next()) |e| {
            switch (e.tag() orelse continue) {
                .@"missing-glyph" => self.missing = try glyphOf(arena, e, width),
                .glyph => if (glyphs.items.len < 0xfffe) {
                    const g = try glyphOf(arena, e, width);
                    try glyphs.append(arena, g);
                    if (g.text.len == 1) {
                        const entry = try self.by_char.getOrPut(arena, g.text[0]);
                        if (!entry.found_existing) entry.value_ptr.* = @intCast(glyphs.items.len);
                    }
                },
                .hkern => if (kerns.items.len < 1 << 16) try kerns.append(arena, .{
                    .u1_ = try arena.dupe(u8, e.get("u1") orelse ""),
                    .u2_ = try arena.dupe(u8, e.get("u2") orelse ""),
                    .g1 = try arena.dupe(u8, e.get("g1") orelse ""),
                    .g2 = try arena.dupe(u8, e.get("g2") orelse ""),
                    .k = number(e, "k", 0),
                }),
                else => {},
            }
        }
        self.glyphs = glyphs.items;
        self.kerns = kerns.items;
        return self;
    }

    /// Glyphs are numbered from 1; 0 is the missing one.
    pub fn glyph(self: *const SvgFont, c: u21) u16 {
        return self.by_char.get(c) orelse 0;
    }

    fn at(self: *const SvgFont, g: u16) Glyph {
        return if (g == 0 or g > self.glyphs.len) self.missing else self.glyphs[g - 1];
    }

    pub fn advance(self: *const SvgFont, g: u16) f64 {
        return self.at(g).advance;
    }

    /// The glyph in the Arabic form asked for, among those of the same character.
    pub fn formed(self: *const SvgFont, c: u21, form: []const u8) ?u16 {
        const want = if (std.mem.eql(u8, form, "init")) "initial" else if (std.mem.eql(u8, form, "medi")) "medial" else if (std.mem.eql(u8, form, "fina")) "terminal" else "isolated";
        for (self.glyphs, 1..) |g, i| if (g.text.len == 1 and g.text[0] == c and std.mem.eql(u8, g.form, want)) return @intCast(i);
        return null;
    }

    pub const Ligature = struct { glyph: u16, len: usize };

    /// The longest glyph of several characters that `text` begins with.
    pub fn ligature(self: *const SvgFont, text: []const u21) ?Ligature {
        var best: ?Ligature = null;
        for (self.glyphs, 1..) |g, i| {
            if (g.text.len < 2 or g.text.len > text.len) continue;
            if (!std.mem.eql(u21, g.text, text[0..g.text.len])) continue;
            if (best == null or g.text.len > best.?.len) best = .{ .glyph = @intCast(i), .len = g.text.len };
        }
        return best;
    }

    /// Whether `g` is named by a kerning side: a list of glyph names, or of characters and `U+` ranges.
    fn inSide(g: Glyph, characters: []const u8, names: []const u8) bool {
        var n = std.mem.splitScalar(u8, names, ',');
        while (n.next()) |name| if (name.len > 0 and std.mem.eql(u8, std.mem.trim(u8, name, " "), g.name)) return true;
        if (g.text.len != 1 or characters.len == 0) return false;
        var u = std.mem.splitScalar(u8, characters, ',');
        while (u.next()) |raw| {
            const item = if (raw.len > 1) std.mem.trim(u8, raw, " ") else raw;
            if (std.mem.startsWith(u8, item, "U+") and item.len > 2) {
                var range = std.mem.splitScalar(u8, item[2..], '-');
                var low_text: [6]u8 = undefined;
                const first = range.next().?;
                if (first.len > low_text.len) continue;
                var high_text: [6]u8 = undefined;
                for (first, 0..) |ch, i| {
                    low_text[i] = if (ch == '?') '0' else ch;
                    high_text[i] = if (ch == '?') 'F' else ch;
                }
                const low = std.fmt.parseInt(u32, low_text[0..first.len], 16) catch continue;
                const high = if (range.next()) |h| std.fmt.parseInt(u32, h, 16) catch continue else std.fmt.parseInt(u32, high_text[0..first.len], 16) catch continue;
                if (g.text[0] >= low and g.text[0] <= high) return true;
                continue;
            }
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(g.text[0], &buf) catch continue;
            if (std.mem.eql(u8, item, buf[0..len])) return true;
        }
        return false;
    }

    /// The change to the advance between two glyphs, in font units.
    pub fn kerning(self: *const SvgFont, left: u16, right: u16) f64 {
        const a = self.at(left);
        const b = self.at(right);
        for (self.kerns) |k| if (inSide(a, k.u1_, k.g1) and inSide(b, k.u2_, k.g2)) return -k.k;
        return 0;
    }

    /// Adds a glyph's shape, taken through `matrix` from font units (y upward).
    pub fn outline(self: *const SvgFont, gpa: Allocator, g: u16, matrix: path.Matrix, out: *path.Outline) Allocator.Error!void {
        var own = try path.Outline.fromText(gpa, self.at(g).d);
        defer own.deinit();
        var p: usize = 0;
        for (own.verbs.items) |verb| {
            switch (verb) {
                .move => try out.moveTo(matrix.apply(own.points.items[p])),
                .line => try out.lineTo(matrix.apply(own.points.items[p])),
                .cubic => try out.cubicTo(matrix.apply(own.points.items[p]), matrix.apply(own.points.items[p + 1]), matrix.apply(own.points.items[p + 2])),
                .close => try out.close(),
            }
            p += verb.points();
        }
    }
};
