# svg-zig

SVG for Zig: read, edit, write and draw. It aims at all of SVG 1.1 and SVG 2, keeps what Inkscape puts in a file,
and needs nothing but Zig and [xml-zig](https://github.com/BearzRobotics/xml-zig).

It is not finished. `ai/SPEC.md` lists what is missing and where it departs from the specifications.

## What it does

- Reads SVG and SVGZ into a document you can change, and writes it back with comments, unknown elements and other
  programs' namespaces intact.
- Computes styles: presentation attributes, `<style>` sheets, `style` attributes, inheritance, custom properties,
  `calc()` and geometry set from CSS.
- Cleans untrusted files of scripts and outside references, and works with Inkscape layers.
- Draws to RGBA or PNG: shapes and paths, strokes with dashes, joins and caps, gradients, patterns, markers,
  clipping, masking, opacity and blend modes, PNG, JPEG and SVG images, every filter primitive, and elements
  taken from other files.
- Text: TrueType, CFF, SVG and web fonts (`@font-face`, WOFF); wrapping (`inline-size`, `shape-inside` and
  Inkscape's flowed text); vertical text; Latin, Greek, Hebrew, Arabic joining and the Indic scripts.

```zig
const svg = @import("svg");

const doc = try svg.Document.parse(gpa, bytes, .{}, null);
defer doc.destroy();
const picture = try svg.render(gpa, doc, .{ .width = 800 });
defer picture.deinit(gpa);
try picture.writePng(gpa, writer);
```

Text needs fonts, which the library does not look for on its own:

```zig
var fonts: svg.FontSet = .init(gpa, io);
defer fonts.deinit();
try fonts.addFolder("/usr/share/fonts");
const picture = try svg.render(gpa, doc, .{ .fonts = &fonts });
```

## Untrusted files

Nothing in a document is run, and nothing outside it is read unless you give a `resolver`. Size, depth and the
number of things drawn are bounded (`Options`). Font and PNG files are read with bounds checks.

## Building

Zig 0.17.1.

    zig build          # the svgtool command
    zig build test
    zig-out/bin/svgtool render drawing.svg drawing.png -w 1200

`scripts/w3c.sh` draws the W3C SVG 1.1 test suite and measures each picture against its reference.

## Licence

LGPL-2.1-or-later with the Simple Library Usage Exception; see `LICENSE` and `NOTICE`.
