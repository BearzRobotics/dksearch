// SPDX-License-Identifier: LGPL-2.1-or-later WITH OCaml-LGPL-linking-exception
//! The values of the properties of `layout.Typography` and `layout.Box` that
//! are more than a keyword, a length or a colour.
//!
//! Lists are slices into memory that lives as long as the document's styles
//! (the arena the blocks are in), shared between elements that have the same.

const values = @import("values.zig");

pub const Length = values.Length;
pub const Color = values.Color;

/// One shadow of `box-shadow` or `text-shadow`. A null colour is the colour of
/// the text. The lengths are in ems.
pub const Shadow = struct {
    x: Length,
    y: Length,
    blur: Length,
    spread: Length,
    color: ?Color,
    inset: bool,
};

/// One setting of `font-feature-settings` (the value is 0 for off, 1 for on,
/// or a number choosing a variant) or `font-variation-settings` (an axis
/// value).
pub const FontSetting = struct {
    tag: [4]u8,
    value: f32,
};

/// The two radii of one corner, horizontal then vertical.
pub const Radius = struct {
    h: Length,
    v: Length,
};

pub const ImageKind = enum {
    /// No image: a layer that shows nothing.
    none,
    /// `text` is the URL as written, to be resolved against the document.
    url,
    /// The gradients are given as the function's text, for the reader to
    /// read.
    linear_gradient,
    radial_gradient,
    conic_gradient,
    /// `image-set()`, `image()`, `cross-fade()` and the like, as text.
    other,
};

pub const Image = struct {
    kind: ImageKind,
    text: []const u8,
};

/// Where a background starts, as the distance from the left and from the top
/// of the box it is positioned in (a percentage of the room to spare, plus a
/// length).
pub const BackgroundPosition = struct {
    x: Length,
    y: Length,
};

pub const BackgroundSize = struct {
    kind: enum { explicit, cover, contain },
    /// Null for `auto`.
    width: ?Length,
    height: ?Length,
};

pub const Repeat = enum { repeat, no_repeat, space, round };
pub const BackgroundRepeat = struct { x: Repeat, y: Repeat };
pub const Attachment = enum { scroll, fixed, local };
pub const BackgroundBox = enum { border_box, padding_box, content_box, text, border_area };

pub const Ligatures = struct {
    common: bool = true,
    discretionary: bool = false,
    historical: bool = false,
    contextual: bool = true,
};

pub const Numeric = struct {
    figure: enum { normal, lining, oldstyle } = .normal,
    spacing: enum { normal, proportional, tabular } = .normal,
    fraction: enum { normal, diagonal, stacked } = .normal,
    ordinal: bool = false,
    slashed_zero: bool = false,
};

pub const EastAsian = struct {
    variant: enum { normal, jis78, jis83, jis90, jis04, simplified, traditional } = .normal,
    width: enum { normal, full, proportional } = .normal,
    ruby: bool = false,
};

pub const VariantPosition = enum { normal, sub, super };
pub const VariantEmoji = enum { normal, text, emoji, unicode };

/// Which faces the system may make up when a font has none.
pub const Synthesis = struct {
    weight: bool = true,
    style: bool = true,
    small_caps: bool = true,
    position: bool = true,
};

pub const OpticalSizing = enum { auto, none };
pub const TextRendering = enum { auto, optimize_speed, optimize_legibility, geometric_precision };
pub const TextJustify = enum { auto, none, inter_word, inter_character, distribute };
pub const DominantBaseline = enum { auto, text_bottom, alphabetic, ideographic, middle, central, mathematical, hanging, text_top };
pub const AlignmentBaseline = enum { baseline, text_bottom, alphabetic, ideographic, middle, central, mathematical, text_top, top, center, bottom };
/// `text-autospace`: `normal` and `auto` are the reader's choice. The
/// combinations of `ideograph-alpha`, `ideograph-numeric` and `punctuation`
/// are not read.
pub const TextAutospace = enum { normal, auto, no_autospace, ideograph_alpha, ideograph_numeric, punctuation };
pub const BoxDecorationBreak = enum { slice, clone };
pub const ContainerType = enum { normal, size, inline_size, scroll_state };
pub const InterpolateSize = enum { numeric_only, allow_keywords };
pub const TextWrapStyle = enum { auto, balance, stable, pretty };
pub const SkipInk = enum { auto, none, all };
pub const SpacingTrim = enum { normal, space_all, space_first, trim_start };
pub const CombineUpright = enum { none, all, digits };

pub const Hanging = struct {
    first: bool = false,
    last: bool = false,
    force_end: bool = false,
    allow_end: bool = false,
};

pub const UnderlinePosition = struct {
    from_font: bool = false,
    under: bool = false,
    left: bool = false,
    right: bool = false,
};

pub const EmphasisPosition = struct {
    over: bool = true,
    right: bool = true,
};

/// The fewest letters in a word to hyphenate, and the fewest before and after
/// the hyphen.
pub const HyphenLimit = struct {
    word: u16 = 5,
    before: u16 = 2,
    after: u16 = 2,
};

pub const Positioning = enum { static, relative, absolute, fixed, sticky };
pub const Overflow = enum { visible, hidden, clip, scroll, auto };
pub const FlexDirection = enum { row, row_reverse, column, column_reverse };
pub const FlexWrap = enum { nowrap, wrap, wrap_reverse };
pub const ObjectFit = enum { fill, contain, cover, none, scale_down };
pub const ColumnFill = enum { balance, auto, balance_all };
pub const ColumnSpan = enum { none, all };

/// `justify-content`, `align-items` and the rest of the box alignment
/// properties, with the keywords that go with `safe` and `unsafe` left out.
pub const Alignment = enum {
    normal,
    stretch,
    start,
    end,
    flex_start,
    flex_end,
    center,
    left,
    right,
    self_start,
    self_end,
    baseline,
    first_baseline,
    last_baseline,
    space_between,
    space_around,
    space_evenly,
    auto,
};

/// The kind of layout an element's own box has, from `display`.
pub const Formatting = enum { flow, flex, grid, table, ruby, math, contents };
