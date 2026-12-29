# 0130: Service booklets and music

Date: 2026-12-29

## Context

The owner makes liturgical material, Eastern and Western, with chant in Gregorio and modern notation in MuseScore.

## Decision

- Six booklet templates give orders of service only: many translations are in copyright.
- Notation is left to the programs made for it. dksearch ships starting `.gabc` and `.musicxml` files and keeps such
  files (and `.mscz`) in projects.
- `contrib/gabc2musicxml.py` brings chant into modern notation: pitches, clefs, flats, the mora and the bars.
- `contrib/score2svg.py` sets a score to a column's width and places the columns side by side, through LuaLaTeX with
  shell escape off.

## Consequences

The orders of service are written from general knowledge and must be checked. Byzantine neumes are not covered.
