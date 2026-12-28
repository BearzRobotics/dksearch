# 0120: Relation charts drawn by dksearch

Date: 2026-12-27

## Context

The owner draws by hand, in Dia and Inkscape, charts of which case relies on which.

## Decision

- Relations join sources of one project. Proposals come only from a document holding another's citation.
- dksearch lays the chart out itself (longest path, then ordered under what each hangs from) and writes SVG. No
  layout program.
- Each box is a group with an id, so that a move made in Inkscape can be read back from its transform.

## Consequences

Large charts will have crossing arrows; hand arrangement is the remedy. No PNG without another program.
