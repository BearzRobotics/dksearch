# TEST-001: An attribute size limit assertion accepts any error

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (dbe1198)
- **Location:** `src/tests.zig:177`

## Problem

`expectError(error.LimitExceeded, drain(...) catch error.LimitExceeded)` turns **every** failure from `drain` into `LimitExceeded` before checking it.

## Evidence

Replacing the input with the unrelated broken document `<a x=oops/>` leaves the suite **passing**.

## Suggested fix

Remove the `catch`.

## Effect of the fix on existing behaviour

Test only.
