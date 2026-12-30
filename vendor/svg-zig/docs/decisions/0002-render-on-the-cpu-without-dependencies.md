# 0002: Draw on the processor, with no other libraries

## Context

The library is to be usable anywhere Zig builds, and to be given to others under one licence.

## Decision

Rasterizing, fonts, PNG and filters are written here. No Cairo, Skia, FreeType or HarfBuzz.

## Consequences

Portable and simple to build. Shaping of complex scripts is far behind HarfBuzz, and drawing is slower than a
graphics-card renderer.
