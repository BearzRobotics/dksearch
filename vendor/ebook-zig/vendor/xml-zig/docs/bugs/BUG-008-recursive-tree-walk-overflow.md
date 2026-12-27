# BUG-008: Tree traversal recurses, so a raised max_depth can segfault

- **Severity:** Low
- **Status:** Fixed in 0.2.0 (0296ad2)
- **Location:** `src/dom.zig:86-92` (`appendText`), `:266-277` (`writeElement`)

## Problem

Parsing is iterative, but `appendText`/`textContent` and `Document.write` recurse once per level. `max_depth` is a public `u32` with no documented safe ceiling. The default of 256 is safe.

## Evidence

With `max_depth = 1_000_000` and 1,000,000 nested elements, parsing succeeds and `textContent` segfaults (stack overflow in `appendText`). `writeElement` has the same shape and was not run separately.

## Suggested fix

Walk with an explicit stack, or document and enforce a ceiling.

## Effect of the fix on existing behaviour

None with an explicit stack.
