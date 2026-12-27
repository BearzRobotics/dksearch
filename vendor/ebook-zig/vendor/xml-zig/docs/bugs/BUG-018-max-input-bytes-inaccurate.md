# BUG-018: max_input_bytes does not count input bytes

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (a3f810f)
- **Location:** `src/reader.zig:279-290`, `:347-380`, `:241-258`

## Problem

The documentation says "Total input accepted, in bytes". `consumed` counts decoded UTF-8 bytes in `takeByte`. BOM bytes are not counted. The LF of a CRLF pair skips the limit check. UTF-16 input uses about twice the counted amount for ASCII text. Latin-1 high bytes count twice.

## Evidence

All accepted:

* UTF-16 `<a>12345</a>` (26 input bytes) with limit 12
* BOM + `<a/>` (7 bytes) with limit 4
* `<a/>\r\n` (6 bytes) with limit 5

## Suggested fix

Count in `tossRaw`, where source bytes are consumed, and check the limit there.

## Effect of the fix on existing behaviour

UTF-16 documents near the limit would newly be rejected, which matches the documentation.
