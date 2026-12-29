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

The orders were compared with books in the owner's library: the Latin Mass with an altar missal of the 1860s, Vespers
with a breviary of the 1880s, the Liturgy and Great Vespers with Hapgood's Service Book (1906), Evensong with the 1549
book and a black-letter edition. Not compared, for want of a source there: the current Roman Mass, and the end of the
1662 Evensong. Byzantine neumes are not covered.
