# BUG-036: zig build test neither runs conformance nor compiles the programs

- **Severity:** Low
- **Status:** Fixed in 0.2.0 (885e5f1)
- **Location:** `build.zig:31-33`

## Problem

The step is described as "Run unit and conformance tests", but it only runs the library module's tests. The W3C suite does not run. `bench/xml_parse.zig` and `bench/conformance.zig` are not compiled, so they can break while the tests stay green.

## Evidence

Found by reading the build graph: `test_step` depends only on `unit`.

## Suggested fix

Make `test` also compile both executables without running them, and fix the description.

## Effect of the fix on existing behaviour

None. Running the suite should stay opt-in because it needs a download.
