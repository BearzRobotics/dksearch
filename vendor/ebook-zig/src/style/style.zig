// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! Computed styles for a small set of properties (decision 0007): the cascade
//! and inheritance of CSS Cascading and Inheritance Level 4, with a default
//! sheet simplified from the HTML Standard's "Rendering" section. No layout.
//!
//! Lengths are in ems of the reader's base font size (16px = 1em), or
//! percentages of the width laid out into.

const std = @import("std");
const mem = std.mem;

const css = @import("../css/parser.zig");
const Limits = @import("../limits.zig").Limits;
const xmldoc = @import("../xmldoc.zig");
pub const selector = @import("selector.zig");
pub const media = @import("media.zig");
pub const Viewport = media.Viewport;
pub const values = @import("values.zig");
pub const layout = @import("layout.zig");
pub const counters = @import("counters.zig");
pub const effects = @import("effects.zig");
const valid = @import("valid.zig");
const shorthand = @import("shorthand.zig");
pub const Typography = layout.Typography;
pub const Box = layout.Box;
pub const marker = layout.marker;
pub const Length = values.Length;
pub const Color = values.Color;
const Units = values.Units;

pub const Display = enum { @"inline", block, list_item, none };
pub const Align = enum { start, left, right, center, justify };
pub const Break = enum { auto, page, avoid };
pub const Transform = enum { none, uppercase, lowercase, capitalize };
/// `auto` is HTML's `dir="auto"`: the first strong character decides.
pub const Direction = enum { ltr, rtl, auto };

/// `text-decoration-style`.
pub const LineStyle = enum { solid, double, dotted, dashed, wavy };
/// The lines of `text-decoration-line`; `blink` is not kept.
pub const Lines = struct { underline: bool = false, overline: bool = false, line_through: bool = false };

/// One line drawn along text.
pub const Line = struct {
    style: LineStyle = .solid,
    /// Null for the reader's own colour.
    color: ?Color = null,
    /// Null for the font's own.
    thickness: ?Length = null,
};

/// The lines to draw along some text, from the element and those around it
/// (CSS Text Decoration 3 §2): an element cannot take away a line an outer one
/// draws.
pub const Decorations = struct {
    underline: ?Line = null,
    overline: ?Line = null,
    line_through: ?Line = null,

    /// With the lines `computed` draws itself. Of two of a kind the inner one
    /// is kept.
    pub fn with(outer: Decorations, computed: *const Computed) Decorations {
        // The line's colour is that of the element that draws it.
        const line: Line = .{ .style = computed.decoration_style, .color = computed.decoration_color orelse computed.color, .thickness = computed.decoration_thickness };
        var out = outer;
        if (computed.decoration_line.underline) out.underline = line;
        if (computed.decoration_line.overline) out.overline = line;
        if (computed.decoration_line.line_through) out.line_through = line;
        return out;
    }
};

/// `vertical-align`. A `shift` raises by that much, or lowers if negative; a
/// percentage is of the line height.
pub const VerticalAlign = union(enum) {
    baseline,
    sub,
    super,
    text_top,
    text_bottom,
    middle,
    top,
    bottom,
    shift: Length,
};

pub const Computed = struct {
    // Inherited.
    /// As written, for example `"Times New Roman", serif`; "" for the reader's.
    font_family: []const u8 = "",
    /// The named page the element's box goes on (`page`); "" for `auto`. Not inherited.
    page: []const u8 = "",
    font_size: f32 = 1,
    /// 100 to 900.
    font_weight: u16 = 400,
    italic: bool = false,
    /// Null for the reader's own colour.
    color: ?Color = null,
    text_align: Align = .start,
    text_indent: Length = .{ .em = 0 },
    /// `white-space: pre` or `pre-wrap`.
    preformatted: bool = false,
    /// `visibility: hidden` or `collapse`.
    invisible: bool = false,
    text_transform: Transform = .none,
    direction: Direction = .ltr,
    /// `white-space: nowrap` or `pre`: lines break only where the text does.
    no_wrap: bool = false,
    /// `white-space: pre-line`: spaces collapse but line breaks are kept.
    keep_lines: bool = false,
    typography: Typography = .{},
    /// The `quotes` property as written; null for `auto`.
    quotes: ?[]const css.Value = null,
    /// The custom properties (`--name`) in force. Only for use while the
    /// styles are being computed: `Blocks` has null here.
    custom: ?*const Custom = null,
    /// The elements around, this one too, that `container-name` names. Like
    /// `custom`, only while styles are being computed.
    containers: ?*const Container = null,

    // Not inherited.
    display: Display = .@"inline",
    margin_top: Length = .{ .em = 0 },
    margin_right: Length = .{ .em = 0 },
    margin_bottom: Length = .{ .em = 0 },
    margin_left: Length = .{ .em = 0 },
    break_before: Break = .auto,
    break_after: Break = .auto,
    /// What this element draws itself; see `Decorations` for what its text
    /// gets.
    decoration_line: Lines = .{},
    decoration_style: LineStyle = .solid,
    /// Null for the colour of the text.
    decoration_color: ?Color = null,
    decoration_thickness: ?Length = null,
    vertical_align: VerticalAlign = .baseline,
    /// `inline-block` and the like: lines drawn around it stop here.
    atomic: bool = false,
    box: Box = .{},
    /// What `::before`, `::after` or `::marker` say, and what the element does
    /// to counters, as written. Like `custom`, only while styles are being
    /// computed: `Blocks` has null here and in `quotes`.
    content: ?[]const css.Value = null,
    counter_reset: ?[]const css.Value = null,
    counter_set: ?[]const css.Value = null,
    counter_increment: ?[]const css.Value = null,

    /// What a child starts from.
    pub fn inherit(parent: Computed) Computed {
        return .{
            .font_family = parent.font_family,
            .font_size = parent.font_size,
            .font_weight = parent.font_weight,
            .italic = parent.italic,
            .color = parent.color,
            .text_align = parent.text_align,
            .text_indent = parent.text_indent,
            .preformatted = parent.preformatted,
            .invisible = parent.invisible,
            .text_transform = parent.text_transform,
            .direction = parent.direction,
            .no_wrap = parent.no_wrap,
            .keep_lines = parent.keep_lines,
            .typography = parent.typography,
            .quotes = parent.quotes,
            .custom = parent.custom,
            .containers = parent.containers,
        };
    }
};

pub const Property = enum {
    display,
    font_family,
    font_size,
    font_weight,
    font_style,
    color,
    text_align,
    text_indent,
    white_space,
    visibility,
    text_transform,
    direction,
    margin_top,
    margin_right,
    margin_bottom,
    margin_left,
    break_before,
    break_after,
    decoration_line,
    decoration_style,
    decoration_color,
    decoration_thickness,
    vertical_align,
    quotes,
    content,
    counter_reset,
    counter_set,
    counter_increment,
    // Named as the fields of `layout.Typography`, then of `layout.Box`.
    line_height,
    letter_spacing,
    word_spacing,
    font_variant_caps,
    font_stretch,
    hyphens,
    text_align_last,
    word_break,
    overflow_wrap,
    line_break,
    writing_mode,
    text_orientation,
    text_emphasis_style,
    text_emphasis_color,
    list_style_type,
    page,
    list_style_position,
    widows,
    orphans,
    tab_size,
    border_collapse,
    border_spacing,
    caption_side,
    padding_top,
    padding_right,
    padding_bottom,
    padding_left,
    border_top_width,
    border_right_width,
    border_bottom_width,
    border_left_width,
    border_top_style,
    border_right_style,
    border_bottom_style,
    border_left_style,
    border_top_color,
    border_right_color,
    border_bottom_color,
    border_left_color,
    background_color,
    width,
    height,
    min_width,
    min_height,
    max_width,
    max_height,
    box_sizing,
    float,
    clear,
    break_inside,
    unicode_bidi,
    font_kerning,
    font_variant_ligatures,
    font_variant_numeric,
    font_variant_east_asian,
    font_variant_position,
    font_variant_emoji,
    font_feature_settings,
    font_variation_settings,
    font_synthesis,
    font_size_adjust,
    font_optical_sizing,
    text_rendering,
    text_justify,
    text_wrap_style,
    hanging_punctuation,
    text_underline_offset,
    text_underline_position,
    text_decoration_skip_ink,
    text_emphasis_position,
    text_shadow,
    hyphenate_character,
    hyphenate_limit_chars,
    text_combine_upright,
    text_spacing_trim,
    list_style_image,
    position,
    top,
    right,
    bottom,
    left,
    z_index,
    opacity,
    overflow_x,
    overflow_y,
    border_top_left_radius,
    border_top_right_radius,
    border_bottom_right_radius,
    border_bottom_left_radius,
    box_shadow,
    outline_width,
    outline_style,
    outline_color,
    outline_offset,
    background_image,
    background_position,
    background_size,
    background_repeat,
    background_attachment,
    background_clip,
    background_origin,
    mask_image,
    mask_mode,
    mask_repeat,
    mask_position,
    mask_clip,
    mask_origin,
    mask_size,
    mask_composite,
    mask_type,
    object_fit,
    object_position,
    aspect_ratio,
    flex_direction,
    flex_wrap,
    flex_grow,
    flex_shrink,
    flex_basis,
    order,
    justify_content,
    justify_items,
    justify_self,
    align_content,
    align_items,
    align_self,
    row_gap,
    column_gap,
    grid_template_columns,
    grid_template_rows,
    grid_template_areas,
    grid_auto_columns,
    grid_auto_rows,
    grid_auto_flow,
    grid_column_start,
    grid_column_end,
    grid_row_start,
    grid_row_end,
    column_count,
    column_width,
    column_rule_width,
    column_rule_style,
    column_rule_color,
    column_fill,
    column_span,
    dominant_baseline,
    text_autospace,
    alignment_baseline,
    box_decoration_break,
    container_type,
    interpolate_size,
    white_space_collapse,
    text_wrap_mode,
    font_palette,
    font_variant_alternates,
    cursor,
    pointer_events,
    transform,
    transform_origin,
    transform_box,
    transform_style,
    translate,
    rotate,
    scale,
    perspective,
    perspective_origin,
    backface_visibility,
    filter,
    backdrop_filter,
    clip_path,
    will_change,
    contain,
    content_visibility,
    margin_trim,
    container_name,
    mix_blend_mode,
    isolation,
    transition_property,
    transition_duration,
    transition_delay,
    transition_timing_function,
    transition_behavior,
    animation_name,
    animation_duration,
    animation_delay,
    animation_timing_function,
    animation_iteration_count,
    animation_direction,
    animation_fill_mode,
    animation_play_state,
    animation_composition,
    animation_timeline,
    user_select,
    // The logical properties, which stand for physical ones (see `shorthand`).
    margin_block_start,
    margin_block_end,
    margin_inline_start,
    margin_inline_end,
    padding_block_start,
    padding_block_end,
    padding_inline_start,
    padding_inline_end,
    inset_block_start,
    inset_block_end,
    inset_inline_start,
    inset_inline_end,
    border_block_start_width,
    border_block_end_width,
    border_inline_start_width,
    border_inline_end_width,
    border_block_start_style,
    border_block_end_style,
    border_inline_start_style,
    border_inline_end_style,
    border_block_start_color,
    border_block_end_color,
    border_inline_start_color,
    border_inline_end_color,
    border_start_start_radius,
    border_start_end_radius,
    border_end_start_radius,
    border_end_end_radius,
    inline_size,
    block_size,
    min_inline_size,
    min_block_size,
    max_inline_size,
    max_block_size,
};

pub const Declaration = struct {
    property: Property,
    /// Without white space around it.
    value: []const css.Value,
    important: bool,
    /// The property or shorthand as written, when `value` holds `var()` and
    /// can be read only once the element's custom properties are known.
    pending: ?[]const u8 = null,
};

const CustomDeclaration = struct {
    name: []const u8,
    value: []const css.Value,
    important: bool,
};

/// The custom properties an element sets, in front of those it inherits.
pub const Custom = struct {
    parent: ?*const Custom,
    /// A null value is one set to nothing usable.
    map: std.StringHashMapUnmanaged(?[]const css.Value),
};

/// An element `@container` can ask for by name (CSS Conditional 5 §5.4).
pub const Container = struct {
    parent: ?*const Container,
    /// As `container-name` was written.
    names: []const u8,
    custom: ?*const Custom,
};

/// One of the conditions an `@container` rule lists.
const Query = struct {
    /// "" for the nearest element, whatever its name.
    name: []const u8,
    /// Empty to ask only that a container of the name is there.
    query: []const css.Value,
};

/// The conditions of an `@container` rule and of those around it.
const Condition = struct {
    /// As `Rule.condition`.
    parent: u32,
    /// One of these has to hold.
    any: []const Query,
};

/// Conditions one `@container` rule may list.
const max_queries = 32;

/// Component values one `var()` substitution may come to.
const max_substitution = 4096;
/// Component values all the custom properties of a document may keep.
const max_custom_values = 1 << 18;
const max_var_depth = 32;

const Rule = struct {
    selector: selector.Selector,
    declarations: []const Declaration,
    custom: []const CustomDeclaration,
    /// 0 for the default sheet, 1 for the book's.
    origin: u1,
    order: u32,
    /// The cascade layer, as an index into `Sheets.layers` plus one; 0 for
    /// none.
    layer: u16,
    /// The `@container` rules around, as an index into `Sheets.conditions`
    /// plus one; 0 for none.
    condition: u32,
};

/// A cascade layer (CSS Cascade 5 §6.4). `parent` is as `Rule.layer`.
const Layer = struct { parent: u16, name: []const u8 };

const max_layers = 1024;
/// Style rules nested in style rules deeper than this are not read.
const max_rule_nesting = 8;

pub const Slant = enum { normal, italic, oblique };

/// An `@font-face` rule (CSS Fonts 4 §4), as far as it is read: the family,
/// where the font is, the weights, widths and slant it is for, the characters
/// it is for, and the installed fonts (`local()`) it names. Descriptors that
/// are not valid are ignored, as the rest of the rule stands.
pub const Face = struct {
    family: []const u8,
    weight_min: u16,
    weight_max: u16,
    slant: Slant,
    /// The widths it is for, as percentages of the normal width.
    stretch_min: f32 = 100,
    stretch_max: f32 = 100,
    /// The code points it is for, as pairs from and to, both included; none
    /// for all of them (`U+0-10FFFF`).
    unicode_ranges: []const [2]u32 = &.{},
    /// The names of the installed fonts the rule offers, as written.
    locals: []const []const u8 = &.{},
    /// The `url()` sources, best first, as written.
    sources: []const []const u8,
    /// What the URLs are relative to: `Sheets.base` when the sheet was added.
    base: u32,
};

/// The sixteen margin boxes of a page (Paged Media 3 §4.1), by the name of
/// their at-rules.
pub const MarginKind = enum {
    top_left_corner,
    top_left,
    top_center,
    top_right,
    top_right_corner,
    left_top,
    left_middle,
    left_bottom,
    right_top,
    right_middle,
    right_bottom,
    bottom_left_corner,
    bottom_left,
    bottom_center,
    bottom_right,
    bottom_right_corner,
};

/// What a margin box's rule says: its declarations, for `Sheets.marginBox`.
pub const MarginBox = struct {
    kind: MarginKind,
    declarations: []const Declaration,
};

/// A `@page` rule (CSS Paged Media 3). `marks`, `bleed` and the page-based
/// counters are not read; the margin boxes are kept, and their `content` is
/// left for the reader to write, which knows the page.
pub const PageRule = struct {
    margin_boxes: []const MarginBox = &.{},
    /// The name of the page it is for; "" for any.
    name: []const u8 = "",
    first: bool = false,
    blank: bool = false,
    side: enum { any, left, right } = .any,
    /// Top, right, bottom and left; null for `auto` or not given.
    margin: [4]?values.Length = @splat(null),
    padding: [4]?values.Length = @splat(null),
    /// Null for not given. A null length is `auto`.
    size: ?struct { width: ?values.Length, height: ?values.Length, landscape: bool } = null,
    background_color: ?Color = null,
};

const max_pages = 256;
const max_faces = 256;
const max_unicode_ranges = 256;
const max_counter_styles = 256;
const max_sources = 8;

/// A family name from the start of `values`, up to a comma: one string, or
/// identifiers joined by single spaces (§2.1.1). Null if it is neither.
/// The `size` descriptor: `auto`, a landscape or portrait, a length or two,
/// or a paper name with an orientation.
fn pageSize(value: []const css.Value, units: Units) ?@FieldType(PageRule, "size") {
    var width: ?values.Length = null;
    var height: ?values.Length = null;
    var landscape = false;
    var lengths: usize = 0;
    var named = false;
    var any = false;
    for (value) |v| {
        if (isSpace(v)) continue;
        any = true;
        if (keyword(v)) |k| {
            if (std.ascii.eqlIgnoreCase(k, "auto")) continue;
            if (std.ascii.eqlIgnoreCase(k, "landscape")) {
                landscape = true;
                continue;
            }
            if (std.ascii.eqlIgnoreCase(k, "portrait")) continue;
            // In millimetres, as the standard gives them.
            const papers = [_]struct { []const u8, f32, f32 }{
                .{ "a5", 148, 210 },        .{ "a4", 210, 297 },         .{ "a3", 297, 420 },     .{ "b5", 176, 250 },
                .{ "b4", 250, 353 },        .{ "jis-b5", 182, 257 },     .{ "jis-b4", 257, 364 }, .{ "letter", 215.9, 279.4 },
                .{ "legal", 215.9, 355.6 }, .{ "ledger", 279.4, 431.8 },
            };
            const found = for (papers) |p| {
                if (std.ascii.eqlIgnoreCase(k, p[0])) break p;
            } else return null;
            if (named or lengths != 0) return null;
            named = true;
            const em = 96.0 / 25.4 / 16.0;
            width = .{ .em = found[1] * em };
            height = .{ .em = found[2] * em };
            continue;
        }
        const l = values.length(v, units) orelse return null;
        if (named or lengths == 2 or l == .percent) return null;
        if (lengths == 0) width = l else height = l;
        lengths += 1;
    }
    if (!any) return null;
    if (lengths == 1) height = width;
    return .{ .width = width, .height = height, .landscape = landscape };
}

fn familyName(a: mem.Allocator, list: []const css.Value) error{OutOfMemory}!?[]const u8 {
    var name: std.ArrayList(u8) = .empty;
    var words: usize = 0;
    var only: []const u8 = "";
    for (list) |v| {
        if (isSpace(v)) continue;
        if (v != .token) return null;
        switch (v.token.type) {
            .comma => break,
            .string => return if (words == 0 and v.token.value.len != 0 and v.token.value.len <= max_family) v.token.value else null,
            .ident => {},
            else => return null,
        }
        words += 1;
        if (words == 1) {
            only = v.token.value;
            continue;
        }
        if (words == 2) try name.appendSlice(a, only);
        if (name.items.len + 1 + v.token.value.len > max_family) return null;
        try name.append(a, ' ');
        try name.appendSlice(a, v.token.value);
    }
    if (words == 0 or only.len > max_family) return null;
    return if (words == 1) only else name.items;
}

/// A `format()` hint that names a kind of font a reader may well load.
fn usableFormat(v: css.Value) bool {
    if (v != .group or v.group.open != .function or !std.ascii.eqlIgnoreCase(v.group.name, "format")) return true;
    for (v.group.values) |inner| {
        if (isSpace(inner) or inner != .token) continue;
        var name = inner.token.value;
        if (std.ascii.endsWithIgnoreCase(name, "-variations")) name = name[0 .. name.len - "-variations".len];
        return eqlAny(name, &.{ "opentype", "truetype", "woff", "woff2", "collection" });
    }
    return false;
}

/// The name in `local("name")` or `local(name words)`.
fn localName(v: css.Value) ?[]const u8 {
    if (v != .group or v.group.open != .function or !std.ascii.eqlIgnoreCase(v.group.name, "local")) return null;
    // A name of several unquoted words is not kept: it would need joining.
    var found: ?[]const u8 = null;
    for (v.group.values) |inner| {
        if (isSpace(inner)) continue;
        if (found != null) return null;
        if (inner == .token and (inner.token.type == .string or inner.token.type == .ident)) found = inner.token.value else return null;
    }
    return found;
}

fn sourceUrl(v: css.Value) ?[]const u8 {
    switch (v) {
        .token => |t| return if (t.type == .url) t.value else null,
        .group => |g| {
            if (g.open != .function or !std.ascii.eqlIgnoreCase(g.name, "url")) return null;
            for (g.values) |inner| {
                if (isSpace(inner)) continue;
                return if (inner == .token and inner.token.type == .string) inner.token.value else null;
            }
            return null;
        },
    }
}

/// `normal`, `bold` or a number from 1 to 1000.
fn faceWeight(v: css.Value) ?u16 {
    if (v != .token) return null;
    if (v.token.type == .ident) {
        if (std.ascii.eqlIgnoreCase(v.token.value, "normal")) return 400;
        if (std.ascii.eqlIgnoreCase(v.token.value, "bold")) return 700;
        return null;
    }
    if (v.token.type != .number or !(v.token.number >= 1 and v.token.number <= 1000)) return null;
    return @intFromFloat(v.token.number);
}

/// Selectors beyond these are not kept.
const max_rules = 20_000;
/// Work allowed for matching in one document.
pub const max_match_steps = 20_000_000;
const max_family = 256;

const default_sheet =
    \\html,body,div,p,h1,h2,h3,h4,h5,h6,ul,ol,dl,dt,dd,blockquote,pre,table,caption,thead,tbody,tfoot,tr,
    \\section,article,aside,nav,header,footer,main,figure,figcaption,hr,address,center,details,summary,form,fieldset {display:block}
    \\li {display:list-item}
    \\head,script,style,template,title,meta,link,[hidden] {display:none}
    \\p,ul,ol,dl,pre,figure,blockquote {margin-block:1em}
    \\blockquote,figure {margin-inline:40px}
    \\ul,ol,dd {margin-inline-start:40px}
    \\h1 {font-size:2em;margin-block:.67em} h2 {font-size:1.5em;margin-block:.83em} h3 {font-size:1.17em;margin-block:1em}
    \\h4 {margin-block:1.33em} h5 {font-size:.83em;margin-block:1.67em} h6 {font-size:.67em;margin-block:2.33em}
    \\ul ul,ul ol,ol ul,ol ol,ul dl,ol dl,dl ul,dl ol,dl dl {margin-block:0}
    \\h1,h2,h3,h4,h5,h6,th {font-weight:bold} b,strong {font-weight:bolder}
    \\ruby,rt {text-indent:0} rt {font-size:50%;line-height:normal;text-align:start}
    \\audio:not([controls]) {display:none}
    \\i,em,cite,var,dfn,address {font-style:italic}
    \\code,kbd,samp,tt,pre {font-family:monospace}
    \\pre {white-space:pre}
    \\small,sub,sup {font-size:smaller} big {font-size:larger}
    \\center,th,caption {text-align:center}
    \\.mbp-pagebreak {display:block;page-break-before:always}
    \\u,ins,a:link {text-decoration:underline} s,strike,del {text-decoration:line-through}
    \\abbr[title],acronym[title] {text-decoration:underline dotted}
    \\sub {vertical-align:sub} sup {vertical-align:super}
    \\ol {list-style-type:decimal} ul ul {list-style-type:circle} ul ul ul {list-style-type:square}
    \\mark {background-color:#ff0;color:#000}
    \\q::before {content:open-quote} q::after {content:close-quote}
    \\thead,tbody,tfoot,table>tr {vertical-align:middle} tr,td,th {vertical-align:inherit}
;

/// The rules that apply to one document. Everything is in the arena it was
/// given.
pub const Sheets = struct {
    a: mem.Allocator,
    limits: Limits,
    rules: std.ArrayList(Rule) = .empty,
    by_id: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,
    by_class: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,
    /// The element that last applied each class's rules, so that a class
    /// written many times is looked at once.
    class_seen: std.StringHashMapUnmanaged(u64) = .empty,
    element: u64 = 0,
    conditions: std.ArrayList(Condition) = .empty,
    /// Some condition asks for a container by name.
    named_queries: bool = false,
    /// While rules are applied: the style of the element `@container` asks,
    /// which is the parent of the one being styled.
    queried: ?*const Computed = null,
    faces: std.ArrayList(Face) = .empty,
    /// What `@counter-style` rules define, the last of a name winning.
    counter_styles: std.ArrayList(counters.Named) = .empty,
    /// The `@page` rules, in order; later ones are the stronger of equal ones.
    pages: std.ArrayList(PageRule) = .empty,
    /// Recorded in the faces of the next sheet added.
    base: u32 = 0,
    /// For `@media` conditions on size; set before adding the book's sheets.
    viewport: ?Viewport = null,
    /// One copy of each font family name computed.
    families: std.StringHashMapUnmanaged(void) = .empty,
    /// Memory the book's sheets have taken to parse.
    parsed_bytes: u64 = 0,
    by_type: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,
    other: std.ArrayList(u32) = .empty,
    steps: u64 = max_match_steps,
    custom_values: usize = max_custom_values,
    /// In the order each was first named.
    layers: std.ArrayList(Layer) = .empty,
    /// Where each layer comes, by `Rule.layer`; made when first needed.
    ranks: []const u16 = &.{},
    /// The layer the next sheet added goes into, for `@import ... layer()`.
    outer: u16 = 0,
    /// The pseudo-elements some rule is for.
    pseudos: std.EnumSet(selector.Pseudo) = .empty,

    pub fn init(a: mem.Allocator, limits: Limits) error{OutOfMemory}!Sheets {
        var s: Sheets = .{ .a = a, .limits = limits };
        try s.add(default_sheet, 0);
        return s;
    }

    /// Adds a style sheet of the book, after the ones already added. One that
    /// cannot be parsed within the limits is ignored.
    pub fn addAuthor(s: *Sheets, bytes: []const u8) error{OutOfMemory}!void {
        return s.add(bytes, 1);
    }

    /// Charges `bytes` to the memory the book's sheets may take; false, and
    /// nothing charged, if that would be more than `Limits.max_css_memory`.
    fn spend(s: *Sheets, bytes: usize) bool {
        if (s.parsed_bytes + bytes > s.limits.max_css_memory) return false;
        s.parsed_bytes += bytes;
        return true;
    }

    fn add(s: *Sheets, bytes: []const u8, origin: u1) error{OutOfMemory}!void {
        // The parse results live as long as the arena, so together they may
        // take twice what one may.
        if (s.parsed_bytes >= s.limits.max_css_memory) return;
        const sheet = css.parse(.stylesheet, s.a, bytes, "", s.limits, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        s.parsed_bytes += sheet.used;
        // `@namespace` holds for the sheet it is in.
        var namespaces: selector.Namespaces = .{};
        for (sheet.value) |rule| try s.addNamespace(&namespaces, rule);
        try s.addRules(sheet.value, .{ .origin = origin, .namespaces = &namespaces, .layer = if (origin == 0) 0 else s.outer });
    }

    /// The layer `name` (as `a.b`) within `parent`, made if new. An empty name
    /// is a new layer of its own.
    fn layerNamed(s: *Sheets, parent: u16, name: []const css.Value) error{OutOfMemory}!?u16 {
        var at = parent;
        var parts: usize = 0;
        var dot = true;
        for (name) |v| {
            if (isSpace(v)) continue;
            if (delim(v, ".")) {
                if (dot) return null;
                dot = true;
                continue;
            }
            const part = keyword(v) orelse return null;
            if (!dot or part.len > max_family) return null;
            dot = false;
            parts += 1;
            if (parts > max_rule_nesting) return null;
            at = for (s.layers.items, 1..) |l, i| {
                if (l.parent == at and mem.eql(u8, l.name, part)) break @intCast(i);
            } else try s.newLayer(at, part) orelse return null;
        }
        if (parts == 0) return s.newLayer(parent, "");
        return if (dot) null else at;
    }

    fn newLayer(s: *Sheets, parent: u16, name: []const u8) error{OutOfMemory}!?u16 {
        if (s.layers.items.len >= max_layers) return null;
        // An anonymous one has a name no sheet can write.
        try s.layers.append(s.a, .{ .parent = parent, .name = try s.a.dupe(u8, name) });
        s.ranks = &.{};
        return @intCast(s.layers.items.len);
    }

    /// The layer `@import`'s `layer` or `layer(name)` puts a sheet in.
    pub fn importLayer(s: *Sheets, parent: u16, name: []const css.Value) error{OutOfMemory}!u16 {
        return try s.layerNamed(parent, name) orelse parent;
    }

    /// `@layer a, b.c;`.
    pub fn declareLayers(s: *Sheets, parent: u16, prelude: []const css.Value) error{OutOfMemory}!void {
        var start: usize = 0;
        for (0..prelude.len + 1) |i| {
            if (i < prelude.len and !(prelude[i] == .token and prelude[i].token.type == .comma)) continue;
            if (trim(prelude[start..i]).len != 0) _ = try s.layerNamed(parent, prelude[start..i]);
            start = i + 1;
        }
    }

    /// Later layers beat earlier ones, a layer's own rules beat those of the
    /// layers inside it, and rules in no layer beat them all.
    fn rankLayers(s: *Sheets) error{OutOfMemory}!void {
        const ranks = try s.a.alloc(u16, s.layers.items.len + 1);
        var next: u16 = 0;
        s.rankInside(0, ranks, &next);
        s.ranks = ranks;
    }

    fn rankInside(s: *Sheets, layer: u16, ranks: []u16, next: *u16) void {
        // A layer is always made after the one around it.
        for (s.layers.items[layer..], layer + 1..) |l, i| {
            if (l.parent == layer) s.rankInside(@intCast(i), ranks, next);
        }
        ranks[layer] = next.*;
        next.* += 1;
    }

    /// `@namespace prefix? url`.
    fn addNamespace(s: *Sheets, namespaces: *selector.Namespaces, rule: css.Rule) error{OutOfMemory}!void {
        if (rule.kind != .at or !std.ascii.eqlIgnoreCase(rule.name, "namespace")) return;
        var prefix: ?[]const u8 = null;
        var uri: ?[]const u8 = null;
        for (rule.prelude) |v| {
            if (isSpace(v)) continue;
            if (uri != null) return;
            if (v == .token and v.token.type == .ident and prefix == null) {
                prefix = v.token.value;
            } else if (v == .token and v.token.type == .string) {
                uri = v.token.value;
            } else uri = sourceUrl(v) orelse return;
        }
        const found = uri orelse return;
        if (prefix) |name| try namespaces.prefixes.put(s.a, name, found) else namespaces.default = found;
    }

    /// A rule without both a family and a source it can use is ignored. Of a
    /// descriptor written twice, the last one counts.
    fn addCounterStyle(s: *Sheets, rule: css.Rule) error{OutOfMemory}!void {
        if (!rule.block or s.counter_styles.items.len >= max_counter_styles) return;
        // One name, which is none of the words that mean something else.
        var name: ?[]const u8 = null;
        for (rule.prelude) |v| {
            if (isSpace(v)) continue;
            if (name != null or v != .token or v.token.type != .ident) return;
            name = v.token.value;
        }
        const given = name orelse return;
        for ([_][]const u8{ "none", "inherit", "initial", "unset", "default", "revert", "revert-layer" }) |reserved| {
            if (std.ascii.eqlIgnoreCase(given, reserved)) return;
        }
        const defined = try counters.parse(s.a, rule.declarations) orelse return;
        try s.counter_styles.append(s.a, .{ .name = try s.a.dupe(u8, given), .style = defined });
    }

    fn addPage(s: *Sheets, rule: css.Rule) error{OutOfMemory}!void {
        if (!rule.block) return;
        // `@page name:first, :left { ... }`: a rule for each selector.
        var selectors: std.ArrayList(PageRule) = .empty;
        var current: PageRule = .{};
        var started = false;
        var at: usize = 0;
        const items = rule.prelude;
        while (at <= items.len) : (at += 1) {
            if (at == items.len or (items[at] == .token and items[at].token.type == .comma)) {
                if (!started and at != items.len) return;
                if (started or items.len == 0) try selectors.append(s.a, current);
                current = .{};
                started = false;
                continue;
            }
            const v = items[at];
            if (isSpace(v)) continue;
            started = true;
            if (v == .token and v.token.type == .ident and current.name.len == 0) {
                current.name = try s.a.dupe(u8, v.token.value);
            } else if (v == .token and v.token.type == .colon and at + 1 < items.len and items[at + 1] == .token and items[at + 1].token.type == .ident) {
                at += 1;
                const pseudo = items[at].token.value;
                if (std.ascii.eqlIgnoreCase(pseudo, "first")) {
                    current.first = true;
                } else if (std.ascii.eqlIgnoreCase(pseudo, "blank")) {
                    current.blank = true;
                } else if (std.ascii.eqlIgnoreCase(pseudo, "left")) {
                    current.side = .left;
                } else if (std.ascii.eqlIgnoreCase(pseudo, "right")) {
                    current.side = .right;
                } else return;
            } else return;
        }
        if (selectors.items.len == 0) try selectors.append(s.a, .{});
        // The declarations are the same for each.
        var declared: PageRule = .{};
        const units: Units = .{ .viewport = s.viewport };
        // Declarations may follow a margin box (CSS Syntax 3 §5.4.4); the parser
        // keeps those apart, as `nested_declarations` rules (CSS-12).
        for (0..rule.rules.len + 1) |run| {
            const written = if (run == 0) rule.declarations else if (rule.rules[run - 1].kind == .nested_declarations) rule.rules[run - 1].declarations else continue;
            for (written) |d| {
                if (std.ascii.eqlIgnoreCase(d.name, "size")) {
                    declared.size = pageSize(trim(d.value), units) orelse continue;
                    continue;
                }
                var list: std.ArrayList(Declaration) = .empty;
                try expand(s.a, &list, d, s.viewport, false);
                if (!s.spend(list.items.len * @sizeOf(Declaration))) return;
                for (list.items) |x| {
                    if (x.value.len == 0) continue;
                    const margins = [_]Property{ .margin_top, .margin_right, .margin_bottom, .margin_left };
                    const paddings = [_]Property{ .padding_top, .padding_right, .padding_bottom, .padding_left };
                    for (margins, 0..) |p, i| if (x.property == p) {
                        declared.margin[i] = values.length(trim(x.value)[0], units);
                    };
                    for (paddings, 0..) |p, i| if (x.property == p) {
                        declared.padding[i] = values.length(trim(x.value)[0], units);
                    };
                    if (x.property == .background_color) declared.background_color = values.color(trim(x.value)[0]);
                }
            }
        }
        // The margin boxes: `@top-center { content: counter(page) }` and the like.
        var boxes: std.ArrayList(MarginBox) = .empty;
        for (rule.rules) |inner| {
            if (inner.kind != .at or !inner.block) continue;
            const kind = std.meta.stringToEnum(MarginKind, try lowerDashes(s.a, inner.name)) orelse continue;
            var declarations: std.ArrayList(Declaration) = .empty;
            for (inner.declarations) |d| {
                if (isCustom(d.name)) continue;
                const before = declarations.items.len;
                try expand(s.a, &declarations, d, s.viewport, false);
                if (declarations.items.len > before and !s.spend((declarations.items.len - before) * @sizeOf(Declaration))) return;
            }
            if (declarations.items.len == 0 or boxes.items.len >= 16) continue;
            try boxes.append(s.a, .{ .kind = kind, .declarations = declarations.items });
        }
        declared.margin_boxes = boxes.items;
        // A rule that sets nothing a reader uses is not kept.
        if (std.meta.eql(declared, PageRule{})) return;
        for (selectors.items) |sel| {
            if (s.pages.items.len >= max_pages) return;
            var out = declared;
            out.name = sel.name;
            out.first = sel.first;
            out.blank = sel.blank;
            out.side = sel.side;
            try s.pages.append(s.a, out);
        }
    }

    fn addFace(s: *Sheets, declarations: []const css.Declaration) error{OutOfMemory}!void {
        if (s.faces.items.len >= max_faces) return;
        var face: Face = .{ .family = "", .weight_min = 400, .weight_max = 400, .slant = .normal, .sources = &.{}, .base = s.base };
        for (declarations) |d| {
            const value = trim(d.value);
            if (value.len == 0) continue;
            if (std.ascii.eqlIgnoreCase(d.name, "font-family")) {
                face.family = try familyName(s.a, value) orelse "";
            } else if (std.ascii.eqlIgnoreCase(d.name, "font-style")) {
                const k = keyword(value[0]) orelse continue;
                if (std.ascii.eqlIgnoreCase(k, "normal")) face.slant = .normal;
                if (std.ascii.eqlIgnoreCase(k, "italic")) face.slant = .italic;
                if (std.ascii.eqlIgnoreCase(k, "oblique")) face.slant = .oblique;
            } else if (std.ascii.eqlIgnoreCase(d.name, "font-weight")) {
                var weights: [2]u16 = undefined;
                var n: usize = 0;
                for (value) |v| {
                    if (isSpace(v)) continue;
                    const w = faceWeight(v) orelse break;
                    if (n == 2) break;
                    weights[n] = w;
                    n += 1;
                } else if (n != 0) {
                    face.weight_min = @min(weights[0], weights[n - 1]);
                    face.weight_max = @max(weights[0], weights[n - 1]);
                }
            } else if (std.ascii.eqlIgnoreCase(d.name, "font-stretch")) {
                var widths: [2]f32 = undefined;
                var n: usize = 0;
                for (value) |v| {
                    if (isSpace(v)) continue;
                    if (n == 2) break;
                    widths[n] = layout.stretch(v) orelse break;
                    n += 1;
                } else if (n != 0) {
                    face.stretch_min = @min(widths[0], widths[n - 1]);
                    face.stretch_max = @max(widths[0], widths[n - 1]);
                }
            } else if (std.ascii.eqlIgnoreCase(d.name, "unicode-range")) {
                var ranges: std.ArrayList([2]u32) = .empty;
                var ok = true;
                for (value) |v| {
                    if (isSpace(v) or (v == .token and v.token.type == .comma)) continue;
                    if (v != .token or v.token.type != .unicode_range or v.token.range_start > v.token.range_end or v.token.range_end > 0x10FFFF or ranges.items.len >= max_unicode_ranges) {
                        ok = false;
                        break;
                    }
                    try ranges.append(s.a, .{ v.token.range_start, v.token.range_end });
                }
                if (ok and ranges.items.len != 0) face.unicode_ranges = ranges.items;
            } else if (std.ascii.eqlIgnoreCase(d.name, "src")) {
                var sources: std.ArrayList([]const u8) = .empty;
                var locals: std.ArrayList([]const u8) = .empty;
                var url: ?[]const u8 = null;
                var usable = true;
                for (value, 0..) |v, i| {
                    const comma = v == .token and v.token.type == .comma;
                    if (!comma) {
                        if (localName(v)) |found| {
                            if (locals.items.len < max_sources) try locals.append(s.a, found);
                        }
                        if (sourceUrl(v)) |found| url = found;
                        if (!usableFormat(v)) usable = false;
                    }
                    if (comma or i == value.len - 1) {
                        if (url) |u| if (usable and sources.items.len < max_sources) try sources.append(s.a, u);
                        url = null;
                        usable = true;
                    }
                }
                face.sources = sources.items;
                face.locals = locals.items;
            }
        }
        if (face.family.len != 0 and face.sources.len != 0) try s.faces.append(s.a, face);
    }

    /// Where in a sheet rules are being read.
    const Place = struct {
        origin: u1,
        namespaces: *const selector.Namespaces,
        layer: u16,
        /// The selectors of the style rule around, for nested rules.
        parent: ?[]const selector.Selector = null,
        depth: u32 = 0,
        /// As `Rule.condition`.
        condition: u32 = 0,
    };

    fn addRules(s: *Sheets, rules: []const css.Rule, place: Place) error{OutOfMemory}!void {
        if (place.depth > max_rule_nesting) return;
        for (rules) |rule| switch (rule.kind) {
            .at => try s.addAtRule(rule, place),
            .qualified => {
                var selectors: std.ArrayList(selector.Selector) = .empty;
                try selector.parse(s.a, &selectors, rule.prelude, place.namespaces, place.parent);
                if (selectors.items.len == 0) continue;
                try s.addStyle(selectors.items, rule.declarations, place);
                // `&` cannot stand for a pseudo-element.
                var elements: std.ArrayList(selector.Selector) = .empty;
                for (selectors.items) |sel| if (sel.pseudo == .none) try elements.append(s.a, sel);
                if (elements.items.len == 0) continue;
                var inside = place;
                inside.parent = elements.items;
                inside.depth += 1;
                try s.addRules(rule.rules, inside);
            },
            // Declarations after a nested rule, or directly in a nested
            // `@media`: they belong to the style rule around.
            .nested_declarations => if (place.parent) |selectors| try s.addStyle(selectors, rule.declarations, place),
        };
    }

    fn addAtRule(s: *Sheets, rule: css.Rule, place: Place) error{OutOfMemory}!void {
        var inside = place;
        inside.depth += 1;
        if (std.ascii.eqlIgnoreCase(rule.name, "font-face")) return s.addFace(rule.declarations);
        if (std.ascii.eqlIgnoreCase(rule.name, "counter-style")) return s.addCounterStyle(rule);
        if (std.ascii.eqlIgnoreCase(rule.name, "page")) return s.addPage(rule);
        if (std.ascii.eqlIgnoreCase(rule.name, "media")) {
            if (!media.matches(rule.prelude, s.viewport)) return;
        } else if (std.ascii.eqlIgnoreCase(rule.name, "supports")) {
            if (!try s.supported(rule.prelude, place.namespaces)) return;
        } else if (std.ascii.eqlIgnoreCase(rule.name, "container")) {
            inside.condition = try s.addCondition(place.condition, rule.prelude) orelse return;
        } else if (std.ascii.eqlIgnoreCase(rule.name, "layer")) {
            if (!rule.block) return s.declareLayers(place.layer, rule.prelude);
            inside.layer = try s.layerNamed(place.layer, rule.prelude) orelse return;
        } else return;
        if (place.parent) |selectors| try s.addStyle(selectors, rule.declarations, inside);
        try s.addRules(rule.rules, inside);
    }

    fn addStyle(s: *Sheets, selectors: []const selector.Selector, written: []const css.Declaration, place: Place) error{OutOfMemory}!void {
        var custom: std.ArrayList(CustomDeclaration) = .empty;
        var declarations: std.ArrayList(Declaration) = .empty;
        var charged: usize = 0;
        for (written) |d| {
            if (isCustom(d.name)) {
                try custom.append(s.a, .{ .name = d.name, .value = trim(d.value), .important = d.important });
            } else try expand(s.a, &declarations, d, s.viewport, false);
            // `all` becomes some three hundred declarations, so what is kept
            // is not in proportion to what was written (CSS-3): it is charged
            // to the parser's memory, and the rule is dropped once that is
            // spent.
            if (declarations.items.len > charged) {
                if (!s.spend((declarations.items.len - charged) * @sizeOf(Declaration))) return;
                charged = declarations.items.len;
            }
        }
        if (declarations.items.len == 0 and custom.items.len == 0) return;
        for (selectors) |sel| {
            if (s.rules.items.len >= max_rules) return;
            const n: u32 = @intCast(s.rules.items.len);
            try s.rules.append(s.a, .{ .selector = sel, .declarations = declarations.items, .custom = custom.items, .origin = place.origin, .order = n, .layer = place.layer, .condition = place.condition });
            if (sel.pseudo == .other) continue;
            s.pseudos.insert(sel.pseudo);
            try s.file(sel, n);
        }
    }

    /// The condition of `@supports` (CSS Conditional 3 and 4). A declaration is
    /// supported if its property is one that is read; of values only those of
    /// `display` that ask for a layout no one here does are refused.
    fn supported(s: *Sheets, prelude: []const css.Value, namespaces: *const selector.Namespaces) error{OutOfMemory}!bool {
        return try s.condition(trim(prelude), namespaces, 0) orelse false;
    }

    /// Null for a condition that cannot be read, which makes the whole false.
    fn condition(s: *Sheets, list: []const css.Value, namespaces: *const selector.Namespaces, depth: u32) error{OutOfMemory}!?bool {
        if (depth > max_rule_nesting) return null;
        var parts: std.ArrayList(css.Value) = .empty;
        for (list) |v| if (!isSpace(v)) try parts.append(s.a, v);
        const items = parts.items;
        if (items.len == 0) return null;
        const negate = keyword(items[0]) != null and std.ascii.eqlIgnoreCase(keyword(items[0]).?, "not");
        if (negate) {
            if (items.len != 2) return null;
            return !(try s.term(items[1], namespaces, depth) orelse return null);
        }
        var out = try s.term(items[0], namespaces, depth) orelse return null;
        if (items.len % 2 == 0) return null;
        var i: usize = 1;
        const joined = if (items.len > 1) keyword(items[1]) orelse return null else "and";
        const all = std.ascii.eqlIgnoreCase(joined, "and");
        if (!all and !std.ascii.eqlIgnoreCase(joined, "or")) return null;
        while (i < items.len) : (i += 2) {
            if (keyword(items[i]) == null or !std.ascii.eqlIgnoreCase(keyword(items[i]).?, joined)) return null;
            const next = try s.term(items[i + 1], namespaces, depth) orelse return null;
            out = if (all) out and next else out or next;
        }
        return out;
    }

    fn term(s: *Sheets, v: css.Value, namespaces: *const selector.Namespaces, depth: u32) error{OutOfMemory}!?bool {
        if (v != .group) return null;
        const g = v.group;
        if (g.open == .function) {
            if (!std.ascii.eqlIgnoreCase(g.name, "selector")) return false;
            var found: std.ArrayList(selector.Selector) = .empty;
            try selector.parse(s.a, &found, g.values, namespaces, null);
            return found.items.len == 1;
        }
        if (g.open != .open_paren) return null;
        const inner = trim(g.values);
        if (inner.len == 0) return null;
        const name = keyword(inner[0]) orelse return s.condition(inner, namespaces, depth + 1);
        if (std.ascii.eqlIgnoreCase(name, "not")) return s.condition(inner, namespaces, depth + 1);
        var i: usize = 1;
        while (i < inner.len and isSpace(inner[i])) i += 1;
        if (i == inner.len or inner[i] != .token or inner[i].token.type != .colon) return false;
        const value = trim(inner[i + 1 ..]);
        if (isCustom(name)) return true;
        if (std.ascii.eqlIgnoreCase(name, "display") and value.len == 1) {
            if (keyword(value[0])) |k| {
                if (eqlAny(k, &.{ "flex", "grid", "inline-flex", "inline-grid", "flow-root", "table-caption" })) return false;
            }
        }
        var declarations: std.ArrayList(Declaration) = .empty;
        try expand(s.a, &declarations, .{ .name = name, .value = value, .important = false }, s.viewport, false);
        return declarations.items.len != 0;
    }

    /// Reads `<container-condition>#`. Null for a list that is not one, which
    /// drops the rule.
    fn addCondition(s: *Sheets, parent: u32, prelude: []const css.Value) error{OutOfMemory}!?u32 {
        var list: std.ArrayList(Query) = .empty;
        var at: usize = 0;
        while (true) {
            var end = at;
            while (end < prelude.len and !(prelude[end] == .token and prelude[end].token.type == .comma)) end += 1;
            var one = trim(prelude[at..end]);
            if (one.len == 0 or list.items.len == max_queries) return null;
            var name: []const u8 = "";
            if (keyword(one[0])) |k| if (!std.ascii.eqlIgnoreCase(k, "not")) {
                if (eqlAny(k, &.{ "none", "and", "or" })) return null;
                name = try s.a.dupe(u8, k);
                one = trim(one[1..]);
            };
            try list.append(s.a, .{ .name = name, .query = try copy(s.a, one) });
            if (name.len != 0) s.named_queries = true;
            if (end == prelude.len) break;
            at = end + 1;
        }
        try s.conditions.append(s.a, .{ .parent = parent, .any = list.items });
        return @intCast(s.conditions.items.len);
    }

    /// Whether the rules under the condition numbered `first` apply to the
    /// element being styled.
    fn holds(s: *Sheets, temp: mem.Allocator, first: u32) error{OutOfMemory}!bool {
        var at = first;
        while (at != 0) {
            const c = s.conditions.items[at - 1];
            for (c.any) |q| {
                if (try s.queryHolds(temp, q)) break;
            } else return false;
            at = c.parent;
        }
        return true;
    }

    fn queryHolds(s: *Sheets, temp: mem.Allocator, q: Query) error{OutOfMemory}!bool {
        s.steps -|= 1;
        const around = s.queried orelse return false;
        var custom = around.custom;
        if (q.name.len != 0) {
            var at = around.containers;
            custom = while (at) |c| : (at = c.parent) {
                s.steps -|= 1;
                var names = mem.tokenizeAny(u8, c.names, " \t\r\n\x0c");
                const found = while (names.next()) |n| {
                    if (mem.eql(u8, n, q.name)) break true;
                } else false;
                if (found) break c.custom;
            } else return false;
        }
        // A name alone: such a container is there.
        if (q.query.len == 0) return q.name.len != 0;
        return try s.containerQuery(temp, q.query, custom, .container, 0) orelse false;
    }

    /// `not`, `and` and `or` over the terms of a container query, or of the
    /// query inside `style()`. Null for unknown: a size, a scroll state, a
    /// property that is not a custom one, and anything not read. One such part
    /// makes the whole unknown, as no container is then chosen.
    fn containerQuery(s: *Sheets, temp: mem.Allocator, list: []const css.Value, custom: ?*const Custom, kind: enum { container, style }, depth: u32) error{OutOfMemory}!?bool {
        if (depth > max_rule_nesting or s.steps == 0) return null;
        // Read once per element the rule may apply to: charged by its length,
        // or a long prelude costs without limit (CSS-2).
        s.steps -|= list.len;
        var parts: std.ArrayList(css.Value) = .empty;
        for (list) |v| if (!isSpace(v)) try parts.append(temp, v);
        const items = parts.items;
        if (items.len == 0) return null;
        const first = keyword(items[0]);
        const negate = first != null and std.ascii.eqlIgnoreCase(first.?, "not");
        if (negate and items.len != 2) return null;
        if (!negate and items.len % 2 == 0) return null;
        var all = true;
        var out = false;
        const start: usize = if (negate) 1 else 0;
        var i = start;
        while (i < items.len) : (i += 2) {
            s.steps -|= 1;
            const v = items[i];
            if (v != .group) return null;
            const g = v.group;
            const result: ?bool = switch (g.open) {
                .function => if (kind == .container and std.ascii.eqlIgnoreCase(g.name, "style"))
                    try s.styleQuery(temp, g.values, custom, depth + 1)
                else
                    null,
                .open_paren => if (kind == .container)
                    try s.containerQuery(temp, g.values, custom, .container, depth + 1)
                else
                    try s.styleQuery(temp, g.values, custom, depth + 1),
                else => null,
            };
            const next = result orelse return null;
            out = if (i == start) next else if (all) out and next else out or next;
            if (i + 1 < items.len) {
                const joined = keyword(items[i + 1]) orelse return null;
                const is_and = std.ascii.eqlIgnoreCase(joined, "and");
                if (!is_and and !std.ascii.eqlIgnoreCase(joined, "or")) return null;
                // The two do not mix without parentheses.
                if (i != start and is_and != all) return null;
                all = is_and;
            }
        }
        return out != negate;
    }

    /// `<style-query>`: one feature, or a combination of them in parentheses.
    fn styleQuery(s: *Sheets, temp: mem.Allocator, list: []const css.Value, custom: ?*const Custom, depth: u32) error{OutOfMemory}!?bool {
        const inner = trim(list);
        if (inner.len == 0) return null;
        const name = keyword(inner[0]) orelse return s.containerQuery(temp, inner, custom, .style, depth);
        if (std.ascii.eqlIgnoreCase(name, "not")) return s.containerQuery(temp, inner, custom, .style, depth);
        if (!isCustom(name)) return null;
        var rest = trim(inner[1..]);
        const have = try s.find(temp, name, .{ .inherited = custom }, 0);
        // Different from the initial value, which is no value at all.
        if (rest.len == 0) return have != null;
        if (rest[0] != .token or rest[0].token.type != .colon) return null;
        rest = trim(rest[1..]);
        if (rest.len == 1) if (keyword(rest[0])) |k| if (isWide(k)) {
            return if (std.ascii.eqlIgnoreCase(k, "initial")) have == null else null;
        };
        var want: std.ArrayList(css.Value) = .empty;
        var size: usize = 0;
        if (!try s.substitute(temp, &want, rest, .{ .inherited = custom }, 0, &size)) return false;
        return sameValues(have orelse return false, want.items);
    }

    /// Indexed by the rarest thing the last compound asks for.
    fn file(s: *Sheets, sel: selector.Selector, n: u32) error{OutOfMemory}!void {
        var key: []const u8 = "";
        var map: ?*std.StringHashMapUnmanaged(std.ArrayList(u32)) = null;
        var rank: u8 = 0;
        for (sel.last()) |t| switch (t) {
            .id => |v| {
                key = v;
                map = &s.by_id;
                rank = 3;
            },
            .class => |v| if (rank < 2) {
                key = v;
                map = &s.by_class;
                rank = 2;
            },
            .type => |v| if (rank < 1) {
                key = v;
                map = &s.by_type;
                rank = 1;
            },
            else => {},
        };
        const list = if (map) |m| blk: {
            const slot = try m.getOrPut(s.a, key);
            if (!slot.found_existing) slot.value_ptr.* = .empty;
            break :blk slot.value_ptr;
        } else &s.other;
        try list.append(s.a, n);
    }

    const Winner = struct {
        /// Importance, origin, style attribute, specificity and order.
        weight: u128 = 0,
        value: ?[]const css.Value = null,
        pending: ?[]const u8 = null,
        /// The value is in a sheet, and lives as long as the sheets.
        stable: bool = true,
        /// The logical property this was written for, when it was moved to
        /// the physical one it stands for.
        logical: ?Property = null,
    };

    const CustomWinner = struct {
        weight: u128,
        value: []const css.Value,
        state: enum { written, resolving, done } = .written,
        /// Once `done`.
        result: ?[]const css.Value = null,
    };

    const Cascade = struct {
        /// Only rules for this part of the element are taken.
        pseudo: selector.Pseudo = .none,
        matched: bool = false,
        winners: [std.enums.values(Property).len]Winner = @splat(.{}),
        /// The default sheet's, which `revert` goes back to.
        defaults: [std.enums.values(Property).len]Winner = @splat(.{}),
        custom: std.StringArrayHashMapUnmanaged(CustomWinner) = .empty,
    };

    /// The computed style of `node`. `root_size` is the font size of the root
    /// element, for `rem`. `hints` are what presentation attributes ask for,
    /// below anything a sheet says. `gpa` is for parsing those and the `style`
    /// attribute, and gets it all back.
    pub fn compute(s: *Sheets, gpa: mem.Allocator, node: *const selector.Node, parent: *const Computed, root_size: f32, hints: []const u8) error{OutOfMemory}!Computed {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const temp = scratch.allocator();
        const cascade = try temp.create(Cascade);
        cascade.* = .{};

        s.queried = parent;
        var hinted = if (hints.len != 0) try s.inline_(gpa, temp, hints, 1, cascade) else null;
        defer if (hinted) |*parsed| parsed.deinit();
        const el = node.element;
        try s.collect(temp, node, cascade);
        var styled = if (el.attr("style")) |style| try s.inline_(gpa, temp, style, 3, cascade) else null;
        defer if (styled) |*parsed| parsed.deinit();

        return s.finish(temp, cascade, parent.*, root_size);
    }

    /// The style and the `content` of a margin box, as the book's rules make
    /// them. `content` is the value as text (`"Page " counter(page)`), for the
    /// one who lays out pages to write; "" for none.
    pub fn marginBox(s: *Sheets, gpa: mem.Allocator, box: MarginBox, root_size: f32) error{OutOfMemory}!struct { style: Computed, content: []const u8 } {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const temp = scratch.allocator();
        const cascade = try temp.create(Cascade);
        cascade.* = .{};
        for (box.declarations, 0..) |d, i| {
            take(&cascade.winners[@backingInt(d.property)], weight(d.important, 1, 0, 0, @intCast(i)), d);
        }
        var out = try s.finish(temp, cascade, .{}, root_size);
        var content: []const u8 = "";
        if (out.content) |list| content = try layout.grammar.text(.{ .a = temp, .ctx = s, .keep_fn = keepBytes }, list);
        out.content = null;
        return .{ .style = out, .content = content };
    }

    /// The style of `::before` and the like of `node`, whose own style is
    /// `own`; null if no rule is for it.
    pub fn computePseudo(s: *Sheets, gpa: mem.Allocator, node: *const selector.Node, pseudo: selector.Pseudo, own: *const Computed, root_size: f32) error{OutOfMemory}!?Computed {
        if (!s.pseudos.contains(pseudo)) return null;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const temp = scratch.allocator();
        const cascade = try temp.create(Cascade);
        cascade.* = .{ .pseudo = pseudo };
        // The element a pseudo-element comes from can be its container.
        s.queried = own;
        try s.collect(temp, node, cascade);
        if (!cascade.matched) return null;
        return try s.finish(temp, cascade, own.*, root_size);
    }

    /// Puts what the sheets' rules say of `node` into `cascade`.
    fn collect(s: *Sheets, temp: mem.Allocator, node: *const selector.Node, cascade: *Cascade) error{OutOfMemory}!void {
        if (s.ranks.len == 0) try s.rankLayers();
        s.element += 1;
        const el = node.element;
        if (el.attr("id")) |id| try s.apply(temp, s.by_id.get(id), node, cascade);
        if (el.attr("class")) |classes| {
            var it = mem.tokenizeAny(u8, classes, " \t\r\n\x0c");
            while (it.next()) |class| {
                const list = s.by_class.get(class) orelse continue;
                const seen = try s.class_seen.getOrPut(s.a, class);
                if (!seen.found_existing) {
                    seen.key_ptr.* = try s.a.dupe(u8, class);
                } else if (seen.value_ptr.* == s.element) continue;
                seen.value_ptr.* = s.element;
                try s.apply(temp, list, node, cascade);
            }
        }
        try s.apply(temp, s.by_type.get(el.name.local), node, cascade);
        try s.apply(temp, s.other, node, cascade);
    }

    fn finish(s: *Sheets, temp: mem.Allocator, cascade: *Cascade, parent: Computed, root_size: f32) error{OutOfMemory}!Computed {
        var out = parent.inherit();
        if (cascade.custom.count() != 0) out.custom = try s.customProperties(temp, &cascade.custom, parent.custom);
        var units: Units = .{ .em = parent.font_size, .rem = root_size, .viewport = s.viewport };
        // Other lengths in ems are measured in this.
        if (try s.winning(temp, cascade, .font_size, out.custom)) |v| fontSize(v, units, &out.font_size);
        units.em = out.font_size;
        // Logical properties take the place of the physical ones they stand
        // for, by which of them the cascade favours.
        var mode = out.typography.writing_mode;
        var rtl = out.direction == .rtl;
        if (try s.winning(temp, cascade, .writing_mode, out.custom)) |v| {
            if (layout.enumValue(layout.WritingMode, v[0])) |m| mode = m;
        }
        if (try s.winning(temp, cascade, .direction, out.custom)) |v| {
            if (layout.enumValue(Direction, v[0])) |d| rtl = d == .rtl;
        }
        for (shorthand.logical) |l| {
            const written = cascade.winners[@backingInt(l.tag)];
            const physical = shorthand.physical(l, mode, rtl);
            // `revert` goes to what the default sheet says, which it may say
            // with the logical property (`margin-block`) (CSS-13).
            const given = cascade.defaults[@backingInt(l.tag)];
            const reverted = &cascade.defaults[@backingInt(physical)];
            if (given.value != null and (reverted.value == null or given.weight > reverted.weight)) reverted.* = given;
            if (written.value == null) continue;
            const target = &cascade.winners[@backingInt(physical)];
            if (target.value == null or written.weight > target.weight) {
                target.* = written;
                target.logical = l.tag;
            }
        }
        for (std.enums.values(Property)) |property| {
            if (property == .font_size) continue;
            const v = try s.winning(temp, cascade, property, out.custom) orelse continue;
            try set(&out, property, v, parent, units, .{ .a = temp, .ctx = s, .keep_fn = keepBytes });
        }
        if (s.named_queries and out.box.container_name.len != 0) {
            const made = try s.a.create(Container);
            made.* = .{ .parent = parent.containers, .names = out.box.container_name, .custom = out.custom };
            out.containers = made;
        }
        // These may point into a parse that ends with this call.
        if (out.font_family.ptr != parent.font_family.ptr) out.font_family = try s.keep(out.font_family);
        if (out.page.ptr != parent.page.ptr and out.page.len != 0) out.page = try s.keep(layout.grammar.utf8Prefix(out.page, max_family));
        const string = &out.typography.list_style_string;
        if (string.ptr != parent.typography.list_style_string.ptr) {
            string.* = try s.keep(layout.grammar.utf8Prefix(string.*, max_family));
        }
        inline for ([_]Property{ .quotes, .content, .counter_reset, .counter_set, .counter_increment }) |property| {
            const field = &@field(out, @tagName(property));
            const winner = cascade.winners[@backingInt(property)];
            if (field.* != null and winner.value != null and (!winner.stable or winner.pending != null)) {
                field.* = try s.hold(field.*.?);
            }
        }
        return out;
    }

    /// A copy that lasts, from the budget the custom properties have; null
    /// once that is spent.
    fn hold(s: *Sheets, list: []const css.Value) error{OutOfMemory}!?[]const css.Value {
        const cost = weigh(list, max_custom_values + 1);
        if (cost > s.custom_values) {
            s.custom_values = 0;
            return null;
        }
        s.custom_values -= cost;
        return try copy(s.a, list);
    }

    /// One copy of a name, as long as the sheets.
    fn keep(s: *Sheets, name: []const u8) error{OutOfMemory}![]const u8 {
        const slot = try s.families.getOrPut(s.a, name);
        if (!slot.found_existing) {
            // Lists of values are kept here too, and read in place.
            const copy_ = try s.a.alignedAlloc(u8, .@"8", name.len);
            @memcpy(copy_, name);
            slot.key_ptr.* = copy_;
        }
        return slot.key_ptr.*;
    }

    fn keepBytes(ctx: *anyopaque, bytes: []const u8) error{OutOfMemory}![]const u8 {
        const s: *Sheets = @ptrCast(@alignCast(ctx));
        return s.keep(bytes);
    }

    /// The value a property is set to, with any `var()` filled in.
    fn winning(s: *Sheets, temp: mem.Allocator, cascade: *Cascade, property: Property, custom: ?*const Custom) error{OutOfMemory}!?[]const css.Value {
        const winner = cascade.winners[@backingInt(property)];
        const value = winner.value orelse return null;
        // A value that cannot be filled in acts as `unset` (Variables §3).
        const unset: []const css.Value = &.{.{ .token = .{ .type = .ident, .start = 0, .end = 0, .value = "unset" } }};
        // `revert-layer` is taken for `revert`.
        if (value.len == 1) if (keyword(value[0])) |k| if (eqlAny(k, &.{ "revert", "revert-layer" })) {
            return cascade.defaults[@backingInt(property)].value orelse unset;
        };
        const name = winner.pending orelse return value;
        var filled: std.ArrayList(css.Value) = .empty;
        var size: usize = 0;
        if (!try s.substitute(temp, &filled, value, .{ .inherited = custom }, 0, &size)) return unset;
        var declarations: std.ArrayList(Declaration) = .empty;
        try expand(temp, &declarations, .{ .name = name, .value = filled.items, .important = false }, s.viewport, false);
        const wanted = winner.logical orelse property;
        for (declarations.items) |d| if (d.property == wanted and d.pending == null) return d.value;
        return unset;
    }

    const Lookup = struct {
        /// Those the element itself sets, still being worked out.
        own: ?*std.StringArrayHashMapUnmanaged(CustomWinner) = null,
        inherited: ?*const Custom,
    };

    fn find(s: *Sheets, temp: mem.Allocator, name: []const u8, lookup: Lookup, depth: u32) error{OutOfMemory}!?[]const css.Value {
        if (lookup.own) |own| if (own.getPtr(name)) |w| {
            switch (w.state) {
                .done => return w.result,
                // It refers to itself.
                .resolving => return null,
                .written => {},
            }
            w.state = .resolving;
            var result: ?[]const css.Value = null;
            const wide = if (w.value.len == 1) keyword(w.value[0]) else null;
            if (wide != null and isWide(wide.?)) {
                if (!std.ascii.eqlIgnoreCase(wide.?, "initial")) result = try s.find(temp, name, .{ .inherited = lookup.inherited }, depth);
            } else {
                var filled: std.ArrayList(css.Value) = .empty;
                var size: usize = 0;
                if (try s.substitute(temp, &filled, w.value, lookup, depth + 1, &size)) result = filled.items;
            }
            // `own` does not grow while it is being resolved.
            w.state = .done;
            w.result = result;
            return result;
        };
        var at = lookup.inherited;
        while (at) |scope| : (at = scope.parent) {
            s.steps -|= 1;
            if (scope.map.get(name)) |value| return value;
        }
        return null;
    }

    /// Appends `list` with every `var()` filled in. False if one has neither a
    /// value nor a fallback, or the result is too large. `size` counts the
    /// component values the result has, those inside groups too: a value
    /// found by `find` is shared, so it counts as a tree (CSS-1: sixteen
    /// copies of a value that has sixteen copies of another come to a tree
    /// no list length shows), and counts against `steps` as well.
    fn substitute(s: *Sheets, temp: mem.Allocator, out: *std.ArrayList(css.Value), list: []const css.Value, lookup: Lookup, depth: u32, size: *usize) error{OutOfMemory}!bool {
        if (depth > max_var_depth) return false;
        for (list) |v| {
            if (size.* >= max_substitution or s.steps == 0) return false;
            s.steps -= 1;
            switch (v) {
                .token => {
                    size.* += 1;
                    try out.append(temp, v);
                },
                .group => |g| if (g.open == .function and std.ascii.eqlIgnoreCase(g.name, "var")) {
                    var i: usize = 0;
                    while (i < g.values.len and isSpace(g.values[i])) i += 1;
                    if (i == g.values.len) return false;
                    const name = keyword(g.values[i]) orelse return false;
                    if (!isCustom(name)) return false;
                    i += 1;
                    while (i < g.values.len and isSpace(g.values[i])) i += 1;
                    const fallback: ?[]const css.Value = if (i == g.values.len) null else blk: {
                        if (g.values[i] != .token or g.values[i].token.type != .comma) return false;
                        break :blk trim(g.values[i + 1 ..]);
                    };
                    if (try s.find(temp, name, lookup, depth)) |found| {
                        const n = count(found, max_substitution + 1);
                        if (size.* + n > max_substitution) return false;
                        size.* += n;
                        s.steps -|= n;
                        try out.appendSlice(temp, found);
                    } else if (!try s.substitute(temp, out, fallback orelse return false, lookup, depth + 1, size)) return false;
                } else {
                    size.* += 1;
                    var inner: std.ArrayList(css.Value) = .empty;
                    if (!try s.substitute(temp, &inner, g.values, lookup, depth + 1, size)) return false;
                    const group = try temp.create(css.Group);
                    group.* = .{ .open = g.open, .name = g.name, .values = inner.items };
                    try out.append(temp, .{ .group = group });
                },
            }
        }
        return true;
    }

    /// The scope an element's custom properties make.
    fn customProperties(s: *Sheets, temp: mem.Allocator, own: *std.StringArrayHashMapUnmanaged(CustomWinner), inherited: ?*const Custom) error{OutOfMemory}!?*const Custom {
        const scope = try s.a.create(Custom);
        scope.* = .{ .parent = inherited, .map = .empty };
        for (own.keys()) |name| {
            const result = try s.find(temp, name, .{ .own = own, .inherited = inherited }, 0);
            // Past the budget, the rest are as if never written.
            const cost = 1 + name.len / 16 + if (result) |r| weigh(r, max_custom_values + 1) else 0;
            if (cost > s.custom_values) {
                s.custom_values = 0;
                break;
            }
            s.custom_values -= cost;
            try scope.map.put(s.a, try s.a.dupe(u8, name), if (result) |r| try copy(s.a, r) else null);
        }
        return scope;
    }

    fn apply(s: *Sheets, temp: mem.Allocator, list: ?std.ArrayList(u32), node: *const selector.Node, cascade: *Cascade) error{OutOfMemory}!void {
        const found = list orelse return;
        for (found.items) |n| {
            // The default sheet is small and always applies.
            const rule = &s.rules.items[n];
            // Its rules come first in every list. A rule is charged for being
            // looked at, those for a pseudo-element the element is not styled
            // as too (CSS-16).
            if (rule.origin == 1) {
                if (s.steps == 0) return;
                s.steps -= 1;
            }
            if (rule.selector.pseudo != cascade.pseudo) continue;
            var unlimited: u64 = 1 << 20;
            const steps = if (rule.origin == 0) &unlimited else &s.steps;
            if (!selector.matches(rule.selector, node, steps, temp)) continue;
            if (rule.condition != 0 and !try s.holds(temp, rule.condition)) continue;
            steps.* -|= rule.declarations.len + rule.custom.len;
            cascade.matched = true;
            for (rule.declarations) |d| {
                const w = weight(d.important, rule.origin, s.ranks[rule.layer], rule.selector.specificity, rule.order);
                take(&cascade.winners[@backingInt(d.property)], w, d);
                if (rule.origin == 0) take(&cascade.defaults[@backingInt(d.property)], w, d);
            }
            for (rule.custom) |d| {
                try takeCustom(temp, cascade, weight(d.important, rule.origin, s.ranks[rule.layer], rule.selector.specificity, rule.order), d);
            }
        }
    }

    /// Declarations without a selector: presentation hints (level 1, below
    /// every sheet of the book) and `style` attributes (level 3, above).
    /// The winners point into what is returned.
    fn inline_(s: *Sheets, gpa: mem.Allocator, scratch: mem.Allocator, text: []const u8, level: u2, cascade: *Cascade) error{OutOfMemory}!?css.Parsed([]const css.Item) {
        var block = css.parse(.block_contents, gpa, text, "", s.limits, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        errdefer block.deinit();
        const temp = block.arena.allocator();
        var declarations: std.ArrayList(Declaration) = .empty;
        for (block.value, 0..) |item, i| {
            if (item != .declaration) continue;
            const d = item.declaration;
            const order: u32 = @intCast(@min(i, std.math.maxInt(u32)));
            const w = if (level == 1) weight(false, 1, 0, 0, 0) else weight(d.important, 2, 0, 0, order);
            if (isCustom(d.name)) {
                try takeCustom(scratch, cascade, w, .{ .name = d.name, .value = trim(d.value), .important = d.important });
                continue;
            }
            const from = declarations.items.len;
            // What the library asks for itself, as `direction: auto`, is not CSS.
            try expand(temp, &declarations, d, s.viewport, level == 1);
            for (declarations.items[from..]) |one| {
                const winner = &cascade.winners[@backingInt(one.property)];
                take(winner, w, one);
                if (winner.weight == w) winner.stable = false;
            }
        }
        return block;
    }

    /// `level` is 0 for the default sheet, 1 for the book's, 2 for a `style`
    /// attribute.
    fn weight(important: bool, level: u2, rank: u16, specificity: u32, order: u32) u128 {
        // Among important declarations the order of layers is reversed.
        const layer: u16 = if (important) std.math.maxInt(u16) - rank else rank;
        return @as(u128, @intFromBool(important)) << 100 | @as(u128, level) << 90 | @as(u128, layer) << 70 | @as(u128, specificity) << 40 | @as(u128, order) + 1;
    }

    fn take(winner: *Winner, w: u128, d: Declaration) void {
        // A later declaration of equal weight wins.
        if (w >= winner.weight) winner.* = .{ .weight = w, .value = d.value, .pending = d.pending };
    }

    fn takeCustom(temp: mem.Allocator, cascade: *Cascade, w: u128, d: CustomDeclaration) error{OutOfMemory}!void {
        const slot = try cascade.custom.getOrPut(temp, d.name);
        if (!slot.found_existing or w >= slot.value_ptr.weight) slot.value_ptr.* = .{ .weight = w, .value = d.value };
    }
};

/// Whether two values are the same tokens, white space apart.
fn sameValues(a: []const css.Value, b: []const css.Value) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < a.len and isSpace(a[i])) i += 1;
        while (j < b.len and isSpace(b[j])) j += 1;
        if (i == a.len or j == b.len) return i == a.len and j == b.len;
        switch (a[i]) {
            .token => |t| {
                if (b[j] != .token) return false;
                const u = b[j].token;
                if (t.type != u.type or t.number != u.number or !mem.eql(u8, t.value, u.value)) return false;
            },
            .group => |g| {
                if (b[j] != .group) return false;
                const h = b[j].group;
                if (g.open != h.open or !mem.eql(u8, g.name, h.name) or !sameValues(g.values, h.values)) return false;
            },
        }
        i += 1;
        j += 1;
    }
}

fn isSpace(v: css.Value) bool {
    return v == .token and v.token.type == .whitespace;
}

fn trim(list: []const css.Value) []const css.Value {
    var from: usize = 0;
    var to = list.len;
    while (from < to and isSpace(list[from])) from += 1;
    while (to > from and isSpace(list[to - 1])) to -= 1;
    return list[from..to];
}

/// `Times New Roman` without quotes is one name: made into one string here.
fn joinFamily(a: mem.Allocator, value: []const css.Value) error{OutOfMemory}![]const css.Value {
    const name = try familyName(a, value) orelse return value;
    if (value[0] != .token or value[0].token.type != .ident or name.ptr == value[0].token.value.ptr) return value;
    var token = value[0].token;
    token.type = .string;
    token.value = name;
    const one = try a.alloc(css.Value, 1);
    one[0] = .{ .token = token };
    return one;
}

/// Each `var()` names a custom property, and then ends or has a fallback.
fn varsWellFormed(list: []const css.Value, depth: u32) bool {
    for (list) |v| if (v == .group) {
        const g = v.group;
        if (g.open == .function and std.ascii.eqlIgnoreCase(g.name, "var")) {
            var at: usize = 0;
            while (at < g.values.len and isSpace(g.values[at])) at += 1;
            if (at == g.values.len or keyword(g.values[at]) == null or !isCustom(keyword(g.values[at]).?)) return false;
            at += 1;
            while (at < g.values.len and isSpace(g.values[at])) at += 1;
            if (at < g.values.len and g.values[at] != .token) return false;
            if (at < g.values.len and g.values[at].token.type != .comma) return false;
        }
        if (depth < max_var_depth and !varsWellFormed(g.values, depth + 1)) return false;
    };
    return true;
}

fn isCustom(name: []const u8) bool {
    return name.len > 2 and mem.startsWith(u8, name, "--");
}

fn hasVar(list: []const css.Value, depth: u32) bool {
    for (list) |v| if (v == .group) {
        if (v.group.open == .function and std.ascii.eqlIgnoreCase(v.group.name, "var")) return true;
        if (depth < max_var_depth and hasVar(v.group.values, depth + 1)) return true;
    };
    return false;
}

/// How many component values there are, those inside groups included, or
/// `cap` if there are more. Groups are shared between values (`var()` fills
/// in the same one many times), so what is counted is the tree, and counting
/// stops at `cap` instead of walking it all.
fn count(list: []const css.Value, cap: usize) usize {
    var n: usize = list.len;
    for (list) |v| {
        if (n >= cap) return cap;
        if (v == .group) n += count(v.group.values, cap - n);
    }
    return @min(n, cap);
}

/// `font-weight: bolder` of an inherited weight (CSS Fonts 4 §2.2.1).
fn bolder(w: u16) u16 {
    if (w < 350) return 400;
    if (w < 550) return 700;
    // From 900 up there is no change.
    return @max(w, 900);
}

/// `font-weight: lighter` of an inherited weight (CSS Fonts 4 §2.2.1).
fn lighter(w: u16) u16 {
    if (w < 100) return w;
    if (w < 550) return 100;
    if (w < 750) return 400;
    return 700;
}

test "bolder and lighter follow the table of CSS Fonts 4 section 2.2.1" {
    const testing = std.testing;
    const cases = [_][3]u16{
        .{ 1, 400, 1 },     .{ 99, 400, 99 },     .{ 100, 400, 100 }, .{ 349, 400, 100 },
        .{ 350, 700, 100 }, .{ 400, 700, 100 },   .{ 549, 700, 100 }, .{ 550, 900, 400 },
        .{ 700, 900, 400 }, .{ 749, 900, 400 },   .{ 750, 900, 700 }, .{ 899, 900, 700 },
        .{ 900, 900, 700 }, .{ 1000, 1000, 700 },
    };
    for (cases) |c| {
        try testing.expectEqual(c[1], bolder(c[0]));
        try testing.expectEqual(c[2], lighter(c[0]));
    }
}

/// What keeping a copy of `list` costs from the budget of the custom
/// properties: a unit per component value and one for each sixteen bytes of
/// text in them (CSS-14: a long string is copied for every element), or `cap`.
fn weigh(list: []const css.Value, cap: usize) usize {
    var n: usize = 0;
    for (list) |v| {
        if (n >= cap) return cap;
        n += 1;
        switch (v) {
            .token => |t| n += t.value.len / 16,
            .group => |g| n += weigh(g.values, cap - @min(n, cap)) + g.name.len / 16,
        }
    }
    return @min(n, cap);
}

/// Values that outlive the parse they came from.
fn lowerDashes(a: mem.Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    const out = try a.alloc(u8, name.len);
    for (name, out) |c, *to| to.* = if (c == '-') '_' else std.ascii.toLower(c);
    return out;
}

fn copy(a: mem.Allocator, list: []const css.Value) error{OutOfMemory}![]const css.Value {
    const out = try a.alloc(css.Value, list.len);
    for (list, out) |v, *to| switch (v) {
        .token => |t| {
            var token = t;
            token.value = try a.dupe(u8, t.value);
            // The text of a number points into the parse too (CSS-6): left
            // as it was, it is read after the style attribute's parse is gone.
            token.repr = try a.dupe(u8, t.repr);
            to.* = .{ .token = token };
        },
        .group => |g| {
            const group = try a.create(css.Group);
            group.* = .{ .open = g.open, .name = try a.dupe(u8, g.name), .values = try copy(a, g.values) };
            to.* = .{ .group = group };
        },
    };
    return out;
}

/// What a shorthand sets.
const shorthands = [_]struct { []const u8, []const Property }{
    .{ "margin", &.{ .margin_top, .margin_right, .margin_bottom, .margin_left } },
    .{ "font", &font_longhands },
    .{ "text-decoration", &.{ .decoration_line, .decoration_style, .decoration_color, .decoration_thickness } },
    .{ "padding", &.{ .padding_top, .padding_right, .padding_bottom, .padding_left } },
    .{ "inset", &.{ .top, .right, .bottom, .left } },
    .{ "border-width", &.{ .border_top_width, .border_right_width, .border_bottom_width, .border_left_width } },
    .{ "border-style", &.{ .border_top_style, .border_right_style, .border_bottom_style, .border_left_style } },
    .{ "border-color", &.{ .border_top_color, .border_right_color, .border_bottom_color, .border_left_color } },
    .{ "border-top", &.{ .border_top_width, .border_top_style, .border_top_color } },
    .{ "border-right", &.{ .border_right_width, .border_right_style, .border_right_color } },
    .{ "border-bottom", &.{ .border_bottom_width, .border_bottom_style, .border_bottom_color } },
    .{ "border-left", &.{ .border_left_width, .border_left_style, .border_left_color } },
    .{ "border", &.{ .border_top_width, .border_top_style, .border_top_color, .border_right_width, .border_right_style, .border_right_color, .border_bottom_width, .border_bottom_style, .border_bottom_color, .border_left_width, .border_left_style, .border_left_color } },
    .{ "text-emphasis", &.{ .text_emphasis_style, .text_emphasis_color } },
};

/// Other names books use for a property.
const aliases = [_]struct { []const u8, []const u8 }{
    .{ "page-break-inside", "break-inside" },
    .{ "word-wrap", "overflow-wrap" },
    .{ "-epub-hyphens", "hyphens" },
    .{ "-webkit-hyphens", "hyphens" },
    .{ "-moz-hyphens", "hyphens" },
    .{ "adobe-hyphenate", "hyphens" },
    .{ "-epub-writing-mode", "writing-mode" },
    .{ "-webkit-writing-mode", "writing-mode" },
    .{ "-epub-text-orientation", "text-orientation" },
    .{ "-webkit-text-orientation", "text-orientation" },
    .{ "-epub-word-break", "word-break" },
    .{ "-epub-line-break", "line-break" },
    .{ "-webkit-line-break", "line-break" },
    .{ "-epub-text-align-last", "text-align-last" },
    .{ "-epub-text-emphasis", "text-emphasis" },
    .{ "-webkit-text-emphasis", "text-emphasis" },
    .{ "-webkit-transform", "transform" },
    .{ "-webkit-transform-origin", "transform-origin" },
    .{ "-webkit-transition", "transition" },
    .{ "-webkit-animation", "animation" },
    .{ "-webkit-filter", "filter" },
    .{ "-webkit-backdrop-filter", "backdrop-filter" },
    .{ "-webkit-clip-path", "clip-path" },
    .{ "-webkit-user-select", "user-select" },
    .{ "-epub-text-emphasis-style", "text-emphasis-style" },
    .{ "-webkit-text-emphasis-style", "text-emphasis-style" },
    .{ "-epub-text-emphasis-color", "text-emphasis-color" },
    .{ "-webkit-text-emphasis-color", "text-emphasis-color" },
};

/// The CSS name of each property that is named as its field is.
const named_as_fields = blk: {
    @setEvalBranchQuota(1 << 20);
    const first = @backingInt(Property.line_height);
    const all = std.enums.values(Property)[first..];
    var out: [all.len]struct { []const u8, Property } = undefined;
    for (all, &out) |property, *entry| {
        var name = @tagName(property)[0..@tagName(property).len].*;
        std.mem.replaceScalar(u8, &name, '_', '-');
        const stored = name;
        entry.* = .{ &stored, property };
    }
    break :blk out;
};

/// Turns a declaration into the properties it sets.
/// Appends the longhands `written` sets. A value that is not valid sets
/// nothing, so that what came before it still holds.
fn expand(a: mem.Allocator, list: *std.ArrayList(Declaration), written: css.Declaration, viewport: ?Viewport, trusted: bool) error{OutOfMemory}!void {
    const from = list.items.len;
    try split(a, list, written, viewport);
    if (trusted) return;
    for (list.items[from..]) |one| {
        if (one.pending != null or one.value.ptr == initial_value.ptr) continue;
        if (!valid.valid(one.property, one.value, viewport, a)) return list.shrinkRetainingCapacity(from);
    }
}

fn split(a: mem.Allocator, list: *std.ArrayList(Declaration), written: css.Declaration, viewport: ?Viewport) error{OutOfMemory}!void {
    var d = written;
    for (aliases) |alias| {
        if (std.ascii.eqlIgnoreCase(d.name, alias[0])) d.name = alias[1];
    }
    const value = trim(d.value);
    if (value.len == 0) return;
    const names = [_]struct { []const u8, Property }{
        .{ "display", .display },                        .{ "font-family", .font_family },
        .{ "font-size", .font_size },                    .{ "font-weight", .font_weight },
        .{ "font-style", .font_style },                  .{ "color", .color },
        .{ "text-align", .text_align },                  .{ "text-indent", .text_indent },
        .{ "margin-top", .margin_top },                  .{ "visibility", .visibility },
        .{ "text-transform", .text_transform },          .{ "direction", .direction },
        .{ "margin-right", .margin_right },              .{ "margin-bottom", .margin_bottom },
        .{ "margin-left", .margin_left },                .{ "break-before", .break_before },
        .{ "break-after", .break_after },                .{ "page-break-before", .break_before },
        .{ "page-break-after", .break_after },           .{ "vertical-align", .vertical_align },
        .{ "text-decoration-line", .decoration_line },   .{ "text-decoration-style", .decoration_style },
        .{ "text-decoration-color", .decoration_color }, .{ "text-decoration-thickness", .decoration_thickness },
        .{ "quotes", .quotes },                          .{ "content", .content },
        .{ "counter-reset", .counter_reset },            .{ "counter-set", .counter_set },
        .{ "counter-increment", .counter_increment },
    };
    if (hasVar(value, 0)) {
        if (!varsWellFormed(value, 0)) return;
        for (named_as_fields) |n| if (std.ascii.eqlIgnoreCase(d.name, n[0])) {
            return list.append(a, .{ .property = n[1], .value = value, .important = d.important, .pending = n[0] });
        };
        for (names) |n| if (std.ascii.eqlIgnoreCase(d.name, n[0])) {
            return list.append(a, .{ .property = n[1], .value = value, .important = d.important, .pending = n[0] });
        };
        for (shorthands) |short| if (std.ascii.eqlIgnoreCase(d.name, short[0])) {
            for (short[1]) |property| try list.append(a, .{ .property = property, .value = value, .important = d.important, .pending = short[0] });
        };
        if (shorthand.tags(d.name)) |own| {
            for (own) |property| try list.append(a, .{ .property = property, .value = value, .important = d.important, .pending = d.name });
        }
        return;
    }
    for (names) |n| if (std.ascii.eqlIgnoreCase(d.name, n[0])) {
        if (n[1] == .font_family and !valid.valid(.font_family, value, null, a)) return;
        const kept = if (n[1] == .font_family) try joinFamily(a, value) else value;
        return list.append(a, .{ .property = n[1], .value = kept, .important = d.important });
    };
    for (named_as_fields) |n| if (std.ascii.eqlIgnoreCase(d.name, n[0])) {
        return list.append(a, .{ .property = n[1], .value = value, .important = d.important });
    };

    // The shorthands. Each part is one component value.
    var parts: std.ArrayList(usize) = .empty;
    for (value, 0..) |v, i| if (!isSpace(v)) try parts.append(a, i);
    if (std.ascii.eqlIgnoreCase(d.name, "text-decoration")) return decorationShorthand(a, list, value, parts.items, d.important);
    if (try shorthand.split(a, list, d.name, value, parts.items, d.important)) return;
    for (shorthands) |short| {
        if (!std.ascii.eqlIgnoreCase(d.name, short[0])) continue;
        // One to four sides.
        if (eqlAny(short[0], &.{ "margin", "padding", "border-width", "border-style", "border-color", "inset" })) {
            const n = parts.items.len;
            if (n > 4) return;
            const pick = [4][4]usize{ .{ 0, 0, 0, 0 }, .{ 0, 1, 0, 1 }, .{ 0, 1, 2, 1 }, .{ 0, 1, 2, 3 } };
            for (short[1], pick[n - 1]) |property, which| {
                const at = parts.items[which];
                try list.append(a, .{ .property = property, .value = value[at .. at + 1], .important = d.important });
            }
            return;
        }
        if (mem.startsWith(u8, short[0], "border")) return borderShorthand(a, list, short[1], value, parts.items, d.important);
        if (std.ascii.eqlIgnoreCase(short[0], "font")) break;
        return otherShorthand(a, list, value, parts.items, d.important);
    }
    if (std.ascii.eqlIgnoreCase(d.name, "font")) return fontShorthand(a, list, value, parts.items, d.important, viewport);
}

/// What `font` sets: all of these, and the ones it resets to their initial.
const font_longhands = [_]Property{
    .font_style,          .font_variant_caps,     .font_variant_ligatures,  .font_variant_numeric, .font_variant_east_asian, .font_variant_position, .font_variant_emoji,
    .font_weight,         .font_stretch,          .font_size,               .line_height,          .font_family,             .font_size_adjust,      .font_kerning,
    .font_optical_sizing, .font_feature_settings, .font_variation_settings,
};

/// `[ <style> || <variant> || <weight> || <stretch> ]? <size> [ / <line-height> ]?
/// <family>`, or the name of a system font (CSS Fonts 4 §3.7). One part that
/// does not fit and nothing is set.
fn fontShorthand(a: mem.Allocator, list: *std.ArrayList(Declaration), value: []const css.Value, parts: []const usize, important: bool, viewport: ?Viewport) error{OutOfMemory}!void {
    if (parts.len == 0) return;
    var each: [font_longhands.len][]const css.Value = @splat(initial_value);
    const set_at = struct {
        fn of(property: Property) usize {
            return for (font_longhands, 0..) |p, i| {
                if (p == property) break i;
            } else unreachable;
        }
    }.of;
    if (parts.len == 1 and keyword(value[parts[0]]) != null and eqlAny(keyword(value[parts[0]]).?, &.{ "inherit", "initial", "unset", "revert", "revert-layer" })) {
        each = @splat(value[parts[0] .. parts[0] + 1]);
    } else if (parts.len == 1 and keyword(value[parts[0]]) != null and eqlAny(keyword(value[parts[0]]).?, &.{ "caption", "icon", "menu", "message-box", "small-caption", "status-bar" })) {
        // The system's own font is the reader's: its size is the reader's medium.
    } else {
        var slots: [4]bool = @splat(false); // style, variant, weight, stretch
        var normals: usize = 0;
        var i: usize = 0;
        var size_at: ?usize = null;
        while (i < parts.len) : (i += 1) {
            const at = parts[i];
            const v = value[at];
            if (keyword(v)) |k| {
                if (std.ascii.eqlIgnoreCase(k, "normal")) {
                    normals += 1;
                    continue;
                }
                if (eqlAny(k, &.{ "italic", "oblique" })) {
                    if (slots[0]) return;
                    slots[0] = true;
                    var end = at + 1;
                    // `oblique` may take an angle.
                    if (std.ascii.eqlIgnoreCase(k, "oblique") and i + 1 < parts.len and values.angle(value[parts[i + 1]]) != null and value[parts[i + 1]] == .token and value[parts[i + 1]].token.type == .dimension) {
                        i += 1;
                        end = parts[i] + 1;
                    }
                    each[set_at(.font_style)] = value[at..end];
                    continue;
                }
                if (std.ascii.eqlIgnoreCase(k, "small-caps")) {
                    if (slots[1]) return;
                    slots[1] = true;
                    each[set_at(.font_variant_caps)] = value[at .. at + 1];
                    continue;
                }
                if (eqlAny(k, &.{ "bold", "bolder", "lighter" })) {
                    if (slots[2]) return;
                    slots[2] = true;
                    each[set_at(.font_weight)] = value[at .. at + 1];
                    continue;
                }
                if (eqlAny(k, &.{ "ultra-condensed", "extra-condensed", "condensed", "semi-condensed", "semi-expanded", "expanded", "extra-expanded", "ultra-expanded" })) {
                    if (slots[3]) return;
                    slots[3] = true;
                    each[set_at(.font_stretch)] = value[at .. at + 1];
                    continue;
                }
            } else if (v == .token and v.token.type == .number and v.token.number >= 1 and v.token.number <= 1000) {
                if (slots[2]) return;
                slots[2] = true;
                each[set_at(.font_weight)] = value[at .. at + 1];
                continue;
            }
            size_at = i;
            break;
        }
        const size_index = size_at orelse return;
        if (normals + @as(usize, @intFromBool(slots[0])) + @intFromBool(slots[1]) + @intFromBool(slots[2]) + @intFromBool(slots[3]) > 4) return;
        const size_value = value[parts[size_index] .. parts[size_index] + 1];
        if (!valid.valid(.font_size, size_value, viewport, a)) return;
        each[set_at(.font_size)] = size_value;
        var family = size_index + 1;
        if (family + 1 < parts.len and delim(value[parts[family]], "/")) {
            const lh = value[parts[family + 1] .. parts[family + 1] + 1];
            if (!valid.valid(.line_height, lh, viewport, a)) return;
            each[set_at(.line_height)] = lh;
            family += 2;
        }
        if (family >= parts.len) return;
        const rest = value[parts[family]..];
        if (!valid.valid(.font_family, rest, null, a)) return;
        each[set_at(.font_family)] = try joinFamily(a, rest);
    }
    for (font_longhands, each) |property, part| try list.append(a, .{ .property = property, .value = part, .important = important });
}

pub const initial_value: []const css.Value = &.{.{ .token = .{ .type = .ident, .start = 0, .end = 0, .value = "initial" } }};
pub const auto_value: []const css.Value = &.{.{ .token = .{ .type = .ident, .start = 0, .end = 0, .value = "auto" } }};

fn isWide(k: []const u8) bool {
    return eqlAny(k, &.{ "inherit", "initial", "unset" });
}

/// The CSS-wide keywords a shorthand passes on to each of its longhands;
/// `revert` among them (CSS-18).
fn isWideOrRevert(k: []const u8) bool {
    return isWide(k) or eqlAny(k, &.{ "revert", "revert-layer" });
}

/// `line || style || colour || thickness`. One part that is none of these, and
/// the whole declaration is ignored.
fn decorationShorthand(a: mem.Allocator, list: *std.ArrayList(Declaration), value: []const css.Value, parts: []const usize, important: bool) error{OutOfMemory}!void {
    const longhands = [_]Property{ .decoration_line, .decoration_style, .decoration_color, .decoration_thickness };
    var each: [longhands.len][]const css.Value = @splat(initial_value);
    if (parts.len == 1 and keyword(value[parts[0]]) != null and isWideOrRevert(keyword(value[parts[0]]).?)) {
        each = @splat(value);
    } else {
        // Where the run of words naming lines begins and ends.
        var first: ?usize = null;
        var last: usize = 0;
        var seen: [longhands.len]bool = @splat(false);
        for (parts, 0..) |at, i| {
            const v = value[at];
            var which: usize = undefined;
            if (keyword(v) != null and eqlAny(keyword(v).?, &.{ "none", "underline", "overline", "line-through", "blink" })) {
                if (first != null and last != i - 1) return;
                if (first == null) first = at;
                last = i;
                each[0] = value[first.? .. at + 1];
                continue;
            } else if (keyword(v) != null and lineStyle(keyword(v).?) != null) {
                which = 1;
            } else if (keyword(v) != null and eqlAny(keyword(v).?, &.{ "auto", "from-font" })) {
                which = 3;
            } else if (values.color(v) != null or (keyword(v) != null and std.ascii.eqlIgnoreCase(keyword(v).?, "currentcolor"))) {
                which = 2;
            } else if (values.length(v, .{}) != null) {
                which = 3;
            } else return;
            if (seen[which]) return;
            seen[which] = true;
            each[which] = value[at .. at + 1];
        }
    }
    for (longhands, each) |property, part| try list.append(a, .{ .property = property, .value = part, .important = important });
}

/// `width || style || colour`, for one side or for all four. `longhands` runs
/// width, style, colour for each side.
fn borderShorthand(a: mem.Allocator, list: *std.ArrayList(Declaration), longhands: []const Property, value: []const css.Value, parts: []const usize, important: bool) error{OutOfMemory}!void {
    var each: [3][]const css.Value = @splat(initial_value);
    if (parts.len == 1 and keyword(value[parts[0]]) != null and isWideOrRevert(keyword(value[parts[0]]).?)) {
        each = @splat(value);
    } else {
        var seen: [3]bool = @splat(false);
        for (parts) |at| {
            const v = value[at];
            const which: usize = if (layout.enumValue(layout.BorderStyle, v) != null)
                1
            else if (values.color(v) != null or (keyword(v) != null and std.ascii.eqlIgnoreCase(keyword(v).?, "currentcolor")))
                2
            else if (values.length(v, .{}) != null or (keyword(v) != null and eqlAny(keyword(v).?, &.{ "thin", "medium", "thick" })))
                0
            else
                return;
            if (seen[which]) return;
            seen[which] = true;
            each[which] = value[at .. at + 1];
        }
    }
    for (longhands, 0..) |property, i| try list.append(a, .{ .property = property, .value = each[i % 3], .important = important });
}

/// `text-emphasis`.
fn otherShorthand(a: mem.Allocator, list: *std.ArrayList(Declaration), value: []const css.Value, parts: []const usize, important: bool) error{OutOfMemory}!void {
    const wide = parts.len == 1 and keyword(value[parts[0]]) != null and isWideOrRevert(keyword(value[parts[0]]).?);
    const add = struct {
        fn one(al: mem.Allocator, out: *std.ArrayList(Declaration), property: Property, part: []const css.Value, flag: bool) error{OutOfMemory}!void {
            return out.append(al, .{ .property = property, .value = part, .important = flag });
        }
    }.one;
    // `text-emphasis`: the style may be two words; the colour is one value.
    var color = if (wide) value else initial_value;
    for (parts) |at| {
        if (values.color(value[at]) != null) color = value[at .. at + 1];
    }
    // Without the colour, which may come before or after.
    var words: std.ArrayList(css.Value) = .empty;
    for (parts) |at| {
        if (values.color(value[at]) == null) try words.append(a, value[at]);
    }
    try add(a, list, .text_emphasis_style, if (wide) value else if (words.items.len == 0) initial_value else words.items, important);
    return add(a, list, .text_emphasis_color, color, important);
}

fn lineStyle(k: []const u8) ?LineStyle {
    inline for (std.enums.values(LineStyle)) |s| {
        if (std.ascii.eqlIgnoreCase(k, @tagName(s))) return s;
    }
    return null;
}

fn decorationLines(value: []const css.Value) ?Lines {
    var out: Lines = .{};
    var found = false;
    for (value) |v| {
        const k = keyword(v) orelse continue;
        if (std.ascii.eqlIgnoreCase(k, "underline")) out.underline = true;
        if (std.ascii.eqlIgnoreCase(k, "overline")) out.overline = true;
        if (std.ascii.eqlIgnoreCase(k, "line-through")) out.line_through = true;
        if (eqlAny(k, &.{ "none", "underline", "overline", "line-through", "blink" })) found = true;
    }
    return if (found) out else null;
}

fn verticalAlign(value: []const css.Value, units: Units) ?VerticalAlign {
    // `first baseline`, `last baseline`, and a baseline with a shift.
    var buffer: [4]css.Value = undefined;
    const parts = layout.grammar.nonSpace(value, &buffer) orelse return null;
    if (parts.len == 2 and eqlAny(keyword(parts[0]) orelse "", &.{ "first", "last" }) and eqlAny(keyword(parts[1]) orelse "", &.{"baseline"})) return .baseline;
    if (parts.len == 2 and eqlAny(keyword(parts[0]) orelse "", &.{ "baseline", "alphabetic", "central", "center", "ideographic", "mathematical", "hanging" })) {
        return verticalAlignOne(parts[1], units);
    }
    if (parts.len != 1) return null;
    if (keyword(parts[0])) |k| {
        if (eqlAny(k, &.{ "last", "alphabetic", "central", "center", "ideographic", "mathematical", "hanging" })) return .baseline;
    }
    return verticalAlignOne(parts[0], units);
}

fn verticalAlignOne(v: css.Value, units: Units) ?VerticalAlign {
    if (keyword(v)) |k| {
        const words = [_]struct { []const u8, VerticalAlign }{
            .{ "baseline", .baseline },       .{ "sub", .sub },       .{ "super", .super }, .{ "text-top", .text_top },
            .{ "text-bottom", .text_bottom }, .{ "middle", .middle }, .{ "top", .top },     .{ "bottom", .bottom },
        };
        for (words) |w| if (std.ascii.eqlIgnoreCase(k, w[0])) return w[1];
        return null;
    }
    const l = values.length(v, units) orelse return null;
    return if (l.isZero()) .baseline else .{ .shift = l };
}

/// Reduces `display` (CSS Display 3) to what a list of blocks can show.
fn setDisplay(out: *Computed, value: []const css.Value) void {
    var item = false;
    var in_line = false;
    var block = false;
    var root = false;
    var kind = false;
    for (value) |v| {
        const k = keyword(v) orelse continue;
        if (std.ascii.eqlIgnoreCase(k, "none")) {
            out.display = .none;
            out.atomic = false;
            return;
        }
        if (std.ascii.eqlIgnoreCase(k, "list-item")) item = true;
        if (eqlAny(k, &.{ "inline", "contents", "table-cell", "ruby", "ruby-base", "ruby-text", "ruby-base-container", "ruby-text-container", "math" })) in_line = true;
        if (std.ascii.eqlIgnoreCase(k, "block")) block = true;
        if (std.ascii.eqlIgnoreCase(k, "flow-root")) root = true;
        if (eqlAny(k, &.{ "table", "flex", "grid" })) kind = true;
        if (eqlAny(k, &.{ "inline-block", "inline-table", "inline-flex", "inline-grid", "-webkit-inline-box", "-webkit-inline-flex" })) {
            in_line = true;
            root = true;
        }
    }
    // `ruby` alone is inline; `block ruby` is not.
    const flows = in_line and !block;
    out.atomic = flows and (root or kind);
    out.display = if (item) .list_item else if (flows) .@"inline" else .block;
    out.box.formatting = .flow;
    for (value) |v| {
        const k = keyword(v) orelse continue;
        const kinds = [_]struct { []const u8, layout.types.Formatting }{
            .{ "flex", .flex },                .{ "inline-flex", .flex },         .{ "-webkit-box", .flex }, .{ "-webkit-flex", .flex },
            .{ "-webkit-inline-box", .flex },  .{ "-webkit-inline-flex", .flex }, .{ "grid", .grid },        .{ "inline-grid", .grid },
            .{ "table", .table },              .{ "inline-table", .table },       .{ "table-row", .table },  .{ "table-row-group", .table },
            .{ "table-header-group", .table }, .{ "table-footer-group", .table }, .{ "table-cell", .table }, .{ "table-column", .table },
            .{ "table-column-group", .table }, .{ "table-caption", .table },      .{ "ruby", .ruby },        .{ "math", .math },
            .{ "contents", .contents },
        };
        for (kinds) |kind_| if (std.ascii.eqlIgnoreCase(k, kind_[0])) {
            out.box.formatting = kind_[1];
        };
    }
}

fn keyword(v: css.Value) ?[]const u8 {
    return if (v == .token and v.token.type == .ident) v.token.value else null;
}

fn delim(v: css.Value, c: []const u8) bool {
    return v == .token and v.token.type == .delim and mem.eql(u8, v.token.value, c);
}

fn eqlAny(text: []const u8, options: []const []const u8) bool {
    for (options) |o| if (std.ascii.eqlIgnoreCase(text, o)) return true;
    return false;
}

/// CSS Fonts 4: the absolute size keywords relative to `medium`.
fn fontKeyword(k: []const u8) ?f32 {
    const sizes = [_]struct { []const u8, f32 }{
        .{ "xx-small", 0.5625 }, .{ "x-small", 0.625 }, .{ "small", 0.8125 }, .{ "medium", 1 },
        .{ "large", 1.125 },     .{ "x-large", 1.5 },   .{ "xx-large", 2 },   .{ "xxx-large", 3 },
    };
    for (sizes) |s| if (std.ascii.eqlIgnoreCase(k, s[0])) return s[1];
    return null;
}

/// `units.em` is the parent's font size.
fn fontSize(value: []const css.Value, units: Units, out: *f32) void {
    const parent = units.em;
    const v = value[0];
    var size: ?f32 = null;
    if (keyword(v)) |k| {
        if (eqlAny(k, &.{ "inherit", "unset" })) size = parent;
        if (std.ascii.eqlIgnoreCase(k, "initial")) size = 1;
        if (std.ascii.eqlIgnoreCase(k, "smaller")) size = parent / 1.2;
        if (std.ascii.eqlIgnoreCase(k, "larger")) size = parent * 1.2;
        if (fontKeyword(k)) |f| size = f;
    } else if (values.length(v, units)) |l| {
        size = switch (l) {
            .em => |e| e,
            .percent => |p| parent * p / 100,
            .mixed => |m| parent * m.percent / 100 + m.em,
        };
    }
    if (size) |s| if (s >= 0) {
        out.* = @min(s, 100);
    };
}

/// Whether a child starts with its parent's value.
fn isInherited(property: Property) bool {
    return switch (property) {
        .display, .margin_top, .margin_right, .margin_bottom, .margin_left, .break_before, .break_after => false,
        .decoration_line, .decoration_style, .decoration_color, .decoration_thickness, .vertical_align => false,
        .content, .counter_reset, .counter_set, .counter_increment, .page => false,
        inline else => |p| !@hasField(Box, @tagName(p)),
    };
}

/// The value `property` has in `from`.
fn copyProperty(out: *Computed, property: Property, from: Computed) void {
    switch (property) {
        .display => {
            out.display = from.display;
            out.atomic = from.atomic;
            out.box.formatting = from.box.formatting;
        },
        .white_space_collapse => {
            out.preformatted = from.preformatted;
            out.keep_lines = from.keep_lines;
        },
        .text_wrap_mode => out.no_wrap = from.no_wrap,
        // Worked out first, by `fontSize`.
        .font_size => {},
        .font_style => out.italic = from.italic,
        .white_space => {
            out.preformatted = from.preformatted;
            out.no_wrap = from.no_wrap;
            out.keep_lines = from.keep_lines;
        },
        .visibility => out.invisible = from.invisible,
        .list_style_type => {
            out.typography.list_style_type = from.typography.list_style_type;
            out.typography.list_style_string = from.typography.list_style_string;
        },
        inline else => |p| {
            const name = @tagName(p);
            if (@hasField(Typography, name)) {
                @field(out.typography, name) = @field(from.typography, name);
            } else if (@hasField(Box, name)) {
                @field(out.box, name) = @field(from.box, name);
            } else if (@hasField(Computed, name)) {
                @field(out, name) = @field(from, name);
            }
        },
    }
}

fn set(out: *Computed, property: Property, value: []const css.Value, parent: Computed, units: Units, sink: layout.grammar.Sink) error{OutOfMemory}!void {
    if (value.len == 0) return;
    const v = value[0];
    const initial: Computed = .{};
    if (keyword(v)) |k| {
        const from: ?Computed = if (std.ascii.eqlIgnoreCase(k, "inherit")) parent else if (std.ascii.eqlIgnoreCase(k, "initial")) initial else if (std.ascii.eqlIgnoreCase(k, "unset")) (if (isInherited(property)) parent else initial) else null;
        if (from) |f| return copyProperty(out, property, f);
    }
    switch (property) {
        .quotes => out.quotes = if (keyword(v) != null and std.ascii.eqlIgnoreCase(keyword(v).?, "auto")) null else value,
        .content => out.content = value,
        .page => out.page = if (keyword(v)) |k| (if (std.ascii.eqlIgnoreCase(k, "auto")) "" else k) else "",
        .counter_reset => out.counter_reset = value,
        .counter_set => out.counter_set = value,
        .counter_increment => out.counter_increment = value,
        .decoration_line => if (decorationLines(value)) |lines| {
            out.decoration_line = lines;
        },
        .decoration_style => if (keyword(v)) |k| {
            if (lineStyle(k)) |s| out.decoration_style = s;
        },
        .decoration_color => if (keyword(v) != null and std.ascii.eqlIgnoreCase(keyword(v).?, "currentcolor")) {
            out.decoration_color = null;
        } else if (values.color(v)) |c| {
            out.decoration_color = c;
        },
        .decoration_thickness => if (keyword(v)) |k| {
            if (eqlAny(k, &.{ "auto", "from-font" })) out.decoration_thickness = null;
        } else if (values.length(v, units)) |l| {
            out.decoration_thickness = l;
        },
        .vertical_align => if (verticalAlign(value, units)) |x| {
            out.vertical_align = x;
        },
        .display => setDisplay(out, value),
        .white_space_collapse => if (keyword(v)) |k| {
            if (eqlAny(k, &.{ "collapse", "preserve", "preserve-breaks", "break-spaces" })) {
                out.preformatted = eqlAny(k, &.{ "preserve", "break-spaces" });
                out.keep_lines = std.ascii.eqlIgnoreCase(k, "preserve-breaks");
            }
        },
        .text_wrap_mode => if (keyword(v)) |k| {
            if (eqlAny(k, &.{ "wrap", "nowrap" })) out.no_wrap = std.ascii.eqlIgnoreCase(k, "nowrap");
        },
        .font_family => {
            // Kept as text; the first name is enough to choose a face.
            // No real name is long, and every run looks at it.
            if (v == .token and (v.token.type == .string or v.token.type == .ident) and v.token.value.len <= max_family) out.font_family = v.token.value;
        },
        .font_size => {},
        .font_weight => if (keyword(v)) |k| {
            if (std.ascii.eqlIgnoreCase(k, "normal")) out.font_weight = 400;
            if (std.ascii.eqlIgnoreCase(k, "bold")) out.font_weight = 700;
            if (std.ascii.eqlIgnoreCase(k, "bolder")) out.font_weight = bolder(parent.font_weight);
            if (std.ascii.eqlIgnoreCase(k, "lighter")) out.font_weight = lighter(parent.font_weight);
        } else if (values.number(v, units)) |n| {
            if (!std.math.isNan(n)) out.font_weight = @intFromFloat(std.math.clamp(n, 1, 1000));
        },
        .font_style => if (keyword(v)) |k| {
            if (std.ascii.eqlIgnoreCase(k, "normal")) out.italic = false;
            if (eqlAny(k, &.{ "italic", "oblique" })) out.italic = true;
        },
        .color => if (values.color(v)) |c| {
            out.color = c;
        } else if (keyword(v)) |k| {
            // On `color` itself it means the inherited one.
            if (std.ascii.eqlIgnoreCase(k, "currentcolor")) out.color = parent.color;
        },
        .text_align => if (keyword(v)) |written| {
            // `-webkit-center` and the like say the same as the plain word.
            const k = if (std.ascii.startsWithIgnoreCase(written, "-webkit-")) written["-webkit-".len..] else written;
            if (eqlAny(k, &.{ "start", "left", "right", "center", "justify" })) {
                inline for (.{ Align.start, Align.left, Align.right, Align.center, Align.justify }) |a| {
                    if (std.ascii.eqlIgnoreCase(k, @tagName(a))) out.text_align = a;
                }
            }
            if (std.ascii.eqlIgnoreCase(k, "end")) out.text_align = .right;
            if (std.ascii.eqlIgnoreCase(k, "justify-all")) out.text_align = .justify;
            if (std.ascii.eqlIgnoreCase(k, "match-parent")) out.text_align = parent.text_align;
        },
        // `hanging` and `each-line` may come before or after the length; they
        // are not applied (the first line is indented as usual) but do not
        // make the length unread (CSS-18).
        .text_indent => for (value) |part| {
            if (values.length(part, units)) |l| {
                out.text_indent = l;
                break;
            }
        },
        .white_space => if (keyword(v)) |k| {
            if (eqlAny(k, &.{ "normal", "nowrap", "pre", "pre-wrap", "pre-line", "break-spaces" })) {
                out.preformatted = eqlAny(k, &.{ "pre", "pre-wrap", "break-spaces" });
                out.no_wrap = eqlAny(k, &.{ "nowrap", "pre" });
                out.keep_lines = std.ascii.eqlIgnoreCase(k, "pre-line");
            }
        },
        .visibility => if (keyword(v)) |k| {
            if (std.ascii.eqlIgnoreCase(k, "visible")) out.invisible = false;
            if (eqlAny(k, &.{ "hidden", "collapse" })) out.invisible = true;
        },
        // Full-width and kana forms are not reported.
        .text_transform => for (value) |part| {
            const k = keyword(part) orelse continue;
            inline for (std.enums.values(Transform)) |t| {
                if (std.ascii.eqlIgnoreCase(k, @tagName(t))) out.text_transform = t;
            }
        },
        // `auto` is not a CSS value; it comes from the `dir` hint.
        .direction => if (keyword(v)) |k| {
            inline for (std.enums.values(Direction)) |d| {
                if (std.ascii.eqlIgnoreCase(k, @tagName(d))) out.direction = d;
            }
        },
        inline .margin_top, .margin_right, .margin_bottom, .margin_left => |p| {
            if (values.length(v, units)) |l| @field(out, @tagName(p)) = l;
        },
        inline .break_before, .break_after => |p| if (keyword(v)) |k| {
            if (eqlAny(k, &.{ "page", "always", "left", "right", "recto", "verso" })) @field(out, @tagName(p)) = .page;
            if (eqlAny(k, &.{ "avoid", "avoid-page" })) @field(out, @tagName(p)) = .avoid;
            if (std.ascii.eqlIgnoreCase(k, "auto")) @field(out, @tagName(p)) = .auto;
        },
        inline else => |p| {
            const name = @tagName(p);
            if (@hasField(Typography, name)) {
                _ = try layout.set(name, &out.typography, value, units, sink);
            } else if (@hasField(Box, name)) {
                _ = try layout.set(name, &out.box, value, units, sink);
            }
        },
    }
}
