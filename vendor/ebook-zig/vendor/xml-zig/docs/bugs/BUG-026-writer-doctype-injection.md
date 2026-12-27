# BUG-026: Writer.doctype writes its argument unchecked, allowing markup injection

- **Severity:** High
- **Status:** Fixed in 0.2.0 (bbee78b)
- **Location:** `src/writer.zig:101-108`

## Problem

Only the character class is checked. A `>` ends the declaration early, and whatever follows becomes real markup. The README and XML-9 say the writer escapes everything and rejects invalid content. If any part of the DOCTYPE string comes from external data, that data controls document structure.

## Evidence

`doctype("a><evil attr='1'/><!--")` followed by `start("a"); finish()` writes `<!DOCTYPE a><evil attr='1'/><!--><a/>` and returns no error.

## Suggested fix

Validate the argument with the same scanner the reader should use (BUG-010): a name first, balanced quotes, brackets and comments, and no top-level `>`.

## Effect of the fix on existing behaviour

Anything the reader can legitimately report must still be accepted, or `Document.write` round trips would break.
