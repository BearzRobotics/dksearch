# 0117: A table of authorities from a PDF, by styles in TOML

Date: 2026-12-27

## Context

The owner wants research projects to lead into writing. Making a table of authorities is slow by hand and poorly
served outside Microsoft Office. They asked for Michigan and Indigo Book forms and formats of their own.

## Decision

- The draft is given as a **PDF**. A `.docx` or `.odt` has no fixed pages; a PDF of the brief as filed does. The
  draft is read with `pdftotext` and removed.
- Citations are found **by their form**, not by a model, with a reporter list and code names in `src/toa.zig`. An
  authority is listed as the draft writes it.
- The person **reviews** the table as lines of text before the Word file is made, with a link from each entry into
  the library.
- A **style** is a TOML file: heading, sections, `passim`, ranges, and authorities of one's own. The built-in styles
  are written the same way, so they are the examples.
- The Word file is written by dksearch; no office program is run.

## Consequences

- No new program or library. Nothing is stored but a person's styles.
- Forms not in the lists are missed until added. Secondary sources need naming in a style.
- `.docx` input, and inserting the table into the draft or through the document server, are left for later.

## Checked

The Michigan *Contempt of Court Benchbook* prints its own table: all 184 of its case citations that its text cites
were found. This checks finding, not page numbers or how every name reads.
