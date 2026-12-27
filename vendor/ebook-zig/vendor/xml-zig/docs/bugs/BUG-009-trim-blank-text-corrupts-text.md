# BUG-009: trim_blank_text deletes significant whitespace

- **Severity:** High
- **Status:** Fixed in 0.2.0 (4b9af3a)
- **Location:** `src/dom.zig:201-204`

## Problem

Blankness is tested per reader **event**, before adjacent runs are merged. When a dropped comment splits a run, a whitespace piece in the middle of real text is deleted and words are joined. This is clearly a bug.

Two related cases follow the option's literal wording but still lose data:

* `xml:space="preserve"` is ignored. This hits `<w:t xml:space="preserve"> </w:t>` in docx, the main use case in the spec, and `docs/api.md` shows `trim_blank_text = true` on a docx-shaped document.
* Whitespace written deliberately as `&#32;` is dropped.

## Evidence

* `<a>Hello<!--c--> <!--d-->world</a>`, with `trim_blank_text` and `keep_comments = false`: textContent is `Helloworld`.
* `<w:t>Hello</w:t><w:t xml:space='preserve'> </w:t><w:t>world</w:t>` (in a namespaced parent), with `trim_blank_text`: `Helloworld`.
* `<a>&#32;</a>`: 0 children.

## Suggested fix

Decide blankness on the whole merged run (fix together with BUG-004). Honour inherited `xml:space="preserve"`.

## Effect of the fix on existing behaviour

Honouring `xml:space` changes current output, so decide that explicitly. The split-run fix is a pure bug fix. `&#32;` needs the reader to report that a reference was used, so documenting it may be enough.

## Resolution note

Whitespace written as &#32; is still treated as whitespace; this is documented.
