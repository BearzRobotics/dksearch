# BUG-021: Error line and column point past the fault, sometimes onto another line

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (b20c8cd)
- **Location:** `src/reader.zig:211-214`; end-of-token checks at `:575`, `:590`, `:608`, `:706`, `:726`

## Problem

`fail` reports the position of the **next** byte, so errors found on a consumed byte are at least one column late. Errors validated at the end of a token (characters, UTF-8, names) point to the end of the token, which can be many lines below the fault. XML-2 requires a 1-based line and column.

## Evidence

| input | fault at | reported |
|---|---|---|
| `<a>\x01\n\n\n</a>` | 1:4 | **4:1** |
| `<a b$='1'/>` | 1:5 | 1:6 |
| `<a b='<'/>` | 1:7 | 1:8 |

## Suggested fix

Keep the position of the last consumed byte, and validate characters as they are read or record where each token starts. Add column assertions (TEST-005).

## Effect of the fix on existing behaviour

Only diagnostic values change.
