# 0124: Writing a draft in the document server

Date: 2026-12-28

Status: accepted

## Context

Projects start documents from templates (0121). The owner wants to write them in the document server, with the
project's sources at hand. Until now the document server only viewed (0113).

## Decision

- A project keeps `.docx` files; a template can be saved straight into one.
- **Write** opens OnlyOffice in edit mode. It needs a JWT secret; without one, editing is not offered.
- The document server fetches and returns the file at `/draft-server` on the public listener. A token signed with a
  key made from the JWT secret names the account, project and file for a day. A save is read only from a signed JWT,
  must carry the key of the editing session now open, and is fetched from the configured server's address with only
  the path and query taken from the message; redirects are not followed.
- Each save keeps the state before it, up to 10.
- That one path reads bodies up to 256 KiB without a cookie.
- Collabora (saving over WOPI) later. (Built: 0128.)

## Consequences

The first way into a project that is not a signed-in browser: whoever holds both a page's token and the document
server's secret can replace that draft. The token is in the editor page, so it does nothing without the signature.
The key comes from the secret so that saves still arrive after a restart. The document server must be allowed to reach
dksearch at a private address. A disabled account takes no more saves.

Tried with OnlyOffice 10.0 on one machine: typed in a headless browser, saved with Ctrl+S and by closing the page.
