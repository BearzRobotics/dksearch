// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! The properties that shape how a box is drawn or animated, and a few that
//! steer a pointer: transforms (CSS Transforms 1 and 2), filters and masking
//! (Filter Effects 1, Masking 1), transitions and animations (CSS Transitions
//! 1 and 2, Animations 1 and 2), containment (Containment 2 and 3), and
//! `font-palette`, `font-variant-alternates`, `margin-trim`, `cursor` and
//! their kin.
//!
//! Nothing here is drawn or run. A value is checked against the grammar of its
//! property, and kept as text in the computed style for whoever draws it; a
//! value the property does not take is dropped like any other. Where a grammar
//! has a long tail (the arguments of `path()`, the stops of `linear()`) the
//! check is of the shape and the kinds of the parts, not of every detail, which
//! is said where it happens.

const std = @import("std");
const mem = std.mem;

const css = @import("../css/parser.zig");
const values = @import("values.zig");
const grammar = @import("grammar.zig");
const Units = values.Units;

const word = grammar.word;
const ident = grammar.ident;
const isSpace = grammar.isSpace;
const isComma = grammar.isComma;

/// The properties of this file.
const names = [_][]const u8{
    "transform",                 "transform_origin",          "transform_box",       "transform_style",
    "translate",                 "rotate",                    "scale",               "perspective",
    "perspective_origin",        "backface_visibility",       "filter",              "backdrop_filter",
    "clip_path",                 "will_change",               "contain",             "content_visibility",
    "margin_trim",               "container_name",            "mix_blend_mode",      "isolation",
    "transition_property",       "transition_duration",       "transition_delay",    "transition_timing_function",
    "transition_behavior",       "animation_name",            "animation_duration",  "animation_delay",
    "animation_timing_function", "animation_iteration_count", "animation_direction", "animation_fill_mode",
    "animation_play_state",      "animation_composition",     "animation_timeline",  "font_palette",
    "font_variant_alternates",   "cursor",                    "pointer_events",      "user_select",
    "mask_mode",                 "mask_clip",                 "mask_origin",         "mask_composite",
    "mask_type",
};

pub fn handles(comptime name: []const u8) bool {
    inline for (names) |n| if (comptime mem.eql(u8, n, name)) return true;
    return false;
}

// ------------------------------------------------------------ the parts

/// The most items of a list, and arguments of a function, taken.
const max_items = 64;
const max_args = 16;

const Kind = enum { number, number_or_percent, length, length_or_percent, angle, time, non_negative_time };

fn isMath(v: css.Value) bool {
    if (v != .group or v.group.open != .function) return false;
    const math = [_][]const u8{ "calc", "min", "max", "clamp", "round", "mod", "rem", "sin", "cos", "tan", "asin", "acos", "atan", "atan2", "pow", "sqrt", "hypot", "log", "exp", "abs", "sign" };
    for (math) |m| if (std.ascii.eqlIgnoreCase(v.group.name, m)) return true;
    return false;
}

fn unitIn(v: css.Value, units: []const []const u8) bool {
    if (v != .token or v.token.type != .dimension) return false;
    for (units) |u| if (std.ascii.eqlIgnoreCase(v.token.value, u)) return true;
    return false;
}

fn isZero(v: css.Value) bool {
    return v == .token and v.token.type == .number and v.token.number == 0;
}

/// One value of the kind. A calculation is taken as of any kind: its type is
/// for the one who draws to know, which `values` does not tell apart here.
fn is(v: css.Value, kind: Kind, units: Units) bool {
    if (isMath(v)) return true;
    return switch (kind) {
        .number => v == .token and v.token.type == .number,
        .number_or_percent => v == .token and (v.token.type == .number or v.token.type == .percentage),
        .length => v == .token and v.token.type != .percentage and values.length(v, units) != null,
        .length_or_percent => values.length(v, units) != null,
        .angle => unitIn(v, &.{ "deg", "grad", "rad", "turn" }) or isZero(v),
        .time => unitIn(v, &.{ "s", "ms" }),
        .non_negative_time => unitIn(v, &.{ "s", "ms" }) and v.token.number >= 0,
    };
}

/// The values of a list without white space, if no more than `max_args`.
fn compact(list: []const css.Value, buffer: *[max_args]css.Value) ?[]const css.Value {
    var n: usize = 0;
    for (list) |v| {
        if (isSpace(v)) continue;
        if (n == buffer.len) return null;
        buffer[n] = v;
        n += 1;
    }
    return buffer[0..n];
}

/// The arguments of a function, the commas taken away; each is one value.
/// Null for none, or for a list with an empty place in it.
fn args(g: *const css.Group, buffer: *[max_args]css.Value) ?[]const css.Value {
    var n: usize = 0;
    var expect_value = true;
    for (g.values) |v| {
        if (isSpace(v)) continue;
        if (isComma(v)) {
            if (expect_value) return null;
            expect_value = true;
            continue;
        }
        if (!expect_value or n == buffer.len) return null;
        buffer[n] = v;
        n += 1;
        expect_value = false;
    }
    if (n == 0 or expect_value) return null;
    return buffer[0..n];
}

fn blank(g: *const css.Group) bool {
    for (g.values) |v| if (!isSpace(v)) return false;
    return true;
}

const Function = struct {
    name: []const u8,
    kinds: []const Kind,
    /// The fewest arguments.
    min: u8,
};

const sixteen: [16]Kind = @splat(.number);
const six: [6]Kind = @splat(.number);

const transform_functions = [_]Function{
    .{ .name = "matrix", .kinds = &six, .min = 6 },
    .{ .name = "matrix3d", .kinds = &sixteen, .min = 16 },
    .{ .name = "translate", .kinds = &.{ .length_or_percent, .length_or_percent }, .min = 1 },
    .{ .name = "translatex", .kinds = &.{.length_or_percent}, .min = 1 },
    .{ .name = "translatey", .kinds = &.{.length_or_percent}, .min = 1 },
    .{ .name = "translatez", .kinds = &.{.length}, .min = 1 },
    .{ .name = "translate3d", .kinds = &.{ .length_or_percent, .length_or_percent, .length }, .min = 3 },
    .{ .name = "scale", .kinds = &.{ .number_or_percent, .number_or_percent }, .min = 1 },
    .{ .name = "scalex", .kinds = &.{.number_or_percent}, .min = 1 },
    .{ .name = "scaley", .kinds = &.{.number_or_percent}, .min = 1 },
    .{ .name = "scalez", .kinds = &.{.number_or_percent}, .min = 1 },
    .{ .name = "scale3d", .kinds = &.{ .number_or_percent, .number_or_percent, .number_or_percent }, .min = 3 },
    .{ .name = "rotate", .kinds = &.{.angle}, .min = 1 },
    .{ .name = "rotatex", .kinds = &.{.angle}, .min = 1 },
    .{ .name = "rotatey", .kinds = &.{.angle}, .min = 1 },
    .{ .name = "rotatez", .kinds = &.{.angle}, .min = 1 },
    .{ .name = "rotate3d", .kinds = &.{ .number, .number, .number, .angle }, .min = 4 },
    .{ .name = "skew", .kinds = &.{ .angle, .angle }, .min = 1 },
    .{ .name = "skewx", .kinds = &.{.angle}, .min = 1 },
    .{ .name = "skewy", .kinds = &.{.angle}, .min = 1 },
};

fn callOf(v: css.Value, table: []const Function, units: Units) bool {
    if (v != .group or v.group.open != .function) return false;
    var buffer: [max_args]css.Value = undefined;
    for (table) |f| {
        if (!std.ascii.eqlIgnoreCase(v.group.name, f.name)) continue;
        const given = args(v.group, &buffer) orelse return false;
        if (given.len < f.min or given.len > f.kinds.len) return false;
        for (given, 0..) |g, i| if (!is(g, f.kinds[i], units)) return false;
        return true;
    }
    return false;
}

fn isNonNegativeLength(v: css.Value, units: Units) bool {
    if (!is(v, .length, units)) return false;
    return v != .token or v.token.number >= 0;
}

/// `perspective(<length [0,∞)> | none)`.
fn perspectiveCall(v: css.Value, units: Units) bool {
    if (v != .group or !std.ascii.eqlIgnoreCase(v.group.name, "perspective")) return false;
    var buffer: [max_args]css.Value = undefined;
    const given = args(v.group, &buffer) orelse return false;
    return given.len == 1 and (word(given[0], &.{"none"}) or isNonNegativeLength(given[0], units));
}

/// The values of a list that is not comma separated, white space gone.
fn many(list: []const css.Value, buffer: *[max_items]css.Value) ?[]const css.Value {
    var n: usize = 0;
    for (list) |v| {
        if (isSpace(v)) continue;
        if (n == buffer.len) return null;
        buffer[n] = v;
        n += 1;
    }
    return if (n == 0) null else buffer[0..n];
}

/// `none | <transform-function>+`.
fn transformList(list: []const css.Value, units: Units) bool {
    var buffer: [max_items]css.Value = undefined;
    const p = many(list, &buffer) orelse return false;
    if (p.len == 1 and word(p[0], &.{"none"})) return true;
    for (p) |v| if (!callOf(v, &transform_functions, units) and !perspectiveCall(v, units)) return false;
    return true;
}

/// `transform-origin` and `perspective-origin`: one to three values, the third
/// a length.
fn origin(list: []const css.Value, units: Units, allow_z: bool) bool {
    var buffer: [max_args]css.Value = undefined;
    const p = compact(list, &buffer) orelse return false;
    if (p.len == 0 or p.len > (if (allow_z) @as(usize, 3) else 2)) return false;
    const edges = [_][]const u8{ "left", "right", "top", "bottom", "center" };
    for (p[0..@min(p.len, 2)]) |v| {
        if (!word(v, &edges) and !is(v, .length_or_percent, units)) return false;
    }
    if (p.len >= 2) {
        const a_h = word(p[0], &.{ "left", "right" });
        const b_h = word(p[1], &.{ "left", "right" });
        const a_v = word(p[0], &.{ "top", "bottom" });
        const b_v = word(p[1], &.{ "top", "bottom" });
        // `left right` and `top bottom` name one axis twice.
        if ((a_h and b_h) or (a_v and b_v)) return false;
        // A length cannot follow a vertical keyword.
        if (a_v and is(p[1], .length_or_percent, units) and !word(p[1], &edges)) return false;
    }
    if (p.len == 3 and !is(p[2], .length, units)) return false;
    return true;
}

/// `translate`: `none | <lp> [ <lp> <length>? ]?`.
fn translateProperty(list: []const css.Value, units: Units) bool {
    var buffer: [max_args]css.Value = undefined;
    const p = compact(list, &buffer) orelse return false;
    if (p.len == 1 and word(p[0], &.{"none"})) return true;
    if (p.len == 0 or p.len > 3) return false;
    for (p, 0..) |v, i| if (!is(v, if (i == 2) .length else .length_or_percent, units)) return false;
    return true;
}

/// `rotate`: `none | <angle> | [ x | y | z | <number>{3} ] && <angle>`.
fn rotateProperty(list: []const css.Value, units: Units) bool {
    var buffer: [max_args]css.Value = undefined;
    const p = compact(list, &buffer) orelse return false;
    if (p.len == 1) return word(p[0], &.{"none"}) or is(p[0], .angle, units);
    if (p.len == 2) {
        if (word(p[0], &.{ "x", "y", "z" })) return is(p[1], .angle, units);
        return word(p[1], &.{ "x", "y", "z" }) and is(p[0], .angle, units);
    }
    if (p.len == 4) {
        if (is(p[0], .number, units) and is(p[1], .number, units) and is(p[2], .number, units) and is(p[3], .angle, units)) return true;
        return is(p[0], .angle, units) and is(p[1], .number, units) and is(p[2], .number, units) and is(p[3], .number, units);
    }
    return false;
}

/// `scale`: `none | <number-or-percent>{1,3}`.
fn scaleProperty(list: []const css.Value, units: Units) bool {
    var buffer: [max_args]css.Value = undefined;
    const p = compact(list, &buffer) orelse return false;
    if (p.len == 1 and word(p[0], &.{"none"})) return true;
    if (p.len == 0 or p.len > 3) return false;
    for (p) |v| if (!is(v, .number_or_percent, units)) return false;
    return true;
}

// ------------------------------------------------------------ filters

const percent_filters = [_][]const u8{ "brightness", "contrast", "grayscale", "invert", "opacity", "saturate", "sepia" };

fn filterFunction(v: css.Value, units: Units) bool {
    if (v == .token) return v.token.type == .url;
    if (v != .group or v.group.open != .function) return false;
    const name = v.group.name;
    if (std.ascii.eqlIgnoreCase(name, "url")) return true;
    if (std.ascii.eqlIgnoreCase(name, "drop-shadow")) {
        // One shadow: two or three lengths and a colour in either place.
        var lengths: usize = 0;
        var colors: usize = 0;
        for (v.group.values) |part| {
            if (isSpace(part)) continue;
            if (is(part, .length, units)) lengths += 1 else if (values.color(part) != null or word(part, &.{"currentcolor"})) colors += 1 else return false;
        }
        return lengths >= 2 and lengths <= 3 and colors <= 1;
    }
    var known = std.ascii.eqlIgnoreCase(name, "blur") or std.ascii.eqlIgnoreCase(name, "hue-rotate");
    for (percent_filters) |f| {
        if (std.ascii.eqlIgnoreCase(name, f)) known = true;
    }
    if (!known) return false;
    // Every argument is optional.
    if (blank(v.group)) return true;
    var buffer: [max_args]css.Value = undefined;
    const given = args(v.group, &buffer) orelse return false;
    if (given.len != 1) return false;
    if (std.ascii.eqlIgnoreCase(name, "blur")) return isNonNegativeLength(given[0], units);
    if (std.ascii.eqlIgnoreCase(name, "hue-rotate")) return is(given[0], .angle, units);
    return is(given[0], .number_or_percent, units) and (given[0] != .token or given[0].token.number >= 0);
}

/// `none | <filter-value>+`.
fn filterList(list: []const css.Value, units: Units) bool {
    var buffer: [max_items]css.Value = undefined;
    const p = many(list, &buffer) orelse return false;
    if (p.len == 1 and word(p[0], &.{"none"})) return true;
    for (p) |v| if (!filterFunction(v, units)) return false;
    return true;
}

const shape_functions = [_][]const u8{ "inset", "circle", "ellipse", "polygon", "path", "rect", "xywh", "shape" };
const geometry_boxes = [_][]const u8{ "margin-box", "border-box", "padding-box", "content-box", "fill-box", "stroke-box", "view-box" };

fn isUrl(v: css.Value) bool {
    if (v == .token) return v.token.type == .url;
    return v == .group and v.group.open == .function and std.ascii.eqlIgnoreCase(v.group.name, "url");
}

/// `none | <url> | <basic-shape> || <geometry-box>`. What is inside a shape is
/// not checked: its grammar is long, and nothing is drawn.
fn clipPath(list: []const css.Value) bool {
    var buffer: [max_args]css.Value = undefined;
    const p = compact(list, &buffer) orelse return false;
    if (p.len == 0 or p.len > 2) return false;
    if (p.len == 1 and word(p[0], &.{"none"})) return true;
    var shapes: usize = 0;
    var geometry: usize = 0;
    var urls: usize = 0;
    for (p) |v| {
        if (isUrl(v)) {
            urls += 1;
        } else if (v == .group and v.group.open == .function) {
            const known = for (shape_functions) |f| {
                if (std.ascii.eqlIgnoreCase(v.group.name, f)) break true;
            } else false;
            if (!known) return false;
            shapes += 1;
        } else if (word(v, &geometry_boxes)) geometry += 1 else return false;
    }
    // A URL stands alone.
    if (urls != 0) return p.len == 1;
    return shapes <= 1 and geometry <= 1;
}

// ------------------------------------------------------ time and easing

/// The parts of a comma separated list; null if one is empty or there are too
/// many.
fn items(list: []const css.Value, out: *[max_items][]const css.Value) ?[]const []const css.Value {
    var n: usize = 0;
    var from: usize = 0;
    var i: usize = 0;
    while (i <= list.len) : (i += 1) {
        if (i != list.len and !isComma(list[i])) continue;
        var part = list[from..i];
        while (part.len != 0 and isSpace(part[0])) part = part[1..];
        while (part.len != 0 and isSpace(part[part.len - 1])) part = part[0 .. part.len - 1];
        if (part.len == 0 or n == out.len) return null;
        out[n] = part;
        n += 1;
        from = i + 1;
    }
    return out[0..n];
}

fn single(part: []const css.Value) ?css.Value {
    return if (part.len == 1) part[0] else null;
}

const easing_words = [_][]const u8{ "ease", "ease-in", "ease-out", "ease-in-out", "linear", "step-start", "step-end" };

/// `linear(<number> <percentage>*, ...)`: the shape of each stop.
fn linearStops(g: *const css.Group) bool {
    var numbers: usize = 0;
    var at_start = true;
    for (g.values) |part| {
        if (isSpace(part)) continue;
        if (isComma(part)) {
            if (at_start) return false;
            at_start = true;
        } else if (part == .token and part.token.type == .number) {
            if (!at_start) return false;
            numbers += 1;
            at_start = false;
        } else if (part == .token and part.token.type == .percentage) {
            if (at_start) return false;
        } else if (isMath(part)) {
            at_start = false;
        } else return false;
    }
    return !at_start and numbers != 0;
}

fn easing(v: css.Value, units: Units) bool {
    if (word(v, &easing_words)) return true;
    if (v != .group or v.group.open != .function) return false;
    var buffer: [max_args]css.Value = undefined;
    if (std.ascii.eqlIgnoreCase(v.group.name, "cubic-bezier")) {
        const given = args(v.group, &buffer) orelse return false;
        if (given.len != 4) return false;
        for (given, 0..) |g, i| {
            if (!is(g, .number, units)) return false;
            // The x values lie between zero and one.
            if (i % 2 == 0 and g == .token and (g.token.number < 0 or g.token.number > 1)) return false;
        }
        return true;
    }
    if (std.ascii.eqlIgnoreCase(v.group.name, "steps")) {
        const given = args(v.group, &buffer) orelse return false;
        if (given.len > 2) return false;
        const steps = given[0];
        if (!isMath(steps) and (steps != .token or steps.token.type != .number or !steps.token.integer or steps.token.number < 1)) return false;
        if (given.len == 2) return word(given[1], &.{ "jump-start", "jump-end", "jump-none", "jump-both", "start", "end" });
        return true;
    }
    return std.ascii.eqlIgnoreCase(v.group.name, "linear") and linearStops(v.group);
}

fn eachItem(list: []const css.Value, context: anytype, comptime check: fn (@TypeOf(context), []const css.Value) bool) bool {
    var out: [max_items][]const css.Value = undefined;
    const all = items(list, &out) orelse return false;
    for (all) |part| if (!check(context, part)) return false;
    return true;
}

fn timeItem(units: Units, part: []const css.Value) bool {
    const v = single(part) orelse return false;
    return is(v, .time, units);
}

fn durationItem(units: Units, part: []const css.Value) bool {
    const v = single(part) orelse return false;
    return is(v, .non_negative_time, units);
}

fn animationDurationItem(units: Units, part: []const css.Value) bool {
    const v = single(part) orelse return false;
    return word(v, &.{"auto"}) or is(v, .non_negative_time, units);
}

fn easingItem(units: Units, part: []const css.Value) bool {
    const v = single(part) orelse return false;
    return easing(v, units);
}

const Words = struct { list: []const []const u8 };

fn wordItem(w: Words, part: []const css.Value) bool {
    const v = single(part) orelse return false;
    return word(v, w.list);
}

fn isCustomIdent(v: css.Value) bool {
    const k = ident(v) orelse return false;
    return k.len != 0 and !word(v, &.{ "inherit", "initial", "unset", "revert", "revert-layer", "default" });
}

fn propertyItem(_: void, part: []const css.Value) bool {
    const v = single(part) orelse return false;
    return isCustomIdent(v) and !word(v, &.{"none"});
}

fn nameItem(_: void, part: []const css.Value) bool {
    const v = single(part) orelse return false;
    if (v == .token and v.token.type == .string) return true;
    return isCustomIdent(v);
}

fn countItem(units: Units, part: []const css.Value) bool {
    const v = single(part) orelse return false;
    if (word(v, &.{"infinite"})) return true;
    if (!is(v, .number, units)) return false;
    return v != .token or v.token.number >= 0;
}

fn timelineItem(_: void, part: []const css.Value) bool {
    const v = single(part) orelse return false;
    if (word(v, &.{ "auto", "none" }) or isCustomIdent(v)) return true;
    return v == .group and v.group.open == .function and (std.ascii.eqlIgnoreCase(v.group.name, "scroll") or std.ascii.eqlIgnoreCase(v.group.name, "view"));
}

/// `none | <ident>#`, `all` being an ident, for `transition-property`.
fn transitionProperty(list: []const css.Value) bool {
    var out: [max_items][]const css.Value = undefined;
    const all = items(list, &out) orelse return false;
    if (all.len == 1) if (single(all[0])) |v| if (word(v, &.{"none"})) return true;
    for (all) |part| if (!propertyItem({}, part)) return false;
    return true;
}

fn commaList(list: []const css.Value, words: []const []const u8) bool {
    return eachItem(list, Words{ .list = words }, wordItem);
}

// ------------------------------------------------------ the rest

/// `<geometry-box>` of CSS Masking 1.
const mask_boxes = [_][]const u8{ "border-box", "padding-box", "content-box", "margin-box", "fill-box", "stroke-box", "view-box" };

/// `will-change: auto | <animateable-feature>#`.
fn willChange(list: []const css.Value) bool {
    var out: [max_items][]const css.Value = undefined;
    const all = items(list, &out) orelse return false;
    if (all.len == 1) if (single(all[0])) |v| if (word(v, &.{"auto"})) return true;
    for (all) |part| {
        const v = single(part) orelse return false;
        if (!isCustomIdent(v) or word(v, &.{ "will-change", "auto", "none", "all" })) return false;
    }
    return true;
}

/// `contain: none | strict | content | [ size || layout || style || paint ]`,
/// with `inline-size` for Containment 3.
fn contain(list: []const css.Value) bool {
    var buffer: [max_args]css.Value = undefined;
    const p = compact(list, &buffer) orelse return false;
    if (p.len == 0) return false;
    if (p.len == 1 and word(p[0], &.{ "none", "strict", "content" })) return true;
    const known = [_][]const u8{ "size", "layout", "style", "paint", "inline-size" };
    var seen: u8 = 0;
    for (p) |v| {
        const at = for (known, 0..) |w, i| {
            if (word(v, &.{w})) break i;
        } else return false;
        const bit = @as(u8, 1) << @intCast(at);
        if (seen & bit != 0) return false;
        seen |= bit;
    }
    // `size` and `inline-size` exclude each other.
    return seen & 1 == 0 or seen & 16 == 0;
}

/// `margin-trim: none | [ block || inline ] | [ block-start || block-end ||
/// inline-start || inline-end ]`.
fn marginTrim(list: []const css.Value) bool {
    var buffer: [max_args]css.Value = undefined;
    const p = compact(list, &buffer) orelse return false;
    if (p.len == 0) return false;
    if (p.len == 1 and word(p[0], &.{"none"})) return true;
    const group_a = [_][]const u8{ "block", "inline" };
    const group_b = [_][]const u8{ "block-start", "block-end", "inline-start", "inline-end" };
    const which: []const []const u8 = if (word(p[0], &group_a)) &group_a else &group_b;
    var seen: u8 = 0;
    for (p) |v| {
        const at = for (which, 0..) |w, i| {
            if (word(v, &.{w})) break i;
        } else return false;
        const bit = @as(u8, 1) << @intCast(at);
        if (seen & bit != 0) return false;
        seen |= bit;
    }
    return true;
}

/// `container-name: none | <custom-ident>+`.
fn containerName(list: []const css.Value) bool {
    var buffer: [max_args]css.Value = undefined;
    const p = compact(list, &buffer) orelse return false;
    if (p.len == 0) return false;
    if (p.len == 1 and word(p[0], &.{"none"})) return true;
    for (p) |v| if (!isCustomIdent(v) or word(v, &.{ "none", "and", "not", "or" })) return false;
    return true;
}

/// `font-palette: normal | light | dark | <dashed-ident> | palette-mix(...)`.
fn fontPalette(list: []const css.Value) bool {
    var buffer: [max_args]css.Value = undefined;
    const p = compact(list, &buffer) orelse return false;
    if (p.len != 1) return false;
    const v = p[0];
    if (word(v, &.{ "normal", "light", "dark" })) return true;
    if (ident(v)) |k| return k.len > 2 and mem.startsWith(u8, k, "--");
    return v == .group and v.group.open == .function and std.ascii.eqlIgnoreCase(v.group.name, "palette-mix");
}

/// `font-variant-alternates: normal | [ stylistic(<ident>) || historical-forms
/// || styleset(<ident>#) || character-variant(<ident>#) || swash(<ident>) ||
/// ornaments(<ident>) || annotation(<ident>) ]`.
fn fontVariantAlternates(list: []const css.Value) bool {
    var buffer: [max_args]css.Value = undefined;
    const p = compact(list, &buffer) orelse return false;
    if (p.len == 0) return false;
    if (p.len == 1 and word(p[0], &.{"normal"})) return true;
    const known = [_][]const u8{ "stylistic", "historical-forms", "styleset", "character-variant", "swash", "ornaments", "annotation" };
    var seen: u8 = 0;
    for (p) |v| {
        var at: ?usize = null;
        if (word(v, &.{"historical-forms"})) {
            at = 1;
        } else if (v == .group and v.group.open == .function) {
            for (known, 0..) |w, i| {
                if (i != 1 and std.ascii.eqlIgnoreCase(v.group.name, w)) at = i;
            }
            if (at) |i| {
                var inner: [max_args]css.Value = undefined;
                const given = args(v.group, &inner) orelse return false;
                // `styleset` and `character-variant` take a list.
                if (i != 2 and i != 3 and given.len != 1) return false;
                for (given) |g| if (!isCustomIdent(g)) return false;
            }
        }
        const found = at orelse return false;
        const bit = @as(u8, 1) << @intCast(found);
        if (seen & bit != 0) return false;
        seen |= bit;
    }
    return true;
}

const cursor_words = [_][]const u8{
    "auto",        "default",     "none",      "context-menu",  "help",       "pointer",    "progress",  "wait",
    "cell",        "crosshair",   "text",      "vertical-text", "alias",      "copy",       "move",      "no-drop",
    "not-allowed", "grab",        "grabbing",  "all-scroll",    "col-resize", "row-resize", "n-resize",  "e-resize",
    "s-resize",    "w-resize",    "ne-resize", "nw-resize",     "se-resize",  "sw-resize",  "ew-resize", "ns-resize",
    "nesw-resize", "nwse-resize", "zoom-in",   "zoom-out",
};

/// `cursor: [ <url> [ <x> <y> ]? , ]* <keyword>`.
fn cursor(list: []const css.Value, units: Units) bool {
    var out: [max_items][]const css.Value = undefined;
    const all = items(list, &out) orelse return false;
    for (all[0 .. all.len - 1]) |part| {
        var buffer: [max_args]css.Value = undefined;
        const p = compact(part, &buffer) orelse return false;
        if (p.len == 0) return false;
        const first = p[0];
        const image_set = first == .group and first.group.open == .function and std.ascii.eqlIgnoreCase(first.group.name, "image-set");
        if (!isUrl(first) and !image_set) return false;
        if (p.len == 1) continue;
        if (p.len != 3 or !is(p[1], .number, units) or !is(p[2], .number, units)) return false;
    }
    const last = single(all[all.len - 1]) orelse return false;
    return word(last, &cursor_words);
}

const blend_modes = [_][]const u8{
    "normal",       "multiply",   "screen",     "overlay",   "darken", "lighten",    "color-dodge", "color-burn",
    "hard-light",   "soft-light", "difference", "exclusion", "hue",    "saturation", "color",       "luminosity",
    "plus-lighter",
};

/// Whether `list` is a value of the property `name`.
pub fn valid(comptime name: []const u8, list: []const css.Value, units: Units) bool {
    const eql = comptime mem.eql;
    var p_buffer: [max_args]css.Value = undefined;
    if (comptime eql(u8, name, "transform")) return transformList(list, units);
    if (comptime eql(u8, name, "transform_origin")) return origin(list, units, true);
    if (comptime eql(u8, name, "perspective_origin")) return origin(list, units, false);
    if (comptime eql(u8, name, "translate")) return translateProperty(list, units);
    if (comptime eql(u8, name, "rotate")) return rotateProperty(list, units);
    if (comptime eql(u8, name, "scale")) return scaleProperty(list, units);
    if (comptime eql(u8, name, "perspective")) {
        const p = compact(list, &p_buffer) orelse return false;
        return p.len == 1 and (word(p[0], &.{"none"}) or isNonNegativeLength(p[0], units));
    }
    if (comptime eql(u8, name, "filter") or eql(u8, name, "backdrop_filter")) return filterList(list, units);
    if (comptime eql(u8, name, "clip_path")) return clipPath(list);
    if (comptime eql(u8, name, "will_change")) return willChange(list);
    if (comptime eql(u8, name, "contain")) return contain(list);
    if (comptime eql(u8, name, "margin_trim")) return marginTrim(list);
    if (comptime eql(u8, name, "container_name")) return containerName(list);
    if (comptime eql(u8, name, "font_palette")) return fontPalette(list);
    if (comptime eql(u8, name, "font_variant_alternates")) return fontVariantAlternates(list);
    if (comptime eql(u8, name, "cursor")) return cursor(list, units);
    if (comptime eql(u8, name, "transition_property")) return transitionProperty(list);
    if (comptime eql(u8, name, "transition_duration")) return eachItem(list, units, durationItem);
    if (comptime eql(u8, name, "animation_duration")) return eachItem(list, units, animationDurationItem);
    if (comptime eql(u8, name, "transition_delay") or eql(u8, name, "animation_delay")) return eachItem(list, units, timeItem);
    if (comptime eql(u8, name, "transition_timing_function") or eql(u8, name, "animation_timing_function")) return eachItem(list, units, easingItem);
    if (comptime eql(u8, name, "animation_name")) return eachItem(list, {}, nameItem);
    if (comptime eql(u8, name, "animation_iteration_count")) return eachItem(list, units, countItem);
    if (comptime eql(u8, name, "animation_timeline")) return eachItem(list, {}, timelineItem);
    if (comptime eql(u8, name, "transition_behavior")) return commaList(list, &.{ "normal", "allow-discrete" });
    if (comptime eql(u8, name, "animation_direction")) return commaList(list, &.{ "normal", "reverse", "alternate", "alternate-reverse" });
    if (comptime eql(u8, name, "animation_fill_mode")) return commaList(list, &.{ "none", "forwards", "backwards", "both" });
    if (comptime eql(u8, name, "animation_play_state")) return commaList(list, &.{ "running", "paused" });
    if (comptime eql(u8, name, "animation_composition")) return commaList(list, &.{ "replace", "add", "accumulate" });
    if (comptime eql(u8, name, "mask_mode")) return commaList(list, &.{ "alpha", "luminance", "match-source" });
    if (comptime eql(u8, name, "mask_composite")) return commaList(list, &.{ "add", "subtract", "intersect", "exclude" });
    if (comptime eql(u8, name, "mask_clip")) return commaList(list, &(mask_boxes ++ .{"no-clip"}));
    if (comptime eql(u8, name, "mask_origin")) return commaList(list, &mask_boxes);
    // The single keyword properties.
    const p = compact(list, &p_buffer) orelse return false;
    if (p.len != 1) return false;
    const v = p[0];
    if (comptime eql(u8, name, "mask_type")) return word(v, &.{ "luminance", "alpha" });
    if (comptime eql(u8, name, "transform_box")) return word(v, &.{ "content-box", "border-box", "fill-box", "stroke-box", "view-box" });
    if (comptime eql(u8, name, "transform_style")) return word(v, &.{ "flat", "preserve-3d" });
    if (comptime eql(u8, name, "backface_visibility")) return word(v, &.{ "visible", "hidden" });
    if (comptime eql(u8, name, "content_visibility")) return word(v, &.{ "visible", "hidden", "auto" });
    if (comptime eql(u8, name, "mix_blend_mode")) return word(v, &blend_modes);
    if (comptime eql(u8, name, "isolation")) return word(v, &.{ "auto", "isolate" });
    if (comptime eql(u8, name, "pointer_events")) return word(v, &.{ "auto", "none", "visiblepainted", "visiblefill", "visiblestroke", "visible", "painted", "fill", "stroke", "all" });
    if (comptime eql(u8, name, "user_select")) return word(v, &.{ "auto", "text", "none", "contain", "all" });
    @compileError("not a property of effects.zig: " ++ name);
}

const testing = std.testing;

fn parsed(a: mem.Allocator, text: []const u8) ![]const css.Value {
    return (try css.parse(.values, a, text, "", .{}, null)).value;
}

test "transforms" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, bool }{
        .{ "none", true },
        .{ "translate(10px, 20px) rotate(45deg) scale(1.5)", true },
        .{ "matrix(1, 0, 0, 1, 0, 0)", true },
        .{ "matrix(1, 0, 0, 1, 0)", false },
        .{ "rotate(45)", false },
        .{ "rotate(0)", true },
        .{ "translate(10px 20px)", false },
        .{ "scale(50%)", true },
        .{ "perspective(none) rotateX(1turn)", true },
        .{ "skew(10deg, 20deg) translateZ(3px)", true },
        .{ "translateZ(10%)", false },
        .{ "wobble(3)", false },
        .{ "translate(calc(1px + 2px))", true },
        .{ "", false },
    };
    for (cases) |case| try testing.expectEqual(case[1], valid("transform", try parsed(a, case[0]), .{}));
}

test "the other properties of effects" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, []const u8, bool };
    const cases = [_]Case{
        .{ "filter", "blur(3px) brightness(120%) hue-rotate(30deg)", true },
        .{ "filter", "blur(-3px)", false },
        .{ "filter", "drop-shadow(2px 2px 4px red)", true },
        .{ "filter", "drop-shadow(2px)", false },
        .{ "filter", "url(#f)", true },
        .{ "filter", "sepia()", true },
        .{ "filter", "wobble(1)", false },
        .{ "transition_timing_function", "ease, cubic-bezier(0.1, 0.7, 1, 0.1), steps(4, jump-end)", true },
        .{ "transition_timing_function", "cubic-bezier(2, 0, 1, 1)", false },
        .{ "transition_timing_function", "linear(0, 0.25 75%, 1)", true },
        .{ "transition_duration", "1s, 200ms", true },
        .{ "transition_duration", "-1s", false },
        .{ "transition_delay", "-1s", true },
        .{ "animation_iteration_count", "infinite, 2.5", true },
        .{ "animation_iteration_count", "-1", false },
        .{ "animation_name", "spin, 'fade'", true },
        .{ "clip_path", "circle(50% at 50% 50%) border-box", true },
        .{ "clip_path", "wibble(1)", false },
        .{ "contain", "layout paint", true },
        .{ "contain", "size inline-size", false },
        .{ "will_change", "transform, opacity", true },
        .{ "mask_mode", "alpha, match-source", true },
        .{ "mask_mode", "alpha luminance", false },
        .{ "mask_clip", "fill-box, no-clip", true },
        .{ "mask_origin", "no-clip", false },
        .{ "mask_composite", "exclude, add", true },
        .{ "mask_type", "alpha, alpha", false },
        .{ "will_change", "none", false },
        .{ "margin_trim", "block-start inline-end", true },
        .{ "margin_trim", "block inline-start", false },
        .{ "font_variant_alternates", "styleset(a, b) historical-forms", true },
        .{ "font_variant_alternates", "swash(a, b)", false },
        .{ "font_palette", "--brand", true },
        .{ "cursor", "url(a.cur) 2 3, pointer", true },
        .{ "cursor", "url(a.cur)", false },
        .{ "transform_origin", "left 10px", true },
        .{ "transform_origin", "left right", false },
        .{ "rotate", "x 45deg", true },
        .{ "rotate", "1 0 0 45deg", true },
        .{ "scale", "1 2 3", true },
        .{ "translate", "10px 20px 30px", true },
    };
    inline for (cases) |case| try testing.expectEqual(case[2], valid(case[0], try parsed(a, case[1]), .{}));
}
