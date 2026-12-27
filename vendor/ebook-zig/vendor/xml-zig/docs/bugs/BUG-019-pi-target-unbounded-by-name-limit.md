# BUG-019: Processing instruction targets ignore max_name_bytes

- **Severity:** Low
- **Status:** Fixed in 0.2.0 (05e0329)
- **Location:** `src/reader.zig:614-618`

## Problem

The target is a Name, but it is collected with `append`, so only `max_token_bytes` (16 MiB) applies. XML-4 promises a bounded name length.

## Evidence

A 5000-byte target with `max_name_bytes = 16` is accepted.

## Suggested fix

Check the target length against `max_name_bytes`.

## Effect of the fix on existing behaviour

Only affects over-long targets.
