# 0104: Marking from accounts and chat, and picking passages by title

Status: accepted, 2026-12-27.

## Context

Only the owner could mark results, so nobody else could say which answers were good. A set of basic questions showed
the chat was often handed a side page, a list or a translation ahead of the page named for the subject.

## Decision

- **Marking** is ticked per account, off by default. A ticked account marks results, sources and whole chat answers.
  A mark saves at once and a later one wins. Answer marks are kept apart, in `answer-feedback.jsonl`.
- **Marks do not change ranking.** They are for measuring it with `dksearch eval`.
- **Passage picking** for chat also searches titles for the question's main words, leaves out list pages and translated
  copies, and favours titles made of the question's words.
- A signed-in request to `/settings` or `/feedback` may be larger than the public listener's usual limit, which had
  refused a long profile.

## Consequences

- Marks do not record who made them and have no review page, so only trusted accounts should be ticked.
- On 38 basic questions the expected source came first 24 times instead of 18; it was among the six passages 29 times
  both before and after. The expected titles were guesses, so the figures are a rough gauge.
