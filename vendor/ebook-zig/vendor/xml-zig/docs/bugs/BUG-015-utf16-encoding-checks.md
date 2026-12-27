# BUG-015: Contradictory or missing UTF-16 declarations are accepted

- **Severity:** Low
- **Status:** Fixed in 0.2.0 (8d8ccc4)
- **Location:** `src/reader.zig:367-379`, `:450-451`

## Problem

* Any of `utf-16`, `utf-16le` and `utf-16be` is accepted whatever byte order was detected. XML-7 says a contradicting declaration is refused.
* UTF-16 with neither a BOM nor an encoding declaration is accepted. XML 1.0 section 4.3.3 makes that a fatal error. XML-1 ("with or without a byte order mark") and the test at `src/tests.zig:395` expect it to be accepted, so the spec and the standard disagree.

## Evidence

Big-endian bytes with a BOM declaring `encoding='UTF-16LE'` are accepted. BOM-less UTF-16 `<a/>` with no declaration is accepted.

## Suggested fix

Compare the declared byte order with the detected one. For BOM-less input, either require a declaration or record the leniency under "Known deviations".

## Effect of the fix on existing behaviour

Rejecting BOM-less input without a declaration removes behaviour that is currently supported and tested. Documenting it keeps the behaviour.

## Resolution note

The wrong byte order is now refused. Undeclared UTF-16 without a BOM is still accepted (XML-1) and listed in SPEC under known deviations.
