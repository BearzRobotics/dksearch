# 0001: A document tree of our own over xml-zig

## Context

Editing SVG needs a tree that can be changed. xml-zig 0.5.0's document tree is read-only; its reader and writer are
complete.

## Decision

`dom.zig` holds its own mutable tree, built from xml-zig's reader and written with its writer. Names are kept with
the prefixes the file used, so other programs' data comes back as it was.

## Consequences

Some of what xml-zig's tree does is repeated here. If xml-zig gains editing, this can be reconsidered.
