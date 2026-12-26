# 0084: Answers on a conversation screen

Status: accepted; extended by 0093 (saved chats, answers shown as they are written)

## Context

An answer shown above the search results did not read as a conversation, only the newest answer could be checked
against its sources, and the tinting of statements was distracting while simply reading.

## Decision

`/chat` shows every exchange in turn, with a box for the next question. Asking for an answer on the search page opens
it. It is a plain GET form and works without JavaScript. Each exchange keeps its own sources in memory (the existing
limits: six exchanges, 64 conversations). Tints and highlights appear only while that exchange's source panel is open
(CSS `:has`/`:target`). Warnings about dissents, head matter and courts show always.

## Consequences

The result list is no longer shown beside an answer. A reload repeats nothing: the last exchange is recognised. The
address carries the question typed, as a search address does.
