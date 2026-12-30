// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! svg-zig: reading, editing, writing and drawing SVG 1.1 and SVG 2 in Zig. See ai/SPEC.md.

pub const tables = @import("tables.zig");
pub const dom = @import("dom.zig");
pub const geometry = @import("geometry.zig");
pub const sanitize = @import("sanitize.zig");
pub const inkscape = @import("inkscape.zig");
pub const css = @import("css.zig");
pub const style = @import("style.zig");
pub const scan = @import("value/scan.zig");
pub const length = @import("value/length.zig");
pub const color = @import("value/color.zig");
pub const transform = @import("value/transform.zig");
pub const calc = @import("value/calc.zig");
pub const path = @import("value/path.zig");

pub const png = @import("image/png.zig");
pub const jpeg = @import("image/jpeg.zig");
pub const paint = @import("render/paint.zig");
pub const renderer = @import("render/render.zig");
pub const render = renderer.render;
pub const surface = @import("render/surface.zig");
pub const raster = @import("render/raster.zig");
pub const stroke = @import("render/stroke.zig");

pub const font = @import("text/font.zig");
pub const fontset = @import("text/fontset.zig");
pub const bidi = @import("text/bidi.zig");
pub const svgfont = @import("text/svgfont.zig");
pub const FontSet = fontset.FontSet;

pub const Length = length.Length;
pub const Color = color.Color;
pub const Matrix = transform.Matrix;
pub const Point = transform.Point;

pub const Tag = tables.Tag;
pub const Document = dom.Document;
pub const Element = dom.Element;
pub const Node = dom.Node;
pub const Attribute = dom.Attribute;
pub const ns = dom.ns;

test {
    _ = tables;
    _ = dom;
    _ = geometry;
    _ = calc;
    _ = sanitize;
    _ = inkscape;
    _ = css;
    _ = style;
    _ = scan;
    _ = length;
    _ = color;
    _ = transform;
    _ = path;
    _ = png;
    _ = jpeg;
    _ = font;
    _ = fontset;
    _ = bidi;
    _ = svgfont;
    _ = paint;
    _ = renderer;
    _ = surface;
    _ = raster;
    _ = stroke;
}
