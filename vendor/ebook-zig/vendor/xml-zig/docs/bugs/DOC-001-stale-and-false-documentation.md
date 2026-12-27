# DOC-001: Documentation is stale or claims more than is true

- **Severity:** Low
- **Status:** Fixed in 0.2.0 (4294499)
- **Location:** several files

## Problem

* `src/reader.zig:10` refers to `docs/decisions/0002`, which does not exist.
* `src/reader.zig:35` says `UnsupportedEncoding` covers UTF-16, but UTF-16 is supported.
* `src/tests.zig:3` and `docs/decisions/0001:39` say the W3C suite has not been run. SPEC says it has.
* `docs/decisions/0001:37` says the reader is under 800 lines. It is 926.
* `src/api_examples.zig:1` and `docs/api.md:3` say the examples are compiled and run. "Write a tree back" has no counterpart there.
* `ai/AGENTS.md` section 4 expects `docs/architecture.md`, which is missing.
* `ai/SPEC.md`: XML-2, XML-4, XML-7, XML-8, XML-9 and the conformance paragraph claim more than the code delivers. See the BUG and TEST entries.

## Evidence

Checked with `grep`, `wc -l`, `ls` and by comparing the files.

## Suggested fix

Fix the stale text. Update the SPEC claims or "Known deviations" along with each code fix. Do not weaken requirements just to match bugs (AGENTS section 4).

## Effect of the fix on existing behaviour

Documentation only.
