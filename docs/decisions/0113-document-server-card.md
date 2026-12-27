# 0113: The document server is connected from the administration interface, not run by it

Status: accepted

## Context

Opening office files needs a document server, and until now only the configuration file could say where it is.

## Decision

- A card on the Settings page edits `[docserver]`. A secret typed there goes to `data_dir/docserver-secret`, readable only by the server's user, and is never shown.
- A test button checks that dksearch reaches the server, that the server accepts the secret, and that it can fetch a test file (`/wopi/files/probe/contents`, only with a token made for it).
- The administration interface does not run or manage Docker: that needs the powers of root. The manual says how to do it.

## Consequences

The test uses what the running server has, so a saved change is tested after a restart. For Collabora only reachability is tested.
