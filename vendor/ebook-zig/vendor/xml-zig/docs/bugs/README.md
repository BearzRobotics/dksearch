# Bug audit of xml-zig

Date: 2026-11-24. Audited commit: `873b8e8`. Toolchain: Zig 0.17.1 on Linux.

**Update: all findings are fixed in 0.2.0; each report names its commits. The rest of this page, and the Evidence sections, describe commit 873b8e8.** One regression introduced while fixing BUG-025 (`endExpanded` panicked) was found by the new round-trip tests and fixed before release (6693f4c).

46 findings: 12 High, 21 Medium, 13 Low. No source code was changed.

## Baseline

- A fresh-cache `zig build test` passes 36 of 36, so none of these problems is visible from the current tests.
- The W3C suite (xmlts20130923) reports 1487 pass and 0 FAIL, as SPEC says. Read TEST-007 to TEST-009 before relying on that number.

## How findings were verified

Temporary programs and deliberately broken copies of `src/` were run outside the repository. `xmllint` was used as a second opinion where a report says so. Each report has an **Evidence** section. It says so where something comes only from reading the code. The temporary programs were not kept; the evidence gives the inputs needed to reproduce each result.

## Suggested order of work

1. **Make the checks trustworthy:** TEST-001, TEST-002, TEST-004, TEST-007, TEST-008.
2. **Memory, crashes and denial of service:** BUG-001, BUG-003, BUG-004, BUG-005.
3. **Silent data corruption and bad output:** BUG-009, BUG-024, BUG-026, BUG-029.
4. Everything else.

Each report ends with the effect of its fix on existing behaviour. Decide these before changing anything, because some fixes reject input or calls that currently succeed, or change output: BUG-009, BUG-010, BUG-014, BUG-015, BUG-023, BUG-025, BUG-028, BUG-029, BUG-032.

Add a regression test with every fix.

## Library, tools and build

| ID | Severity | Problem |
|---|---|---|
| [BUG-001](BUG-001-document-arena-leak.md) | High | Document.parse leaks memory (arena copied before its last allocations) |
| [BUG-003](BUG-003-counter-overflow-4gib.md) | High | A line longer than 4 GiB panics the parser (u32 column overflow) |
| [BUG-004](BUG-004-quadratic-text-merge.md) | High | Merging adjacent text uses quadratic memory (denial of service) |
| [BUG-005](BUG-005-namespace-lookup-dos.md) | High | Linear namespace lookup lets a small document burn many seconds of CPU |
| [BUG-009](BUG-009-trim-blank-text-corrupts-text.md) | High | trim_blank_text deletes significant whitespace |
| [BUG-024](BUG-024-writer-duplicate-attributes.md) | High | The writer emits duplicate attributes |
| [BUG-026](BUG-026-writer-doctype-injection.md) | High | Writer.doctype writes its argument unchecked, allowing markup injection |
| [BUG-029](BUG-029-writer-indent-changes-content.md) | High | Indenting changes the text of mixed and empty elements |
| [BUG-002](BUG-002-reader-panic-after-error.md) | Medium | Calling next() again after an error can panic |
| [BUG-006](BUG-006-unbounded-aggregate-memory.md) | Medium | max_token_bytes does not bound what the reader holds |
| [BUG-007](BUG-007-unbuffered-source-panic.md) | Medium | A source with a zero-length buffer panics |
| [BUG-010](BUG-010-doctype-not-checked.md) | Medium | Malformed DOCTYPE declarations are accepted |
| [BUG-011](BUG-011-doctype-comment-ends-early.md) | Medium | A valid DTD comment beginning `<!-->` makes the document fail |
| [BUG-012](BUG-012-xmlns-element-prefix.md) | Medium | Elements with the reserved prefix xmlns are accepted |
| [BUG-013](BUG-013-ncname-not-enforced.md) | Medium | The local part of a qualified name is not checked as an NCName |
| [BUG-014](BUG-014-us-ascii-not-enforced.md) | Medium | A document declared US-ASCII may contain non-ASCII bytes |
| [BUG-016](BUG-016-caller-entity-names-limited.md) | Medium | Some caller-supplied entities can never match |
| [BUG-018](BUG-018-max-input-bytes-inaccurate.md) | Medium | max_input_bytes does not count input bytes |
| [BUG-021](BUG-021-diagnostic-positions-wrong.md) | Medium | Error line and column point past the fault, sometimes onto another line |
| [BUG-025](BUG-025-writer-namespaces-unchecked.md) | Medium | The writer produces output its default reader refuses |
| [BUG-027](BUG-027-writer-prolog-order.md) | Medium | The writer allows malformed prologs |
| [BUG-028](BUG-028-writer-lossy-cr-and-pi-space.md) | Medium | CR and leading processing instruction whitespace do not survive a round trip |
| [BUG-030](BUG-030-writer-state-after-oom.md) | Medium | An allocation failure in start() corrupts the writer and can panic |
| [BUG-033](BUG-033-cli-ignores-write-errors.md) | Medium | xml-parse exits 0 when its output cannot be written |
| [BUG-008](BUG-008-recursive-tree-walk-overflow.md) | Low | Tree traversal recurses, so a raised max_depth can segfault |
| [BUG-015](BUG-015-utf16-encoding-checks.md) | Low | Contradictory or missing UTF-16 declarations are accepted |
| [BUG-017](BUG-017-entities-override-predefined.md) | Low | Caller entities silently override lt, gt, amp, quot and apos |
| [BUG-019](BUG-019-pi-target-unbounded-by-name-limit.md) | Low | Processing instruction targets ignore max_name_bytes |
| [BUG-020](BUG-020-token-limit-off-by-delimiter.md) | Low | Comment and CDATA limits include terminator bytes |
| [BUG-022](BUG-022-diagnostic-empty-for-io-oom.md) | Low | Diagnostic stays empty on ReadFailed and OutOfMemory |
| [BUG-023](BUG-023-namespaces-off-still-splits.md) | Low | With namespaces off, names are still split at the colon |
| [BUG-031](BUG-031-writer-declaration-comment-wrong.md) | Low | The declarationWith doc comment contradicts the code |
| [BUG-032](BUG-032-keep-comments-drops-doctype.md) | Low | keep_comments = false also drops the DOCTYPE |
| [BUG-034](BUG-034-cli-argument-and-error-handling.md) | Low | xml-parse handles arguments and file errors badly |
| [BUG-035](BUG-035-fetch-script-no-integrity-check.md) | Low | The conformance download is not verified |
| [BUG-036](BUG-036-build-test-step-coverage.md) | Low | zig build test neither runs conformance nor compiles the programs |

## Tests

| ID | Severity | Problem |
|---|---|---|
| [TEST-002](TEST-002-chunking-tests-ignore-content.md) | High | The short-read tests never compare parsed content |
| [TEST-004](TEST-004-oom-tests-too-narrow.md) | High | The allocation-failure test misses a real leak and can pass without ever succeeding |
| [TEST-007](TEST-007-conformance-excuses-hide-bugs.md) | High | The conformance runner excuses any accepted bad document that has a DOCTYPE |
| [TEST-008](TEST-008-conformance-passes-with-no-tests.md) | High | The conformance runner succeeds when it runs nothing |
| [TEST-001](TEST-001-limit-assertion-tautology.md) | Medium | An attribute size limit assertion accepts any error |
| [TEST-003](TEST-003-random-fuzz-reaches-nothing.md) | Medium | The random-bytes test almost never gets past the first bytes |
| [TEST-005](TEST-005-columns-never-tested.md) | Medium | "positions are reported" never checks a column |
| [TEST-006](TEST-006-untested-guards.md) | Medium | Many guards and options can be removed without any test failing |
| [TEST-009](TEST-009-conformance-shallow-verdicts.md) | Medium | The conformance runner checks only accept or reject |

## Documentation

| ID | Severity | Problem |
|---|---|---|
| [DOC-001](DOC-001-stale-and-false-documentation.md) | Low | Documentation is stale or claims more than is true |
