# TEST-008: The conformance runner succeeds when it runs nothing

- **Severity:** High
- **Status:** Fixed in 0.2.0 (0fce7fc)
- **Location:** `bench/conformance.zig:64-77`, `:89`

## Problem

An unreadable or unparsable catalog is printed and skipped. The exit status depends only on the FAIL count. A wrong `-Dsuite` path, a broken download, or a parser regression that stops a catalog parsing can all give success. A parser bug can therefore remove the tests that would expose it.

## Evidence

With `-Dsuite=<empty directory>`, every catalog reports `FileNotFound`, the total is `pass 0, FAIL 0`, and the **exit status is 0**.

## Suggested fix

Fail on any catalog error, and assert the expected number of tests in each catalog.

## Effect of the fix on existing behaviour

Test only.
