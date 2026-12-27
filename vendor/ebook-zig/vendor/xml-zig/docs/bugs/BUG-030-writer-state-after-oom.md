# BUG-030: An allocation failure in start() corrupts the writer and can panic

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (607dbe5)
- **Location:** `src/writer.zig:136-140`, `:219-222`

## Problem

`<name` is written before three separate appends. If one fails, the output holds an unterminated tag and `names`, `lens` and `only_elements` disagree. A later `end` or `finish` can unwrap `only_elements.pop().?` on an empty list. `endWith` also pops state before writing, so a write error leaves state half-updated (from the code, not run).

## Evidence

`FailingAllocator` with `fail_index = 2`: `start` returns `OutOfMemory` with `lens = 1` and `only_elements = 0`. `finish()` then panics with "attempt to use null value" at `writer.zig:220`.

## Suggested fix

Reserve capacity in all three lists before writing anything, then append with the capacity assumed.

## Effect of the fix on existing behaviour

None.
