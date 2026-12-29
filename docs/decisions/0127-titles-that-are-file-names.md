# 0127: Titles that are file names are tidied as they are shown

Date: 2026-12-28

## Context

Converted books are titled by their file names: underscores for spaces and colons, empty square brackets, `.pdf` in
the title. They show in results, citations, charts and spreadsheets. The pictures taken out of a book carry its title,
and a citation could be taken to one of them.

## Decision

- A title that equals its file's name is tidied when it is read from the index. Nothing stored changes, so no import
  or rebuild is needed. Other titles, from a page, a ZIM file or the document's own details, are left alone.
- Labels in square brackets stay in results, since a person put them there. A citation and a new project source drop
  them, and a picture's number.
- Looking up a citation, and quoting from works, leave out pictures (`-tag:image`).

## Consequences

Words are still searched as stored. A name in small letters stays so: capitals would be a guess. A source already in
a project keeps the title it was saved with.
