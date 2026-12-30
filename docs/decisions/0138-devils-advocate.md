# 0138: A devil's advocate chat mode

Date: 2026-12-30

## Context

The owner writes from research and wants the strongest case against a position met before others raise it, even when
the position is right.

## Decision

- A fifth mode, **Devil's advocate**. It names the position it argues against, sets out the objections as their best
  defenders would, and ends with what the writer must answer.
- The model is also asked for the words the other side would write, and passages found with them are read first, so the
  search is not only for what supports the position.
- It may speak from the model's own knowledge; a sentence that names no source is marked, as in general chat.
- Ticked per account, off until then, and not offered to visitors: like general chat it answers without sources.

## Consequences

One more model request and search per question. It argues a side on purpose: its answer is not a finding about who is
right.
