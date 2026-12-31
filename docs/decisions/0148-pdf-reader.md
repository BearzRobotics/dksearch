# 0148: A PDF reader for projects

Date: 2026-12-30. Status: accepted. Extends 0147.

## Context

Research in a project is mostly reading PDFs. The browser's own viewer cannot be told to keep a
highlight with a project or to send a passage to a note.

## Decision

- Pages are drawn by `pdftoppm` and their words placed by `pdftotext -bbox`, both already used here.
  The page script lays the words over the picture so they can be selected. No PDF library is bundled
  (the usual one in the browser is Apache-2.0, which GPL-2.0-only does not take).
- A highlight is a page and rectangles in ten-thousandths of it, with its words, colour and note, kept
  in the project. The PDF is never written.
- A captured picture is not stored: the note links to that part of the page, drawn when shown.
- Drawing is bounded: four at once, 30 seconds and 32 MiB each.

## Consequences

- Highlights are not inside the PDF, so other programs do not show them.
- Removing the file from the project leaves notes' pictures of it broken; quotations remain.
- A library document is read by reference: the project keeps its id and the highlights. Every request
  for its pages checks that the caller may see that document. If it leaves the library, the
  highlights and notes remain but its pages cannot be shown.
