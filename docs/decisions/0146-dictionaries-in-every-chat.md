# 0146: Dictionaries in every chat, and no Dictionary mode

Date: 2026-12-30. Status: accepted. Replaces the mode of 0140.

## Context

The dictionaries could be asked only by choosing a mode that did nothing else.

## Decision

- A question put as one of meaning is given dictionary entries as sources, in every mode: StarDict
  entries and those of the library's dictionaries, each named for its dictionary.
- Only such questions: entries for ordinary words would crowd out the passages a question needs.
- The Dictionary mode is removed. Chats saved in it are still shown; quoting without a model is the
  dictionary page's (0145).

## Consequences

- A question that asks for a meaning in other words gets no entry.
- Entries are cut to 1500 bytes for the model.
- Citing is the model's act, as with any source.
