# TEST-005: "positions are reported" never checks a column

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (b20c8cd)
- **Location:** `src/tests.zig:186-201`

## Problem

Only `line` and a non-empty message are asserted. No test in the project checks `column`, so BUG-021 goes unnoticed.

## Evidence

Removing the column increment completely leaves the suite **passing**.

## Suggested fix

Table-driven cases asserting the exact line and column, written from the intended behaviour, not from current output.

## Effect of the fix on existing behaviour

Test only.
