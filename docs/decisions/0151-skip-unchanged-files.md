# 0151: Files that have not changed are not read again

Date: 2026-12-31. Status: accepted.

## Context

A re-import read every file, converted it and ran `pdfinfo` on its original, only for the pipeline to
find the result unchanged. Daily imports of large libraries took many minutes.

## Decision

- `state.db` keeps, for each file, a stamp (size, modification time, the source's settings, and the
  original PDF's size and time) and the ids of the documents it made, written in the same transaction.
- A file is left alone when the stamp matches and every one of those documents is still recorded, so
  removing or pruning documents needs no extra step.
- `import --reread` ignores the stamps. A change to how files are turned into documents raises the
  version in the connector, which changes every stamp.

## Consequences

- A file rewritten with the same size and modification time is missed until `--reread`.
- The first import after this change reads everything once.
- A deleted `index.db` is restored with `rebuild`, not by importing again.
