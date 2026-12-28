# 0114: A citation is taken to the document it names, or said to be missing

Status: accepted

## Context

The owner reads a citation and wants to go to the source. A search for `John 3:16` or `Canon 916` returned documents that mention it, with nothing to say that the source itself was further down or not held at all.

## Decision

- A search that is only a citation is resolved to documents, by title and by the numbering in their text, with no model.
- A document that merely mentions the citation is never offered as it. When none can be identified, the page says so.
- Bible chapters have no headings in the converted text: a chapter begins where verse numbers start again at 1.
- Catechism paragraphs are followed in order within each of the five parts; footnotes are told apart by their spacing.
- The place is opened in the stored text (`/doc/ID?at=N`), and in the original PDF by counting its page breaks.

## Consequences

The rules follow the layout of particular editions (King James, the English Catechism, the Summa as published by Project Gutenberg); another edition needs its own. The two-column Douay-Rheims is not read by verse. Statutes and cases are found only where this server indexes them: a peer's are not looked for.
