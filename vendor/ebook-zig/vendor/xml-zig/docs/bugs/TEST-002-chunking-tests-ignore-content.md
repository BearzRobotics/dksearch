# TEST-002: The short-read tests never compare parsed content

- **Severity:** High
- **Status:** Fixed in 0.2.0 (f3da258)
- **Location:** `src/tests.zig:264-306`, `:415-425`

## Problem

* "the result does not depend on how the input arrives" compares only event **tag names**, not names, attributes, text or URIs.
* "the one-byte-at-a-time reader gives the same result for every encoding" compares **nothing**. It only checks that no error occurs, and covers only UTF-16LE and Latin-1.
* "a reader with a tiny buffer still works" also only drains.

XML-6 cites these tests.

## Evidence

The parser was changed to turn every `o` in text into `O` when the source buffer is 16 bytes or smaller. Run with `--test-filter`, **all three tests passed**.

## Suggested fix

Serialize full events, as `collect` in `reader.zig:895` does and including URIs, and compare them with the result from a fixed reader, for each encoding and byte order.

## Effect of the fix on existing behaviour

Test only.
