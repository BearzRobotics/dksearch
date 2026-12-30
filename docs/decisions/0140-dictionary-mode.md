# 0140: A Dictionary mode in the chat

Date: 2026-12-30. Status: accepted.

## Context

The library holds many dictionaries. A written answer paraphrases them, and a paraphrased definition
is not one to rely on or cite.

## Decision

- `[search] dictionaries` is a search filter (`tag:dictionary`, `source:NAME`) that picks them. Empty:
  the mode is not offered. A filter, so that dictionaries inside larger sources need no source of
  their own and are not indexed twice.
- The chat mode *Dictionary* quotes entries word for word and asks no model. It is open to anyone who
  may use the chat, within the sources they may see.
- A passage with a line headed by the word comes first; hyphens, accent marks and case in printed
  headwords are ignored. Without one, passages that mention the word are shown and said to be that.

## Consequences

- Nothing can be invented, and saved chats and research projects work with it as with any answer.
- Only the passages the search returns are looked at, so a headword deep in a long dictionary can be
  missed. Scanned dictionaries show their scanning errors.
