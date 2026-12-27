# BUG-029: Indenting changes the text of mixed and empty elements

- **Severity:** High
- **Status:** Fixed in 0.2.0 (83df26a)
- **Location:** `src/writer.zig:95-99`, `:135`, `:228`; `src/dom.zig:245-254`

## Problem

The writer decides whether to indent when a child **starts**, before it knows whether text will follow. If an element child or comment comes before the first text, whitespace has already been inserted into mixed content. `endExpanded` also adds a newline inside a truly empty element, because `only_elements` is still true.

This contradicts `writer.zig:23-25` ("text content is never altered") and `docs/api.md`. `Document.write` with `indent` is also affected, and re-indenting already indented input adds more whitespace text.

## Evidence

* `start a; start b; end; text "x"` writes `<a>\n  <b/>x</a>`.
* `Document.write(indent=2)` on `<p><b>a</b> and <i>b</i></p>`: textContent changes from `a and b` to `\n  a and b`.
* On `<r><b></b></r>`: textContent changes from empty to `\n  \n  \n`.

## Suggested fix

In `end`, only add a newline if the element had a child. For `Document.write`, work out per element, before writing, whether it has any text or CDATA child. The streaming writer cannot know about later text, so it needs a way to declare mixed content on `start`, or the documented guarantee must be narrowed.

## Effect of the fix on existing behaviour

Indented output changes for mixed content. The element-only test expectations should stay the same.
