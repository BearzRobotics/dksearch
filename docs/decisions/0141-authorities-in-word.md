# 0141: A Table of Authorities inside the Word file

Date: 2026-12-30. Status: accepted.

## Context

The table of 0117 is a separate file of ordinary text. A brief's writer works in the Word file and
needs the table there, and needs to make it again after changes.

## Decision

- A `.docx` given to `/authorities` comes back with `TA` marks at its citations and `TOA` fields whose
  results are already written, one field a section, its category the section's place in the style.
- Page numbers are read from a PDF: the person's own, or one the configured document server makes.
  Working out Word's page breaks ourselves is not attempted.
- The XML is edited as text; what is not added or replaced is unchanged.
- What was written before is recognised by its fields, not by bookmarks or content controls:
  LibreOffice moves those when it saves, and keeps the fields.
- A mark is replaced when it names an authority the draft cites, or one the finder knows that the
  draft no longer holds. Other marks stay.

## Consequences

- LibreOffice shows the table and keeps it when saving (checked with 26.2). Word and OnlyOffice were
  not tried. The document server conversion is tested only against a stand-in.
- There is no step to correct the entries before the Word file is made.
