# TEST-007: The conformance runner excuses any accepted bad document that has a DOCTYPE

- **Severity:** High
- **Status:** Fixed in 0.2.0 (469a005)
- **Location:** `bench/conformance.zig:156-164`

## Problem

`hasDtd` searches the whole file for `<!DOCTYPE` or `<!ENTITY`, even inside comments. If the substring is present, or `ENTITIES` is not `none`, an accepted not-well-formed document is reported as `dtd-syntax` instead of FAIL, wherever its fault is. "FAIL 0" does not support the SPEC claim that all 404 are "faulty only inside a DTD".

## Evidence

The suite was run: 1487 pass, 0 FAIL, 404 dtd-syntax, matching the SPEC. The 404 were then checked with `xmllint --noout --nonet`, using the line of its first error:

* 353 were on the DOCTYPE's lines. This includes faults in the declaration itself that the parser should catch (BUG-010).
* 2 were **after** the DOCTYPE. `rmt-ns10-012` is legitimately DTD-dependent (NMTOKEN normalization). **`rmt-ns-e1.0-13c` is a real parser bug** (BUG-012).
* In 49, xmllint reported no matching error without loading external files. All 49 reference `SYSTEM` or `PUBLIC`.

This was a triage by line, not a review of all 404. More parser bugs could remain among them. The 83 `uses-entities` results looked plausible: all are unknown-entity refusals in files with an entity declaration, a parameter-entity marker or an external identifier. That is also a coarse check. The rule itself (`:152`) would excuse any wrong `UndefinedEntity`.

## Suggested fix

Replace the heuristic with an explicit, reviewed list of excused test IDs with a reason for each. Anything not on the list fails. Apply the same to `uses-entities`.

## Effect of the fix on existing behaviour

Test only. Expect new failures once the excuses are explicit.
