# 0152: Page references into a numbered set of books are linked when shown

Date: 2027-01-01. Status: accepted.

## Context

An index to a set of books cites passages as volume, author and page. With the volumes on the server, a
reader should get from the reference to the page.

## Decision

- `pagerefs.json` in the data directory, made by whoever prepares the set, names the sources that hold
  references, each volume's document and how its printed pages map to PDF pages, and where documents that
  are parts of a volume begin. Without the file nothing changes.
- Links are added to the formatted view only, so the stored text that is searched and given to the model
  stays as it was read.
- A link opens the volume's PDF at the page (`/doc/ID/pdf#page=N`) and is subject to the same access check
  as any other page.

## Consequences

- A page no run places is left unlinked; a wrong map or a misread number opens the wrong page.
- The references are recognised by their shape ("7 Plato: ... 300b"), which suits this kind of set and is
  not a general citation parser.
