# BUG-033: xml-parse exits 0 when its output cannot be written

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (7d06c0d)
- **Location:** `bench/xml_parse.zig:21`

## Problem

In `text` and `events` modes the final flush happens only in `defer ... flush() catch {}`. A full disk or a failed redirect truncates the output while reporting success.

## Evidence

`xml-parse text ok.xml > /dev/full` and the same with `events` both **exit 0**.

## Suggested fix

Flush with `try` on the success path, and exit non-zero on failure.

## Effect of the fix on existing behaviour

Only failure cases change.
