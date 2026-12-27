# BUG-031: The declarationWith doc comment contradicts the code

- **Severity:** Low
- **Status:** Fixed in 0.2.0 (0852d45)
- **Location:** `src/writer.zig:63-64` and `:72-74`

## Problem

The doc comment says a non-UTF-8 `encoding` "is refused". The code silently replaces it with `UTF-8`, as the inner comment says.

## Evidence

`declarationWith("1.0", "ISO-8859-1", null)` succeeds and writes `encoding="UTF-8"`.

## Suggested fix

Correct the doc comment. `Document.write` relies on the replacement.

## Effect of the fix on existing behaviour

Fix the comment, not the behaviour.
