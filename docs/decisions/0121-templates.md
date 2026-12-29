# 0121: Templates are Word files made by dksearch

Date: 2026-12-27

## Decision

Templates (Michigan pleading, essay, book) are written as `.docx` by `src/templates.zig`, so they need no document
server and open in any editor. The pleading's caption follows MCR 2.113(C) as read in the owner's copy of the court
rules on this date.

## Consequences

A court's local forms are not covered. The wording and look are a first proposal for the owner to correct.

Added 2026-12-28: a spreadsheet of a project's sources (`.xlsx`), written the same way. Its cells are text, never formulas.
