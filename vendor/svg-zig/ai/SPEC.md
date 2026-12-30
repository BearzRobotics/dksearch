# Specification

## Purpose

A Zig library to read, edit, write and draw SVG, for dksearch and for anyone else.

## Standards

| Area | Specification |
|---|---|
| SVG 1.1 (Second Edition) | https://www.w3.org/TR/SVG11/ |
| SVG 2 | https://www.w3.org/TR/SVG2/ |
| Filters | https://www.w3.org/TR/filter-effects-1/ |
| Clipping and masking | https://www.w3.org/TR/css-masking-1/ |
| Compositing and blending | https://www.w3.org/TR/compositing-1/ |
| CSS syntax, selectors, cascade | https://www.w3.org/TR/css-syntax-3/, https://www.w3.org/TR/selectors-3/ |
| PNG | https://www.w3.org/TR/png-3/ |
| Values, `calc()` | https://www.w3.org/TR/css-values-4/ |
| Custom properties | https://www.w3.org/TR/css-variables-1/ |
| Basic shapes | https://www.w3.org/TR/css-shapes-1/ |
| `@font-face` | https://www.w3.org/TR/css-fonts-4/ |
| WOFF 1.0 | https://www.w3.org/TR/WOFF/ |
| Vertical text | https://www.w3.org/TR/css-writing-modes-4/ |
| Indic scripts | https://learn.microsoft.com/typography/script-development/devanagari |
| OpenType | https://learn.microsoft.com/typography/opentype/spec/ |

No claim of conformance is made. What the W3C suite shows is recorded in `docs/PROGRESS.md`.

## Requirements

- Both versions of SVG, read and written; unknown content is kept.
- Inkscape files survive being opened and saved.
- Input is untrusted: bounded size, depth and work; no code run; no outside reads without the caller's resolver.
- No dependency but xml-zig. Libraries take `std.Io` where they do input or output.
- Text for Latin, Greek and Hebrew first, with their marks.
- Inkscape's flowed text (`<flowRoot>`) is drawn.

## Not done

- Animation and scripting are kept in the file and not run.
- Images: GIF and WebP are not decoded; PNG and JPEG colour profiles and gamma are ignored.
- Fonts: WOFF 2 (it needs Brotli), CFF2, colour glyphs, `font-stretch`, `font-variant`, `unicode-range`.
- Text: full Unicode bidirectional algorithm (no explicit embeddings or isolates); line breaking beyond spaces,
  hyphens and East Asian ideographs; hyphenation; wrapping of vertical text; shaping of Sinhala, Khmer, Myanmar,
  Thai mark placement and other complex scripts not named below.
- Indic shaping covers the common path of the nine ISCII-derived scripts: no dotted circle in a broken syllable,
  and the older script tags are served as the newer ones.
- Paint: `color-interpolation: linearRGB` for gradients, mesh gradients, hatches.
- CSS: `shape()`; `@import`; properties of an animation or transition.
- Filters: `BackgroundImage`, `FillPaint`, `StrokePaint` inputs; `url()` mixed with filter functions in one value;
  `kernelUnitLength`.
- `foreignObject` is not drawn.

## Known departures

- `vector-effect: non-scaling-stroke` scales by the output scale only.
- A pattern is drawn as one picture of a tile and repeated, so it is slightly soft when turned.
- Filters work in device pixels; a skewed filter region is its bounding rectangle.
- Antialiasing is by exact area coverage; adjoining shapes can show a faint seam, as in most renderers.
- A line of text in a shape is measured against the shape at three heights of the line, not at every point of it,
  and `shape-margin` widens what is avoided only sideways and at those heights.
- `clip-path: inset(... round r)` takes one radius for all corners.
