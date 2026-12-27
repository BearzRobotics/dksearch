# BUG-025: The writer produces output its default reader refuses

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (72a639e)
- **Location:** `src/writer.zig:80-81`, `:130-154`

## Problem

Only the XML 1.0 Name rule is checked. Undeclared prefixes, multiple colons, `xmlns:p=""`, reserved-prefix misuse and colons in processing instruction targets are all written. The default reader (`namespaces = true`) rejects each of them, which breaks "produces output that parses back".

## Evidence

| written | reading it back |
|---|---|
| `<p:a/>` | UnboundPrefix |
| `<a:b:c/>` | InvalidName |
| `<a xmlns:p=""/>` | InvalidSyntax |
| `<a><?a:b?></a>` | InvalidName |

## Suggested fix

Add a writer `namespaces` option, with QName and binding checks. Prefix binding can only be checked when the start tag closes.

## Effect of the fix on existing behaviour

The writer is also the way to write output for `namespaces = false`, and to write prefixed fragments. Keep an opt-out. A strict default would change behaviour.
