# 0124: Writing a draft in the document server

Date: 2026-12-28

Status: proposed, not built

## Context

Projects start documents from templates (0121). The owner wants to write them in the document server, with the
project's sources at hand. Today the document server only views (0113).

## Proposal

- A project keeps `.docx` drafts; a template can be saved straight into one.
- **Write** opens OnlyOffice in edit mode. It needs a JWT secret; without one, editing is not offered.
- The document server sends the saved file back to an address on the public listener. It is accepted only with the
  server's signature and a short-lived token naming the account, project and file; the file is fetched only from the
  configured document server's address; size and kind are checked.
- Each save is kept beside the draft it came from, so that nothing is lost.
- Collabora (saving over WOPI) later.

## Consequences

The first way into a project that is not a signed-in browser. It also needs the document server to be allowed to
reach dksearch at a private address.
