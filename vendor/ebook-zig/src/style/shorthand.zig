// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! The shorthands that set the box, flex, grid, column, background and font
//! variant properties, and the logical properties and what they stand for.
//!
//! A shorthand with a part that fits none of its longhands sets nothing.

const std = @import("std");
const mem = std.mem;

const css = @import("../css/parser.zig");
const style = @import("style.zig");
const layout = @import("layout.zig");
const grammar = @import("grammar.zig");
const values = @import("values.zig");
const Property = style.Property;
const Declaration = style.Declaration;
const List = std.ArrayList(Declaration);
const Error = error{OutOfMemory};

const word = grammar.word;
const ident = grammar.ident;

pub fn identValue(name: []const u8) css.Value {
    return .{ .token = .{ .type = .ident, .start = 0, .end = 0, .value = name } };
}

/// `repr` is what `grammar.serialize` writes: a value without it comes out
/// empty (CSS-11).
fn numberValue(comptime n: f64) css.Value {
    return .{ .token = .{ .type = .number, .start = 0, .end = 0, .number = n, .integer = @floor(n) == n, .repr = std.fmt.comptimePrint("{d}", .{n}) } };
}

fn percentValue(comptime n: f64) css.Value {
    return .{ .token = .{ .type = .percentage, .start = 0, .end = 0, .number = n, .repr = std.fmt.comptimePrint("{d}", .{n}) } };
}

const comma: css.Value = .{ .token = .{ .type = .comma, .start = 0, .end = 0 } };

fn isWide(v: css.Value) bool {
    return grammar.word(v, &.{ "inherit", "initial", "unset", "revert", "revert-layer" });
}

/// The one value of `value`, as a slice of it, if a CSS-wide keyword.
fn wide(value: []const css.Value, parts: []const usize) ?[]const css.Value {
    if (parts.len == 1 and isWide(value[parts[0]])) return value[parts[0] .. parts[0] + 1];
    return null;
}

fn trimSpace(list: []const css.Value) []const css.Value {
    var from: usize = 0;
    var to = list.len;
    while (from < to and grammar.isSpace(list[from])) from += 1;
    while (to > from and grammar.isSpace(list[to - 1])) to -= 1;
    return list[from..to];
}

fn one(value: []const css.Value, at: usize) []const css.Value {
    return value[at .. at + 1];
}

// ------------------------------------------------------------ the tables

/// Shorthands of one or two values, the second defaulting to the first.
const pairs = [_]struct { []const u8, [2]Property }{
    .{ "gap", .{ .row_gap, .column_gap } },
    .{ "grid-gap", .{ .row_gap, .column_gap } },
    .{ "overflow", .{ .overflow_x, .overflow_y } },
    .{ "place-content", .{ .align_content, .justify_content } },
    .{ "place-items", .{ .align_items, .justify_items } },
    .{ "place-self", .{ .align_self, .justify_self } },
    .{ "margin-block", .{ .margin_block_start, .margin_block_end } },
    .{ "margin-inline", .{ .margin_inline_start, .margin_inline_end } },
    .{ "padding-block", .{ .padding_block_start, .padding_block_end } },
    .{ "padding-inline", .{ .padding_inline_start, .padding_inline_end } },
    .{ "inset-block", .{ .inset_block_start, .inset_block_end } },
    .{ "inset-inline", .{ .inset_inline_start, .inset_inline_end } },
    .{ "border-block-width", .{ .border_block_start_width, .border_block_end_width } },
    .{ "border-block-style", .{ .border_block_start_style, .border_block_end_style } },
    .{ "border-block-color", .{ .border_block_start_color, .border_block_end_color } },
    .{ "border-inline-width", .{ .border_inline_start_width, .border_inline_end_width } },
    .{ "border-inline-style", .{ .border_inline_start_style, .border_inline_end_style } },
    .{ "border-inline-color", .{ .border_inline_start_color, .border_inline_end_color } },
};

/// Shorthands of a width, a style and a colour, in any order, for each side.
pub const triples = [_]struct { []const u8, []const Property }{
    .{ "outline", &.{ .outline_width, .outline_style, .outline_color } },
    .{ "column-rule", &.{ .column_rule_width, .column_rule_style, .column_rule_color } },
    .{ "border-block-start", &.{ .border_block_start_width, .border_block_start_style, .border_block_start_color } },
    .{ "border-block-end", &.{ .border_block_end_width, .border_block_end_style, .border_block_end_color } },
    .{ "border-inline-start", &.{ .border_inline_start_width, .border_inline_start_style, .border_inline_start_color } },
    .{ "border-inline-end", &.{ .border_inline_end_width, .border_inline_end_style, .border_inline_end_color } },
    .{ "border-block", &.{ .border_block_start_width, .border_block_start_style, .border_block_start_color, .border_block_end_width, .border_block_end_style, .border_block_end_color } },
    .{ "border-inline", &.{ .border_inline_start_width, .border_inline_start_style, .border_inline_start_color, .border_inline_end_width, .border_inline_end_style, .border_inline_end_color } },
};

/// What the others set.
const others = [_]struct { []const u8, []const Property }{
    .{ "border-radius", &.{ .border_top_left_radius, .border_top_right_radius, .border_bottom_right_radius, .border_bottom_left_radius } },
    .{ "columns", &.{ .column_width, .column_count } },
    .{ "flex", &.{ .flex_grow, .flex_shrink, .flex_basis } },
    .{ "flex-flow", &.{ .flex_direction, .flex_wrap } },
    .{ "text-wrap", &.{ .text_wrap_mode, .text_wrap_style } },
    .{ "background", &.{ .background_image, .background_position, .background_size, .background_repeat, .background_attachment, .background_origin, .background_clip, .background_color } },
    .{ "font-variant", &.{ .font_variant_caps, .font_variant_ligatures, .font_variant_numeric, .font_variant_east_asian, .font_variant_position, .font_variant_emoji } },
    .{ "grid-row", &.{ .grid_row_start, .grid_row_end } },
    .{ "grid-column", &.{ .grid_column_start, .grid_column_end } },
    .{ "grid-area", &.{ .grid_row_start, .grid_column_start, .grid_row_end, .grid_column_end } },
    .{ "list-style", &.{ .list_style_type, .list_style_position, .list_style_image } },
    .{ "mask", &.{ .mask_image, .mask_position, .mask_size, .mask_repeat, .mask_origin, .mask_clip, .mask_composite, .mask_mode } },
};

/// What a shorthand of this file sets, for one whose value holds `var()`.
pub fn tags(name: []const u8) ?[]const Property {
    for (pairs) |p| if (std.ascii.eqlIgnoreCase(name, p[0])) return &p[1];
    for (triples) |t| if (std.ascii.eqlIgnoreCase(name, t[0])) return t[1];
    for (others) |o| if (std.ascii.eqlIgnoreCase(name, o[0])) return o[1];
    if (std.ascii.eqlIgnoreCase(name, "white-space")) return &.{ .white_space_collapse, .text_wrap_mode };
    if (std.ascii.eqlIgnoreCase(name, "transition")) return &transition_longhands;
    if (std.ascii.eqlIgnoreCase(name, "animation")) return &animation_longhands;
    if (std.ascii.eqlIgnoreCase(name, "container")) return &.{ .container_name, .container_type };
    return null;
}

// ------------------------------------------------------------- logical

const Edge = enum { top, right, bottom, left };

/// Which edge of the box the start or end of an axis is on.
fn edgeOf(mode: layout.WritingMode, rtl: bool, block: bool, end: bool) Edge {
    const vertical = mode != .horizontal_tb;
    if (block == !vertical) {
        // The block axis of horizontal text, or the inline axis of vertical.
        if (block) return if (end) .bottom else .top;
        // Inline of vertical text: down from the top, or up from the bottom.
        const upward = (mode == .sideways_lr) != rtl;
        return if (end != upward) .bottom else .top;
    }
    if (block) {
        // The block axis of vertical text: right to left, or left to right.
        const from_right = mode == .vertical_rl or mode == .sideways_rl;
        return if (end != from_right) .right else .left;
    }
    return if (end != rtl) .right else .left;
}

const Kind = enum { margin, padding, border_width, border_style, border_color, inset, radius, size, min_size, max_size };

const Logical = struct { tag: Property, kind: Kind, block: bool, end: bool };

pub const logical = [_]Logical{
    .{ .tag = .margin_block_start, .kind = .margin, .block = true, .end = false },
    .{ .tag = .margin_block_end, .kind = .margin, .block = true, .end = true },
    .{ .tag = .margin_inline_start, .kind = .margin, .block = false, .end = false },
    .{ .tag = .margin_inline_end, .kind = .margin, .block = false, .end = true },
    .{ .tag = .padding_block_start, .kind = .padding, .block = true, .end = false },
    .{ .tag = .padding_block_end, .kind = .padding, .block = true, .end = true },
    .{ .tag = .padding_inline_start, .kind = .padding, .block = false, .end = false },
    .{ .tag = .padding_inline_end, .kind = .padding, .block = false, .end = true },
    .{ .tag = .inset_block_start, .kind = .inset, .block = true, .end = false },
    .{ .tag = .inset_block_end, .kind = .inset, .block = true, .end = true },
    .{ .tag = .inset_inline_start, .kind = .inset, .block = false, .end = false },
    .{ .tag = .inset_inline_end, .kind = .inset, .block = false, .end = true },
    .{ .tag = .border_block_start_width, .kind = .border_width, .block = true, .end = false },
    .{ .tag = .border_block_end_width, .kind = .border_width, .block = true, .end = true },
    .{ .tag = .border_inline_start_width, .kind = .border_width, .block = false, .end = false },
    .{ .tag = .border_inline_end_width, .kind = .border_width, .block = false, .end = true },
    .{ .tag = .border_block_start_style, .kind = .border_style, .block = true, .end = false },
    .{ .tag = .border_block_end_style, .kind = .border_style, .block = true, .end = true },
    .{ .tag = .border_inline_start_style, .kind = .border_style, .block = false, .end = false },
    .{ .tag = .border_inline_end_style, .kind = .border_style, .block = false, .end = true },
    .{ .tag = .border_block_start_color, .kind = .border_color, .block = true, .end = false },
    .{ .tag = .border_block_end_color, .kind = .border_color, .block = true, .end = true },
    .{ .tag = .border_inline_start_color, .kind = .border_color, .block = false, .end = false },
    .{ .tag = .border_inline_end_color, .kind = .border_color, .block = false, .end = true },
    // Corners are named by their block side then their inline side.
    .{ .tag = .border_start_start_radius, .kind = .radius, .block = false, .end = false },
    .{ .tag = .border_start_end_radius, .kind = .radius, .block = false, .end = true },
    .{ .tag = .border_end_start_radius, .kind = .radius, .block = true, .end = false },
    .{ .tag = .border_end_end_radius, .kind = .radius, .block = true, .end = true },
    .{ .tag = .inline_size, .kind = .size, .block = false, .end = false },
    .{ .tag = .block_size, .kind = .size, .block = true, .end = false },
    .{ .tag = .min_inline_size, .kind = .min_size, .block = false, .end = false },
    .{ .tag = .min_block_size, .kind = .min_size, .block = true, .end = false },
    .{ .tag = .max_inline_size, .kind = .max_size, .block = false, .end = false },
    .{ .tag = .max_block_size, .kind = .max_size, .block = true, .end = false },
};

fn physicalEdge(kind: Kind, edge: Edge) Property {
    const i = @backingInt(edge);
    return switch (kind) {
        .margin => ([_]Property{ .margin_top, .margin_right, .margin_bottom, .margin_left })[i],
        .padding => ([_]Property{ .padding_top, .padding_right, .padding_bottom, .padding_left })[i],
        .inset => ([_]Property{ .top, .right, .bottom, .left })[i],
        .border_width => ([_]Property{ .border_top_width, .border_right_width, .border_bottom_width, .border_left_width })[i],
        .border_style => ([_]Property{ .border_top_style, .border_right_style, .border_bottom_style, .border_left_style })[i],
        .border_color => ([_]Property{ .border_top_color, .border_right_color, .border_bottom_color, .border_left_color })[i],
        else => unreachable,
    };
}

/// The physical property a logical one stands for with these text directions.
pub fn physical(l: Logical, mode: layout.WritingMode, rtl: bool) Property {
    switch (l.kind) {
        .radius => {
            // `block` here is the end of the block axis, `end` of the inline.
            const vertical_edge = edgeOf(mode, rtl, true, l.block);
            const horizontal_edge = edgeOf(mode, rtl, false, l.end);
            const v = if (vertical_edge == .top or vertical_edge == .bottom) vertical_edge else horizontal_edge;
            const h = if (vertical_edge == .top or vertical_edge == .bottom) horizontal_edge else vertical_edge;
            return if (v == .top and h == .left)
                .border_top_left_radius
            else if (v == .top)
                .border_top_right_radius
            else if (h == .left)
                .border_bottom_left_radius
            else
                .border_bottom_right_radius;
        },
        .size, .min_size, .max_size => {
            const across = (mode == .horizontal_tb) == !l.block;
            return switch (l.kind) {
                .size => if (across) .width else .height,
                .min_size => if (across) .min_width else .min_height,
                else => if (across) .max_width else .max_height,
            };
        },
        else => return physicalEdge(l.kind, edgeOf(mode, rtl, l.block, l.end)),
    }
}

/// A property that has the same grammar as the logical one, to judge by.
pub fn standIn(p: Property) ?Property {
    for (logical) |l| if (l.tag == p) return physical(l, .horizontal_tb, false);
    return null;
}

pub fn logicalOf(p: Property) ?Logical {
    for (logical) |l| if (l.tag == p) return l;
    return null;
}

// ------------------------------------------------- transitions, animations

const transition_longhands = [_]Property{ .transition_property, .transition_duration, .transition_timing_function, .transition_delay, .transition_behavior };
const animation_longhands = [_]Property{
    .animation_duration,  .animation_timing_function, .animation_delay, .animation_iteration_count, .animation_direction,
    .animation_fill_mode, .animation_play_state,      .animation_name,  .animation_composition,     .animation_timeline,
};

const LayerKind = enum { transition, animation };

const time_zero: css.Value = .{ .token = .{ .type = .dimension, .start = 0, .end = 0, .value = "s", .number = 0, .repr = "0" } };

fn isTime(v: css.Value) bool {
    if (v != .token or v.token.type != .dimension) return false;
    return std.ascii.eqlIgnoreCase(v.token.value, "s") or std.ascii.eqlIgnoreCase(v.token.value, "ms");
}

fn isEasing(v: css.Value) bool {
    if (word(v, &.{ "ease", "ease-in", "ease-out", "ease-in-out", "linear", "step-start", "step-end" })) return true;
    if (v != .group or v.group.open != .function) return false;
    return grammar.word(identValue(v.group.name), &.{ "cubic-bezier", "steps", "linear" });
}

/// `transition` and `animation` (Transitions 1 §2.3, Animations 1 §3.9): comma
/// separated layers, each a few parts in any order. Each longhand gets one list
/// with an item for every layer; a part a layer does not give is the
/// longhand's initial value. One layer that does not fit and nothing is set.
fn layered(a: mem.Allocator, list: *List, longhands: []const Property, kind: LayerKind, value: []const css.Value, parts: []const usize, important: bool) Error!void {
    if (parts.len == 0) return;
    if (wide(value, parts)) |w| {
        for (longhands) |p| try append(a, list, p, w, important);
        return;
    }
    const n = longhands.len;
    var out: [10]std.ArrayList(css.Value) = @splat(.empty);
    var at: usize = 0;
    var layers: usize = 0;
    while (at <= parts.len) {
        var end = at;
        while (end < parts.len and !grammar.isComma(value[parts[end]])) end += 1;
        if (end == at) return;
        layers += 1;
        if (layers > 32) return;
        // What this layer says, by slot.
        var given: [10]?css.Value = @splat(null);
        var times: usize = 0;
        for (parts[at..end]) |i| {
            const v = value[i];
            const slot: usize = switch (kind) {
                .transition => blk: {
                    if (isTime(v)) {
                        times += 1;
                        if (times > 2) return;
                        break :blk if (times == 1) 1 else 3;
                    }
                    if (isEasing(v)) break :blk 2;
                    if (word(v, &.{ "normal", "allow-discrete" })) break :blk 4;
                    if (grammar.ident(v) != null) break :blk 0;
                    return;
                },
                .animation => blk: {
                    if (isTime(v)) {
                        times += 1;
                        if (times > 2) return;
                        break :blk if (times == 1) 0 else 2;
                    }
                    if (isEasing(v)) break :blk 1;
                    if (word(v, &.{"infinite"}) or (v == .token and v.token.type == .number)) break :blk 3;
                    if (word(v, &.{ "normal", "reverse", "alternate", "alternate-reverse" })) break :blk 4;
                    if (word(v, &.{ "forwards", "backwards", "both" })) break :blk 5;
                    if (word(v, &.{ "running", "paused" })) break :blk 6;
                    if (word(v, &.{"none"}) or grammar.ident(v) != null or (v == .token and v.token.type == .string)) break :blk 7;
                    return;
                },
            };
            if (given[slot] != null) return;
            given[slot] = v;
        }
        for (0..n) |slot| {
            const default: css.Value = switch (kind) {
                .transition => switch (slot) {
                    0 => identValue("all"),
                    1, 3 => time_zero,
                    2 => identValue("ease"),
                    else => identValue("normal"),
                },
                .animation => switch (slot) {
                    0 => identValue("auto"),
                    1 => identValue("ease"),
                    2 => time_zero,
                    3 => numberValue(1),
                    4 => identValue("normal"),
                    5 => identValue("none"),
                    6 => identValue("running"),
                    7 => identValue("none"),
                    8 => identValue("replace"),
                    else => identValue("auto"),
                },
            };
            if (layers > 1) try out[slot].append(a, comma);
            try out[slot].append(a, given[slot] orelse default);
        }
        at = end + 1;
        if (end == parts.len) break;
    }
    for (longhands, 0..) |p, slot| try append(a, list, p, out[slot].items, important);
}

const normal_value = [_]css.Value{identValue("normal")};

/// `container: <name> [ / <type> ]?`.
fn container(a: mem.Allocator, list: *List, value: []const css.Value, parts: []const usize, important: bool) Error!void {
    if (parts.len == 0) return;
    if (wide(value, parts)) |w| {
        try append(a, list, .container_name, w, important);
        try append(a, list, .container_type, w, important);
        return;
    }
    var slash: ?usize = null;
    for (parts, 0..) |at, i| {
        const v = value[at];
        if (v == .token and v.token.type == .delim and v.token.value.len == 1 and v.token.value[0] == '/') {
            if (slash != null) return;
            slash = i;
        }
    }
    const names = parts[0 .. slash orelse parts.len];
    if (names.len == 0) return;
    var name: std.ArrayList(css.Value) = .empty;
    for (names, 0..) |at, i| {
        if (i != 0) try name.append(a, .{ .token = .{ .type = .whitespace, .start = 0, .end = 0 } });
        try name.append(a, value[at]);
    }
    try append(a, list, .container_name, name.items, important);
    if (slash) |s| {
        const type_parts = parts[s + 1 ..];
        if (type_parts.len == 0) return;
        var kind: std.ArrayList(css.Value) = .empty;
        for (type_parts) |at| try kind.append(a, value[at]);
        try append(a, list, .container_type, kind.items, important);
    } else try append(a, list, .container_type, &normal_value, important);
}

// ---------------------------------------------------------------- split

fn append(a: mem.Allocator, list: *List, property: Property, value: []const css.Value, important: bool) Error!void {
    try list.append(a, .{ .property = property, .value = value, .important = important });
}

/// One list from several, with commas between.
fn joined(a: mem.Allocator, lists: []const []const css.Value) Error![]const css.Value {
    var out: std.ArrayList(css.Value) = .empty;
    for (lists, 0..) |l, i| {
        if (i != 0) try out.append(a, comma);
        try out.appendSlice(a, l);
    }
    return out.items;
}

/// Sets what the shorthand `name` sets; false if it is not one of these.
pub fn split(a: mem.Allocator, list: *List, name: []const u8, value: []const css.Value, parts: []const usize, important: bool) Error!bool {
    const eql = std.ascii.eqlIgnoreCase;
    if (eql(name, "transition")) {
        try layered(a, list, &transition_longhands, .transition, value, parts, important);
        return true;
    }
    if (eql(name, "animation")) {
        try layered(a, list, &animation_longhands, .animation, value, parts, important);
        return true;
    }
    if (eql(name, "container")) {
        try container(a, list, value, parts, important);
        return true;
    }
    if (eql(name, "all")) {
        if (parts.len == 1 and isWide(value[parts[0]])) {
            for (std.enums.values(Property)) |p| {
                // Neither direction nor the custom properties are reset.
                if (p == .direction or p == .unicode_bidi or logicalOf(p) != null or p == .white_space) continue;
                try append(a, list, p, one(value, parts[0]), important);
            }
        }
        return true;
    }
    for (pairs) |p| if (eql(name, p[0])) {
        if (parts.len == 0 or parts.len > 2) return true;
        if (wide(value, parts)) |w| {
            try append(a, list, p[1][0], w, important);
            try append(a, list, p[1][1], w, important);
            return true;
        }
        const first = one(value, parts[0]);
        const second = if (parts.len == 2) one(value, parts[1]) else first;
        try append(a, list, p[1][0], first, important);
        try append(a, list, p[1][1], second, important);
        return true;
    };
    for (triples) |t| if (eql(name, t[0])) {
        // `auto` is a style of an outline.
        const wide_value = wide(value, parts);
        var each: [3][]const css.Value = @splat(style.initial_value);
        if (wide_value) |w| {
            each = @splat(w);
        } else {
            var seen: [3]bool = @splat(false);
            for (parts) |at| {
                const v = value[at];
                const which: usize = if (layout.enumValue(layout.BorderStyle, v) != null or (t[1][0] == .outline_width and word(v, &.{"auto"})))
                    1
                else if (values.color(v) != null or word(v, &.{"currentcolor"}))
                    2
                else if (values.length(v, .{ .viewport = .{ .width = 1, .height = 1 } }) != null or word(v, &.{ "thin", "medium", "thick" }))
                    0
                else
                    return true;
                if (seen[which]) return true;
                seen[which] = true;
                each[which] = one(value, at);
            }
        }
        for (t[1], 0..) |property, i| try append(a, list, property, each[i % 3], important);
        return true;
    };

    if (eql(name, "border-radius")) {
        // `a b c d / e f g h`.
        var split_at: ?usize = null;
        for (parts, 0..) |at, i| if (value[at] == .token and value[at].token.type == .delim and value[at].token.value.len == 1 and value[at].token.value[0] == '/') {
            if (split_at != null) return true;
            split_at = i;
        };
        const horizontal = parts[0 .. split_at orelse parts.len];
        const vertical = if (split_at) |s| parts[s + 1 ..] else horizontal;
        if (horizontal.len == 0 or horizontal.len > 4 or vertical.len == 0 or vertical.len > 4) return true;
        if (wide(value, parts)) |w| {
            for (others[0].@"1") |property| try append(a, list, property, w, important);
            return true;
        }
        const pick = [4][4]usize{ .{ 0, 0, 0, 0 }, .{ 0, 1, 0, 1 }, .{ 0, 1, 2, 1 }, .{ 0, 1, 2, 3 } };
        for (others[0].@"1", 0..) |property, corner| {
            const pair = try a.alloc(css.Value, 2);
            pair[0] = value[horizontal[pick[horizontal.len - 1][corner]]];
            pair[1] = value[vertical[pick[vertical.len - 1][corner]]];
            try append(a, list, property, pair, important);
        }
        return true;
    }

    if (eql(name, "columns")) {
        if (wide(value, parts)) |w| {
            try append(a, list, .column_width, w, important);
            try append(a, list, .column_count, w, important);
            return true;
        }
        var width: []const css.Value = style.auto_value;
        var count_: []const css.Value = style.auto_value;
        var seen_width = false;
        var seen_count = false;
        if (parts.len == 0 or parts.len > 2) return true;
        for (parts) |at| {
            const v = value[at];
            if (word(v, &.{"auto"})) continue;
            if (v == .token and v.token.type == .number and v.token.integer) {
                if (seen_count) return true;
                seen_count = true;
                count_ = one(value, at);
            } else {
                if (seen_width) return true;
                seen_width = true;
                width = one(value, at);
            }
        }
        try append(a, list, .column_width, width, important);
        try append(a, list, .column_count, count_, important);
        return true;
    }

    if (eql(name, "flex")) {
        if (wide(value, parts)) |w| {
            for (others[2].@"1") |property| try append(a, list, property, w, important);
            return true;
        }
        if (parts.len == 0 or parts.len > 3) return true;
        const keyword_only = parts.len == 1 and ident(value[parts[0]]) != null;
        if (keyword_only and word(value[parts[0]], &.{"none"})) {
            try append(a, list, .flex_grow, comptime &.{numberValue(0)}, important);
            try append(a, list, .flex_shrink, comptime &.{numberValue(0)}, important);
            try append(a, list, .flex_basis, style.auto_value, important);
            return true;
        }
        if (keyword_only and word(value[parts[0]], &.{"auto"})) {
            try append(a, list, .flex_grow, comptime &.{numberValue(1)}, important);
            try append(a, list, .flex_shrink, comptime &.{numberValue(1)}, important);
            try append(a, list, .flex_basis, style.auto_value, important);
            return true;
        }
        // Up to two numbers, and a basis before or after them.
        var numbers: [2][]const css.Value = undefined;
        var n: usize = 0;
        var basis: ?[]const css.Value = null;
        for (parts) |at| {
            const v = value[at];
            if (v == .token and v.token.type == .number and n < 2) {
                numbers[n] = one(value, at);
                n += 1;
            } else {
                if (basis != null) return true;
                basis = one(value, at);
            }
        }
        if (n == 0 and basis == null) return true;
        try append(a, list, .flex_grow, if (n > 0) numbers[0] else comptime &.{numberValue(1)}, important);
        try append(a, list, .flex_shrink, if (n > 1) numbers[1] else comptime &.{numberValue(1)}, important);
        try append(a, list, .flex_basis, basis orelse comptime &.{percentValue(0)}, important);
        return true;
    }

    if (eql(name, "text-wrap")) {
        if (wide(value, parts)) |w| {
            try append(a, list, .text_wrap_mode, w, important);
            try append(a, list, .text_wrap_style, w, important);
            return true;
        }
        var mode: []const css.Value = comptime &.{identValue("wrap")};
        var kind: []const css.Value = comptime &.{identValue("auto")};
        var seen_mode = false;
        var seen_style = false;
        if (parts.len == 0 or parts.len > 2) return true;
        for (parts) |at| {
            const v = value[at];
            if (word(v, &.{ "wrap", "nowrap" })) {
                if (seen_mode) return true;
                seen_mode = true;
                mode = one(value, at);
            } else if (word(v, &.{ "auto", "balance", "stable", "pretty" })) {
                if (seen_style) return true;
                seen_style = true;
                kind = one(value, at);
            } else return true;
        }
        try append(a, list, .text_wrap_mode, mode, important);
        try append(a, list, .text_wrap_style, kind, important);
        return true;
    }

    if (eql(name, "flex-flow")) {
        if (wide(value, parts)) |w| {
            try append(a, list, .flex_direction, w, important);
            try append(a, list, .flex_wrap, w, important);
            return true;
        }
        var direction: []const css.Value = comptime &.{identValue("row")};
        var wrap_: []const css.Value = comptime &.{identValue("nowrap")};
        var seen_direction = false;
        var seen_wrap = false;
        if (parts.len == 0 or parts.len > 2) return true;
        for (parts) |at| {
            const v = value[at];
            if (word(v, &.{ "row", "row-reverse", "column", "column-reverse" })) {
                if (seen_direction) return true;
                seen_direction = true;
                direction = one(value, at);
            } else if (word(v, &.{ "nowrap", "wrap", "wrap-reverse" })) {
                if (seen_wrap) return true;
                seen_wrap = true;
                wrap_ = one(value, at);
            } else return true;
        }
        try append(a, list, .flex_direction, direction, important);
        try append(a, list, .flex_wrap, wrap_, important);
        return true;
    }

    if (eql(name, "white-space")) {
        // A shorthand of `white-space-collapse` and `text-wrap-mode` (CSS Text
        // 4 §3), so that a longhand before or after it in the cascade loses
        // or wins by its place, as for any shorthand (CSS-9). The legacy
        // keywords are values of the two.
        if (wide(value, parts)) |w| {
            try append(a, list, .white_space_collapse, w, important);
            try append(a, list, .text_wrap_mode, w, important);
            return true;
        }
        var collapse: []const css.Value = comptime &.{identValue("collapse")};
        var wrap_: []const css.Value = comptime &.{identValue("wrap")};
        if (parts.len == 1 and value[parts[0]] == .token and value[parts[0]].token.type == .ident) {
            const legacy = [_][3][]const u8{
                .{ "normal", "collapse", "wrap" },   .{ "pre", "preserve", "nowrap" },
                .{ "pre-wrap", "preserve", "wrap" }, .{ "pre-line", "preserve-breaks", "wrap" },
                .{ "nowrap", "collapse", "nowrap" }, .{ "break-spaces", "break-spaces", "wrap" },
            };
            inline for (legacy) |l| if (eql(value[parts[0]].token.value, l[0])) {
                try append(a, list, .white_space_collapse, comptime &.{identValue(l[1])}, important);
                try append(a, list, .text_wrap_mode, comptime &.{identValue(l[2])}, important);
                return true;
            };
        }
        var seen_collapse = false;
        var seen_wrap = false;
        if (parts.len == 0 or parts.len > 3) return true;
        for (parts) |at| {
            const v = value[at];
            if (word(v, &.{ "collapse", "preserve", "preserve-breaks", "break-spaces" })) {
                if (seen_collapse) return true;
                seen_collapse = true;
                collapse = one(value, at);
            } else if (word(v, &.{ "wrap", "nowrap" })) {
                if (seen_wrap) return true;
                seen_wrap = true;
                wrap_ = one(value, at);
            } else if (!word(v, &.{ "trim-inner", "discard-before", "discard-after", "discard-inner" })) return true;
        }
        try append(a, list, .white_space_collapse, collapse, important);
        try append(a, list, .text_wrap_mode, wrap_, important);
        return true;
    }

    if (eql(name, "grid-row") or eql(name, "grid-column") or eql(name, "grid-area")) {
        // Lines separated by slashes.
        var lines: [4][]const css.Value = undefined;
        var n: usize = 0;
        var start: usize = 0;
        for (value, 0..) |v, i| {
            const slash = v == .token and v.token.type == .delim and mem.eql(u8, v.token.value, "/");
            if (!slash and i + 1 != value.len) continue;
            const end = if (slash) i else i + 1;
            if (n == lines.len) return true;
            lines[n] = trimSpace(value[start..end]);
            if (lines[n].len == 0) return true;
            n += 1;
            start = i + 1;
        }
        const area = eql(name, "grid-area");
        const limit: usize = if (area) 4 else 2;
        if (n == 0 or n > limit) return true;
        const row_pair = [_]Property{ .grid_row_start, .grid_row_end };
        const column_pair = [_]Property{ .grid_column_start, .grid_column_end };
        const all_four = [_]Property{ .grid_row_start, .grid_column_start, .grid_row_end, .grid_column_end };
        const target: []const Property = if (eql(name, "grid-row")) &row_pair else if (eql(name, "grid-column")) &column_pair else &all_four;
        for (target, 0..) |property, i| {
            const given = if (i < n) lines[i] else if (area and i >= 2) lines[i - 2] else style.auto_value;
            try append(a, list, property, given, important);
        }
        return true;
    }

    if (eql(name, "list-style")) {
        var kind: []const css.Value = style.initial_value;
        var position: []const css.Value = style.initial_value;
        var picture: []const css.Value = style.initial_value;
        if (wide(value, parts)) |w| {
            kind = w;
            position = w;
            picture = w;
        } else {
            var seen_position = false;
            var seen_kind = false;
            var seen_picture = false;
            var nones: usize = 0;
            for (parts) |at| {
                const v = value[at];
                if (layout.enumValue(layout.ListPosition, v) != null) {
                    if (seen_position) return true;
                    seen_position = true;
                    position = one(value, at);
                } else if (word(v, &.{"none"})) {
                    // One for the type and one for the image.
                    nones += 1;
                    if (nones > 2) return true;
                    if (!seen_kind) kind = one(value, at);
                    if (!seen_picture) picture = one(value, at);
                } else if (v == .group and v.group.open == .function and !std.ascii.eqlIgnoreCase(v.group.name, "symbols") or (v == .token and v.token.type == .url)) {
                    if (seen_picture) return true;
                    seen_picture = true;
                    picture = one(value, at);
                } else {
                    if (seen_kind) return true;
                    seen_kind = true;
                    kind = one(value, at);
                }
            }
            if (nones == 2 and (seen_kind or seen_picture)) return true;
            if (nones == 1 and seen_kind and seen_picture) return true;
        }
        try append(a, list, .list_style_type, kind, important);
        try append(a, list, .list_style_position, position, important);
        try append(a, list, .list_style_image, picture, important);
        return true;
    }

    if (eql(name, "font-variant")) return fontVariant(a, list, value, parts, important);
    if (eql(name, "background")) return background(a, list, value, important);
    if (eql(name, "mask")) return mask(a, list, value, parts, important);
    return false;
}

fn fontVariant(a: mem.Allocator, list: *List, value: []const css.Value, parts: []const usize, important: bool) Error!bool {
    const longhands = others[6].@"1";
    if (wide(value, parts)) |w| {
        for (longhands) |p| try append(a, list, p, w, important);
        return true;
    }
    const normal = identValue("normal");
    var each: [6]std.ArrayList(css.Value) = @splat(.empty);
    if (parts.len == 0) return true;
    if (parts.len == 1 and word(value[parts[0]], &.{"normal"})) {
        // All of them are their initial.
    } else if (parts.len == 1 and word(value[parts[0]], &.{"none"})) {
        try each[1].append(a, identValue("none"));
    } else for (parts) |at| {
        const v = value[at];
        const group: usize = if (word(v, &.{ "small-caps", "all-small-caps", "petite-caps", "all-petite-caps", "unicase", "titling-caps" }))
            0
        else if (word(v, &.{ "common-ligatures", "no-common-ligatures", "discretionary-ligatures", "no-discretionary-ligatures", "historical-ligatures", "no-historical-ligatures", "contextual", "no-contextual" }))
            1
        else if (word(v, &.{ "lining-nums", "oldstyle-nums", "proportional-nums", "tabular-nums", "diagonal-fractions", "stacked-fractions", "ordinal", "slashed-zero" }))
            2
        else if (word(v, &.{ "jis78", "jis83", "jis90", "jis04", "simplified", "traditional", "full-width", "proportional-width", "ruby" }))
            3
        else if (word(v, &.{ "sub", "super" }))
            4
        else if (word(v, &.{ "text", "emoji", "unicode" }))
            5
        else if (v == .group and v.group.open == .function and word(identValue(v.group.name), &.{ "stylistic", "historical-forms", "styleset", "character-variant", "swash", "ornaments", "annotation" }))
            continue
        else if (word(v, &.{"historical-forms"}))
            continue
        else
            return true;
        if (group == 0 and each[0].items.len != 0) return true;
        if (group == 4 and each[4].items.len != 0) return true;
        if (group == 5 and each[5].items.len != 0) return true;
        try each[group].append(a, v);
    }
    for (longhands, 0..) |p, i| {
        try append(a, list, p, if (each[i].items.len == 0) try a.dupe(css.Value, &.{normal}) else each[i].items, important);
    }
    return true;
}

// ------------------------------------------------------------ background

const Layer = struct {
    image: []const css.Value = &.{},
    position: []const css.Value = &.{},
    size: []const css.Value = &.{},
    repeat: []const css.Value = &.{},
    attachment: []const css.Value = &.{},
    origin: []const css.Value = &.{},
    clip: []const css.Value = &.{},
    color: ?[]const css.Value = null,
};

fn isPositionPart(v: css.Value, units: values.Units) bool {
    return word(v, &.{ "left", "right", "top", "bottom", "center" }) or grammar.lp(v, units, false, true) != null;
}

fn layer(item: []const css.Value, last: bool) ?Layer {
    const units: values.Units = .{ .viewport = .{ .width = 1, .height = 1 } };
    var out: Layer = .{};
    var at: usize = 0;
    var boxes: usize = 0;
    var first_box: []const css.Value = &.{};
    while (at < item.len) {
        const v = item[at];
        if (grammar.isSpace(v)) {
            at += 1;
            continue;
        }
        if (v == .token and v.token.type == .delim and v.token.value.len == 1 and v.token.value[0] == '/') return null;
        if (word(v, &.{"none"}) or (v == .token and v.token.type == .url) or (v == .group and v.group.open == .function and !word(identValue(v.group.name), &.{ "calc", "min", "max", "clamp", "var" }) and values.color(v) == null)) {
            if (out.image.len != 0) return null;
            out.image = item[at .. at + 1];
            at += 1;
        } else if (word(v, &.{ "repeat-x", "repeat-y", "repeat", "no-repeat", "space", "round" })) {
            if (out.repeat.len != 0) return null;
            var end = at + 1;
            var look = end;
            while (look < item.len and grammar.isSpace(item[look])) look += 1;
            if (!word(v, &.{ "repeat-x", "repeat-y" }) and look < item.len and word(item[look], &.{ "repeat", "no-repeat", "space", "round" })) end = look + 1;
            out.repeat = item[at..end];
            at = end;
        } else if (word(v, &.{ "scroll", "fixed", "local" })) {
            if (out.attachment.len != 0) return null;
            out.attachment = item[at .. at + 1];
            at += 1;
        } else if (word(v, &.{ "border-box", "padding-box", "content-box", "text" })) {
            boxes += 1;
            if (boxes > 2) return null;
            if (boxes == 1) {
                first_box = item[at .. at + 1];
                out.origin = first_box;
                out.clip = first_box;
            } else out.clip = item[at .. at + 1];
            at += 1;
        } else if (word(v, &.{"currentcolor"}) or values.color(v) != null) {
            if (out.color != null or !last) return null;
            out.color = item[at .. at + 1];
            at += 1;
        } else if (isPositionPart(v, units)) {
            if (out.position.len != 0) return null;
            var end = at;
            var count_: usize = 0;
            while (end < item.len) {
                if (grammar.isSpace(item[end])) {
                    end += 1;
                    continue;
                }
                if (!isPositionPart(item[end], units) or count_ == 4) break;
                count_ += 1;
                end += 1;
            }
            // Trailing white space is not part of it.
            var stop = end;
            while (stop > at and grammar.isSpace(item[stop - 1])) stop -= 1;
            out.position = item[at..stop];
            at = stop;
            // `/ size`.
            var look = at;
            while (look < item.len and grammar.isSpace(item[look])) look += 1;
            if (look < item.len and item[look] == .token and item[look].token.type == .delim and item[look].token.value.len == 1 and item[look].token.value[0] == '/') {
                look += 1;
                const from = look;
                var size_end = look;
                var sizes: usize = 0;
                while (size_end < item.len) {
                    if (grammar.isSpace(item[size_end])) {
                        size_end += 1;
                        continue;
                    }
                    const w = item[size_end];
                    const fits = word(w, &.{ "auto", "cover", "contain" }) or grammar.lp(w, units, true, true) != null;
                    if (!fits or sizes == 2) break;
                    sizes += 1;
                    size_end += 1;
                }
                var stop_size = size_end;
                while (stop_size > from and grammar.isSpace(item[stop_size - 1])) stop_size -= 1;
                if (sizes == 0) return null;
                out.size = item[from..stop_size];
                at = stop_size;
            }
        } else return null;
    }
    return out;
}

fn background(a: mem.Allocator, list: *List, value: []const css.Value, important: bool) Error!bool {
    const longhands = others[5].@"1";
    var layers: std.ArrayList(Layer) = .empty;
    var items: grammar.Items = .{ .values = value };
    var n: usize = 0;
    while (items.next()) |item| {
        n += 1;
        if (n > 32) return true;
        // The next one decides whether this is the last.
        var rest = items;
        const last = rest.next() == null;
        try layers.append(a, layer(item, last) orelse return true);
    }
    if (layers.items.len == 0) return true;
    var defaults: [7][]const css.Value = .{
        comptime &.{identValue("none")},
        comptime &.{ identValue("left"), identValue("top") },
        comptime &.{identValue("auto")},
        comptime &.{identValue("repeat")},
        comptime &.{identValue("scroll")},
        comptime &.{identValue("padding-box")},
        comptime &.{identValue("border-box")},
    };
    _ = &defaults;
    inline for (.{ "image", "position", "size", "repeat", "attachment", "origin", "clip" }, 0..) |field, i| {
        var each: std.ArrayList([]const css.Value) = .empty;
        for (layers.items) |l| {
            const given = @field(l, field);
            // Alone, one box is both the origin and the clip.
            try each.append(a, if (given.len != 0) given else defaults[i]);
        }
        try append(a, list, longhands[i], try joined(a, each.items), important);
    }
    const color = layers.items[layers.items.len - 1].color;
    try append(a, list, .background_color, color orelse style.initial_value, important);
    return true;
}

// ---------------------------------------------------------------- mask

/// One layer of `mask`, its parts in any order (CSS Masking 1 §7.9). The
/// fields are in the order of the longhands.
const MaskLayer = struct {
    image: []const css.Value = &.{},
    position: []const css.Value = &.{},
    size: []const css.Value = &.{},
    repeat: []const css.Value = &.{},
    origin: []const css.Value = &.{},
    clip: []const css.Value = &.{},
    composite: []const css.Value = &.{},
    mode: []const css.Value = &.{},
};

fn isDelimiter(v: css.Value, c: u8) bool {
    return v == .token and v.token.type == .delim and v.token.value.len == 1 and v.token.value[0] == c;
}

fn maskLayer(item: []const css.Value) ?MaskLayer {
    const units: values.Units = .{ .viewport = .{ .width = 1, .height = 1 } };
    const boxes = [_][]const u8{ "border-box", "padding-box", "content-box", "margin-box", "fill-box", "stroke-box", "view-box" };
    const repeats = [_][]const u8{ "repeat", "no-repeat", "space", "round" };
    var out: MaskLayer = .{};
    var at: usize = 0;
    var given: usize = 0;
    var no_clip = false;
    while (at < item.len) {
        const v = item[at];
        if (grammar.isSpace(v)) {
            at += 1;
            continue;
        }
        var end = at + 1;
        if (word(v, &.{"none"}) or (v == .token and v.token.type == .url) or (v == .group and v.group.open == .function and !word(identValue(v.group.name), &.{ "calc", "min", "max", "clamp", "var" }))) {
            if (out.image.len != 0) return null;
            out.image = item[at..end];
        } else if (word(v, &.{ "repeat-x", "repeat-y" }) or word(v, &repeats)) {
            if (out.repeat.len != 0) return null;
            var look = end;
            while (look < item.len and grammar.isSpace(item[look])) look += 1;
            if (word(v, &repeats) and look < item.len and word(item[look], &repeats)) end = look + 1;
            out.repeat = item[at..end];
        } else if (word(v, &boxes)) {
            // One box is both the origin and the clip, unless `no-clip` is.
            given += 1;
            if (given > 2) return null;
            if (given == 1) {
                out.origin = item[at..end];
                if (!no_clip) out.clip = item[at..end];
            } else if (no_clip) return null else out.clip = item[at..end];
        } else if (word(v, &.{"no-clip"})) {
            if (no_clip or given == 2) return null;
            no_clip = true;
            out.clip = item[at..end];
        } else if (word(v, &.{ "add", "subtract", "intersect", "exclude" })) {
            if (out.composite.len != 0) return null;
            out.composite = item[at..end];
        } else if (word(v, &.{ "alpha", "luminance", "match-source" })) {
            if (out.mode.len != 0) return null;
            out.mode = item[at..end];
        } else if (isPositionPart(v, units)) {
            if (out.position.len != 0) return null;
            var parts_: usize = 1;
            var look = end;
            while (look < item.len) : (look += 1) {
                if (grammar.isSpace(item[look])) continue;
                if (parts_ == 4 or !isPositionPart(item[look], units)) break;
                parts_ += 1;
                end = look + 1;
            }
            out.position = item[at..end];
            // `/ size`.
            look = end;
            while (look < item.len and grammar.isSpace(item[look])) look += 1;
            if (look < item.len and isDelimiter(item[look], '/')) {
                look += 1;
                const from = look;
                var sizes: usize = 0;
                while (look < item.len) : (look += 1) {
                    if (grammar.isSpace(item[look])) continue;
                    const w = item[look];
                    if (sizes == 2 or !(word(w, &.{ "auto", "cover", "contain" }) or grammar.lp(w, units, true, true) != null)) break;
                    sizes += 1;
                    end = look + 1;
                }
                if (sizes == 0) return null;
                out.size = trimSpace(item[from..end]);
            }
        } else return null;
        at = end;
    }
    return out;
}

/// A layer that cannot be read drops the whole declaration.
fn mask(a: mem.Allocator, list: *List, value: []const css.Value, parts: []const usize, important: bool) Error!bool {
    const longhands = others[11].@"1";
    if (parts.len == 0) return true;
    if (wide(value, parts)) |w| {
        for (longhands) |p| try append(a, list, p, w, important);
        return true;
    }
    var layers: std.ArrayList(MaskLayer) = .empty;
    var items: grammar.Items = .{ .values = value };
    while (items.next()) |item| {
        if (layers.items.len == 32) return true;
        try layers.append(a, maskLayer(item) orelse return true);
    }
    if (layers.items.len == 0) return true;
    const defaults = [_][]const css.Value{
        comptime &.{identValue("none")},
        comptime &.{ identValue("left"), identValue("top") },
        comptime &.{identValue("auto")},
        comptime &.{identValue("repeat")},
        comptime &.{identValue("border-box")},
        comptime &.{identValue("border-box")},
        comptime &.{identValue("add")},
        comptime &.{identValue("match-source")},
    };
    inline for (@typeInfo(MaskLayer).@"struct".field_names, 0..) |field, i| {
        var each: std.ArrayList([]const css.Value) = .empty;
        for (layers.items) |l| {
            const part = @field(l, field);
            try each.append(a, if (part.len != 0) part else defaults[i]);
        }
        try append(a, list, longhands[i], try joined(a, each.items), important);
    }
    return true;
}
