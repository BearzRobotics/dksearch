# 0144: Review and a library check before a table of authorities

Date: 2026-12-30. Status: accepted. Changes 0141, which made the Word file at once.

## Context

A wrong or missed entry could be put right for a PDF draft but not for a Word draft, and nothing
said whether a cited authority was one the person has.

## Decision

- A Word draft is shown row by row, then made. It is held between the two, one file for each account
  (mode 0600), and removed when the file is made; a new draft replaces it.
- Each authority that is a citation is looked up in the person's own library only. Peers are not
  asked: what a draft cites is not sent elsewhere.
- Three answers: found, not found, not checked. Nothing is said about whether it is good law.
- The lookup is bounded (200 entries, 20 seconds).

## Consequences

- A draft stays on the server until made or replaced.
- Making the table again from the returned file starts from what is found, not from the corrections.
