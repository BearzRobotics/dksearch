# 0105: Preferred sources, where a passage came from, and tags in chat

Status: accepted, 2026-12-27.

## Context

The owner named the Bibles and catechisms chat should draw from first. Every source was spoken of as "your
documents", ZIM files and crawled pages too. The model could not use the tag filter that search has. Dashed lines
under unsupported sentences marked up the model's own words.

## Decision

- **A source can be ticked as preferred.** Chat searches it by itself too and puts up to half its passages from
  preferred sources first, only those scoring at least half as well as the best one. A share of the best score, not a
  list of subjects, keeps a Bible out of a question about software. The source's `boost` does not serve: chat ranks
  passages anew. An editor's prefaces and notes (`role:secondary`) are not put first.
- **Badges** say where a passage came from: My documents, ZIM, Web or Other, by the source's kind.
- **The model may narrow a question to a tag** from the index's most used ones, only when the question asks for that
  kind of document. An empty result is searched again without it, and the answer says the question was narrowed.
- In the sources view only what cites a source is coloured; nothing is underlined.

## Consequences

- One more short call to the model for each chat question when the index holds tags.
- ZIM files have no tags in the index, so a narrowed question does not search them.
- Old saved chats have no origin and show no badge for it.
- The half-of-the-best rule is a first setting, not a measured one.
