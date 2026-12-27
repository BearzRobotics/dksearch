# BUG-013: The local part of a qualified name is not checked as an NCName

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (89246b7)
- **Location:** `src/reader.zig:731-736` (`validQName`)

## Problem

`validQName` only checks where the colon is. `isName` checks the whole string, in which digits, `-` and `.` are legal after the first character. The local part may therefore start with a character that cannot start a name.

## Evidence

Accepted: `<a:1b xmlns:a='u'/>`, `<a:-b xmlns:a='u'/>`, `<a xmlns:1='u'/>`. `xmllint` rejects `a:1b` and `xmlns:1` as bad QNames.

## Suggested fix

Require the first code point after the colon to satisfy `isNameStart`.

## Effect of the fix on existing behaviour

Only invalid input is newly rejected.
