# 0092: Translating pages and documents

Status: accepted (2026-12-26)

## Decision

Two separate things, both off by default. `[search] translate_url` puts a link on web results to a translation service
of the operator's choosing; the service learns an address only when someone clicks, and no link is made for files,
private addresses or hidden services. `[answers] translate` translates a stored document with the local answer model,
a part at a time, sharing the answers' rate limit; nothing leaves the machine and nothing is stored.

## Limits

The local model's translation is unchecked, and the models differ greatly in Latin and other old languages.
