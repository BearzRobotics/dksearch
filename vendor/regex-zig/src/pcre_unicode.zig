// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The Unicode data only the `.pcre` dialect uses: the names `\p{..}` takes in
//! PCRE2, the grapheme properties behind `\X`, and the script-run rule of
//! `(*sr:`, all as pcre2pattern(3) and pcre2unicode(3) describe them.

const std = @import("std");
const unicode = @import("unicode.zig");
const utf8 = @import("utf8.zig");
const context = @import("context.zig");

const tables = if (unicode.enabled) @import("pcre_unicode_tables.zig") else struct {};
const Table = unicode.Table;

/// A property: the union of up to four tables and a few single characters.
pub const Property = struct {
    tables: [4]Table = .{ &.{}, &.{}, &.{}, &.{} },
    chars: []const u21 = &.{},
};

fn one(t: Table) Property {
    return .{ .tables = .{ t, &.{}, &.{}, &.{} } };
}

fn category(name: []const u8) Table {
    return unicode.lookupProperty(name).?;
}

fn after(name: []const u8, prefixes: []const []const u8) ?[]const u8 {
    for (prefixes) |prefix| {
        if (name.len > prefix.len and std.mem.startsWith(u8, name, prefix) and
            (name[prefix.len] == ':' or name[prefix.len] == '=')) return name[prefix.len + 1 ..];
    }
    return null;
}

fn lookupScript(name: []const u8) ?Property {
    var buf: [72]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "sc={s}", .{name}) catch return null;
    return one(unicode.lookupProperty(key) orelse return null);
}

/// The property a `\p{..}` name stands for; `name` is lower case with white
/// space, '-' and '_' taken out.
pub fn lookup(name: []const u8) ?Property {
    if (!unicode.enabled) return null;
    if (after(name, &.{ "bc", "bidiclass" })) |v| return one(tables.bidi_class.get(v) orelse return null);
    if (after(name, &.{ "sc", "script" })) |v| return lookupScript(v);
    if (after(name, &.{ "scx", "scriptextensions" })) |v| {
        for ([_][]const u8{ "common", "zyyy", "inherited", "zinh", "qaai", "unknown", "zzzz" }) |s| {
            if (std.mem.eql(u8, v, s)) return lookupScript(v);
        }
        return one(tables.script_extensions.get(v) orelse return null);
    }
    if (name.len == 0 or std.mem.indexOfAny(u8, name, ":=") != null) return null;

    const eql = struct {
        fn f(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.f;
    if (eql(name, "lc") or eql(name, "l&")) return one(category("lc"));
    if (eql(name, "xan")) return .{ .tables = .{ category("l"), category("n"), &.{}, &.{} } };
    if (eql(name, "xwd")) return .{ .tables = .{ category("l"), category("n"), category("mn"), category("pc") } };
    if (eql(name, "xps") or eql(name, "xsp"))
        return .{ .tables = .{ category("z"), &.{ '\t', '\r' }, &.{}, &.{} } };
    if (eql(name, "xuc"))
        return .{ .tables = .{ &.{ 0xA0, 0xD7FF, 0xE000, utf8.max_scalar }, &.{}, &.{}, &.{} }, .chars = &.{ '$', '@', '`' } };
    // General categories go by their short names only.
    if (name.len <= 2) {
        var buf: [8]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "gc={s}", .{name}) catch unreachable;
        if (unicode.lookupProperty(key)) |t| return one(t);
    }
    // These three have no extensions of their own.
    for ([_][]const u8{ "common", "zyyy", "inherited", "zinh", "qaai", "unknown", "zzzz" }) |s| {
        if (eql(name, s)) return lookupScript(name);
    }
    // A script name alone means Script_Extensions (PCRE2 10.40).
    if (tables.script_extensions.get(name)) |t| return one(t);
    return one(tables.binary.get(name) orelse return null);
}

pub const grapheme = if (unicode.enabled) tables.grapheme else struct {
    pub const cr: Table = &.{};
    pub const lf: Table = &.{};
    pub const control: Table = &.{};
    pub const extend: Table = &.{};
    pub const zwj: Table = &.{};
    pub const regional_indicator: Table = &.{};
    pub const prepend: Table = &.{};
    pub const spacing_mark: Table = &.{};
    pub const l: Table = &.{};
    pub const v: Table = &.{};
    pub const t: Table = &.{};
    pub const lv: Table = &.{};
    pub const lvt: Table = &.{};
    pub const extended_pictographic: Table = &.{};
};

// Script ids, in the order the generator fixes.
const common = 0;
const inherited = 1;
const han = 2;
const hiragana = 3;
const katakana = 4;
const hangul = 5;
const bopomofo = 6;
// The combinations with Han that count as scripts of their own.
const japanese = 253;
const korean = 254;
const han_bopomofo = 255;

fn scriptsOf(cp: u21) []const u8 {
    if (!unicode.enabled) return &.{};
    var lo: usize = 0;
    var hi: usize = tables.script_rows.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const row = tables.script_rows[mid];
        if (cp < row.lo) {
            hi = mid;
        } else if (cp > row.hi) {
            lo = mid + 1;
        } else return tables.script_ids[row.start..][0..row.len];
    }
    return &.{};
}

/// The first of the ten digits `cp` belongs to, or null when it is no digit.
fn digitZero(cp: u21) ?u21 {
    if (cp < 0x80) return if (std.ascii.isDigit(@intCast(cp))) '0' else null;
    const t = unicode.digit;
    var i: usize = 0;
    while (i < t.len) : (i += 2) {
        if (cp >= t[i] and cp <= t[i + 1]) return t[i] + (cp - t[i]) / 10 * 10;
    }
    return null;
}

/// Whether `text` is a script run. `utf` false takes each byte as a character.
pub fn isScriptRun(text: []const u8, utf: bool) bool {
    if (!unicode.enabled) return true;
    var possible: std.StaticBitSet(256) = .full;
    var zero: ?u21 = null;
    var count: usize = 0;
    var unknown = false;
    var i: usize = 0;
    while (i < text.len) {
        var cp: u21 = text[i];
        var len: usize = 1;
        if (utf) if (context.decodeAt(text, i)) |d| {
            cp = d.cp;
            len = d.len;
        };
        i += len;
        count += 1;
        const scripts = scriptsOf(cp);
        // An unknown character can only stand alone.
        if (scripts.len == 0) unknown = true;
        if (unknown and count > 1) return false;
        if (digitZero(cp)) |z| {
            if (zero != null and zero != z) return false;
            zero = z;
        }
        if (scripts.len == 0) continue;
        if (scripts.len == 1 and (scripts[0] == common or scripts[0] == inherited)) continue;
        var here: std.StaticBitSet(256) = .empty;
        for (scripts) |s| {
            here.set(s);
            switch (s) {
                han => {
                    here.set(japanese);
                    here.set(korean);
                    here.set(han_bopomofo);
                },
                hiragana, katakana => here.set(japanese),
                hangul => here.set(korean),
                bopomofo => here.set(han_bopomofo),
                else => {},
            }
        }
        possible.setIntersection(here);
        if (possible.count() == 0) return false;
    }
    return true;
}
