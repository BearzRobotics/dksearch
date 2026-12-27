# BUG-014: A document declared US-ASCII may contain non-ASCII bytes

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (b3ed94a)
- **Location:** `src/reader.zig:453-454`

## Problem

A US-ASCII declaration is treated exactly like UTF-8.

## Evidence

`<?xml version='1.0' encoding='US-ASCII'?><a>é</a>` (bytes C3 A9) is accepted. `xmllint` reports invalid bytes for the declared encoding.

## Suggested fix

Remember that US-ASCII was declared, and reject any later byte of 0x80 or above.

## Effect of the fix on existing behaviour

Mislabelled files that load today would be rejected. Character references such as `&#233;` stay legal.
