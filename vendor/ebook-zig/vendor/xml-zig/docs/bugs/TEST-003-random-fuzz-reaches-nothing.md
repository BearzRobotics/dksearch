# TEST-003: The random-bytes test almost never gets past the first bytes

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (632ff2f)
- **Location:** `src/tests.zig:308-318`

## Problem

Uniformly random strings nearly always fail immediately. The test therefore does not exercise tags, attributes, references or namespaces. It also uses a fixed seed and asserts only that nothing crashes. The mutation test is much better, but its inputs have no DTD, UTF-16 or Latin-1.

## Evidence

Instrumented with the same seeds:

| test | reached a start tag | fully accepted |
|---|---|---|
| random bytes | **1 of 4000** | 0 |
| mutated documents | 1204 of 4000 | 116 |

## Suggested fix

Generate from XML fragments (tokens), or mutate a varied corpus. Add namespace, DTD and encoding seeds. Exercise `Document.parse` and write-then-reparse too, and use `std.testing.fuzz` where it fits.

## Effect of the fix on existing behaviour

Test only.
