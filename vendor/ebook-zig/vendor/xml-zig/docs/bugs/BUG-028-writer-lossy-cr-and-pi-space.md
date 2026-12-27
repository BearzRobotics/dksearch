# BUG-028: CR and leading processing instruction whitespace do not survive a round trip

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (4c09b4c)
- **Location:** `src/writer.zig:80-93`, `:187-206`

## Problem

A raw CR written in CDATA, comments or processing instructions is normalized to LF when read. Leading whitespace in processing instruction data is read as the separator. These contexts cannot be escaped, but the writer accepts the values and silently changes their meaning, which breaks XML-9. Parsed trees cannot contain these values, so `write(parse(x))` is unaffected.

## Evidence

| written | read back |
|---|---|
| cdata `c\rd` | `c\nd` |
| comment `e\rf` | `e\nf` |
| processing instruction data `"  g\rh"` | `"g\nh"` |

## Suggested fix

Return `InvalidContent`. For CDATA only, an alternative is to split the section and write `&#13;`, but that changes the node structure.

## Effect of the fix on existing behaviour

Values that are silently altered today would become errors.
