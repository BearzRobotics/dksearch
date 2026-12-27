# BUG-002: Calling next() again after an error can panic

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (220477d)
- **Location:** `src/reader.zig:791-815`, `:850-851`

## Problem

`readStartTag` pushes onto `names` and `name_lens` (791-792) before the checks that can fail (803-808, 822, 829-835). `ns_marks` is only pushed at 815. An error in between leaves the stacks with different lengths. The reader does not mark itself as failed, so a later `next()` carries on from corrupt state and eventually does `ns_marks.pop().?` on an empty list.

The panic is a safety-checked failure in Debug and ReleaseSafe, and undefined behaviour in ReleaseFast. The API does not say that a reader is unusable after an error. `depth()` also counts the rejected element. An `OutOfMemory` between the pushes leaves the same mismatch.

## Evidence

Input `<a xmlns:p=''><b></b></a>`, calling `next()` repeatedly:

    next #0: error.InvalidSyntax
    next #1: start_element
    next #2: end_element
    thread panic: attempt to use null value   (reader.zig:851, endCurrent)

## Suggested fix

Make errors sticky: add a failed state that returns the first error again. Document it.

## Effect of the fix on existing behaviour

Only affects callers that continue after an error, which currently yields wrong events.
