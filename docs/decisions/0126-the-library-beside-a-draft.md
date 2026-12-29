# 0126: The library beside a draft

Date: 2026-12-28

## Context

Writing is where research is used. The free edition of OnlyOffice lets nothing outside the editor put words into the
open document; a plugin inside it can.

## Decision

- dksearch serves a small OnlyOffice plugin at `/draft-library/TOKEN/`, and the editor page adds it to that session.
  Nothing is installed in the document server.
- The token names account, project and file for a day, and is signed with its own key: the token the document server
  is sent for saving searches nothing, and this one saves nothing.
- It reads only: the project's sources, and search, citations and Scripture as `/quote` gives them, within the
  account's sources and safe search.
- It inserts plain text: a citation, a footnote, or a quotation with its citation.
- Its content security policy allows `eval`, which the document server's plugin script needs. The panel's own script
  puts library words on the page only as text.

## Consequences

Whoever holds an editor page, the document server's scripts included, can search that account's library until the
token runs out. Collabora has no panel. Tried with OnlyOffice 10.0: cite, footnote and quote arrived in the saved file.
