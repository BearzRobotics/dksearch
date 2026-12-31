# 0150: Removing deleted files after a server import, and indexes for sort orders

Date: 2026-12-31. Status: accepted.

## Context

Only `dksearch import --prune` removed documents of deleted or renamed files. Imports the server runs
(scheduled, or started from the administration pages) kept them, so a renamed file showed twice.
Browsing with no words in any order but newest read the whole index.

## Decision

- A source may set `prune = true`. After a completed server import its gone documents are removed,
  unless more than a tenth of the source and more than 50 documents look gone: a folder or drive that
  is missing looks exactly like that. It is off by default.
- The crawler is not covered: it has no way yet to say that a page has left a site.
- The index has one more expression index for each of oldest, largest, smallest and title order.

## Consequences

- A large real deletion needs `dksearch import --prune NAME`.
- Each stored document updates four more indexes; the cost to imports has not been measured.
- A search for only very common words in one of these orders still has no index and may time out.
