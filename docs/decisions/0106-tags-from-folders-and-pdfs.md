# 0106: Tags from folders, and the PDF's own details for converted books

Status: accepted, 2026-12-27.

## Context

Chat can narrow by tag, but the books carried almost none. Markdown made from a PDF loses its author and keywords, and
the converter's own record of the original holds only its name, type and hash.

## Decision

- A files source may tag documents with their folders (`folder_tags`, off by default).
- With `pdf_dir`, an import reads the original PDF's author, keywords and subject. Its title is not taken: PDF titles
  are too often left over from the program that made the file.

## Consequences

- Each import runs `pdfinfo` once for every Markdown file with a PDF.
- Keywords are whatever the publisher or scanner wrote; long ones are dropped, short junk is not.
