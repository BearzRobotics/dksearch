# BUG-023: With namespaces off, names are still split at the colon

- **Severity:** Low
- **Status:** Fixed in 0.2.0 (a1b3090)
- **Location:** `src/reader.zig:819`, `:826`, `:874`; `src/dom.zig:281-289`

## Problem

XML-3 says that with `namespaces = false` prefixes are treated as ordinary name characters. `prefix` and `local` are split anyway. `uri` is empty, so `attrNs("", "x")` and `childNs("", "x")` match any `anything:x`.

## Evidence

For `<r p:x='1'><p:b/></r>`: the child has `local = "b"` and `prefix = "p"`, and `attrNs("", "x")` returns `1`.

## Suggested fix

Set `local = qualified` and `prefix = ""` when namespaces are off (the DOM must carry the setting through `dupName`), or document the splitting.

## Effect of the fix on existing behaviour

Callers may rely on the split. Documenting it is the choice that keeps behaviour.
