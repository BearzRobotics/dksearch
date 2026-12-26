# 0023. Image decoding, the picture hash and an EXIF reader

- Status: Accepted (2026-11-15). Written on 2026-12-25 from the code, which cited this number but had no record
- Date: 2026-11-15

## Context

Search by image and picture metadata need image files to be read. The files come from indexed folders, crawled pages and uploads, so they are untrusted.

## Decision

1. **Wuffs decodes images** (JPEG, PNG, GIF, WebP, BMP), vendored in `vendor/wuffs` and compiled only with `-Dmedia`. Its decoders are generated from a memory-safe language. Pictures over 50 million pixels or 64 MiB are refused before decoding.
2. **A difference hash (dHash)** of 64 bits finds copies that were resized, recompressed or slightly recoloured. It does not recognise what a picture shows.
3. **EXIF is read by our own small, bounds-checked reader** (`src/exif.zig`). This is an exception to the rule of using a library for an established format: the C libraries are large with a history of memory-safety bugs, and dksearch uses about a dozen tags.

## Consequences

Other image formats are not read as images. Wuffs v0.4 is alpha upstream. The EXIF reader ignores maker notes, thumbnails and tags it does not use.
