// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Shaping for the nine scripts of India that share the layout of ISCII: Devanagari, Bengali, Gurmukhi, Gujarati,
//! Oriya, Tamil, Telugu, Kannada and Malayalam. Syllables are found, reordered and given their forms as the
//! OpenType script development specifications describe
//! (https://learn.microsoft.com/typography/script-development/devanagari and its siblings).
//!
//! This is the common path, not every rule of those documents or of HarfBuzz: no dotted circle is put into a broken
//! syllable, and the older script tags (`deva` and the rest) are served as the newer ones.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Font = @import("font.zig").Font;
const gsub = @import("gsub.zig");

pub const Script = enum(u8) { devanagari, bengali, gurmukhi, gujarati, oriya, tamil, telugu, kannada, malayalam };

pub fn scriptOf(c: u21) ?Script {
    if (c < 0x900 or c > 0xd7f) return null;
    // The dandas serve every script.
    if (c == 0x964 or c == 0x965) return null;
    return @fromBackingInt(@intCast((c - 0x900) / 0x80));
}

/// Whether a character belongs to a run being shaped: the script's own, and the joiners.
pub fn inRun(script: Script, c: u21) bool {
    return c == 0x200c or c == 0x200d or scriptOf(c) == script or c == 0x964 or c == 0x965;
}

const Kind = enum(u8) { consonant, vowel, nukta, halant, matra, modifier, joiner, non_joiner, other };

fn offset(c: u21) u21 {
    return (c - 0x900) % 0x80;
}

fn kindOf(c: u21) Kind {
    if (c == 0x200d) return .joiner;
    if (c == 0x200c) return .non_joiner;
    const script = scriptOf(c) orelse return .other;
    const o = offset(c);
    return switch (o) {
        0x00...0x03 => .modifier,
        0x04...0x14, 0x60, 0x61 => .vowel,
        0x15...0x39, 0x58...0x5f => .consonant,
        0x3c => .nukta,
        0x4d => .halant,
        0x3a, 0x3b, 0x3e...0x4c, 0x4e, 0x4f, 0x55...0x57, 0x62, 0x63 => .matra,
        0x51...0x54 => .modifier,
        0x70, 0x71 => if (script == .bengali and c == 0x9f0 or c == 0x9f1) .consonant else if (script == .gurmukhi) .modifier else .other,
        else => if (script == .malayalam and c >= 0xd7a and c <= 0xd7f) .consonant else .other,
    };
}

fn isRa(c: u21) bool {
    return offset(c) == 0x30 or c == 0x9f0;
}

/// Matras drawn before the consonants they follow in the text.
fn isPreBase(c: u21) bool {
    return switch (c) {
        0x93f, 0x9bf, 0x9c7, 0x9c8, 0xa3f, 0xabf, 0xb47, 0xbc6, 0xbc7, 0xbc8, 0xd46, 0xd47, 0xd48 => true,
        else => false,
    };
}

/// Matras that stand after their consonant, which some scripts put a reph before.
fn isPostBase(c: u21) bool {
    const o = offset(c);
    return o == 0x3e or o == 0x40 or (o >= 0x49 and o <= 0x4c) or c == 0x9d7 or c == 0xb57;
}

/// Telugu and Kannada vowel signs that go on the base itself, ahead of any consonant stacked under it.
fn precedesStack(c: u21) bool {
    return (c >= 0xc3e and c <= 0xc42) or (c >= 0xc46 and c <= 0xc4c) or (c >= 0xcbe and c <= 0xcc2) or (c >= 0xcc6 and c <= 0xccc);
}

/// Matras that Unicode writes as one character and fonts draw as two.
fn parts(c: u21) ?[]const u21 {
    return switch (c) {
        0x9cb => &.{ 0x9c7, 0x9be },
        0x9cc => &.{ 0x9c7, 0x9d7 },
        0xb48 => &.{ 0xb47, 0xb56 },
        0xb4b => &.{ 0xb47, 0xb3e },
        0xb4c => &.{ 0xb47, 0xb57 },
        0xbca => &.{ 0xbc6, 0xbbe },
        0xbcb => &.{ 0xbc7, 0xbbe },
        0xbcc => &.{ 0xbc6, 0xbd7 },
        0xc48 => &.{ 0xc46, 0xc56 },
        0xcc0 => &.{ 0xcbf, 0xcd5 },
        0xcc7 => &.{ 0xcc6, 0xcd5 },
        0xcc8 => &.{ 0xcc6, 0xcd6 },
        0xcca => &.{ 0xcc6, 0xcc2 },
        0xccb => &.{ 0xcc6, 0xcc2, 0xcd5 },
        0xd4a => &.{ 0xd46, 0xd3e },
        0xd4b => &.{ 0xd47, 0xd3e },
        0xd4c => &.{ 0xd46, 0xd57 },
        else => null,
    };
}

const Char = struct { c: u21, cluster: u32 };

/// The end of the syllable that starts at `start`: consonants joined by halants, then matras and modifiers.
fn syllableEnd(chars: []const Char, start: usize) usize {
    var i = start;
    const first = kindOf(chars[i].c);
    i += 1;
    if (first != .consonant and first != .vowel) return i;
    while (i < chars.len) {
        switch (kindOf(chars[i].c)) {
            .nukta, .matra, .modifier => i += 1,
            .halant => {
                i += 1;
                var joined = i;
                while (joined < chars.len and (kindOf(chars[joined].c) == .joiner or kindOf(chars[joined].c) == .non_joiner)) joined += 1;
                // A non-joiner keeps the halant showing and ends the syllable there.
                if (i < chars.len and kindOf(chars[i].c) == .non_joiner) return joined;
                if (joined < chars.len and kindOf(chars[joined].c) == .consonant) i = joined + 1 else return joined;
            },
            .joiner, .non_joiner => i += 1,
            .consonant, .vowel, .other => break,
        }
    }
    return i;
}

/// Features given only to the glyphs they are meant for.
const Mask = struct {
    const rphf: u32 = 1;
    const half: u32 = 2;
    const blwf: u32 = 4;
    const pstf: u32 = 8;
    const init: u32 = 16;
};

/// What a glyph is while it may still move.
const Role = enum(u8) { plain, pre_matra, reph, halant, base, post_matra, modifier, before_stack, pref };

/// The glyphs of `codepoints`, a run of one script. Each carries the index, within the run, of the first character
/// of its syllable.
pub fn shape(gpa: Allocator, font: *const Font, script: Script, codepoints: []const u21) Allocator.Error!gsub.Buffer {
    var chars: std.ArrayList(Char) = .empty;
    defer chars.deinit(gpa);
    for (codepoints, 0..) |c, i| {
        if (parts(c)) |list| {
            // Only if the font can draw the parts.
            const whole = for (list) |p| {
                if (font.glyph(p) == 0) break true;
            } else false;
            if (!whole) {
                for (list) |p| try chars.append(gpa, .{ .c = p, .cluster = @intCast(i) });
                continue;
            }
        }
        try chars.append(gpa, .{ .c = c, .cluster = @intCast(i) });
    }

    var out: gsub.Buffer = .empty;
    errdefer out.deinit(gpa);
    const tags: []const *const [4]u8 = switch (script) {
        .devanagari => &.{ "dev2", "deva" },
        .bengali => &.{ "bng2", "beng" },
        .gurmukhi => &.{ "gur2", "guru" },
        .gujarati => &.{ "gjr2", "gujr" },
        .oriya => &.{ "ory2", "orya" },
        .tamil => &.{ "tml2", "taml" },
        .telugu => &.{ "tel2", "telu" },
        .kannada => &.{ "knd2", "knda" },
        .malayalam => &.{ "mlm2", "mlym" },
    };
    const table = gsub.Script.find(font.gsub, tags) orelse gsub.Script.find(font.gsub, &.{"DFLT"}) orelse gsub.Script{};
    const halant_char: u21 = 0x94d + @as(u21, @backingInt(script)) * 0x80;
    const halant = font.glyph(halant_char);

    var start: usize = 0;
    var syllable: u32 = 0;
    while (start < chars.items.len) : (syllable += 1) {
        const end = syllableEnd(chars.items, start);
        const piece = chars.items[start..end];
        start = end;

        // A leading Ra and halant before another consonant becomes a reph, drawn later on.
        var reph = false;
        if (piece.len > 2 and isRa(piece[0].c) and kindOf(piece[1].c) == .halant and kindOf(piece[2].c) == .consonant) {
            reph = try gsub.wouldChange(gpa, font, table, &.{"rphf"}, &.{ font.glyph(piece[0].c), font.glyph(piece[1].c) });
        }
        // The base: the last consonant that has no form below or after another.
        var base: ?usize = null;
        var i = piece.len;
        while (i > 0) {
            i -= 1;
            const kind = kindOf(piece[i].c);
            if (kind != .consonant and kind != .vowel) continue;
            if (reph and i == 0) break;
            base = i;
            if (i == 0 or kindOf(piece[i - 1].c) != .halant) break;
            const pair = [2]u16{ halant, font.glyph(piece[i].c) };
            const older = [2]u16{ pair[1], pair[0] };
            const forms: []const *const [4]u8 = &.{ "blwf", "pstf", "pref" };
            if (!try gsub.wouldChange(gpa, font, table, forms, &pair) and !try gsub.wouldChange(gpa, font, table, forms, &older)) break;
        }

        const first_glyph = out.items.len;
        for (piece, 0..) |ch, k| {
            const kind = kindOf(ch.c);
            var g: gsub.Glyph = .{ .id = font.glyph(ch.c), .cluster = piece[0].cluster, .syllable = syllable };
            var role: Role = .plain;
            if (reph and k < 2) {
                g.mask = Mask.rphf;
                role = .reph;
            } else if (base != null and k < base.?) {
                g.mask = Mask.half | Mask.blwf;
                if (kind == .halant) role = .halant;
            } else if (base != null and k > base.?) {
                g.mask = Mask.blwf | Mask.pstf;
                if (kind == .halant) role = .halant;
            }
            if (base != null and k == base.?) role = .base;
            if (kind == .matra) role = if (isPreBase(ch.c)) .pre_matra else if (precedesStack(ch.c)) .before_stack else if (isPostBase(ch.c)) .post_matra else .plain;
            if (kind == .modifier) role = .modifier;
            g.kind = @backingInt(role);
            // Joiners have done their work and are not drawn.
            if (kind == .joiner or kind == .non_joiner) {
                if (k > 0 and kind == .non_joiner) {
                    // No half form before it.
                    for (out.items[first_glyph..]) |*before| before.mask &= ~Mask.half;
                }
                continue;
            }
            try out.append(gpa, g);
        }
        // A matra that is drawn first goes to the front of the syllable for now.
        var at = first_glyph;
        while (at < out.items.len) : (at += 1) {
            if (out.items[at].kind != @backingInt(Role.pre_matra)) continue;
            const matra = out.orderedRemove(at);
            var front = first_glyph;
            while (front < at and out.items[front].kind == @backingInt(Role.pre_matra)) front += 1;
            try out.insert(gpa, front, matra);
        }
    }

    var run: gsub.Run = .{ .gpa = gpa, .font = font, .script = table, .glyphs = &out, .limit = chars.items.len * 3 + 32 };
    var store: [gsub.max_lookups]u16 = undefined;
    // The basic forms, one feature at a time.
    const basic = [_]struct { *const [4]u8, u32 }{
        .{ "locl", 0 },         .{ "ccmp", 0 },         .{ "nukt", 0 },         .{ "akhn", 0 },
        .{ "rphf", Mask.rphf }, .{ "rkrf", 0 },         .{ "pref", Mask.pstf }, .{ "blwf", Mask.blwf },
        .{ "abvf", Mask.pstf }, .{ "half", Mask.half }, .{ "pstf", Mask.pstf }, .{ "vatu", 0 },
        .{ "cjct", 0 },
    };
    for (basic) |step| {
        const lookups = table.collect(&.{step[0]}, &store);
        const forming = std.mem.eql(u8, step[0], "pref");
        if (forming) for (out.items) |*g| {
            if (g.mask & Mask.pstf != 0) g.substituted = false;
        };
        try run.apply(lookups, step[1]);
        if (forming) for (out.items) |*g| {
            if (g.mask & Mask.pstf != 0 and g.substituted) g.kind = @backingInt(Role.pref);
        };
    }

    reorder(out.items, script, halant);

    // Bengali has a form of its own for a matra that begins a word.
    if (out.items.len > 0 and out.items[0].kind == @backingInt(Role.pre_matra)) {
        out.items[0].mask |= Mask.init;
        try run.apply(table.collect(&.{"init"}, &store), Mask.init);
    }
    // What is left applies all together, in the font's order.
    try run.apply(table.collect(&.{ "pres", "abvs", "blws", "psts", "haln", "calt", "clig", "liga" }, &store), 0);
    return out;
}

/// Puts the pre-base matra after the last halant that still shows before the base, a pre-base form in front of the
/// base, the signs of Telugu and Kannada next to it, and the reph where its script draws it.
fn reorder(glyphs: []gsub.Glyph, script: Script, halant: u16) void {
    var start: usize = 0;
    while (start < glyphs.len) {
        var end = start + 1;
        while (end < glyphs.len and glyphs[end].syllable == glyphs[start].syllable) end += 1;
        const piece = glyphs[start..end];
        start = end;

        if (piece[0].kind == @backingInt(Role.pre_matra)) {
            var after: ?usize = null;
            for (piece[1..], 1..) |g, i| {
                if (g.kind == @backingInt(Role.base)) break;
                if (g.id == halant and !g.substituted) after = i;
            }
            if (after) |a| std.mem.rotate(gsub.Glyph, piece[0 .. a + 1], 1);
        }

        // What stacks under the base gives way to the signs written on the base.
        var base_at: ?usize = for (piece, 0..) |g, i| {
            if (g.kind == @backingInt(Role.base)) break i;
        } else null;
        if (base_at) |b| {
            var next = b + 1;
            for (b + 1..piece.len) |i| {
                if (piece[i].kind != @backingInt(Role.before_stack)) continue;
                std.mem.rotate(gsub.Glyph, piece[next .. i + 1], i - next);
                next += 1;
            }
            // A pre-base form, `ra` in Malayalam and Telugu, is drawn before the base.
            for (b + 1..piece.len) |i| {
                if (piece[i].kind != @backingInt(Role.pref)) continue;
                std.mem.rotate(gsub.Glyph, piece[b .. i + 1], i - b);
                base_at = b + 1;
                break;
            }
        }

        // A reph is the two glyphs made one.
        const at = for (piece, 0..) |g, i| {
            if (g.kind == @backingInt(Role.reph) and g.substituted) break i;
        } else continue;
        var to = at + 1;
        while (to < piece.len) : (to += 1) {
            const role: Role = @fromBackingInt(@intCast(piece[to].kind));
            if (role == .modifier) break;
            if (role == .post_matra and (script == .bengali or script == .gurmukhi or script == .oriya)) break;
        }
        std.mem.rotate(gsub.Glyph, piece[at..to], 1);
    }
}

test "syllables are consonants joined by halants, with what follows them" {
    const t = std.testing;
    // ka virama ssa i-matra | ta | a anusvara
    const text = [_]u21{ 0x915, 0x94d, 0x937, 0x93f, 0x924, 0x905, 0x902 };
    var chars: [text.len]Char = undefined;
    for (&chars, text, 0..) |*c, v, i| c.* = .{ .c = v, .cluster = @intCast(i) };
    try t.expectEqual(@as(usize, 4), syllableEnd(&chars, 0));
    try t.expectEqual(@as(usize, 5), syllableEnd(&chars, 4));
    try t.expectEqual(@as(usize, 7), syllableEnd(&chars, 5));
    try t.expectEqual(Script.tamil, scriptOf(0xb95).?);
    try t.expect(scriptOf('a') == null and scriptOf(0x964) == null and inRun(.bengali, 0x964));
}
