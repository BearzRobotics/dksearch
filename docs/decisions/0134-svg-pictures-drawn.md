# 0134: SVG pictures are drawn, with svg-zig

Date: 2026-12-29

## Context

SVG pictures in an indexed folder were found by their file and folder names only: no size, no fingerprint for search
by image, none of the words written in them, and the gallery sent every visitor the whole original. The owner's charts
and posters are SVG, and wanted good SVG support; svg-zig (github.com/BearzRobotics/svg-zig), our own library on
xml-zig, was written for it.

## Decision

- svg-zig is vendored as `vendor/svg-zig` (the commit is in `VENDORED_REVISION`). One change to it: its build file
  names the xml-zig beside it instead of a download, and our build gives it the same module we use.
- `src/drawing.zig` draws a file to pixels. It gives svg-zig no resolver, so nothing outside the file is read, and
  nothing in the file is run. The file (128 MiB), the size drawn and the number of elements are bounded.
- A thumbnail of an SVG is drawn like that of any picture. Importing a `files` source with `images = true` records an
  SVG's size and shape, a difference hash of the drawing, and the words in its text boxes (`src/svgtext.zig`, as for
  project files).

## Consequences

An import reads and draws every SVG, which takes longer; records of existing SVG pictures change on the next import.
Text is drawn with the fonts installed on the server, so a drawing made elsewhere may look a little different. What
svg-zig does not draw (listed in its `ai/SPEC.md`) is missing from a thumbnail. A file crafted to be slow to draw can
hold up one thumbnail or an import for a while: the work is bounded in amount, not in time. `.svgz` files are not
treated as pictures. The original of a file over 64 MiB is still not served, so it gets no thumbnail.
