# BUG-032: keep_comments = false also drops the DOCTYPE

- **Severity:** Low
- **Status:** Fixed in 0.2.0 (e07df87)
- **Location:** `src/dom.zig:183`

## Problem

The option is documented as covering comments and processing instructions (`dom.zig:122-124`, `docs/api.md`, XML-11). It also discards the DOCTYPE, so `write` silently loses it.

## Evidence

`<!DOCTYPE a><a/>` with `keep_comments = false` gives `prolog.len == 0`.

## Suggested fix

Always keep the DOCTYPE, or document that it is dropped.

## Effect of the fix on existing behaviour

Keeping it changes output for users of `keep_comments = false`.
