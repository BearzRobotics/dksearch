# 0128: Writing with Collabora, and presentations

Date: 2026-12-28

## Context

Drafts were Word files written with OnlyOffice only (0124, 0126). The owner also wants Collabora, and help with
presentations.

## Decision

- Collabora writes over WOPI at `/wopi/drafts/ID`: the file's details, the file, and a POST of the file to keep. The
  access token is the same kind as OnlyOffice's callback token. No locks. Bodies up to 32 MiB, only when Collabora
  is configured.
- Collabora signs nothing, so tokens are made from a random key kept in `data_dir/draft.key`.
- The writing page is dksearch's own: the library panel, Collabora in a frame, and a script (allowed by its hash)
  that passes what the panel is asked to insert to the editor as Collabora's `Action_Paste`; a footnote is
  `.uno:InsertFootnote` and then a paste.
- Earlier versions are kept at least ten minutes apart, since Collabora saves by itself.
- `.docx`, `.xlsx` and `.pptx` files are written, in either server.
- A presentation template is a `.pptx` dksearch writes itself: title, question, a slide a source, objection, sources.

## Consequences

Tried with Collabora and OnlyOffice 10.0 on one machine, in a headless browser: a citation inserted and saved in a
document, a spreadsheet and a presentation in each, and a footnote in a document in each. A footnote relies on a
short wait after asking for it. Collabora must be told to allow dksearch's address to frame it.
