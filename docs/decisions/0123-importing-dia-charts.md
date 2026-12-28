# 0123: Importing Dia charts

Date: 2026-12-28

## Decision

`src/diaimport.zig` reads a `.dia` file (XML, plain or gzip, unpacked to 16 MB at most): objects with a string are
boxes, objects tied to two of them are arrows. Nothing else is read. The result is added to a project; the file is not
kept.

## Consequences

Written from the file format and a made-up chart; not yet tried on one of the owner's. Shapes, colours and unjoined
lines are lost.
