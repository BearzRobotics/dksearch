# 0087: Following citations

Status: accepted

## Context

Law cites law. A reader of a section or a case wants to open what it cites.

## Decision

When a Markdown document is shown, statute and case citations in its text become links to `/cite`, which searches for
the citation within what the visitor may see and goes to the document whose title is that citation, else to the search
results. Nothing is stored; it works without JavaScript.

## Consequences

Of relative references only "section N of this title" (U.S. Code) and "section N.N" (Michigan) are recognised. A
parallel case citation that is not in the title goes to the search results.
