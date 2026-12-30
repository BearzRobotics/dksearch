// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Glyph substitution as the OpenType `GSUB` table describes it: single, multiple, alternate, ligature, context and
//! chained context lookups, chosen by script and feature (OpenType specification, chapters "GSUB" and "Common
//! table formats"). Reverse chaining (type 8) is not done.
//!
//! The table is untrusted: reads are bounded, contexts nest only so deep, and a run cannot grow without end.

const std = @import("std");
const Allocator = std.mem.Allocator;
const font_ = @import("font.zig");
const Bytes = font_.Bytes;
const Font = font_.Font;

pub const Glyph = struct {
    id: u16,
    /// The first of the characters this came from.
    cluster: u32,
    /// Which of the features that are applied to some glyphs only may change this one.
    mask: u32 = 0,
    /// Matching does not cross from one syllable to another.
    syllable: u32 = 0,
    /// For the caller.
    kind: u8 = 0,
    substituted: bool = false,
};

pub const Buffer = std.ArrayList(Glyph);

/// The features of one script of a font.
pub const Script = struct {
    features: Bytes = .{ .d = "" },
    lookups: Bytes = .{ .d = "" },
    /// The indexes into the feature list that the script's default language uses.
    indices: Bytes = .{ .d = "" },
    count: u16 = 0,

    /// The first of `tags` the table has a script for; null if it has none of them.
    pub fn find(table: Bytes, tags: []const *const [4]u8) ?Script {
        if (table.u16_(0) != 1) return null;
        const scripts = table.from(table.u16_(4));
        for (tags) |tag| {
            for (0..@min(scripts.u16_(0), 256)) |i| {
                const record = 2 + i * 6;
                if (record + 6 > scripts.d.len or !std.mem.eql(u8, scripts.d[record..][0..4], tag)) continue;
                const script = scripts.from(scripts.u16_(record + 4));
                if (script.u16_(0) == 0) continue;
                const language = script.from(script.u16_(0));
                return .{
                    .features = table.from(table.u16_(6)),
                    .lookups = table.from(table.u16_(8)),
                    .indices = language.from(6),
                    .count = @min(language.u16_(4), 512),
                };
            }
        }
        return null;
    }

    /// The lookups of `tags` together, in the order the font lists them.
    pub fn collect(self: Script, tags: []const *const [4]u8, out: []u16) []u16 {
        var n: usize = 0;
        for (0..self.count) |i| {
            const index = self.indices.u16_(i * 2);
            if (index >= self.features.u16_(0)) continue;
            const record = 2 + @as(usize, index) * 6;
            if (record + 6 > self.features.d.len) continue;
            const wanted = for (tags) |tag| {
                if (std.mem.eql(u8, self.features.d[record..][0..4], tag)) break true;
            } else false;
            if (!wanted) continue;
            const feature = self.features.from(self.features.u16_(record + 4));
            for (0..@min(feature.u16_(2), 512)) |k| {
                const lookup = feature.u16_(4 + k * 2);
                if (n < out.len and std.mem.indexOfScalar(u16, out[0..n], lookup) == null) {
                    out[n] = lookup;
                    n += 1;
                }
            }
        }
        std.mem.sort(u16, out[0..n], {}, std.sort.asc(u16));
        return out[0..n];
    }
};

pub const max_lookups = 256;
const max_context = 64;
const max_nesting = 6;

pub const Run = struct {
    gpa: Allocator,
    font: *const Font,
    script: Script,
    glyphs: *Buffer,
    /// The run may not pass this length.
    limit: usize,
    /// Substitutions left; a font cannot make its lookups feed each other for ever.
    budget: u32 = 1 << 16,

    const Lookup = struct {
        table: Bytes,
        kind: u16,
        flag: u16,
        count: u16,
        mark_set: u16,
    };

    fn lookupAt(self: *Run, index: u16) ?Lookup {
        if (index >= self.script.lookups.u16_(0)) return null;
        const t = self.script.lookups.from(self.script.lookups.u16_(2 + @as(usize, index) * 2));
        const count = @min(t.u16_(4), 256);
        const flag = t.u16_(2);
        return .{ .table = t, .kind = t.u16_(0), .flag = flag, .count = count, .mark_set = if (flag & 0x10 != 0) t.u16_(6 + @as(usize, t.u16_(4)) * 2) else 0 };
    }

    /// Whether the lookup passes over this glyph (the lookup flags).
    fn skips(self: *const Run, lookup: Lookup, id: u16) bool {
        if (lookup.flag & 0xff1e == 0) return false;
        const class = self.font.glyphClass(id);
        if (lookup.flag & 2 != 0 and class == 1) return true;
        if (lookup.flag & 4 != 0 and class == 2) return true;
        if (class != 3) return false;
        if (lookup.flag & 8 != 0) return true;
        if (lookup.flag & 0x10 != 0) return !self.font.inMarkSet(lookup.mark_set, id);
        const attach = lookup.flag >> 8;
        return attach != 0 and self.font.markAttachClass(id) != attach;
    }

    /// Applies each lookup across the run, to the glyphs whose mask has `bit` (all of them when `bit` is zero).
    pub fn apply(self: *Run, lookups: []const u16, bit: u32) Allocator.Error!void {
        for (lookups) |index| {
            const lookup = self.lookupAt(index) orelse continue;
            var i: usize = 0;
            while (i < self.glyphs.items.len) {
                const g = self.glyphs.items[i];
                if ((bit != 0 and g.mask & bit == 0) or self.skips(lookup, g.id)) {
                    i += 1;
                    continue;
                }
                i = (try self.at(lookup, i, 0)) orelse i + 1;
            }
        }
    }

    /// Tries the lookup at position `i`; the position to go on from if it did something.
    fn at(self: *Run, lookup: Lookup, i: usize, depth: u8) Allocator.Error!?usize {
        if (self.budget == 0) return null;
        for (0..lookup.count) |k| {
            var sub = lookup.table.from(lookup.table.u16_(6 + k * 2));
            var kind = lookup.kind;
            if (kind == 7) {
                if (sub.u16_(0) != 1) continue;
                kind = sub.u16_(2);
                sub = sub.from(sub.u32_(4));
            }
            const next = switch (kind) {
                1, 2, 3, 4 => try self.replace(lookup, kind, sub, i),
                5 => try self.context(lookup, sub, i, depth, false),
                6 => try self.context(lookup, sub, i, depth, true),
                else => null,
            };
            if (next) |n| {
                self.budget -= 1;
                return n;
            }
        }
        return null;
    }

    fn replace(self: *Run, lookup: Lookup, kind: u16, sub: Bytes, i: usize) Allocator.Error!?usize {
        const g = &self.glyphs.items[i];
        const covered = Font.coverage(sub.from(sub.u16_(2)), g.id) orelse return null;
        const format = sub.u16_(0);
        switch (kind) {
            1 => {
                g.id = if (format == 1) g.id +% sub.u16_(4) else if (covered < sub.u16_(4)) sub.u16_(6 + covered * 2) else return null;
                g.substituted = true;
                return i + 1;
            },
            // One glyph becomes several, or for alternates the first of them.
            2, 3 => {
                if (covered >= sub.u16_(4)) return null;
                const sequence = sub.from(sub.u16_(6 + covered * 2));
                const n: usize = if (kind == 3) @min(1, sequence.u16_(0)) else sequence.u16_(0);
                if (n == 0 or n > 32 or self.glyphs.items.len + n > self.limit) return null;
                const whole = g.*;
                g.id = sequence.u16_(2);
                g.substituted = true;
                for (1..n) |k| {
                    var more = whole;
                    more.id = sequence.u16_(2 + k * 2);
                    more.substituted = true;
                    try self.glyphs.insert(self.gpa, i + k, more);
                }
                return i + n;
            },
            else => {
                if (covered >= sub.u16_(4)) return null;
                const set = sub.from(sub.u16_(6 + covered * 2));
                // The font lists ligatures best first.
                for (0..@min(set.u16_(0), 512)) |k| {
                    const ligature = set.from(set.u16_(2 + k * 2));
                    const n: usize = ligature.u16_(2);
                    if (n == 0 or n > max_context) continue;
                    var places: [max_context]usize = undefined;
                    places[0] = i;
                    var j = i;
                    const found = for (1..n) |c| {
                        j = self.following(lookup, j, g.syllable) orelse break false;
                        if (self.glyphs.items[j].id != ligature.u16_(4 + (c - 1) * 2)) break false;
                        places[c] = j;
                    } else true;
                    if (!found) continue;
                    g.id = ligature.u16_(0);
                    g.substituted = true;
                    // The parts go; marks passed over stay after the whole.
                    var c = n;
                    while (c > 1) {
                        c -= 1;
                        self.glyphs.items[i].mask |= self.glyphs.items[places[c]].mask;
                        _ = self.glyphs.orderedRemove(places[c]);
                    }
                    return i + 1;
                }
                return null;
            },
        }
    }

    fn following(self: *const Run, lookup: Lookup, from: usize, syllable: u32) ?usize {
        var j = from + 1;
        while (j < self.glyphs.items.len) : (j += 1) {
            const g = self.glyphs.items[j];
            if (g.syllable != syllable) return null;
            if (!self.skips(lookup, g.id)) return j;
        }
        return null;
    }

    fn preceding(self: *const Run, lookup: Lookup, from: usize, syllable: u32) ?usize {
        var j = from;
        while (j > 0) {
            j -= 1;
            const g = self.glyphs.items[j];
            if (g.syllable != syllable) return null;
            if (!self.skips(lookup, g.id)) return j;
        }
        return null;
    }

    /// How the glyphs of a rule are written: as ids, classes or coverage tables.
    const Matcher = struct {
        format: u16,
        sub: Bytes,
        classes: Bytes = .{ .d = "" },

        fn matches(self: Matcher, value: u16, id: u16) bool {
            return switch (self.format) {
                1 => value == id,
                2 => value == Font.classOf(self.classes, id),
                else => Font.coverage(self.sub.from(value), id) != null,
            };
        }
    };

    const Sequence = struct {
        table: Bytes,
        at: usize,
        len: usize,

        fn get(self: Sequence, i: usize) u16 {
            return self.table.u16_(self.at + i * 2);
        }
    };

    /// The parts of one rule. `input` starts with the second glyph, the first being matched already.
    const Rule = struct {
        back: Sequence,
        input: Sequence,
        ahead: Sequence,
        records: Sequence,
    };

    fn context(self: *Run, lookup: Lookup, sub: Bytes, i: usize, depth: u8, chained: bool) Allocator.Error!?usize {
        const id = self.glyphs.items[i].id;
        const format = sub.u16_(0);
        if (format == 3) {
            var r: Rule = undefined;
            var at_: usize = 2;
            if (chained) {
                r.back = .{ .table = sub, .at = at_ + 2, .len = sub.u16_(at_) };
                at_ += 2 + r.back.len * 2;
                const n = sub.u16_(at_);
                if (n == 0) return null;
                r.input = .{ .table = sub, .at = at_ + 4, .len = n - 1 };
                const first = sub.u16_(at_ + 2);
                at_ += 2 + @as(usize, n) * 2;
                r.ahead = .{ .table = sub, .at = at_ + 2, .len = sub.u16_(at_) };
                at_ += 2 + r.ahead.len * 2;
                r.records = .{ .table = sub, .at = at_ + 2, .len = sub.u16_(at_) };
                if (Font.coverage(sub.from(first), id) == null) return null;
            } else {
                const n = sub.u16_(2);
                if (n == 0) return null;
                r = .{
                    .back = .{ .table = sub, .at = 0, .len = 0 },
                    .input = .{ .table = sub, .at = 8, .len = n - 1 },
                    .ahead = .{ .table = sub, .at = 0, .len = 0 },
                    .records = .{ .table = sub, .at = 6 + @as(usize, n) * 2, .len = sub.u16_(4) },
                };
                if (Font.coverage(sub.from(sub.u16_(6)), id) == null) return null;
            }
            const m: Matcher = .{ .format = 3, .sub = sub };
            return self.rule(lookup, r, m, m, m, i, depth);
        }
        if (format != 1 and format != 2) return null;
        const covered = Font.coverage(sub.from(sub.u16_(2)), id) orelse return null;
        var back: Matcher = .{ .format = format, .sub = sub };
        var input = back;
        var ahead = back;
        var set_index = covered;
        var sets_at: usize = 4;
        if (format == 2) {
            if (chained) {
                back.classes = sub.from(sub.u16_(4));
                input.classes = sub.from(sub.u16_(6));
                ahead.classes = sub.from(sub.u16_(8));
                sets_at = 10;
            } else {
                input.classes = sub.from(sub.u16_(4));
                sets_at = 6;
            }
            set_index = Font.classOf(input.classes, id);
        }
        if (set_index >= sub.u16_(sets_at)) return null;
        const offset = sub.u16_(sets_at + 2 + set_index * 2);
        if (offset == 0) return null;
        const set = sub.from(offset);
        for (0..@min(set.u16_(0), 512)) |k| {
            const t = set.from(set.u16_(2 + k * 2));
            var r: Rule = undefined;
            if (chained) {
                var at_: usize = 0;
                r.back = .{ .table = t, .at = 2, .len = t.u16_(0) };
                at_ += 2 + r.back.len * 2;
                const n = t.u16_(at_);
                if (n == 0) continue;
                r.input = .{ .table = t, .at = at_ + 2, .len = n - 1 };
                at_ += @as(usize, n) * 2;
                r.ahead = .{ .table = t, .at = at_ + 2, .len = t.u16_(at_) };
                at_ += 2 + r.ahead.len * 2;
                r.records = .{ .table = t, .at = at_ + 2, .len = t.u16_(at_) };
            } else {
                const n = t.u16_(0);
                if (n == 0) continue;
                r = .{
                    .back = .{ .table = t, .at = 0, .len = 0 },
                    .input = .{ .table = t, .at = 4, .len = n - 1 },
                    .ahead = .{ .table = t, .at = 0, .len = 0 },
                    .records = .{ .table = t, .at = 4 + (@as(usize, n) - 1) * 2, .len = t.u16_(2) },
                };
            }
            if (try self.rule(lookup, r, back, input, ahead, i, depth)) |next| return next;
        }
        return null;
    }

    fn rule(self: *Run, lookup: Lookup, r: Rule, back: Matcher, input: Matcher, ahead: Matcher, i: usize, depth: u8) Allocator.Error!?usize {
        if (r.input.len >= max_context or r.back.len > max_context or r.ahead.len > max_context) return null;
        const syllable = self.glyphs.items[i].syllable;
        var places: [max_context]usize = undefined;
        places[0] = i;
        var j = i;
        for (0..r.input.len) |k| {
            j = self.following(lookup, j, syllable) orelse return null;
            if (!input.matches(r.input.get(k), self.glyphs.items[j].id)) return null;
            places[k + 1] = j;
        }
        var end = j + 1;
        for (0..r.ahead.len) |k| {
            j = self.following(lookup, j, syllable) orelse return null;
            if (!ahead.matches(r.ahead.get(k), self.glyphs.items[j].id)) return null;
        }
        j = i;
        for (0..r.back.len) |k| {
            j = self.preceding(lookup, j, syllable) orelse return null;
            if (!back.matches(r.back.get(k), self.glyphs.items[j].id)) return null;
        }
        if (depth >= max_nesting) return end;
        const count = r.input.len + 1;
        for (0..@min(r.records.len, max_context)) |k| {
            const which = r.records.get(k * 2);
            const nested = self.lookupAt(r.records.get(k * 2 + 1)) orelse continue;
            if (which >= count or places[which] >= self.glyphs.items.len) continue;
            const before = self.glyphs.items.len;
            _ = try self.at(nested, places[which], depth + 1);
            // What follows moves by however much the run grew or shrank.
            const grown = @as(isize, @intCast(self.glyphs.items.len)) - @as(isize, @intCast(before));
            if (grown != 0) {
                for (places[which + 1 .. count]) |*p| p.* = @intCast(@max(0, @as(isize, @intCast(p.*)) + grown));
                end = @intCast(@max(@as(isize, @intCast(i)) + 1, @as(isize, @intCast(end)) + grown));
            }
        }
        return end;
    }
};

/// Whether the lookups of a feature would change this sequence of glyphs standing alone.
pub fn wouldChange(gpa: Allocator, font: *const Font, script: Script, tags: []const *const [4]u8, ids: []const u16) Allocator.Error!bool {
    var store: [max_lookups]u16 = undefined;
    const lookups = script.collect(tags, &store);
    if (lookups.len == 0) return false;
    var glyphs: Buffer = .empty;
    defer glyphs.deinit(gpa);
    for (ids) |id| try glyphs.append(gpa, .{ .id = id, .cluster = 0 });
    var run: Run = .{ .gpa = gpa, .font = font, .script = script, .glyphs = &glyphs, .limit = 16, .budget = 64 };
    try run.apply(lookups, 0);
    for (glyphs.items) |g| if (g.substituted) return true;
    return false;
}

fn word(list: *std.ArrayList(u8), a: Allocator, values: []const u16) !void {
    for (values) |v| try list.appendSlice(a, &.{ @intCast(v >> 8), @intCast(v & 255) });
}

/// An invented `GSUB`: script `test` with three features. `liga` makes 1 2 into 9; `calt` turns 3 into 4 when 1
/// comes before it (a chained context calling the single substitution); `ccmp` splits 5 into 6 7.
fn sampleTable(a: Allocator) ![]const u8 {
    var t: std.ArrayList(u8) = .empty;
    // Header: version, then where the script (10), feature (34) and lookup (72) lists are.
    try word(&t, a, &.{ 1, 0, 10, 34, 72 });
    // One script, whose default language system, at +4 in its table, has three features.
    try word(&t, a, &.{ 1, 0x7465, 0x7374, 8, 4, 0, 0, 0xffff, 3, 0, 1, 2 });
    // Three records, then three feature tables of one lookup each.
    try word(&t, a, &.{ 3, 0x6c69, 0x6761, 20, 0x6361, 0x6c74, 26, 0x6363, 0x6d70, 32 });
    try word(&t, a, &.{ 0, 1, 0, 0, 1, 1, 0, 1, 2 });
    // Four lookups at +10, +42, +80 and +108; the last is only called from the context.
    try word(&t, a, &.{ 4, 10, 42, 80, 108 });
    // Ligature: coverage {1}, one set of one ligature, 9 from 1 2.
    try word(&t, a, &.{ 4, 0, 1, 8, 1, 18, 1, 8, 1, 4, 9, 2, 2, 1, 1, 1 });
    // Chained context, format 3: backtrack {1}, input {3}, no lookahead, lookup 3 at 0.
    try word(&t, a, &.{ 6, 0, 1, 8, 3, 1, 18, 1, 24, 0, 1, 0, 3, 1, 1, 1, 1, 1, 3 });
    // Multiple: 5 becomes 6 7.
    try word(&t, a, &.{ 2, 0, 1, 8, 1, 14, 1, 8, 2, 6, 7, 1, 1, 5 });
    // Single, format 2: 3 becomes 4.
    try word(&t, a, &.{ 1, 0, 1, 8, 2, 8, 1, 4, 1, 1, 3 });
    return t.items;
}

fn runSample(a: Allocator, table: []const u8, ids: []const u16) !Buffer {
    const font: Font = .{ .data = .{ .d = "" }, .gsub = .{ .d = table } };
    const script = Script.find(font.gsub, &.{"test"}) orelse Script{};
    var glyphs: Buffer = .empty;
    for (ids, 0..) |id, i| try glyphs.append(a, .{ .id = id, .cluster = @intCast(i) });
    var run: Run = .{ .gpa = a, .font = &font, .script = script, .glyphs = &glyphs, .limit = 64 };
    var store: [max_lookups]u16 = undefined;
    for ([_]*const [4]u8{ "ccmp", "liga", "calt" }) |tag| try run.apply(script.collect(&.{tag}, &store), 0);
    return glyphs;
}

test "ligature, chained context and multiple substitution" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const table = try sampleTable(a);
    const cases = [_]struct { []const u16, []const u16 }{
        .{ &.{ 1, 2, 2 }, &.{ 9, 2 } },
        .{ &.{ 1, 3, 3 }, &.{ 1, 4, 3 } },
        .{ &.{ 8, 5, 8 }, &.{ 8, 6, 7, 8 } },
    };
    for (cases) |case| {
        const got = try runSample(a, table, case[0]);
        try std.testing.expectEqual(case[1].len, got.items.len);
        for (case[1], got.items) |want, g| try std.testing.expectEqual(want, g.id);
    }
}

test "a damaged table substitutes something or nothing" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const good = try sampleTable(ar.allocator());
    var random: std.Random.DefaultPrng = .init(1);
    const r = random.random();
    var round: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer round.deinit();
    for (0..3000) |_| {
        _ = round.reset(.retain_capacity);
        const bad = try round.allocator().dupe(u8, good);
        for (0..r.intRangeAtMost(usize, 1, 12)) |_| bad[r.uintLessThan(usize, bad.len)] = r.int(u8);
        const got = try runSample(round.allocator(), bad[0..r.intRangeAtMost(usize, 0, bad.len)], &.{ 1, 2, 1, 3, 5, 5 });
        try std.testing.expect(got.items.len <= 64);
    }
}
