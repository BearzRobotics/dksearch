# TEST-006: Many guards and options can be removed without any test failing

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (4c09b4c, 4b9af3a, f5321e0)
- **Location:** `src/writer.zig`, `src/reader.zig`, `src/dom.zig`

## Problem

Several behaviours, mostly writer protections required by XML-9, have no effective test. The writer round-trip tests also use well-behaved values and spot-check only a few results, which is not "the same tree". The DOM round-trip tests compare serialized text rather than trees.

## Evidence

Each change below was made on its own, and the **full suite still passed**:

1. Writer stops escaping CR in text.
2. Writer allows a comment ending in `-`.
3. Writer allows `?>` in processing instruction data.
4. Writer does not validate processing instruction targets.
5. Writer does not validate text characters.
6. Writer passes any declared encoding through.
7. Reader loses processing instruction skipping inside a DOCTYPE.
8. DOM ignores `trim_blank_text` completely.

## Suggested fix

Add a rejection test for each writer guard, a DOCTYPE test with `]`, `>` and quotes inside a processing instruction, and a `trim_blank_text` test. Add a recursive tree-equality helper for round trips.

## Effect of the fix on existing behaviour

Test only.

## Resolution note

Checked by breaking each fix in turn: every mutation that compiled is caught by the suite.
