# BUG-027: The writer allows malformed prologs

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (149751c)
- **Location:** `src/writer.zig:65-77`, `:103-114`

## Problem

`declarationWith` only checks that no root has started, and `doctype` has the same check. `lineBreak` is allowed before the declaration. Version `1.1` is accepted, although the library cannot read it.

## Evidence

Each of these is written without error and fails to re-parse:

* two declarations
* a declaration after a comment
* `lineBreak` and then a declaration
* two DOCTYPEs
* `declarationWith("1.1", ...)` (`UnsupportedVersion`)

## Suggested fix

Track "anything written" and "DOCTYPE written", and reject 1.1.

## Effect of the fix on existing behaviour

Only invalid sequences become errors.
