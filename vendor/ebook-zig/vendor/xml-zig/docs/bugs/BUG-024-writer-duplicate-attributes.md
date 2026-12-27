# BUG-024: The writer emits duplicate attributes

- **Severity:** High
- **Status:** Fixed in 0.2.0 (be73e75)
- **Location:** `src/writer.zig:145-154`

## Problem

Attribute names are not tracked. The result is not well-formed, which breaks XML-9. Code that builds attributes from external keys will produce unreadable files without any error.

## Evidence

`start("a"); attribute("x","1"); attribute("x","2")` writes `<a x="1" x="2"/>`, and the library's own parser returns `DuplicateAttribute`.

## Suggested fix

Track the names in the open tag, and return an error for a repeat.

## Effect of the fix on existing behaviour

Only invalid output becomes an error.
