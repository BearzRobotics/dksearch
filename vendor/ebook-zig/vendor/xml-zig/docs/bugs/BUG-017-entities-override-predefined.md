# BUG-017: Caller entities silently override lt, gt, amp, quot and apos

- **Severity:** Low
- **Status:** Fixed in 0.2.0 (795ada6)
- **Location:** `src/reader.zig:552-556`

## Problem

The caller table is searched before the predefined five. The option is documented as "Entities beyond the five predefined ones". A table generated from an HTML entity list, or a mistake in it, can change the meaning of `&lt;` in every document.

## Evidence

With `lt` and `amp` supplied, `<a>&lt;&amp;</a>` parses to `OVERRIDDENX`.

## Suggested fix

Match the predefined names first.

## Effect of the fix on existing behaviour

Changes behaviour only for callers who rely on overriding, which is undocumented.
