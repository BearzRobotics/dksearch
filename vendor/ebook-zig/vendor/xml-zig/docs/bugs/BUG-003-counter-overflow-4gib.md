# BUG-003: A line longer than 4 GiB panics the parser (u32 column overflow)

- **Severity:** High
- **Status:** Fixed in 0.2.0 (7295958)
- **Location:** `src/reader.zig:150`, `:293-295` (`line`, `col`); also `:526`, `:530` (`digits`)

## Problem

`col` and `line` are `u32` and are incremented unchecked. Whitespace outside the root has no size limit, and a long minified document is a single line made of many small tokens. `max_token_bytes` does not help, and `max_input_bytes` is unlimited by default. The README and decision 0001 promise streaming of arbitrarily large (30 GB) documents.

The `digits` counter of a character reference is also a `u32`. Leading zeros never reach the `0x10FFFF` check or `max_token_bytes`, so a reference can be arbitrarily long. In practice `col` overflows first, but `digits` needs the same fix.

## Evidence

A constant-memory generator reader fed the parser, built ReleaseSafe, with `max_token_bytes = 1024`:

* `<a/>` plus 2^32 spaces: `panic: integer overflow` at `reader.zig:296`, reached through `skipSpace`.
* `<a>&#` plus 2^32 zeros plus `65;</a>`: the same panic, reached through `readReference`.

Each took about 25 s. In ReleaseFast this overflow is undefined behaviour.

## Suggested fix

Use `u64`, or saturating addition, for `line` and `col` (this changes the public `Diagnostic` field types, or needs a clamp). Give character references a length bound, or replace `digits` with a `bool`.

## Effect of the fix on existing behaviour

Widening `Diagnostic.line`/`column` is a source-visible type change. Saturating at the `u32` maximum is not.
