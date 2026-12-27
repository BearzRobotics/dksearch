# BUG-012: Elements with the reserved prefix xmlns are accepted

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (3bfb41c)
- **Location:** `src/reader.zig:745`, `:819-823`

## Problem

`lookupPrefix` resolves `xmlns` for element names as well as attributes. Namespaces in XML says element names MUST NOT use the prefix `xmlns`.

## Evidence

`<xmlns:a/>` is accepted, and `xmllint` rejects it. W3C `rmt-ns-e1.0-13c` (`eduni/namespaces/errata-1e/NE13c.xml`) tests exactly this. **It fails, and the runner counts it as excused** because the file has a DOCTYPE (TEST-007).

## Suggested fix

With namespaces on, reject an element whose prefix is `xmlns`.

## Effect of the fix on existing behaviour

Only invalid input is newly rejected.
