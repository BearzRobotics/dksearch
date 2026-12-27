// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Whether a declaration's value is one its property takes. One that is not is
//! dropped when the sheet is read, so that an earlier declaration still wins
//! (CSS Syntax 3 §9, and the grammar of each property).
//!
//! Values containing `var()` are only judged once substituted.

const std = @import("std");
const mem = std.mem;

const css = @import("../css/parser.zig");
const values = @import("values.zig");
const layout = @import("layout.zig");
const grammar = layout.grammar;
const Property = @import("style.zig").Property;
const shorthand = @import("shorthand.zig");
const Viewport = @import("media.zig").Viewport;
const Units = values.Units;

/// More parts than any single property here takes, `content`, `font-family`
/// and the counter lists aside.
const max_parts = 8;

fn isSpace(v: css.Value) bool {
    return v == .token and v.token.type == .whitespace;
}

fn ident(v: css.Value) ?[]const u8 {
    return if (v == .token and v.token.type == .ident) v.token.value else null;
}

fn isString(v: css.Value) bool {
    return v == .token and v.token.type == .string;
}

fn isComma(v: css.Value) bool {
    return v == .token and v.token.type == .comma;
}

fn word(v: css.Value, words: []const []const u8) bool {
    const k = ident(v) orelse return false;
    for (words) |w| if (std.ascii.eqlIgnoreCase(k, w)) return true;
    return false;
}

/// The keywords every property takes.
pub fn isWide(v: css.Value) bool {
    return word(v, &.{ "inherit", "initial", "unset", "revert", "revert-layer", "revert-rule" });
}

fn color(v: css.Value) bool {
    return values.color(v) != null or word(v, &.{"currentcolor"});
}

const Sign = enum { any, not_negative };

/// A length, and a percentage where `percent` allows one. A calculation may
/// come out negative; a number written out may not where `sign` says so.
fn length(v: css.Value, units: Units, sign: Sign, percent: bool) bool {
    const l = values.length(v, units) orelse return false;
    if (v == .token) {
        if (!percent and v.token.type == .percentage) return false;
        if (sign == .not_negative and v.token.type != .whitespace and v.token.number < 0) return false;
    } else if (!percent and l != .em) return false;
    return true;
}

fn number(v: css.Value, units: Units, lowest: f64, whole: bool) bool {
    const n = values.number(v, units) orelse return false;
    if (v != .token) return true;
    return n >= lowest and (!whole or v.token.integer);
}

/// `words`, each at most once and in any order, one from each group.
fn oneOfEach(parts: []const css.Value, groups: []const []const []const u8) bool {
    var seen: u32 = 0;
    for (parts) |v| {
        const at = for (groups, 0..) |group, i| {
            if (word(v, group)) break i;
        } else return false;
        const bit = @as(u32, 1) << @intCast(at);
        if (seen & bit != 0) return false;
        seen |= bit;
    }
    return parts.len != 0;
}

/// CSS Display 3 §2.
fn display(parts: []const css.Value) bool {
    if (parts.len == 1 and word(parts[0], &.{
        "none",         "contents",            "inline-block",        "inline-table",       "inline-flex",
        "inline-grid",  "table-row",           "table-row-group",     "table-header-group", "table-footer-group",
        "table-cell",   "table-column",        "table-column-group",  "table-caption",      "ruby-base",
        "ruby-text",    "ruby-base-container", "ruby-text-container", "math",               "-webkit-box",
        "-webkit-flex", "-webkit-inline-box",  "-webkit-inline-flex",
    })) return true;
    const outer = &.{ "block", "inline", "run-in" };
    const inner = &.{ "flow", "flow-root", "table", "flex", "grid", "ruby" };
    if (!oneOfEach(parts, &.{ outer, inner, &.{"list-item"} })) return false;
    // A list item is only of the flow kinds.
    var item = false;
    var other = false;
    for (parts) |v| {
        if (word(v, &.{"list-item"})) item = true;
        if (word(v, &.{ "table", "flex", "grid", "ruby" })) other = true;
    }
    return !(item and other);
}

fn fontFamily(value: []const css.Value) bool {
    var count: usize = 0;
    var quoted = false;
    var only: ?css.Value = null;
    var generic = false;
    var i: usize = 0;
    while (i <= value.len) : (i += 1) {
        if (i == value.len or isComma(value[i])) {
            if (count == 0 and !quoted) return false;
            if (count == 1 and isWide(only.?)) return false;
            if (count == 1 and word(only.?, &.{"default"})) return false;
            if (count > 1 and generic) return false;
            count = 0;
            generic = false;
            quoted = false;
            continue;
        }
        if (isSpace(value[i])) continue;
        if (isString(value[i])) {
            if (quoted or count != 0) return false;
            quoted = true;
        } else if (ident(value[i]) != null) {
            if (quoted) return false;
            count += 1;
            only = value[i];
            if (word(value[i], &.{ "serif", "sans-serif", "monospace", "cursive", "fantasy", "system-ui", "ui-serif", "ui-sans-serif", "ui-monospace", "ui-rounded", "math", "emoji", "fangsong" })) generic = true;
        } else if (value[i] == .group and std.ascii.eqlIgnoreCase(value[i].group.name, "generic")) {
            count += 2;
        } else return false;
    }
    return true;
}

/// `symbols( type? symbol+ )`.
fn symbols(g: *const css.Group) bool {
    var kind: []const u8 = "symbolic";
    var count: usize = 0;
    var first = true;
    for (g.values) |v| {
        if (isSpace(v)) continue;
        if (first and ident(v) != null and word(v, &.{ "cyclic", "numeric", "alphabetic", "symbolic", "fixed" })) {
            kind = ident(v).?;
        } else if (isString(v) or ident(v) != null) {
            count += 1;
        } else return false;
        first = false;
    }
    const least: usize = if (std.ascii.eqlIgnoreCase(kind, "numeric") or std.ascii.eqlIgnoreCase(kind, "alphabetic")) 2 else 1;
    return count >= least;
}

fn counterStyleName(v: css.Value) bool {
    if (ident(v) != null) return !isWide(v) and !word(v, &.{"default"});
    return isString(v) or (v == .group and v.group.open == .function and std.ascii.eqlIgnoreCase(v.group.name, "symbols") and symbols(v.group));
}

fn image(v: css.Value) bool {
    if (v == .token) return v.token.type == .url;
    const name = v.group.name;
    if (v.group.open != .function) return false;
    const names = [_][]const u8{
        "url",                       "linear-gradient",           "radial-gradient",          "conic-gradient",
        "repeating-linear-gradient", "repeating-radial-gradient", "repeating-conic-gradient", "image-set",
        "-webkit-image-set",         "image",                     "cross-fade",               "-webkit-linear-gradient",
        "-webkit-gradient",          "-webkit-radial-gradient",   "-moz-linear-gradient",     "-o-linear-gradient",
    };
    for (names) |n| if (std.ascii.eqlIgnoreCase(name, n)) return true;
    return false;
}

fn contentPart(v: css.Value, alternative: bool) bool {
    if (isString(v)) return true;
    if (v == .group) {
        const g = v.group;
        const all = std.ascii.eqlIgnoreCase(g.name, "counters");
        if (all or std.ascii.eqlIgnoreCase(g.name, "counter")) {
            var arguments: [4]css.Value = undefined;
            var n: usize = 0;
            var comma = true;
            for (g.values) |a| {
                if (isSpace(a)) continue;
                if (isComma(a)) {
                    if (comma) return false;
                    comma = true;
                    continue;
                }
                if (!comma or n == arguments.len) return false;
                comma = false;
                arguments[n] = a;
                n += 1;
            }
            const least: usize = if (all) 2 else 1;
            if (comma or n < least or n > least + 1) return false;
            if (ident(arguments[0]) == null or isWide(arguments[0]) or word(arguments[0], &.{"none"})) return false;
            if (all and !isString(arguments[1])) return false;
            return n == least or (counterStyleName(arguments[least]) and !word(arguments[least], &.{"none"}));
        }
        if (std.ascii.eqlIgnoreCase(g.name, "attr") or std.ascii.eqlIgnoreCase(g.name, "string")) return true;
        if (alternative) return false;
        return image(v) or std.ascii.eqlIgnoreCase(g.name, "leader") or std.ascii.eqlIgnoreCase(g.name, "target-counter") or
            std.ascii.eqlIgnoreCase(g.name, "target-counters") or std.ascii.eqlIgnoreCase(g.name, "target-text") or
            std.ascii.eqlIgnoreCase(g.name, "element") or std.ascii.eqlIgnoreCase(g.name, "content");
    }
    if (alternative) return false;
    return word(v, &.{ "open-quote", "close-quote", "no-open-quote", "no-close-quote" }) or v.token.type == .url;
}

fn content(value: []const css.Value) bool {
    var count: usize = 0;
    var alternative = false;
    var after: usize = 0;
    var only: ?css.Value = null;
    for (value) |v| {
        if (isSpace(v)) continue;
        if (v == .token and v.token.type == .delim and mem.eql(u8, v.token.value, "/")) {
            if (alternative or count == 0) return false;
            alternative = true;
            continue;
        }
        count += 1;
        only = v;
        if (alternative) after += 1;
    }
    if (alternative and after == 0) return false;
    if (count == 1 and word(only.?, &.{ "normal", "none" })) return true;
    var slash = false;
    for (value) |v| {
        if (isSpace(v)) continue;
        if (v == .token and v.token.type == .delim) {
            slash = true;
            continue;
        }
        if (!contentPart(v, slash)) return false;
    }
    return count != 0;
}

fn counters(value: []const css.Value, units: Units, reversed: bool) bool {
    var named = false;
    var count: usize = 0;
    for (value) |v| {
        if (isSpace(v)) continue;
        count += 1;
        if (word(v, &.{"none"})) return count == 1 and for (value) |other| {
            if (!isSpace(other) and !word(other, &.{"none"})) break false;
        } else true;
        if (ident(v) != null) {
            if (isWide(v) or word(v, &.{"default"})) return false;
            named = true;
        } else if (reversed and v == .group and std.ascii.eqlIgnoreCase(v.group.name, "reversed")) {
            var inner: usize = 0;
            for (v.group.values) |x| {
                if (isSpace(x)) continue;
                if (ident(x) == null or isWide(x) or word(x, &.{ "none", "default" })) return false;
                inner += 1;
            }
            if (inner != 1) return false;
            named = true;
        } else {
            if (!named or !number(v, units, -std.math.inf(f64), true)) return false;
            named = false;
        }
    }
    return count != 0;
}

fn quotes(value: []const css.Value) bool {
    var strings: usize = 0;
    var words: usize = 0;
    for (value) |v| {
        if (isSpace(v)) continue;
        if (isString(v)) {
            strings += 1;
        } else if (word(v, &.{ "auto", "none", "match-parent" })) {
            words += 1;
        } else return false;
    }
    return if (words != 0) words == 1 and strings == 0 else strings != 0 and strings % 2 == 0;
}

fn sizing(v: css.Value, units: Units) bool {
    if (word(v, &.{ "min-content", "max-content", "fit-content", "stretch", "contain", "-webkit-fill-available", "-moz-available", "-webkit-min-content", "-webkit-max-content", "-webkit-fit-content", "-moz-min-content", "-moz-max-content", "-moz-fit-content" })) return true;
    if (v == .group and std.ascii.eqlIgnoreCase(v.group.name, "fit-content")) return true;
    return length(v, units, .not_negative, true);
}

fn keywordOf(comptime E: type, v: css.Value) bool {
    return layout.enumValue(E, v) != null;
}

/// Whether `property` takes `value`, which has no white space at either end.
const Dummy = struct {
    a: mem.Allocator,

    fn keep(ctx: *anyopaque, bytes: []const u8) mem.Allocator.Error![]const u8 {
        const d: *Dummy = @ptrCast(@alignCast(ctx));
        const copy_ = try d.a.alignedAlloc(u8, .@"8", bytes.len);
        @memcpy(copy_, bytes);
        return copy_;
    }
};

/// The properties judged here, rather than by reading them into a field.
fn judgedHere(property: Property) bool {
    return switch (property) {
        .display, .font_family, .font_size, .font_weight, .font_style, .color, .text_align, .text_indent, .white_space, .visibility, .text_transform, .direction, .margin_top, .margin_right, .margin_bottom, .margin_left, .break_before, .break_after, .decoration_line, .decoration_style, .decoration_color, .decoration_thickness, .vertical_align, .quotes, .content, .counter_reset, .counter_set, .counter_increment, .page => true,
        .line_height, .letter_spacing, .word_spacing, .font_variant_caps, .font_stretch, .hyphens, .text_align_last, .word_break, .overflow_wrap, .line_break, .writing_mode, .text_orientation, .text_emphasis_style, .text_emphasis_color, .list_style_type, .list_style_position, .widows, .orphans, .tab_size, .border_collapse, .border_spacing, .caption_side => true,
        .padding_top, .padding_right, .padding_bottom, .padding_left, .border_top_width, .border_right_width, .border_bottom_width, .border_left_width, .border_top_style, .border_right_style, .border_bottom_style, .border_left_style, .border_top_color, .border_right_color, .border_bottom_color, .border_left_color, .background_color, .width, .height, .min_width, .min_height, .max_width, .max_height, .box_sizing, .float, .clear, .break_inside, .unicode_bidi => true,
        else => false,
    };
}

/// Whether `property`, a field of `Typography` or `Box`, takes `value`: it is
/// read into a copy.
fn readable(property: Property, value: []const css.Value, units: Units, a: mem.Allocator) bool {
    var dummy: Dummy = .{ .a = a };
    const sink: layout.grammar.Sink = .{ .a = a, .ctx = &dummy, .keep_fn = Dummy.keep };
    // One of each, not one per property: they are large, and so is the list.
    var t: layout.Typography = .{};
    var b: layout.Box = .{};
    switch (property) {
        inline else => |p| {
            const name = @tagName(p);
            if (@hasField(layout.Typography, name)) {
                return layout.set(name, &t, value, units, sink) catch false;
            } else if (@hasField(layout.Box, name)) {
                return layout.set(name, &b, value, units, sink) catch false;
            }
            return false;
        },
    }
}

pub fn valid(property: Property, value: []const css.Value, viewport: ?Viewport, a: mem.Allocator) bool {
    // A logical property takes what its physical one does.
    if (shorthand.standIn(property)) |stand| return valid(stand, value, viewport, a);
    if (property == .white_space_collapse or property == .text_wrap_mode) {
        if (value.len == 1 and isWide(value[0])) return true;
        var one_buffer: [2]css.Value = undefined;
        const parts = grammar.nonSpace(value, &one_buffer) orelse return false;
        if (parts.len != 1) return false;
        if (property == .text_wrap_mode) return word(parts[0], &.{ "wrap", "nowrap" });
        return word(parts[0], &.{ "collapse", "preserve", "preserve-breaks", "break-spaces" });
    }
    if (!judgedHere(property)) {
        if (value.len == 0) return false;
        if (value.len == 1 and isWide(value[0])) return true;
        return readable(property, value, .{ .viewport = viewport }, a);
    }
    if (value.len == 0) return false;
    if (value.len == 1 and isWide(value[0])) return true;
    const units: Units = .{ .viewport = viewport };
    switch (property) {
        .font_family => return fontFamily(value),
        .content => return content(value),
        .counter_reset => return counters(value, units, true),
        .counter_set, .counter_increment => return counters(value, units, false),
        .quotes => return quotes(value),
        else => {},
    }
    var buffer: [max_parts]css.Value = undefined;
    var n: usize = 0;
    for (value) |v| {
        if (isSpace(v)) continue;
        if (n == buffer.len) return false;
        buffer[n] = v;
        n += 1;
    }
    const parts = buffer[0..n];
    const v = parts[0];

    // Those that take more than one part.
    switch (property) {
        .display => return display(parts),
        .vertical_align => {
            if (n == 2 and word(v, &.{ "first", "last" })) return word(parts[1], &.{"baseline"});
            if (n == 2 and word(v, &.{ "baseline", "alphabetic", "central", "center", "ideographic", "mathematical", "hanging" })) return length(parts[1], units, .any, true);
            if (n != 1) return false;
            return word(v, &.{ "baseline", "sub", "super", "text-top", "text-bottom", "middle", "top", "bottom", "-webkit-baseline-middle", "last", "alphabetic", "central", "center", "ideographic", "mathematical", "hanging" }) or length(v, units, .any, true);
        },
        .font_style => return (n == 1 and word(v, &.{ "normal", "italic", "oblique", "left", "right" })) or
            (n == 2 and word(v, &.{"oblique"})),
        .text_indent => {
            var lengths: usize = 0;
            var hanging = false;
            var each = false;
            for (parts) |p| {
                if (length(p, units, .any, true)) {
                    lengths += 1;
                } else if (word(p, &.{"hanging"}) and !hanging) {
                    hanging = true;
                } else if (word(p, &.{"each-line"}) and !each) {
                    each = true;
                } else return false;
            }
            return lengths == 1;
        },
        .text_transform => return (n == 1 and word(v, &.{ "none", "math-auto" })) or
            oneOfEach(parts, &.{ &.{ "capitalize", "uppercase", "lowercase" }, &.{"full-width"}, &.{"full-size-kana"} }),
        .decoration_line => return (n == 1 and word(v, &.{ "none", "spelling-error", "grammar-error" })) or
            oneOfEach(parts, &.{ &.{"underline"}, &.{"overline"}, &.{"line-through"}, &.{"blink"} }),
        .text_emphasis_style => {
            if (n == 1 and (isString(v) or word(v, &.{"none"}))) return true;
            return oneOfEach(parts, &.{ &.{ "filled", "open" }, &.{ "dot", "circle", "double-circle", "triangle", "sesame" } });
        },
        .border_spacing => {
            if (n > 2) return false;
            for (parts) |p| if (!length(p, units, .not_negative, false)) return false;
            return true;
        },
        .list_style_type => return n == 1 and counterStyleName(v),
        .page => return n == 1 and ident(v) != null and !isWide(v),
        else => {},
    }
    if (n != 1) return false;
    return switch (property) {
        .font_size => word(v, &.{ "xx-small", "x-small", "small", "medium", "large", "x-large", "xx-large", "xxx-large", "smaller", "larger", "math", "-webkit-xxx-large" }) or length(v, units, .not_negative, true),
        .font_weight => word(v, &.{ "normal", "bold", "bolder", "lighter" }) or (number(v, units, 1, false) and (v != .token or v.token.number <= 1000)),
        .color, .decoration_color, .text_emphasis_color, .border_top_color, .border_right_color, .border_bottom_color, .border_left_color, .background_color => color(v),
        .text_align => word(v, &.{ "start", "end", "left", "right", "center", "justify", "match-parent", "justify-all", "-webkit-center", "-webkit-left", "-webkit-right" }),
        .white_space => word(v, &.{ "normal", "pre", "nowrap", "pre-wrap", "pre-line", "break-spaces" }),
        .visibility => word(v, &.{ "visible", "hidden", "collapse" }),
        .direction => word(v, &.{ "ltr", "rtl" }),
        .margin_top, .margin_right, .margin_bottom, .margin_left => word(v, &.{"auto"}) or length(v, units, .any, true),
        .break_before, .break_after => word(v, &.{ "auto", "avoid", "always", "all", "avoid-page", "page", "left", "right", "recto", "verso", "avoid-column", "column", "avoid-region", "region" }),
        .vertical_align => word(v, &.{ "baseline", "sub", "super", "text-top", "text-bottom", "middle", "top", "bottom", "-webkit-baseline-middle", "last", "alphabetic", "central", "center", "ideographic", "mathematical", "hanging" }) or length(v, units, .any, true),
        .decoration_style => word(v, &.{ "solid", "double", "dotted", "dashed", "wavy" }),
        .decoration_thickness => word(v, &.{ "auto", "from-font" }) or length(v, units, .any, true),
        .line_height => word(v, &.{"normal"}) or number(v, units, 0, false) or length(v, units, .not_negative, true),
        .letter_spacing, .word_spacing => word(v, &.{"normal"}) or length(v, units, .any, true),
        .font_variant_caps => keywordOf(layout.Caps, v),
        .font_stretch => word(v, &.{ "ultra-condensed", "extra-condensed", "condensed", "semi-condensed", "normal", "semi-expanded", "expanded", "extra-expanded", "ultra-expanded" }) or (v == .token and v.token.type == .percentage and v.token.number >= 0),
        .hyphens => keywordOf(layout.Hyphens, v),
        .text_align_last => keywordOf(layout.AlignLast, v) or word(v, &.{"match-parent"}),
        .word_break => keywordOf(layout.WordBreak, v) or word(v, &.{ "manual", "auto-phrase" }),
        .overflow_wrap => keywordOf(layout.OverflowWrap, v),
        .line_break => keywordOf(layout.LineBreak, v),
        .writing_mode => keywordOf(layout.WritingMode, v) or word(v, &.{ "lr", "lr-tb", "rl", "rl-tb", "tb", "tb-rl" }),
        .text_orientation => keywordOf(layout.TextOrientation, v) or word(v, &.{"sideways-right"}),
        .list_style_position => keywordOf(layout.ListPosition, v),
        .widows, .orphans => number(v, units, 1, true),
        .tab_size => number(v, units, 0, false) or length(v, units, .not_negative, false),
        .border_collapse => keywordOf(layout.BorderCollapse, v),
        .caption_side => keywordOf(layout.CaptionSide, v),
        .padding_top, .padding_right, .padding_bottom, .padding_left => length(v, units, .not_negative, true),
        .border_top_width, .border_right_width, .border_bottom_width, .border_left_width => word(v, &.{ "thin", "medium", "thick" }) or length(v, units, .not_negative, false),
        .border_top_style, .border_right_style, .border_bottom_style, .border_left_style => keywordOf(layout.BorderStyle, v),
        .width, .height, .min_width, .min_height => word(v, &.{"auto"}) or sizing(v, units),
        .max_width, .max_height => word(v, &.{"none"}) or sizing(v, units),
        .box_sizing => keywordOf(layout.BoxSizing, v),
        .float => keywordOf(layout.Float, v),
        .clear => keywordOf(layout.Clear, v),
        .break_inside => keywordOf(layout.BreakInside, v) or word(v, &.{"avoid-region"}),
        .unicode_bidi => keywordOf(layout.UnicodeBidi, v) or word(v, &.{ "-webkit-isolate", "-moz-isolate", "-webkit-isolate-override", "-webkit-plaintext" }),
        .display, .font_family, .font_style, .content, .counter_reset, .counter_set, .counter_increment, .quotes, .text_indent, .text_transform, .decoration_line, .text_emphasis_style, .border_spacing, .list_style_type, .page => unreachable,
        else => unreachable,
    };
}
