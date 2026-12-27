# BUG-035: The conformance download is not verified

- **Severity:** Low
- **Status:** Fixed in 0.2.0 (e57e1f4)
- **Location:** `scripts/fetch-conformance.sh:8-9`

## Problem

The archive is downloaded and unpacked with no checksum. TLS protects the transfer, but not against a changed or compromised upstream file. The published conformance numbers also depend on exactly this content. `scripts/` is also missing from `.paths` in `build.zig.zon:7`, although the shipped docs refer to the script.

## Evidence

Found by reading the code.

## Suggested fix

Pin the SHA-256 of a trusted copy and check it before unpacking. Add `scripts` to `.paths`.

## Effect of the fix on existing behaviour

None.
