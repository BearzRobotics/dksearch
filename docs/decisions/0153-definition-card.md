# 0153: A definition card above the results

Date: 2027-01-01. Status: accepted.

## Context

`define: word` left the search for the dictionary page. The owner wants what other search engines do:
the definition first, the results under it, and every dictionary within reach.

## Decision

- `define word` and `define: word` show a card, marked as a dictionary's words, above an ordinary
  search for the word. The card lists every dictionary that has it.
- Without the colon at most three words may follow, and the card is shown only when a dictionary has
  them, so that other searches beginning with "define" stay as they were.
- The entry is quoted word for word. Nothing is composed by a model.
- The *Dictionary* button still leads to the dictionary page.

## Consequences

- Such a search costs a dictionary lookup as well; when no StarDict dictionary has the word the
  library's dictionaries are searched, which takes longer.
- The card does not arrange an entry into meanings, examples and synonyms; it is as the dictionary has it.
