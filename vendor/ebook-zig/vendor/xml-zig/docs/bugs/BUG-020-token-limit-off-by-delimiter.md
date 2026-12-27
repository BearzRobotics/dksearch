# BUG-020: Comment and CDATA limits include terminator bytes

- **Severity:** Low
- **Status:** Fixed in 0.2.0 (111d345)
- **Location:** `src/reader.zig:582-589`, `:598-607`

## Problem

The closing `]]` of CDATA and the first closing `-` of a comment are appended through the limited `append` before being trimmed off. The usable size is therefore smaller than for text, by 2 and 1 bytes.

## Evidence

With `max_token_bytes = 10`, 10 bytes of text are accepted, while a 10-byte comment and a 10-byte CDATA section give `LimitExceeded`.

## Suggested fix

Leave room for the delimiters, or check the length after trimming.

## Effect of the fix on existing behaviour

Slightly more input is accepted.
