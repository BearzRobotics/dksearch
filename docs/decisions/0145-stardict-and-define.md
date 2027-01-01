# 0145: StarDict dictionaries and `define:`

Date: 2026-12-30. Status: accepted. Where `define: word` leads was changed by 0153.

## Context

Dictionaries were documents found by full-text search, which finds mentions as readily as entries.
The person's best dictionaries are in StarDict form, which dksearch could not read.

## Decision

- StarDict files are read where they are: the index is searched for the headword and, for `.dict.dz`,
  only the chunks holding the entry are unpacked. Nothing is imported or cached.
- Of an entry's markup only bold, italic, lines and indentation are kept; all else is escaped or
  dropped. Offsets and sizes from the files are bounded and checked.
- `define: word` in the search box goes to the dictionary page, where one dictionary is shown and the
  others that have the word are offered.

## Consequences

- A headword must be typed as the dictionary has it (case apart); no inflected forms or synonyms.
- Each lookup reads the indexes again.
- Account source limits do not apply to these files.
