# BUG-022: Diagnostic stays empty on ReadFailed and OutOfMemory

- **Severity:** Low
- **Status:** Fixed in 0.2.0 (08c68a2)
- **Location:** `src/reader.zig:220-223`, `:322`, `:372-375`, and the `try ...append` calls

## Problem

These paths return without calling `fail`. The caller's `Diagnostic` keeps `0:0` and an empty message, or whatever it held before. The docs say a failure "fills the `Diagnostic` you passed". `Document.parseReader` allocation errors behave the same.

## Evidence

A failing source gives `ReadFailed` with diag `0:0: `. A failing allocator gives `OutOfMemory` with diag `0:0: `.

## Suggested fix

Fill the position and a message in `next` for any error that did not set them.

## Effect of the fix on existing behaviour

None.
