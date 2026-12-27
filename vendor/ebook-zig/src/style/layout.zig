// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! The properties a reader needs to lay text out: typography, which is
//! inherited, and the box of an element, which is not. Nothing here does the
//! laying out.
//!
//! Each field is named for its CSS property, with `_` for `-`.

const std = @import("std");

const css = @import("../css/parser.zig");
const values = @import("values.zig");
pub const types = @import("types.zig");
pub const grammar = @import("grammar.zig");
const counters = @import("counters.zig");
const effects = @import("effects.zig");
const Length = values.Length;
const Color = values.Color;
const Units = values.Units;

const zero: Length = .{ .em = 0 };
/// `medium`, the width of a border that names none: 3px.
const medium: Length = .{ .em = 3.0 / 16.0 };

/// `normal` is the font's own; a `number` is times the font size of whatever
/// text it applies to.
pub const LineHeight = union(enum) { normal, number: f32, em: f32 };

pub const Caps = enum { normal, small_caps, all_small_caps, petite_caps, all_petite_caps, unicase, titling_caps };
pub const Hyphens = enum { manual, none, auto };
pub const AlignLast = enum { auto, start, end, left, right, center, justify };
pub const WordBreak = enum { normal, break_all, keep_all, break_word };
pub const OverflowWrap = enum { normal, break_word, anywhere };
pub const LineBreak = enum { auto, loose, normal, strict, anywhere };
pub const WritingMode = enum { horizontal_tb, vertical_rl, vertical_lr, sideways_rl, sideways_lr };
pub const TextOrientation = enum { mixed, upright, sideways };
/// The marker of a list item; see `marker`.
pub const ListType = enum {
    disc,
    circle,
    square,
    disclosure_open,
    disclosure_closed,
    decimal,
    decimal_leading_zero,
    lower_roman,
    upper_roman,
    lower_alpha,
    upper_alpha,
    lower_latin,
    upper_latin,
    lower_greek,
    /// `Typography.list_style_string`, as written in the sheet.
    string,
    /// A style a sheet may define, or the standard has beyond those above:
    /// `Typography.list_style_string` is its name, or `symbols()` encoded by
    /// `counters.encodeSymbols`.
    named,
    none,
};
pub const ListPosition = enum { outside, inside };
pub const FontKerning = enum { auto, normal, none };
pub const BorderCollapse = enum { separate, collapse };
pub const CaptionSide = enum { top, bottom };
/// `text-emphasis-style`: the mark set over or beside each character.
pub const Emphasis = struct {
    mark: enum { none, dot, circle, double_circle, triangle, sesame } = .none,
    open: bool = false,
};

/// Inherited.
pub const Typography = struct {
    line_height: LineHeight = .normal,
    letter_spacing: Length = zero,
    word_spacing: Length = zero,
    font_variant_caps: Caps = .normal,
    /// A percentage of the font's normal width.
    font_stretch: f32 = 100,
    hyphens: Hyphens = .manual,
    text_align_last: AlignLast = .auto,
    word_break: WordBreak = .normal,
    overflow_wrap: OverflowWrap = .normal,
    line_break: LineBreak = .auto,
    writing_mode: WritingMode = .horizontal_tb,
    text_orientation: TextOrientation = .mixed,
    text_emphasis_style: Emphasis = .{},
    /// Null for the colour of the text.
    text_emphasis_color: ?Color = null,
    list_style_type: ListType = .disc,
    list_style_string: []const u8 = "",
    list_style_position: ListPosition = .outside,
    widows: u16 = 2,
    orphans: u16 = 2,
    tab_size: u16 = 8,
    border_collapse: BorderCollapse = .separate,
    border_spacing: Length = zero,
    caption_side: CaptionSide = .top,
    font_kerning: FontKerning = .auto,
    font_variant_ligatures: types.Ligatures = .{},
    font_variant_numeric: types.Numeric = .{},
    font_variant_east_asian: types.EastAsian = .{},
    font_variant_position: types.VariantPosition = .normal,
    font_variant_emoji: types.VariantEmoji = .normal,
    font_feature_settings: []const types.FontSetting = &.{},
    font_variation_settings: []const types.FontSetting = &.{},
    font_synthesis: types.Synthesis = .{},
    /// The ratio of the x-height to keep; null for `none`, -1 for `from-font`.
    font_size_adjust: ?f32 = null,
    font_optical_sizing: types.OpticalSizing = .auto,
    text_rendering: types.TextRendering = .auto,
    text_justify: types.TextJustify = .auto,
    dominant_baseline: types.DominantBaseline = .auto,
    text_autospace: types.TextAutospace = .normal,
    text_wrap_style: types.TextWrapStyle = .auto,
    hanging_punctuation: types.Hanging = .{},
    /// Null for `auto`.
    text_underline_offset: ?Length = null,
    text_underline_position: types.UnderlinePosition = .{},
    text_decoration_skip_ink: types.SkipInk = .auto,
    text_emphasis_position: types.EmphasisPosition = .{},
    text_shadow: []const types.Shadow = &.{},
    /// "" for `auto`.
    hyphenate_character: []const u8 = "",
    hyphenate_limit_chars: types.HyphenLimit = .{},
    text_combine_upright: types.CombineUpright = .none,
    text_spacing_trim: types.SpacingTrim = .normal,
    list_style_image: types.Image = .{ .kind = .none, .text = "" },
    /// As above; these are inherited.
    font_palette: []const u8 = "",
    font_variant_alternates: []const u8 = "",
    cursor: []const u8 = "",
    pointer_events: []const u8 = "",
};

pub const BorderStyle = enum { none, hidden, dotted, dashed, solid, double, groove, ridge, inset, outset };
pub const Float = enum { none, left, right, inline_start, inline_end };
pub const Clear = enum { none, left, right, both, inline_start, inline_end };
pub const BreakInside = enum { auto, avoid, avoid_page, avoid_column };
pub const UnicodeBidi = enum { normal, embed, isolate, bidi_override, isolate_override, plaintext };
pub const BoxSizing = enum { content_box, border_box };

/// Not inherited. A border is drawn only where its style is not `none` or
/// `hidden`; a null border colour is the colour of the text.
pub const Box = struct {
    padding_top: Length = zero,
    padding_right: Length = zero,
    padding_bottom: Length = zero,
    padding_left: Length = zero,
    border_top_width: Length = medium,
    border_right_width: Length = medium,
    border_bottom_width: Length = medium,
    border_left_width: Length = medium,
    border_top_style: BorderStyle = .none,
    border_right_style: BorderStyle = .none,
    border_bottom_style: BorderStyle = .none,
    border_left_style: BorderStyle = .none,
    border_top_color: ?Color = null,
    border_right_color: ?Color = null,
    border_bottom_color: ?Color = null,
    border_left_color: ?Color = null,
    /// Null for none.
    background_color: ?Color = null,
    /// Null for `auto` or `none`.
    width: ?Length = null,
    height: ?Length = null,
    min_width: ?Length = null,
    min_height: ?Length = null,
    max_width: ?Length = null,
    max_height: ?Length = null,
    box_sizing: BoxSizing = .content_box,
    float: Float = .none,
    clear: Clear = .none,
    break_inside: BreakInside = .auto,
    unicode_bidi: UnicodeBidi = .normal,
    /// What kind of layout the element's own box has.
    formatting: types.Formatting = .flow,
    position: types.Positioning = .static,
    /// Null for `auto`.
    top: ?Length = null,
    right: ?Length = null,
    bottom: ?Length = null,
    left: ?Length = null,
    /// Null for `auto`.
    z_index: ?i32 = null,
    opacity: f32 = 1,
    overflow_x: types.Overflow = .visible,
    overflow_y: types.Overflow = .visible,
    border_top_left_radius: types.Radius = .{ .h = zero, .v = zero },
    border_top_right_radius: types.Radius = .{ .h = zero, .v = zero },
    border_bottom_right_radius: types.Radius = .{ .h = zero, .v = zero },
    border_bottom_left_radius: types.Radius = .{ .h = zero, .v = zero },
    box_shadow: []const types.Shadow = &.{},
    outline_width: Length = medium,
    outline_style: BorderStyle = .none,
    /// Null for the colour of the text.
    outline_color: ?Color = null,
    outline_offset: Length = zero,
    /// The background layers: each list is used round and round for as many
    /// layers as there are images.
    background_image: []const types.Image = &.{},
    background_position: []const types.BackgroundPosition = &.{},
    background_size: []const types.BackgroundSize = &.{},
    background_repeat: []const types.BackgroundRepeat = &.{},
    background_attachment: []const types.Attachment = &.{},
    background_clip: []const types.BackgroundBox = &.{},
    background_origin: []const types.BackgroundBox = &.{},
    /// The mask layers (CSS Masking 1 §7), as lists like the background's;
    /// those with keywords only are kept as text.
    mask_image: []const types.Image = &.{},
    mask_position: []const types.BackgroundPosition = &.{},
    mask_size: []const types.BackgroundSize = &.{},
    mask_repeat: []const types.BackgroundRepeat = &.{},
    mask_mode: []const u8 = "",
    mask_clip: []const u8 = "",
    mask_origin: []const u8 = "",
    mask_composite: []const u8 = "",
    mask_type: []const u8 = "",
    object_fit: types.ObjectFit = .fill,
    object_position: types.BackgroundPosition = .{ .x = .{ .percent = 50 }, .y = .{ .percent = 50 } },
    /// Null for `auto`.
    aspect_ratio: ?f32 = null,
    flex_direction: types.FlexDirection = .row,
    flex_wrap: types.FlexWrap = .nowrap,
    flex_grow: f32 = 0,
    flex_shrink: f32 = 1,
    /// Null for `auto` and `content`.
    flex_basis: ?Length = null,
    order: i32 = 0,
    justify_content: types.Alignment = .normal,
    justify_items: types.Alignment = .normal,
    justify_self: types.Alignment = .auto,
    align_content: types.Alignment = .normal,
    align_items: types.Alignment = .normal,
    align_self: types.Alignment = .auto,
    /// Null for `normal`.
    row_gap: ?Length = null,
    column_gap: ?Length = null,
    /// The grid properties, as the text of their values.
    grid_template_columns: []const u8 = "",
    grid_template_rows: []const u8 = "",
    grid_template_areas: []const u8 = "",
    grid_auto_columns: []const u8 = "",
    grid_auto_rows: []const u8 = "",
    grid_auto_flow: []const u8 = "",
    grid_column_start: []const u8 = "",
    grid_column_end: []const u8 = "",
    grid_row_start: []const u8 = "",
    grid_row_end: []const u8 = "",
    /// Null for `auto`.
    column_count: ?u16 = null,
    column_width: ?Length = null,
    column_rule_width: Length = medium,
    column_rule_style: BorderStyle = .none,
    column_rule_color: ?Color = null,
    column_fill: types.ColumnFill = .balance,
    column_span: types.ColumnSpan = .none,
    alignment_baseline: types.AlignmentBaseline = .baseline,
    box_decoration_break: types.BoxDecorationBreak = .slice,
    container_type: types.ContainerType = .normal,
    interpolate_size: types.InterpolateSize = .numeric_only,
    /// The text of a value of one of the properties of `effects.zig`; "" is the
    /// initial value.
    transform: []const u8 = "",
    transform_origin: []const u8 = "",
    transform_box: []const u8 = "",
    transform_style: []const u8 = "",
    translate: []const u8 = "",
    rotate: []const u8 = "",
    scale: []const u8 = "",
    perspective: []const u8 = "",
    perspective_origin: []const u8 = "",
    backface_visibility: []const u8 = "",
    filter: []const u8 = "",
    backdrop_filter: []const u8 = "",
    clip_path: []const u8 = "",
    will_change: []const u8 = "",
    contain: []const u8 = "",
    content_visibility: []const u8 = "",
    margin_trim: []const u8 = "",
    container_name: []const u8 = "",
    mix_blend_mode: []const u8 = "",
    isolation: []const u8 = "",
    transition_property: []const u8 = "",
    transition_duration: []const u8 = "",
    transition_delay: []const u8 = "",
    transition_timing_function: []const u8 = "",
    transition_behavior: []const u8 = "",
    animation_name: []const u8 = "",
    animation_duration: []const u8 = "",
    animation_delay: []const u8 = "",
    animation_timing_function: []const u8 = "",
    animation_iteration_count: []const u8 = "",
    animation_direction: []const u8 = "",
    animation_fill_mode: []const u8 = "",
    animation_play_state: []const u8 = "",
    animation_composition: []const u8 = "",
    animation_timeline: []const u8 = "",
    user_select: []const u8 = "",

    /// Whether the layout needs to know about the box: it draws something,
    /// takes part in flex, grid, column or positioned layout, has a size or
    /// floats.
    pub fn significant(b: Box) bool {
        if (b.visible()) return true;
        if (b.formatting == .flex or b.formatting == .grid or b.formatting == .table) return true;
        if (b.position != .static or b.float != .none or b.opacity != 1) return true;
        if (b.overflow_x != .visible or b.overflow_y != .visible) return true;
        if (b.column_count != null or b.column_width != null) return true;
        if (b.width != null or b.height != null or b.min_width != null or b.min_height != null or b.max_width != null or b.max_height != null) return true;
        return b.aspect_ratio != null;
    }

    /// Whether there is anything to draw or leave room for around the content.
    pub fn visible(b: Box) bool {
        if (b.background_color) |c| if (c.a != 0) return true;
        for (b.background_image) |image| if (image.kind != .none) return true;
        if (b.box_shadow.len != 0 or (b.outline_style != .none and b.outline_style != .hidden)) return true;
        for ([_]BorderStyle{ b.border_top_style, b.border_right_style, b.border_bottom_style, b.border_left_style }) |s| {
            if (s != .none and s != .hidden) return true;
        }
        return !(b.padding_top.isZero() and b.padding_right.isZero() and b.padding_bottom.isZero() and b.padding_left.isZero());
    }
};

/// Whether `value` is the keyword `tag` names, with `-` for `_`.
fn is(k: []const u8, tag: []const u8) bool {
    if (k.len != tag.len) return false;
    for (k, tag) |a, b| {
        if (std.ascii.toLower(a) != if (b == '_') '-' else b) return false;
    }
    return true;
}

fn ident(v: css.Value) ?[]const u8 {
    return if (v == .token and v.token.type == .ident) v.token.value else null;
}

pub fn enumValue(comptime E: type, v: css.Value) ?E {
    const k = ident(v) orelse return null;
    // Values the property accepts under other names (CSS-18). The SVG 1.1 ones
    // are optional, and compute to these (CSS Writing Modes 3 §3.2.1.1); the
    // `-webkit-` and `-moz-` ones are the old names of Blink's and WebKit's
    // `isolate` and the like.
    if (E == WritingMode) {
        if (word(v, &.{ "lr", "lr-tb", "rl", "rl-tb" })) return .horizontal_tb;
        if (word(v, &.{ "tb", "tb-rl" })) return .vertical_rl;
    }
    if (E == UnicodeBidi) {
        if (word(v, &.{ "-webkit-isolate", "-moz-isolate" })) return .isolate;
        if (word(v, &.{"-webkit-isolate-override"})) return .isolate_override;
        if (word(v, &.{"-webkit-plaintext"})) return .plaintext;
    }
    inline for (std.enums.values(E)) |e| {
        if (is(k, @tagName(e))) return e;
    }
    return null;
}

fn word(v: css.Value, words: []const []const u8) bool {
    const k = ident(v) orelse return false;
    for (words) |w| if (std.ascii.eqlIgnoreCase(k, w)) return true;
    return false;
}

/// A length that may not be negative.
fn size(v: css.Value, units: Units) ?Length {
    var l = values.length(v, units) orelse return null;
    switch (l) {
        .em, .percent => |*n| if (n.* < 0) {
            // A calculation is brought into range; a number written so is not.
            if (v == .token) return null;
            n.* = 0;
        },
        .mixed => {},
    }
    return l;
}

fn count(v: css.Value, lowest: u16) ?u16 {
    const n = values.number(v, .{}) orelse return null;
    if (!(n >= @as(f64, @floatFromInt(lowest)) and n <= 1000) or n != @floor(n)) return null;
    return @intFromFloat(n);
}

fn lineHeight(v: css.Value, units: Units) ?LineHeight {
    if (word(v, &.{"normal"})) return .normal;
    if (values.number(v, units)) |n| return if (n >= 0) .{ .number = values.clamp(n) } else null;
    return switch (size(v, units) orelse return null) {
        .em => |e| .{ .em = e },
        // A percentage is of the element's own font size, and then inherited
        // as that length.
        .percent => |p| .{ .em = values.clamp(@as(f64, p) / 100 * units.em) },
        .mixed => |m| .{ .em = values.clamp(@as(f64, m.percent) / 100 * units.em + m.em) },
    };
}

pub fn stretch(v: css.Value) ?f32 {
    const keywords = [_]struct { []const u8, f32 }{
        .{ "ultra-condensed", 50 }, .{ "extra-condensed", 62.5 }, .{ "condensed", 75 }, .{ "semi-condensed", 87.5 },
        .{ "normal", 100 },         .{ "semi-expanded", 112.5 },  .{ "expanded", 125 }, .{ "extra-expanded", 150 },
        .{ "ultra-expanded", 200 },
    };
    for (keywords) |k| if (word(v, &.{k[0]})) return k[1];
    if (v == .token and v.token.type == .percentage and v.token.number >= 0) return values.clamp(v.token.number);
    return null;
}

/// `filled || open` and one of the marks.
fn emphasis(list: []const css.Value) ?Emphasis {
    var out: Emphasis = .{};
    var seen = false;
    var named = false;
    for (list) |v| {
        const k = ident(v) orelse continue;
        if (std.ascii.eqlIgnoreCase(k, "none")) return .{};
        if (std.ascii.eqlIgnoreCase(k, "open")) out.open = true else if (std.ascii.eqlIgnoreCase(k, "filled")) out.open = false else {
            out.mark = enumValue(@TypeOf(out.mark), v) orelse return null;
            named = true;
        }
        seen = true;
    }
    if (!seen) return null;
    if (!named) out.mark = .circle;
    return out;
}

/// Properties whose lengths may be negative.
fn signed(comptime name: []const u8) bool {
    const names = [_][]const u8{ "top", "right", "bottom", "left", "text_underline_offset", "outline_offset" };
    inline for (names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

fn singleKeyword(comptime E: type, one: css.Value) ?E {
    return grammar.enumOf(E, one);
}

/// A keyword after `safe`, `unsafe`, `first` or `last`.
fn alignment(parts: []const css.Value) ?types.Alignment {
    if (parts.len == 1) return grammar.enumOf(types.Alignment, parts[0]);
    if (parts.len != 2) return null;
    if (grammar.word(parts[0], &.{ "safe", "unsafe" })) {
        const k = grammar.enumOf(types.Alignment, parts[1]) orelse return null;
        return switch (k) {
            .normal, .stretch, .baseline, .first_baseline, .last_baseline, .space_between, .space_around, .space_evenly, .auto => null,
            else => k,
        };
    }
    if (grammar.word(parts[1], &.{"baseline"})) {
        if (grammar.word(parts[0], &.{"first"})) return .baseline;
        if (grammar.word(parts[0], &.{"last"})) return .last_baseline;
    }
    return null;
}

fn integer(v: css.Value) ?i32 {
    if (v == .token) {
        if (v.token.type != .number or !v.token.integer) return null;
        return @intFromFloat(std.math.clamp(v.token.number, -1e9, 1e9));
    }
    // A calculation comes to a whole number or is rounded to one.
    const n = values.number(v, .{}) orelse return null;
    if (std.math.isNan(n)) return null;
    return @intFromFloat(std.math.clamp(@round(n), -1e9, 1e9));
}

/// Sets one field of `Typography` or `Box` from a value. False, and nothing
/// set, for a value the property does not take.
pub fn set(comptime name: []const u8, out: anytype, list: []const css.Value, units: Units, sink: grammar.Sink) grammar.Error!bool {
    var buffer: [8]css.Value = undefined;
    const parts = grammar.nonSpace(list, &buffer);
    const field = &@field(out, name);
    const T = @TypeOf(field.*);
    const eql = std.mem.eql;
    // The values that take several parts, or a list.
    if (comptime eql(u8, name, "text_emphasis_style")) {
        field.* = emphasis(list) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "text_shadow") or eql(u8, name, "box_shadow")) {
        field.* = try grammar.shadows(list, units, sink, comptime eql(u8, name, "text_shadow")) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "font_feature_settings") or eql(u8, name, "font_variation_settings")) {
        field.* = try grammar.fontSettings(list, sink, comptime eql(u8, name, "font_variation_settings")) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "background_image") or eql(u8, name, "mask_image")) {
        field.* = try grammar.images(list, sink) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "list_style_image")) {
        field.* = try grammar.image(list, sink) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "background_position") or eql(u8, name, "mask_position")) {
        field.* = try grammar.positions(list, units, sink) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "object_position")) {
        field.* = grammar.position(parts orelse return false, units) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "background_size") or eql(u8, name, "mask_size")) {
        field.* = try grammar.sizes(list, units, sink) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "background_repeat") or eql(u8, name, "mask_repeat")) {
        field.* = try grammar.repeats(list, sink) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "background_attachment")) {
        field.* = try grammar.enums(types.Attachment, list, sink) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "background_clip") or eql(u8, name, "background_origin")) {
        field.* = try grammar.enums(types.BackgroundBox, list, sink) orelse return false;
        return true;
    } else if (comptime std.mem.endsWith(u8, name, "_radius")) {
        field.* = grammar.radius(list, units) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "font_variant_ligatures")) {
        field.* = grammar.ligatures(parts orelse return false) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "font_variant_numeric")) {
        field.* = grammar.numeric(parts orelse return false) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "font_variant_east_asian")) {
        field.* = grammar.eastAsian(parts orelse return false) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "font_synthesis")) {
        field.* = grammar.synthesis(parts orelse return false) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "hanging_punctuation")) {
        field.* = grammar.hanging(parts orelse return false) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "text_underline_position")) {
        field.* = grammar.underlinePosition(parts orelse return false) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "text_emphasis_position")) {
        field.* = grammar.emphasisPosition(parts orelse return false) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "hyphenate_limit_chars")) {
        field.* = grammar.hyphenLimit(parts orelse return false) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "hyphenate_character")) {
        field.* = try grammar.hyphenCharacter(parts orelse return false, sink) orelse return false;
        return true;
    } else if (comptime eql(u8, name, "aspect_ratio")) {
        field.* = grammar.aspectRatio(parts orelse return false) orelse return false;
        return true;
    } else if (comptime effects.handles(name)) {
        if (!effects.valid(name, list, units)) return false;
        field.* = try grammar.text(sink, list);
        return true;
    } else if (comptime std.mem.startsWith(u8, name, "grid_")) {
        const p = parts orelse return false;
        if (p.len == 0) return false;
        field.* = try grammar.text(sink, list);
        return true;
    } else if (comptime T == types.Alignment) {
        field.* = alignment(parts orelse return false) orelse return false;
        return true;
    }
    var one = (parts orelse return false);
    // `ex-height 0.5`: which metric is kept apart from the number.
    if (comptime eql(u8, name, "font_size_adjust")) {
        if (one.len == 2 and grammar.word(one[0], &.{ "ex-height", "cap-height", "ch-width", "ic-width", "ic-height" })) one = one[1..];
    }
    if (one.len != 1) return false;
    const v = one[0];
    if (comptime eql(u8, name, "line_height")) {
        field.* = lineHeight(v, units) orelse return false;
    } else if (comptime eql(u8, name, "font_stretch")) {
        field.* = stretch(v) orelse return false;
    } else if (comptime eql(u8, name, "list_style_type")) {
        if (v == .token and v.token.type == .string) {
            out.list_style_type = .string;
            out.list_style_string = v.token.value;
        } else if (v == .group and v.group.open == .function and std.ascii.eqlIgnoreCase(v.group.name, "symbols")) {
            const encoded = (try counters.encodeSymbols(sink.a, v.group)) orelse return false;
            out.list_style_type = .named;
            out.list_style_string = encoded;
        } else if (enumValue(ListType, v)) |x| {
            if (x == .string or x == .named) return false;
            field.* = x;
        } else if (v == .token and v.token.type == .ident) {
            // A name no style defines is written as decimal, by whoever writes it.
            out.list_style_type = .named;
            out.list_style_string = v.token.value;
        } else return false;
    } else if (comptime eql(u8, name, "list_style_string")) {
        // Set together with the type.
        return false;
    } else if (comptime eql(u8, name, "letter_spacing") or eql(u8, name, "word_spacing")) {
        if (grammar.word(v, &.{"normal"})) field.* = zero else field.* = values.length(v, units) orelse return false;
    } else if (comptime eql(u8, name, "font_size_adjust")) {
        if (grammar.word(v, &.{"none"})) {
            field.* = null;
        } else if (grammar.word(v, &.{"from-font"})) {
            field.* = -1;
        } else {
            const n = values.number(v, units) orelse return false;
            if (n < 0) return false;
            field.* = values.clamp(n);
        }
    } else if (comptime eql(u8, name, "outline_style")) {
        field.* = if (grammar.word(v, &.{"auto"})) .solid else enumValue(BorderStyle, v) orelse return false;
    } else if (comptime T == Length) {
        // The width of a border has names.
        if (comptime std.mem.endsWith(u8, name, "_width")) {
            if (grammar.word(v, &.{"thin"})) {
                field.* = .{ .em = 1.0 / 16.0 };
                return true;
            }
            if (grammar.word(v, &.{"medium"})) {
                field.* = medium;
                return true;
            }
            if (grammar.word(v, &.{"thick"})) {
                field.* = .{ .em = 5.0 / 16.0 };
                return true;
            }
        }
        if (comptime signed(name)) {
            field.* = values.length(v, units) orelse return false;
        } else field.* = size(v, units) orelse return false;
    } else if (comptime T == ?Length) {
        if (comptime eql(u8, name, "text_underline_offset") or eql(u8, name, "column_gap") or eql(u8, name, "row_gap") or eql(u8, name, "column_width") or eql(u8, name, "flex_basis") or std.mem.endsWith(u8, name, "width") or std.mem.endsWith(u8, name, "height")) {
            // Lengths that follow the content are left to the layout, as
            // `auto`.
            if (size(v, units)) |x| field.* = x else if (grammar.word(v, &.{ "auto", "none", "normal", "content", "min-content", "max-content", "fit-content", "stretch", "contain", "available", "-webkit-fill-available", "-moz-available", "-webkit-min-content", "-webkit-max-content", "-webkit-fit-content", "-moz-min-content", "-moz-max-content", "-moz-fit-content", "from-font" }) or (v == .group and std.ascii.eqlIgnoreCase(v.group.name, "fit-content"))) field.* = null else return false;
        } else if (grammar.word(v, &.{"auto"})) {
            field.* = null;
        } else field.* = (if (comptime signed(name)) values.length(v, units) else size(v, units)) orelse return false;
    } else if (comptime T == ?Color) {
        if (grammar.word(v, &.{"currentcolor"})) {
            field.* = null;
        } else field.* = values.color(v) orelse return false;
    } else if (comptime T == u16) {
        const lowest: u16 = if (comptime eql(u8, name, "tab_size")) 0 else 1;
        field.* = count(v, lowest) orelse return false;
    } else if (comptime T == ?u16) {
        if (grammar.word(v, &.{"auto"})) field.* = null else field.* = count(v, 1) orelse return false;
    } else if (comptime T == ?i32) {
        if (grammar.word(v, &.{"auto"})) field.* = null else field.* = integer(v) orelse return false;
    } else if (comptime T == i32) {
        field.* = integer(v) orelse return false;
    } else if (comptime T == f32) {
        const n: f64 = if (values.number(v, units)) |plain| plain else if (values.length(v, units)) |l| switch (l) {
            .percent => |c| c / 100.0,
            else => return false,
        } else return false;
        if (std.math.isNan(n)) return false;
        if (comptime eql(u8, name, "opacity")) field.* = values.clamp(std.math.clamp(n, 0, 1)) else {
            if (n < 0) return false;
            field.* = values.clamp(n);
        }
    } else field.* = enumValue(T, v) orelse return false;
    return true;
}

/// The marker of a list item: a symbol, or `ordinal` written in the list's
/// style with a full stop. "" for none, or where a number is needed and there
/// is none. `string` is `Typography.list_style_string`.
pub fn marker(buffer: *[32]u8, list_type: ListType, string: []const u8, ordinal: ?u32) []const u8 {
    switch (list_type) {
        .disc => return "\u{2022}",
        .circle => return "\u{25E6}",
        .square => return "\u{25AA}",
        .disclosure_open => return "\u{25BE}",
        .disclosure_closed => return "\u{25B8}",
        .string => return string,
        .none => return "",
        else => {},
    }
    const n = ordinal orelse return "";
    const written = number(buffer[0 .. buffer.len - 1], list_type, n);
    buffer[written.len] = '.';
    return buffer[0 .. written.len + 1];
}

/// `n` in a counter style, or the symbol of one that is a symbol.
pub fn counter(buffer: *[32]u8, list_type: ListType, n: i64) []const u8 {
    switch (list_type) {
        .disc, .circle, .square, .disclosure_open, .disclosure_closed => return marker(buffer, list_type, "", null),
        .string, .none => return "",
        else => {},
    }
    const value = std.math.cast(u32, n) orelse return std.fmt.bufPrint(buffer, "{d}", .{n}) catch unreachable;
    return number(buffer[0 .. buffer.len - 1], list_type, value);
}

fn number(buffer: []u8, list_type: ListType, n: u32) []const u8 {
    switch (list_type) {
        .lower_alpha, .lower_latin => if (alphabetic(buffer, n, &latin_lower)) |out| return out,
        .upper_alpha, .upper_latin => if (alphabetic(buffer, n, &latin_upper)) |out| return out,
        .lower_greek => if (alphabetic(buffer, n, &greek)) |out| return out,
        .lower_roman => if (roman(buffer, n, false)) |out| return out,
        .upper_roman => if (roman(buffer, n, true)) |out| return out,
        .decimal_leading_zero => return std.fmt.bufPrint(buffer, "{d:0>2}", .{n}) catch unreachable,
        else => {},
    }
    // What a style cannot write is written in decimal (Counter Styles §2).
    return std.fmt.bufPrint(buffer, "{d}", .{n}) catch unreachable;
}

const latin_lower = letters('a');
const latin_upper = letters('A');
const greek = [_]u21{ 'α', 'β', 'γ', 'δ', 'ε', 'ζ', 'η', 'θ', 'ι', 'κ', 'λ', 'μ', 'ν', 'ξ', 'ο', 'π', 'ρ', 'σ', 'τ', 'υ', 'φ', 'χ', 'ψ', 'ω' };

fn letters(first: u21) [26]u21 {
    var out: [26]u21 = undefined;
    for (&out, 0..) |*c, i| c.* = first + @as(u21, @intCast(i));
    return out;
}

/// a, b ... z, aa, ab ...
fn alphabetic(buffer: []u8, ordinal: u32, symbols: []const u21) ?[]const u8 {
    if (ordinal == 0) return null;
    var digits: [8]u21 = undefined;
    var n = ordinal;
    var count_: usize = 0;
    while (n != 0) : (count_ += 1) {
        if (count_ == digits.len) return null;
        n -= 1;
        digits[count_] = symbols[n % symbols.len];
        n /= @intCast(symbols.len);
    }
    var at: usize = 0;
    while (count_ != 0) {
        count_ -= 1;
        at += std.unicode.utf8Encode(digits[count_], buffer[at..]) catch unreachable;
    }
    return buffer[0..at];
}

fn roman(buffer: []u8, ordinal: u32, upper: bool) ?[]const u8 {
    if (ordinal == 0 or ordinal > 3999) return null;
    const parts = [_]struct { u32, []const u8 }{
        .{ 1000, "m" }, .{ 900, "cm" }, .{ 500, "d" }, .{ 400, "cd" }, .{ 100, "c" }, .{ 90, "xc" }, .{ 50, "l" },
        .{ 40, "xl" },  .{ 10, "x" },   .{ 9, "ix" },  .{ 5, "v" },    .{ 4, "iv" },  .{ 1, "i" },
    };
    var n = ordinal;
    var at: usize = 0;
    for (parts) |p| while (n >= p[0]) {
        n -= p[0];
        @memcpy(buffer[at..][0..p[1].len], p[1]);
        at += p[1].len;
    };
    if (upper) {
        for (buffer[0..at]) |*c| c.* = std.ascii.toUpper(c.*);
    }
    return buffer[0..at];
}

test "list markers" {
    const testing = std.testing;
    var buffer: [32]u8 = undefined;
    const cases = [_]struct { ListType, ?u32, []const u8 }{
        .{ .decimal, 7, "7." },              .{ .decimal_leading_zero, 7, "07." },        .{ .lower_alpha, 1, "a." },
        .{ .lower_alpha, 26, "z." },         .{ .upper_alpha, 27, "AA." },                .{ .lower_latin, 28, "ab." },
        .{ .lower_greek, 25, "αα." },
        .{ .lower_roman, 1999, "mcmxcix." }, .{ .upper_roman, 3888, "MMMDCCCLXXXVIII." }, .{ .upper_roman, 4000, "4000." },
        .{ .lower_alpha, 0, "0." },          .{ .decimal, null, "" },                     .{ .disc, null, "\u{2022}" },
        .{ .none, 3, "" },
        .{ .lower_greek, std.math.maxInt(u32), "χλιιδκο." },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case[2], marker(&buffer, case[0], "", case[1]));
    }
}
