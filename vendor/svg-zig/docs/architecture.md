# Architecture

    bytes -> dom (on xml-zig) -> css + style -> render -> surface -> png

| Path | Holds |
|---|---|
| `src/dom.zig` | The mutable document: parse, edit, write |
| `src/tables.zig`, `src/colornames.zig` | Generated names |
| `src/value/` | Scanning, lengths, colours, transforms, paths and outlines |
| `src/css.zig`, `src/style.zig` | Style sheets, selectors, the cascade, computed values |
| `src/geometry.zig` | Basic shapes, `viewBox`, `preserveAspectRatio` |
| `src/render/raster.zig` | Polygon coverage |
| `src/render/stroke.zig` | A stroke's outline |
| `src/render/surface.zig` | Premultiplied pixels, compositing, blend modes |
| `src/render/paint.zig` | Colours, gradients, pictures |
| `src/render/render.zig` | The walk over the document |
| `src/render/text.zig` | Text layout |
| `src/render/wrap.zig` | Lines in a width or a shape |
| `src/render/basic_shape.zig` | `inset()`, `circle()`, `polygon()` and the rest |
| `src/render/filter.zig` | Filter primitives |
| `src/text/` | Font files, the font set, bidirectional order, WOFF, glyph substitution, Indic shaping |
| `src/image/png.zig` | PNG |
| `src/cli.zig` | `svgtool` |

Each layer uses only those above it in this table, except that `text.zig` and `filter.zig` ask the renderer for
styles and drawings through a small interface.

The renderer keeps one set of style sheets and ids for each document it draws from: the one given, then those the
resolver provides.

Ownership: a `Document` owns everything in it; a render allocates from the caller's allocator and frees all but the
returned pixels, documents it fetched included; a `FontSet` owns the fonts it has read.
