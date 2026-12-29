# 0125: Coloured, overlaid relation charts

Date: 2026-12-28

## Context

The owner wants to follow several lines of authority at once and see where they meet.

## Decision

- Up to eight sources can each start a tree. A source reached by several is drawn once, with a numbered stripe for
  each. The number is there so that colour is never the only mark.
- The layout is that of all chosen trees together; hiding one moves nothing.
- In the SVG the arrows and the boxes of each tree are Inkscape layers, with shared layers for what several reach.
  All arrow layers lie under all box layers, so hiding a tree there takes two clicks.
- When a project has two or more kinds of relation, each has its own colour and line, with a key. Kinds are taken
  from the whole project, in the order first used; past five they are drawn as "other".
- Box colour means which tree. Colour for something else, such as the court, is not decided.

## Consequences

Trees replace "only what follows from". Adding a tree can change the colours and numbers of others, since they go by
place among those chosen. A layer moved as a whole in Inkscape is not read back; move boxes.
