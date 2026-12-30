# Progress

What is done, what is next, and what was found on the way. Kept so that work can be taken up again.

## Wanted from xml-zig

Changes there must be additions that leave present behaviour alone, pass its tests and the W3C XML suite, and go out
as a new release.

1. An option, off by default, to expand the general entities a document declares in its internal DTD subset, markup
   included. xml-zig 0.5.0 leaves them unexpanded on purpose, so this changes a decision of that library. Until
   then `src/dom.zig` expands them in the text before parsing, which does not reach UTF-16 files (they are refused).
   Not released: the gain is small so far.

## Done

Document, values (with `calc()`), CSS and cascade with custom properties and geometry properties, shapes,
rasterizer, strokes, gradients, patterns, markers, clipping (basic shapes included), masking, opacity, blending,
elements from other files, PNG and JPEG, SVG images, text (TrueType, CFF, SVG fonts, `@font-face` and WOFF,
kerning, marks, ligatures, Arabic forms, simple bidi, textPath, wrapping, Inkscape's flowed text, vertical text,
Indic shaping), all filter primitives and filter functions, the sanitizer, Inkscape layers, `svgtool`.

## Checked (2026-12-29)

- 56 unit tests pass, among them 700 damaged documents and 3,000 damaged substitution tables; a one-off run of
  5,000 documents with each of six seeds also passed.
- Round trip: the 526 files of the W3C SVG 1.1 suite, and 171,941 of the system's SVG files, read and written the
  same; the other 13 of those are refused by expat too, or were missing.
- Drawing: 4,298 of the system's files drawn with no crash, timeout or error.
- W3C suite drawn (`scripts/w3c.sh`): all 526 draw; of 519 with a reference of the same size, 313 differ in under 5%
  of pixels and 419 in under 10%. The references draw thin lines without smoothing and some are unfinished drafts
  (`struct-use-06-b` scores worse for being right), so the measure is coarse. The worst have been looked at, not
  all.
- Inkscape 1.4.3's example drawings against Inkscape's own rendering: of 29, 27 differ in under 10% of pixels and 19
  in under 2%. The two over 10% name a font that is not installed (Inkscape falls back to sans, this to serif).
- Indic shaping against Inkscape (HarfBuzz) with the Noto Sans fonts: of 61 words in nine scripts, 59 differ in
  under 0.5% of pixels; two Telugu words differ slightly more.
- Wrapping and vertical text were compared with Inkscape by eye on small examples.
- A font packed as WOFF and loaded by `@font-face` draws as the installed one does.
- JPEG against ImageMagick on baseline, progressive, subsampled, grey, CMYK and restart-marker files: no pixel
  clearly differs.

## Next

1. The rest of the W3C suite test by test; the SVG 2 tests of web-platform-tests.
2. Speed: group and filter layers are as large as the canvas; bounding boxes would make them smaller.
3. `color-interpolation: linearRGB` for gradients; GIF and WebP pictures.
4. Line breaking by UAX #14 and the whole bidirectional algorithm.
5. The other complex scripts (Khmer, Myanmar, Sinhala, Thai).
