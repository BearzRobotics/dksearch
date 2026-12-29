# 0129: Spelling suggestions from a word list

Date: 2026-12-29

## Context

The owner's words (Latin, Greek, Hebrew, law, philosophy, computing) are marked wrong by ordinary spell checkers.
"Did you mean" (the index's vocabulary) is offered only when a search finds nothing, and not in chat.

## Decision

- `search.spelling_file`: a plain word list, off unless set. dksearch reads no spell checker's format and depends on
  none; the operator makes the list.
- `GET /api/v1/spelling` offers listed words one edit from an unlisted one, everyday words (earlier lines) first.
- The page script shows them under the search and question boxes, with a tick box kept in the browser.
- The list is not committed to the repository.

## Consequences

One edit only, so a badly mangled word gets nothing. A large list is held in memory. A word the list lacks is
questioned even if the index has it.
