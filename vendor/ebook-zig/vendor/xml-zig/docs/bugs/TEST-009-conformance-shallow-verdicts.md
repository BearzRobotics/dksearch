# TEST-009: The conformance runner checks only accept or reject

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (469a005)
- **Location:** `bench/conformance.zig:136-158`

## Problem

* For valid documents, the suite's canonical `OUTPUT` files are never compared, so wrong text, attribute values or names still count as pass.
* For not-well-formed documents, any error counts as pass, including an unrelated `UnsupportedEncoding` or a parser bug that rejects the file early.
* It tests only the pull reader, not `Document` or `Writer` round trips.
* Namespace mode is chosen from the catalog path (`:81`), not from each test's attributes.

## Evidence

Found by reading the code. `OUTPUT` is never referenced.

## Suggested fix

Compare canonical output where the suite provides it (account for DTD-dependent cases), round-trip valid documents through `Document.write`, and report rejection reasons so that odd ones can be reviewed.

## Effect of the fix on existing behaviour

Test only.

## Resolution note

The point about namespace mode was wrong: choosing it by catalog path agrees with every test's RECOMMENDATION attribute, so it was left as it was. The other points are fixed.
