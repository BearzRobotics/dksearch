# 0136: Byzantine chant scores are Neanes files

Date: 2026-12-29

## Context

0130 left Byzantine notation out. Its neumes say how the melody moves from the note before and do not convert the way
Gregorian notation does. Neanes (github.com/neanes/neanes, GPL-3.0) is a free editor for it.

## Decision

- Projects keep `.byz` and `.byzx` files; their titles and lyrics are read and searched.
- Eight starting scores, one a mode, ship with invented melodies. The mode signatures are Neanes' first one for each
  mode (`src/models/ModeKeys.ts`); the files were written from its source's description of the format.
- No conversion to other notation, and `dksearch score` does not engrave them: Neanes exports PDF itself.

## Consequences

The scores have not been opened in Neanes: they are to be checked there, one of each mode, before being relied on.
The booklet templates for the Divine Liturgy and Great Vespers (0130) are unchanged.
