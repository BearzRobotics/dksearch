# 0142: Notes in projects, and a dictionary page

Date: 2026-12-30. Status: accepted.

## Context

A project kept sources, files and groups of sources, but nowhere to write. The dictionaries could be
asked only as a mode of the chat.

## Decision

- Notes are Markdown, kept in the project's file, each optionally under another.
- They are rendered by the same safe renderer as other Markdown. The raw text is shown beside it and
  edited in an ordinary text box; no script is needed.
- Words that do not fit are refused, never cut.
- `/dictionary?q=` quotes entries without the answer model, from the search bar and from projects.

## Consequences

- There is no live preview; a note is formatted when saved.
- Two tabs editing one note: the last save wins.
- Chat does not read notes.
