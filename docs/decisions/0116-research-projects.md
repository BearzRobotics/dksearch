# 0116: Research projects keep cited passages and notes

Status: accepted

## Context

The owner wants to save the sources that matter while researching, group them, and later draw how they relate (`docs/design/research-projects.md`).

## Decision

- A project belongs to one account. It is one JSON file, readable by the server's user only, and is downloaded as Markdown.
- It keeps the citation, the passage, the note and a link, not the whole document. Whole copies are for documents marked up, which is not built.
- Groups nest. Removing a group keeps what was in it.
- A source can be added by citation alone, so that one held elsewhere, or only on paper, has its place.
- Nothing is removed automatically.

## Consequences

Saving from a chat answer, shared projects, annotated copies, relations and charts are still to be built. A passage is chosen by editing text, not by selecting it on the page. A link to a peer's document is kept as the peer's address.
