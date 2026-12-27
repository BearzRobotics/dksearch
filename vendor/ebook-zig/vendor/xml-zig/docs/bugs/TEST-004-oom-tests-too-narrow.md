# TEST-004: The allocation-failure test misses a real leak and can pass without ever succeeding

- **Severity:** High
- **Status:** Fixed in 0.2.0 (47388f4, e9a1b1b)
- **Location:** `src/dom.zig:389-401`

## Problem

* Its input has no prolog or epilog, so it misses BUG-001.
* If parsing never succeeds within 200 attempts, the loop ends with `fail_index == 200`, and `expect(fail_index > 3)` still passes.
* There is no allocation-failure test for `Reader`, `Writer` or `Document.write`, although XML-8 says "tested". This misses BUG-030.

## Evidence

All 36 tests pass while BUG-001 leaks and BUG-030 panics. The never-succeeds case follows from the loop condition.

## Suggested fix

Use `std.testing.checkAllAllocationFailures` for parse, write and the writer, with a prolog and epilog large enough to force new arena nodes.

## Effect of the fix on existing behaviour

Test only.
