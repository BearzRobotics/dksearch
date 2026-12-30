// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! OpenType and TrueType fonts (the OpenType specification, https://learn.microsoft.com/typography/opentype/spec/),
//! with TrueType (`glyf`) and CFF (Adobe Technical Notes 5176 and 5177) outlines: which glyph a character has, how
//! wide it is, its shape, and the parts of `GPOS` and `GSUB` that Latin, Greek, Hebrew and Arabic text needs.
//!
//! A font file is untrusted input: every read is bounds-checked, and reading outside it gives zero.

const std = @import("std");
const Allocator = std.mem.Allocator;
const path = @import("../value/path.zig");
const Outline = path.Outline;
const Point = path.Point;
const Matrix = path.Matrix;

/// Big-endian reads that cannot leave the data.
pub const Bytes = struct {
    d: []const u8,

    pub fn u8_(self: Bytes, at: usize) u8 {
        return if (at < self.d.len) self.d[at] else 0;
    }
    pub fn u16_(self: Bytes, at: usize) u16 {
        return if (at + 2 <= self.d.len) std.mem.readInt(u16, self.d[at..][0..2], .big) else 0;
    }
    pub fn i16_(self: Bytes, at: usize) i16 {
        return @bitCast(self.u16_(at));
    }
    pub fn u32_(self: Bytes, at: usize) u32 {
        return if (at + 4 <= self.d.len) std.mem.readInt(u32, self.d[at..][0..4], .big) else 0;
    }
    pub fn from(self: Bytes, at: usize) Bytes {
        return .{ .d = if (at <= self.d.len) self.d[at..] else "" };
    }
};

pub const Info = struct {
    family: []const u8 = "",
    weight: u16 = 400,
    italic: bool = false,
    monospace: bool = false,
};

pub const Font = struct {
    data: Bytes,
    units_per_em: f64 = 1000,
    ascender: f64 = 800,
    descender: f64 = -200,
    x_height: f64 = 500,
    glyphs: u32 = 0,
    long_loca: bool = false,
    h_metrics: u32 = 0,
    loca: Bytes = .{ .d = "" },
    glyf: Bytes = .{ .d = "" },
    hmtx: Bytes = .{ .d = "" },
    cmap: Bytes = .{ .d = "" },
    cff: ?Cff = null,
    kern: Bytes = .{ .d = "" },
    gpos: Bytes = .{ .d = "" },
    gsub: Bytes = .{ .d = "" },
    gdef: Bytes = .{ .d = "" },

    pub const ParseError = error{ NotFont, Unsupported };

    /// The number of fonts in a file: more than one for a collection.
    pub fn count(data: []const u8) u32 {
        const b: Bytes = .{ .d = data };
        if (data.len < 12) return 0;
        if (std.mem.eql(u8, data[0..4], "ttcf")) return @min(b.u32_(8), 256);
        return 1;
    }

    fn directory(data: []const u8, index: u32) ?usize {
        const b: Bytes = .{ .d = data };
        if (data.len < 12) return null;
        var at: usize = 0;
        if (std.mem.eql(u8, data[0..4], "ttcf")) {
            if (index >= count(data)) return null;
            at = b.u32_(12 + 4 * index);
        } else if (index != 0) return null;
        const version = b.u32_(at);
        return if (version == 0x00010000 or version == 0x4F54544F or version == 0x74727565) at else null;
    }

    fn table(data: []const u8, at: usize, tag: *const [4]u8) Bytes {
        const b: Bytes = .{ .d = data };
        const n = b.u16_(at + 4);
        for (0..n) |i| {
            const entry = at + 12 + i * 16;
            if (entry + 16 > data.len) break;
            if (!std.mem.eql(u8, data[entry..][0..4], tag)) continue;
            const offset = b.u32_(entry + 8);
            const length = b.u32_(entry + 12);
            if (offset > data.len) break;
            return .{ .d = data[offset..][0..@min(length, data.len - offset)] };
        }
        return .{ .d = "" };
    }

    /// Font `index` of the file. It borrows `data`.
    pub fn parse(data: []const u8, index: u32) ParseError!Font {
        const at = directory(data, index) orelse return error.NotFont;
        const head = table(data, at, "head");
        const maxp = table(data, at, "maxp");
        const hhea = table(data, at, "hhea");
        const os2 = table(data, at, "OS/2");
        var f: Font = .{ .data = .{ .d = data } };
        const em = head.u16_(18);
        if (em == 0) return error.NotFont;
        f.units_per_em = @floatFromInt(em);
        f.long_loca = head.i16_(50) != 0;
        f.glyphs = maxp.u16_(4);
        f.ascender = @floatFromInt(hhea.i16_(4));
        f.descender = @floatFromInt(hhea.i16_(6));
        f.h_metrics = hhea.u16_(34);
        f.x_height = f.units_per_em / 2;
        if (os2.d.len >= 88 and os2.u16_(0) >= 2) f.x_height = @floatFromInt(os2.i16_(86));
        f.hmtx = table(data, at, "hmtx");
        f.loca = table(data, at, "loca");
        f.glyf = table(data, at, "glyf");
        f.kern = table(data, at, "kern");
        f.gpos = table(data, at, "GPOS");
        f.gsub = table(data, at, "GSUB");
        f.gdef = table(data, at, "GDEF");
        const cmap = table(data, at, "cmap");
        // The best Unicode subtable: all of Unicode (format 12) before the first plane (format 4).
        var best: u8 = 0;
        for (0..@min(cmap.u16_(2), 64)) |i| {
            const platform = cmap.u16_(4 + i * 8);
            const encoding = cmap.u16_(6 + i * 8);
            const sub = cmap.from(cmap.u32_(8 + i * 8));
            if (!(platform == 0 or (platform == 3 and (encoding == 1 or encoding == 10 or encoding == 0)))) continue;
            const rank: u8 = switch (sub.u16_(0)) {
                12 => 3,
                4 => 2,
                6, 0 => 1,
                else => 0,
            };
            if (rank > best) {
                best = rank;
                f.cmap = sub;
            }
        }
        const cff = table(data, at, "CFF ");
        if (cff.d.len > 0) f.cff = Cff.parse(cff) else if (f.glyf.d.len == 0) return error.Unsupported;
        if (best == 0) return error.Unsupported;
        return f;
    }

    /// The family, weight and slant of font `index`, the family allocated with `gpa`.
    pub fn info(gpa: Allocator, data: []const u8, index: u32) Allocator.Error!?Info {
        const at = directory(data, index) orelse return null;
        const name = table(data, at, "name");
        const os2 = table(data, at, "OS/2");
        const post = table(data, at, "post");
        const head = table(data, at, "head");
        var out: Info = .{};
        if (os2.d.len >= 64) {
            out.weight = os2.u16_(4);
            out.italic = os2.u16_(62) & 0x201 != 0;
        } else {
            out.weight = if (head.u16_(44) & 1 != 0) 700 else 400;
            out.italic = head.u16_(44) & 2 != 0;
        }
        out.monospace = post.u32_(12) != 0;
        // The typographic family (16) rather than the four-style family (1), from a Unicode or English record.
        var chosen: ?struct { rank: u8, at: usize, len: usize, wide: bool } = null;
        const strings = name.u16_(4);
        for (0..@min(name.u16_(2), 512)) |i| {
            const r = 6 + i * 12;
            const platform = name.u16_(r);
            const language = name.u16_(r + 4);
            const id = name.u16_(r + 6);
            if (id != 1 and id != 16) continue;
            const wide = platform != 1;
            var rank: u8 = if (id == 16) 4 else 2;
            if (platform == 3 and language == 0x409) rank += 1 else if (platform == 3) continue;
            if (chosen == null or rank > chosen.?.rank) chosen = .{ .rank = rank, .at = strings + name.u16_(r + 10), .len = name.u16_(r + 8), .wide = wide };
        }
        const c = chosen orelse return null;
        if (c.at + c.len > name.d.len) return null;
        const raw = name.d[c.at..][0..c.len];
        var text: std.ArrayList(u8) = .empty;
        if (c.wide) {
            var i: usize = 0;
            while (i + 1 < raw.len) : (i += 2) {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(std.mem.readInt(u16, raw[i..][0..2], .big), &buf) catch continue;
                try text.appendSlice(gpa, buf[0..n]);
            }
        } else for (raw) |ch| if (ch < 128) try text.append(gpa, ch);
        out.family = try text.toOwnedSlice(gpa);
        return out;
    }

    /// The glyph for a character; 0, the missing glyph, when there is none.
    pub fn glyph(self: Font, c: u21) u16 {
        const t = self.cmap;
        switch (t.u16_(0)) {
            0 => return if (c < 256) t.u8_(6 + c) else 0,
            6 => {
                const first = t.u16_(6);
                return if (c >= first and c - first < t.u16_(8)) t.u16_(10 + 2 * (c - first)) else 0;
            },
            4 => {
                if (c > 0xffff) return 0;
                const n = t.u16_(6) / 2;
                var lo: usize = 0;
                var hi: usize = n;
                while (lo < hi) {
                    const mid = (lo + hi) / 2;
                    if (t.u16_(14 + mid * 2) < c) lo = mid + 1 else hi = mid;
                }
                if (lo >= n) return 0;
                const start = t.u16_(16 + n * 2 + lo * 2);
                if (c < start) return 0;
                const delta = t.u16_(16 + n * 4 + lo * 2);
                const offset_at = 16 + n * 6 + lo * 2;
                const offset = t.u16_(offset_at);
                if (offset == 0) return @truncate(c +% delta);
                const g = t.u16_(offset_at + offset + (c - start) * 2);
                return if (g == 0) 0 else g +% delta;
            },
            12 => {
                var lo: usize = 0;
                var hi: usize = @min(t.u32_(12), t.d.len / 12);
                while (lo < hi) {
                    const mid = (lo + hi) / 2;
                    const g = 16 + mid * 12;
                    if (t.u32_(g + 4) < c) lo = mid + 1 else if (t.u32_(g) > c) hi = mid else return @truncate(t.u32_(g + 8) +% (c - t.u32_(g)));
                }
                return 0;
            },
            else => return 0,
        }
    }

    /// How far the pen moves after a glyph, in font units.
    pub fn advance(self: Font, g: u16) f64 {
        if (self.h_metrics == 0) return 0;
        return @floatFromInt(self.hmtx.u16_(@min(g, self.h_metrics - 1) * @as(usize, 4)));
    }

    /// Adds the shape of a glyph, taken through `matrix` from font units (y upward).
    pub fn outline(self: Font, gpa: Allocator, g: u16, matrix: Matrix, out: *Outline) Allocator.Error!void {
        if (g >= self.glyphs) return;
        if (self.cff) |cff| return cff.outline(gpa, g, matrix, out);
        var budget: u32 = 20000;
        try self.simpleOrCompound(gpa, g, matrix, out, 0, &budget);
    }

    fn glyphData(self: Font, g: u16) Bytes {
        const start: usize = if (self.long_loca) self.loca.u32_(@as(usize, g) * 4) else @as(usize, self.loca.u16_(@as(usize, g) * 2)) * 2;
        const end: usize = if (self.long_loca) self.loca.u32_(@as(usize, g) * 4 + 4) else @as(usize, self.loca.u16_(@as(usize, g) * 2 + 2)) * 2;
        if (end <= start or end > self.glyf.d.len) return .{ .d = "" };
        return .{ .d = self.glyf.d[start..end] };
    }

    fn simpleOrCompound(self: Font, gpa: Allocator, g: u16, matrix: Matrix, out: *Outline, depth: u8, budget: *u32) Allocator.Error!void {
        if (depth > 8 or budget.* == 0) return;
        budget.* -= 1;
        const d = self.glyphData(g);
        if (d.d.len < 10) return;
        const contours = d.i16_(0);
        if (contours < 0) {
            var at: usize = 10;
            for (0..256) |_| {
                const flags = d.u16_(at);
                const child = d.u16_(at + 2);
                at += 4;
                var dx: f64 = 0;
                var dy: f64 = 0;
                if (flags & 1 != 0) {
                    dx = @floatFromInt(d.i16_(at));
                    dy = @floatFromInt(d.i16_(at + 2));
                    at += 4;
                } else {
                    dx = @floatFromInt(@as(i8, @bitCast(d.u8_(at))));
                    dy = @floatFromInt(@as(i8, @bitCast(d.u8_(at + 1))));
                    at += 2;
                }
                // Arguments that are point numbers, not offsets, are not used.
                if (flags & 2 == 0) {
                    dx = 0;
                    dy = 0;
                }
                const f2 = struct {
                    fn f(b: Bytes, i: usize) f64 {
                        return @as(f64, @floatFromInt(b.i16_(i))) / 16384;
                    }
                }.f;
                var m: Matrix = .{ .e = dx, .f = dy };
                if (flags & 8 != 0) {
                    m.a = f2(d, at);
                    m.d = m.a;
                    at += 2;
                } else if (flags & 0x40 != 0) {
                    m.a = f2(d, at);
                    m.d = f2(d, at + 2);
                    at += 4;
                } else if (flags & 0x80 != 0) {
                    m.a = f2(d, at);
                    m.b = f2(d, at + 2);
                    m.c = f2(d, at + 4);
                    m.d = f2(d, at + 6);
                    at += 8;
                }
                try self.simpleOrCompound(gpa, child, matrix.mul(m), out, depth + 1, budget);
                if (flags & 0x20 == 0) break;
            }
            return;
        }
        const n: usize = @intCast(contours);
        if (n == 0 or 10 + n * 2 > d.d.len) return;
        const total: usize = @as(usize, d.u16_(10 + (n - 1) * 2)) + 1;
        const instructions = d.u16_(10 + n * 2);
        var at: usize = 12 + n * 2 + instructions;
        const Raw = struct { flags: u8, x: i32, y: i32 };
        const points = try gpa.alloc(Raw, total);
        defer gpa.free(points);
        var i: usize = 0;
        while (i < total) {
            if (at >= d.d.len) return;
            const flags = d.u8_(at);
            at += 1;
            var repeat: usize = 1;
            if (flags & 8 != 0) {
                repeat += d.u8_(at);
                at += 1;
            }
            while (repeat > 0 and i < total) : (repeat -= 1) {
                points[i] = .{ .flags = flags, .x = 0, .y = 0 };
                i += 1;
            }
        }
        var x: i32 = 0;
        for (points) |*p| {
            if (p.flags & 2 != 0) {
                const v: i32 = d.u8_(at);
                at += 1;
                x += if (p.flags & 16 != 0) v else -v;
            } else if (p.flags & 16 == 0) {
                x += d.i16_(at);
                at += 2;
            }
            p.x = x;
        }
        var y: i32 = 0;
        for (points) |*p| {
            if (p.flags & 4 != 0) {
                const v: i32 = d.u8_(at);
                at += 1;
                y += if (p.flags & 32 != 0) v else -v;
            } else if (p.flags & 32 == 0) {
                y += d.i16_(at);
                at += 2;
            }
            p.y = y;
        }
        var start: usize = 0;
        for (0..n) |c| {
            const end = @as(usize, d.u16_(10 + c * 2)) + 1;
            if (end <= start or end > total) return;
            const ring = points[start..end];
            start = end;
            const at_ = struct {
                fn f(r: Raw, m: Matrix) Point {
                    return m.apply(.{ .x = @floatFromInt(r.x), .y = @floatFromInt(r.y) });
                }
            }.f;
            // Begin on a point of the curve, or between two control points if there is none.
            var first: usize = 0;
            while (first < ring.len and ring[first].flags & 1 == 0) first += 1;
            const begin: Point = if (first < ring.len) at_(ring[first], matrix) else at_(ring[0], matrix).lerp(at_(ring[ring.len - 1], matrix), 0.5);
            if (first == ring.len) first = ring.len - 1;
            try out.moveTo(begin);
            var control: ?Point = null;
            for (1..ring.len + 1) |k| {
                const r = ring[(first + k) % ring.len];
                const p = at_(r, matrix);
                if (r.flags & 1 != 0) {
                    if (control) |q| try out.quadTo(q, p) else try out.lineTo(p);
                    control = null;
                } else {
                    if (control) |q| try out.quadTo(q, q.lerp(p, 0.5));
                    control = p;
                }
            }
            if (control) |q| try out.quadTo(q, begin);
            try out.close();
        }
    }

    // ----- layout tables -----

    pub const Position = struct { x: f64 = 0, y: f64 = 0 };

    /// The change to the advance between two glyphs, from `GPOS` pair adjustment or the old `kern` table.
    pub fn kerning(self: Font, left: u16, right: u16) f64 {
        var found = false;
        var value: f64 = 0;
        // `dist` is what the Indic and some other scripts call their spacing.
        for ([_]*const [4]u8{ "kern", "dist" }) |feature| {
            var lookups: LookupIterator = .init(self.gpos, feature);
            while (lookups.next()) |lookup| {
                var i: u16 = 0;
                while (lookup.subtable(i)) |sub| : (i += 1) {
                    if (lookup.kindOf(i, 9) != 2) continue;
                    if (pairValue(sub, left, right)) |v| {
                        value += v;
                        found = true;
                        break;
                    }
                }
            }
        }
        if (found) return value;
        // `kern`, version 0, format 0.
        if (self.kern.u16_(0) != 0) return 0;
        var at: usize = 4;
        for (0..@min(self.kern.u16_(2), 16)) |_| {
            const length = self.kern.u16_(at + 2);
            if (self.kern.u16_(at + 4) >> 8 == 0 and self.kern.u16_(at + 4) & 1 != 0) {
                const want = @as(u32, left) << 16 | right;
                var lo: usize = 0;
                var hi: usize = self.kern.u16_(at + 6);
                while (lo < hi) {
                    const mid = (lo + hi) / 2;
                    const have = self.kern.u32_(at + 14 + mid * 6);
                    if (have < want) lo = mid + 1 else if (have > want) hi = mid else return @floatFromInt(self.kern.i16_(at + 18 + mid * 6));
                }
            }
            if (length == 0) break;
            at += length;
        }
        return 0;
    }

    fn valueSize(format: u16) usize {
        return @as(usize, @popCount(format & 0xff)) * 2;
    }

    /// The x advance in a value record, which is the part kerning changes.
    fn valueAdvance(sub: Bytes, at: usize, format: u16) f64 {
        if (format & 4 == 0) return 0;
        return @floatFromInt(sub.i16_(at + @as(usize, @popCount(format & 3)) * 2));
    }

    fn pairValue(sub: Bytes, left: u16, right: u16) ?f64 {
        const index = coverage(sub.from(sub.u16_(2)), left) orelse return null;
        const f1 = sub.u16_(4);
        const f2 = sub.u16_(6);
        const size = valueSize(f1) + valueSize(f2);
        switch (sub.u16_(0)) {
            1 => {
                if (index >= sub.u16_(8)) return null;
                const set = sub.from(sub.u16_(10 + index * 2));
                var lo: usize = 0;
                var hi: usize = set.u16_(0);
                while (lo < hi) {
                    const mid = (lo + hi) / 2;
                    const at = 2 + mid * (2 + size);
                    const g = set.u16_(at);
                    if (g < right) lo = mid + 1 else if (g > right) hi = mid else return valueAdvance(set, at + 2, f1);
                }
                return null;
            },
            2 => {
                const c1 = classOf(sub.from(sub.u16_(8)), left);
                const c2 = classOf(sub.from(sub.u16_(10)), right);
                const n1 = sub.u16_(12);
                const n2 = sub.u16_(14);
                if (c1 >= n1 or c2 >= n2) return null;
                return valueAdvance(sub, 16 + (@as(usize, c1) * n2 + c2) * size, f1);
            },
            else => return null,
        }
    }

    /// The class `GDEF` gives a glyph: 1 base, 2 ligature, 3 mark, 4 component; 0 for none.
    pub fn glyphClass(self: Font, g: u16) u16 {
        const at = self.gdef.u16_(4);
        return if (at == 0) 0 else classOf(self.gdef.from(at), g);
    }

    pub fn isMark(self: Font, g: u16) bool {
        return self.glyphClass(g) == 3;
    }

    pub fn markAttachClass(self: Font, g: u16) u16 {
        const at = self.gdef.u16_(10);
        return if (at == 0) 0 else classOf(self.gdef.from(at), g);
    }

    /// Whether the mark is in one of the sets `GDEF` 1.2 defines.
    pub fn inMarkSet(self: Font, set: u16, g: u16) bool {
        if (self.gdef.u16_(0) != 1 or self.gdef.u16_(2) < 2) return false;
        const at = self.gdef.u16_(12);
        if (at == 0) return false;
        const sets = self.gdef.from(at);
        if (set >= sets.u16_(2)) return false;
        return coverage(sets.from(sets.u32_(4 + @as(usize, set) * 4)), g) != null;
    }

    /// Where `mark` sits on `base`, from the base's origin, by the anchors of `GPOS`. `onto_mark` for a mark
    /// stacked on another mark.
    pub fn markPosition(self: Font, base: u16, mark: u16, onto_mark: bool) ?Position {
        for ([_]*const [4]u8{ if (onto_mark) "mkmk" else "mark", "mark", "abvm", "blwm" }) |feature| {
            var lookups: LookupIterator = .init(self.gpos, feature);
            while (lookups.next()) |lookup| {
                var i: u16 = 0;
                while (lookup.subtable(i)) |sub| : (i += 1) {
                    const kind = lookup.kindOf(i, 9);
                    if (kind != (if (onto_mark) @as(u16, 6) else 4) or sub.u16_(0) != 1) continue;
                    const mi = coverage(sub.from(sub.u16_(2)), mark) orelse continue;
                    const bi = coverage(sub.from(sub.u16_(4)), base) orelse continue;
                    const classes = sub.u16_(6);
                    const marks = sub.from(sub.u16_(8));
                    const bases = sub.from(sub.u16_(10));
                    if (mi >= marks.u16_(0) or bi >= bases.u16_(0)) continue;
                    const class = marks.u16_(2 + mi * 4);
                    if (class >= classes) continue;
                    const mark_anchor = marks.from(marks.u16_(4 + mi * 4));
                    const offset = bases.u16_(2 + (bi * classes + class) * 2);
                    if (offset == 0) continue;
                    const base_anchor = bases.from(offset);
                    return .{
                        .x = @floatFromInt(@as(i32, base_anchor.i16_(2)) - mark_anchor.i16_(2)),
                        .y = @floatFromInt(@as(i32, base_anchor.i16_(4)) - mark_anchor.i16_(4)),
                    };
                }
            }
        }
        return null;
    }

    /// The glyph a single substitution of `feature` gives, as for Arabic joining forms.
    pub fn substitute(self: Font, feature: *const [4]u8, g: u16) ?u16 {
        var lookups: LookupIterator = .init(self.gsub, feature);
        while (lookups.next()) |lookup| {
            var i: u16 = 0;
            while (lookup.subtable(i)) |sub| : (i += 1) {
                if (lookup.kindOf(i, 7) != 1) continue;
                const index = coverage(sub.from(sub.u16_(2)), g) orelse continue;
                if (sub.u16_(0) == 1) return g +% sub.u16_(4);
                if (index < sub.u16_(4)) return sub.u16_(6 + index * 2);
            }
        }
        return null;
    }

    pub const Ligature = struct { glyph: u16, len: usize };

    /// The longest ligature of `feature` that `glyphs` begins with.
    pub fn ligature(self: Font, feature: *const [4]u8, glyphs: []const u16) ?Ligature {
        if (glyphs.len < 2) return null;
        var lookups: LookupIterator = .init(self.gsub, feature);
        while (lookups.next()) |lookup| {
            var i: u16 = 0;
            while (lookup.subtable(i)) |sub| : (i += 1) {
                if (lookup.kindOf(i, 7) != 4) continue;
                const index = coverage(sub.from(sub.u16_(2)), glyphs[0]) orelse continue;
                if (index >= sub.u16_(4)) continue;
                const set = sub.from(sub.u16_(6 + index * 2));
                var best: ?Ligature = null;
                for (0..@min(set.u16_(0), 128)) |k| {
                    const lig = set.from(set.u16_(2 + k * 2));
                    const n: usize = lig.u16_(2);
                    if (n < 2 or n > glyphs.len) continue;
                    for (1..n) |c| {
                        if (lig.u16_(4 + (c - 1) * 2) != glyphs[c]) break;
                    } else if (best == null or n > best.?.len) best = .{ .glyph = lig.u16_(0), .len = n };
                }
                if (best) |b| return b;
            }
        }
        return null;
    }

    pub fn coverage(t: Bytes, g: u16) ?usize {
        var lo: usize = 0;
        var hi: usize = t.u16_(2);
        switch (t.u16_(0)) {
            1 => {
                while (lo < hi) {
                    const mid = (lo + hi) / 2;
                    const have = t.u16_(4 + mid * 2);
                    if (have < g) lo = mid + 1 else if (have > g) hi = mid else return mid;
                }
            },
            2 => {
                while (lo < hi) {
                    const mid = (lo + hi) / 2;
                    const r = 4 + mid * 6;
                    if (t.u16_(r + 2) < g) lo = mid + 1 else if (t.u16_(r) > g) hi = mid else return @as(usize, t.u16_(r + 4)) + g - t.u16_(r);
                }
            },
            else => {},
        }
        return null;
    }

    pub fn classOf(t: Bytes, g: u16) u16 {
        switch (t.u16_(0)) {
            1 => {
                const first = t.u16_(2);
                return if (g >= first and g - first < t.u16_(4)) t.u16_(6 + 2 * @as(usize, g - first)) else 0;
            },
            2 => {
                var lo: usize = 0;
                var hi: usize = t.u16_(2);
                while (lo < hi) {
                    const mid = (lo + hi) / 2;
                    const r = 4 + mid * 6;
                    if (t.u16_(r + 2) < g) lo = mid + 1 else if (t.u16_(r) > g) hi = mid else return t.u16_(r + 4);
                }
                return 0;
            },
            else => return 0,
        }
    }
};

const Lookup = struct {
    table: Bytes,

    fn subtable(self: Lookup, i: u16) ?Bytes {
        if (i >= @min(self.table.u16_(4), 256)) return null;
        var sub = self.table.from(self.table.u16_(6 + @as(usize, i) * 2));
        const kind = self.table.u16_(0);
        // Extension subtables (type 7 in GSUB, 9 in GPOS) point further on.
        if ((kind == 7 or kind == 9) and sub.u16_(0) == 1) {
            const inner = sub.u16_(2);
            if (inner != 7 and inner != 9) sub = sub.from(sub.u32_(4));
        }
        return sub;
    }

    fn kindOf(self: Lookup, i: u16, extension: u16) u16 {
        const kind = self.table.u16_(0);
        if (kind != extension) return kind;
        return self.table.from(self.table.u16_(6 + @as(usize, i) * 2)).u16_(2);
    }
};

/// The lookups of every feature with a given tag, whichever script lists it.
const LookupIterator = struct {
    features: Bytes,
    lookups: Bytes,
    tag: *const [4]u8,
    feature: usize = 0,
    index: usize = 0,
    seen: [32]u16 = undefined,
    n: usize = 0,

    fn init(t: Bytes, tag: *const [4]u8) LookupIterator {
        const ok = t.u16_(0) == 1;
        return .{ .features = if (ok) t.from(t.u16_(6)) else .{ .d = "" }, .lookups = if (ok) t.from(t.u16_(8)) else .{ .d = "" }, .tag = tag };
    }

    fn next(self: *LookupIterator) ?Lookup {
        const total = @min(self.features.u16_(0), 1024);
        while (self.feature < total) {
            const record = 2 + self.feature * 6;
            if (record + 6 <= self.features.d.len and std.mem.eql(u8, self.features.d[record..][0..4], self.tag)) {
                const f = self.features.from(self.features.u16_(record + 4));
                while (self.index < @min(f.u16_(2), 256)) {
                    const i = f.u16_(4 + self.index * 2);
                    self.index += 1;
                    if (i >= self.lookups.u16_(0)) continue;
                    if (std.mem.indexOfScalar(u16, self.seen[0..self.n], i) != null) continue;
                    if (self.n == self.seen.len) return null;
                    self.seen[self.n] = i;
                    self.n += 1;
                    return .{ .table = self.lookups.from(self.lookups.u16_(2 + @as(usize, i) * 2)) };
                }
            }
            self.feature += 1;
            self.index = 0;
        }
        return null;
    }
};

// ----- CFF -----

const Index = struct {
    data: Bytes,
    count: u32,
    off_size: u8,
    /// Where the whole INDEX ends.
    end: usize,

    fn read(b: Bytes, at: usize) Index {
        const count: u32 = b.u16_(at);
        if (count == 0) return .{ .data = .{ .d = "" }, .count = 0, .off_size = 1, .end = at + 2 };
        const off_size = b.u8_(at + 2);
        var self: Index = .{ .data = b.from(at), .count = count, .off_size = off_size, .end = b.d.len };
        if (off_size < 1 or off_size > 4) {
            self.count = 0;
            return self;
        }
        self.end = at + self.base() + self.offset(count);
        return self;
    }

    fn base(self: Index) usize {
        return 3 + (@as(usize, self.count) + 1) * self.off_size - 1;
    }

    fn offset(self: Index, i: u32) usize {
        var v: usize = 0;
        for (0..self.off_size) |k| v = v << 8 | self.data.u8_(3 + @as(usize, i) * self.off_size + k);
        return v;
    }

    fn get(self: Index, i: u32) []const u8 {
        if (i >= self.count) return "";
        const a = self.base() + self.offset(i);
        const b = self.base() + self.offset(i + 1);
        if (b < a or b > self.data.d.len) return "";
        return self.data.d[a..b];
    }
};

/// The value of `operator` in a DICT: its operands.
fn dict(data: []const u8, operator: u16, out: []f64) usize {
    var stack: [48]f64 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    const b: Bytes = .{ .d = data };
    while (i < data.len) {
        const c = data[i];
        var v: f64 = 0;
        if (c <= 21) {
            var op: u16 = c;
            i += 1;
            if (c == 12) {
                op = 1200 + @as(u16, b.u8_(i));
                i += 1;
            }
            if (op == operator) {
                const m = @min(n, out.len);
                @memcpy(out[0..m], stack[0..m]);
                return m;
            }
            n = 0;
            continue;
        } else if (c == 28) {
            v = @floatFromInt(b.i16_(i + 1));
            i += 3;
        } else if (c == 29) {
            v = @floatFromInt(@as(i32, @bitCast(b.u32_(i + 1))));
            i += 5;
        } else if (c == 30) {
            // A real number in nibbles; no operator read here takes one.
            i += 1;
            while (i < data.len) : (i += 1) {
                if (data[i] & 0x0f == 0x0f or data[i] >> 4 == 0x0f) break;
            }
            i += 1;
        } else if (c >= 32 and c <= 246) {
            v = @floatFromInt(@as(i32, c) - 139);
            i += 1;
        } else if (c >= 247 and c <= 250) {
            v = @floatFromInt((@as(i32, c) - 247) * 256 + b.u8_(i + 1) + 108);
            i += 2;
        } else if (c >= 251 and c <= 254) {
            v = @floatFromInt(-(@as(i32, c) - 251) * 256 - b.u8_(i + 1) - 108);
            i += 2;
        } else {
            i += 1;
            continue;
        }
        if (n < stack.len) {
            stack[n] = v;
            n += 1;
        }
    }
    return 0;
}

const Cff = struct {
    data: Bytes,
    char_strings: Index,
    global: Index,
    local: Index,
    /// For CID-keyed fonts: each font DICT has subroutines of its own.
    fd_array: ?Index = null,
    fd_select: usize = 0,

    fn offsetOf(v: f64, len: usize) usize {
        return if (v >= 0 and v <= @as(f64, @floatFromInt(len))) @intFromFloat(v) else len;
    }

    fn privateSubrs(data: Bytes, font_dict: []const u8) Index {
        var v: [2]f64 = undefined;
        const none: Index = .{ .data = .{ .d = "" }, .count = 0, .off_size = 1, .end = 0 };
        if (dict(font_dict, 18, &v) != 2) return none;
        const size = offsetOf(v[0], data.d.len);
        const at = offsetOf(v[1], data.d.len);
        const private = data.d[at..][0..@min(size, data.d.len - at)];
        var s: [1]f64 = undefined;
        if (dict(private, 19, &s) != 1) return none;
        return Index.read(data, at + offsetOf(s[0], data.d.len));
    }

    fn parse(data: Bytes) ?Cff {
        const header = data.u8_(2);
        const names = Index.read(data, header);
        const tops = Index.read(data, names.end);
        const strings = Index.read(data, tops.end);
        const global = Index.read(data, strings.end);
        const top = tops.get(0);
        var v: [1]f64 = undefined;
        if (dict(top, 17, &v) != 1) return null;
        var self: Cff = .{
            .data = data,
            .char_strings = Index.read(data, offsetOf(v[0], data.d.len)),
            .global = global,
            .local = privateSubrs(data, top),
        };
        if (dict(top, 1236, &v) == 1) {
            self.fd_array = Index.read(data, offsetOf(v[0], data.d.len));
            if (dict(top, 1237, &v) == 1) self.fd_select = offsetOf(v[0], data.d.len);
        }
        return self;
    }

    fn subrsFor(self: Cff, g: u16) Index {
        const array = self.fd_array orelse return self.local;
        const t = self.data.from(self.fd_select);
        var fd: u32 = 0;
        if (t.u8_(0) == 0) {
            fd = t.u8_(1 + @as(usize, g));
        } else if (t.u8_(0) == 3) {
            var i: usize = 0;
            const n = t.u16_(1);
            while (i < n) : (i += 1) {
                if (g >= t.u16_(3 + i * 3) and g < t.u16_(6 + i * 3)) {
                    fd = t.u8_(5 + i * 3);
                    break;
                }
            }
        }
        return privateSubrs(self.data, array.get(fd));
    }

    fn outline(self: Cff, gpa: Allocator, g: u16, matrix: Matrix, out: *Outline) Allocator.Error!void {
        _ = gpa;
        var machine: Machine = .{ .cff = self, .local = self.subrsFor(g), .matrix = matrix, .out = out };
        try machine.run(self.char_strings.get(g), 0);
        if (machine.open) try out.close();
    }

    /// The Type 2 charstring interpreter.
    const Machine = struct {
        cff: Cff,
        local: Index,
        matrix: Matrix,
        out: *Outline,
        stack: [48]f64 = undefined,
        n: usize = 0,
        x: f64 = 0,
        y: f64 = 0,
        stems: usize = 0,
        have_width: bool = false,
        open: bool = false,
        done: bool = false,
        budget: u32 = 100_000,

        fn bias(index: Index) i64 {
            return if (index.count < 1240) 107 else if (index.count < 33900) 1131 else 32768;
        }

        /// The first operator that clears the stack may carry the width before its own operands.
        fn takeWidth(self: *Machine, extra: bool) void {
            if (!self.have_width and extra and self.n > 0) {
                std.mem.copyForwards(f64, self.stack[0 .. self.n - 1], self.stack[1..self.n]);
                self.n -= 1;
            }
            self.have_width = true;
        }

        fn move(self: *Machine, dx: f64, dy: f64) Allocator.Error!void {
            if (self.open) try self.out.close();
            self.x += dx;
            self.y += dy;
            try self.out.moveTo(self.matrix.apply(.{ .x = self.x, .y = self.y }));
            self.open = true;
        }

        fn line(self: *Machine, dx: f64, dy: f64) Allocator.Error!void {
            self.x += dx;
            self.y += dy;
            try self.out.lineTo(self.matrix.apply(.{ .x = self.x, .y = self.y }));
        }

        fn curve(self: *Machine, dxa: f64, dya: f64, dxb: f64, dyb: f64, dxc: f64, dyc: f64) Allocator.Error!void {
            const a: Point = .{ .x = self.x + dxa, .y = self.y + dya };
            const b: Point = .{ .x = a.x + dxb, .y = a.y + dyb };
            self.x = b.x + dxc;
            self.y = b.y + dyc;
            try self.out.cubicTo(self.matrix.apply(a), self.matrix.apply(b), self.matrix.apply(.{ .x = self.x, .y = self.y }));
        }

        fn run(self: *Machine, code: []const u8, depth: u8) Allocator.Error!void {
            const b: Bytes = .{ .d = code };
            var i: usize = 0;
            while (i < code.len and !self.done) {
                if (self.budget == 0) return;
                self.budget -= 1;
                const c = code[i];
                i += 1;
                if (c >= 32 or c == 28) {
                    var v: f64 = 0;
                    if (c == 28) {
                        v = @floatFromInt(b.i16_(i));
                        i += 2;
                    } else if (c < 247) {
                        v = @floatFromInt(@as(i32, c) - 139);
                    } else if (c < 251) {
                        v = @floatFromInt((@as(i32, c) - 247) * 256 + b.u8_(i) + 108);
                        i += 1;
                    } else if (c < 255) {
                        v = @floatFromInt(-(@as(i32, c) - 251) * 256 - b.u8_(i) - 108);
                        i += 1;
                    } else {
                        v = @as(f64, @floatFromInt(@as(i32, @bitCast(b.u32_(i))))) / 65536;
                        i += 4;
                    }
                    if (self.n < self.stack.len) {
                        self.stack[self.n] = v;
                        self.n += 1;
                    }
                    continue;
                }
                const s = &self.stack;
                switch (c) {
                    1, 3, 18, 23 => {
                        self.takeWidth(self.n % 2 == 1);
                        self.stems += self.n / 2;
                    },
                    19, 20 => {
                        self.takeWidth(self.n % 2 == 1);
                        self.stems += self.n / 2;
                        i += (self.stems + 7) / 8;
                    },
                    21 => {
                        self.takeWidth(self.n > 2);
                        if (self.n >= 2) try self.move(s[0], s[1]);
                    },
                    22, 4 => {
                        self.takeWidth(self.n > 1);
                        if (self.n >= 1) try if (c == 22) self.move(s[0], 0) else self.move(0, s[0]);
                    },
                    5 => {
                        var k: usize = 0;
                        while (k + 2 <= self.n) : (k += 2) try self.line(s[k], s[k + 1]);
                    },
                    6, 7 => {
                        var horizontal = c == 6;
                        for (s[0..self.n]) |v| {
                            try if (horizontal) self.line(v, 0) else self.line(0, v);
                            horizontal = !horizontal;
                        }
                    },
                    8, 24 => {
                        var k: usize = 0;
                        const tail: usize = if (c == 24) 2 else 0;
                        while (k + 6 + tail <= self.n) : (k += 6) try self.curve(s[k], s[k + 1], s[k + 2], s[k + 3], s[k + 4], s[k + 5]);
                        if (c == 24 and k + 2 <= self.n) try self.line(s[k], s[k + 1]);
                    },
                    25 => {
                        var k: usize = 0;
                        while (k + 8 <= self.n) : (k += 2) try self.line(s[k], s[k + 1]);
                        if (k + 6 <= self.n) try self.curve(s[k], s[k + 1], s[k + 2], s[k + 3], s[k + 4], s[k + 5]);
                    },
                    26, 27 => {
                        var k: usize = self.n % 2;
                        var other: f64 = if (k == 1) s[0] else 0;
                        while (k + 4 <= self.n) : (k += 4) {
                            try if (c == 26) self.curve(other, s[k], s[k + 1], s[k + 2], 0, s[k + 3]) else self.curve(s[k], other, s[k + 1], s[k + 2], s[k + 3], 0);
                            other = 0;
                        }
                    },
                    30, 31 => {
                        var k: usize = 0;
                        var horizontal = c == 31;
                        while (k + 4 <= self.n) : (k += 4) {
                            const last: f64 = if (self.n - k == 5) s[k + 4] else 0;
                            try if (horizontal) self.curve(s[k], 0, s[k + 1], s[k + 2], last, s[k + 3]) else self.curve(0, s[k], s[k + 1], s[k + 2], s[k + 3], last);
                            horizontal = !horizontal;
                        }
                    },
                    10, 29 => {
                        if (self.n == 0 or depth >= 10) return;
                        self.n -= 1;
                        const index = if (c == 10) self.local else self.cff.global;
                        const which = @as(i64, @intFromFloat(std.math.clamp(s[self.n], -65536, 65536))) + bias(index);
                        if (which < 0 or which >= index.count) return;
                        try self.run(index.get(@intCast(which)), depth + 1);
                        continue;
                    },
                    11 => return,
                    14 => {
                        self.takeWidth(self.n == 1 or self.n == 5);
                        self.done = true;
                    },
                    12 => {
                        const op = b.u8_(i);
                        i += 1;
                        if (op == 34 and self.n >= 7) {
                            try self.curve(s[0], 0, s[1], s[2], s[3], 0);
                            try self.curve(s[4], 0, s[5], -s[2], s[6], 0);
                        } else if (op == 35 and self.n >= 12) {
                            try self.curve(s[0], s[1], s[2], s[3], s[4], s[5]);
                            try self.curve(s[6], s[7], s[8], s[9], s[10], s[11]);
                        } else if (op == 36 and self.n >= 9) {
                            try self.curve(s[0], s[1], s[2], s[3], s[4], 0);
                            try self.curve(s[5], 0, s[6], s[7], s[8], -(s[1] + s[3] + s[7]));
                        } else if (op == 37 and self.n >= 11) {
                            const dx = s[0] + s[2] + s[4] + s[6] + s[8];
                            const dy = s[1] + s[3] + s[5] + s[7] + s[9];
                            try self.curve(s[0], s[1], s[2], s[3], s[4], s[5]);
                            if (@abs(dx) > @abs(dy)) try self.curve(s[6], s[7], s[8], s[9], s[10], -dy) else try self.curve(s[6], s[7], s[8], s[9], -dx, s[10]);
                        }
                    },
                    else => {},
                }
                self.n = 0;
            }
        }
    };
};

test "garbage is not a font, and damage does not crash" {
    const t = std.testing;
    try t.expectError(error.NotFont, Font.parse("hello world!", 0));
    var prng = std.Random.DefaultPrng.init(9);
    var buf: [600]u8 = undefined;
    for (0..3000) |_| {
        prng.random().bytes(&buf);
        // A directory that points into the noise.
        @memcpy(buf[0..6], "\x00\x01\x00\x00\x00\x07");
        for ([_]*const [4]u8{ "head", "maxp", "cmap", "glyf", "loca", "hmtx", "GPOS" }, 0..) |tag, i| {
            const e = 12 + i * 16;
            @memcpy(buf[e..][0..4], tag);
            std.mem.writeInt(u32, buf[e + 8 ..][0..4], 128 + prng.random().uintLessThan(u32, 400), .big);
            std.mem.writeInt(u32, buf[e + 12 ..][0..4], 200, .big);
        }
        const f = Font.parse(&buf, 0) catch continue;
        var o: Outline = .init(t.allocator);
        defer o.deinit();
        try f.outline(t.allocator, f.glyph('A'), .identity, &o);
        _ = f.kerning(1, 2);
        _ = f.markPosition(1, 2, false);
        _ = f.advance(3);
    }
}
