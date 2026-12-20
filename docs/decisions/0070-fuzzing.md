# 0070: Fuzzing the parsers of outside input

Status: accepted

## Context

Two bugs of today (an integer underflow in the word-forms stemmer, found by an ordinary test only by luck; a second session parameter left in an address by `frontier.tidy`) are of the kind a fuzzer finds at once. The crawler reads arbitrary web pages, feeds, robots.txt files, sitemaps and wiki answers, and the server reads headers and forms; only two tests used random input.

## Decision

`src/fuzz.zig` holds fuzz targets (`std.testing.fuzz`, Zig's built-in coverage-guided fuzzer) for the parsers of input that nobody here wrote: HTML text, titles and links; RSS and Atom feeds; robots.txt; address tidying; address parts; domain lists; the answers of a wiki's API; `Accept-Language`, language checks and word stems; query text; judgments and feedback lines; picture metadata; configuration files. Each checks what must hold of the result (idempotence, limits, quoting, no leak) besides not crashing. A plain `zig build test` runs each once on its seed inputs; `zig build test --fuzz=300K` searches for failing inputs. The build leaves the C libraries uninstrumented in fuzz mode. The first run found the `tidy` bug within seconds; it is fixed and tested.

## Consequences

New parsers of outside input get a target with a few lines. The report of Zig 0.17.1 ends with "corrupted coverage file ... pcs_len was zero" because the HTTP test binary has no fuzz target; it does not mean nothing ran. Added on 2026-12-20: the ZIP reader, ZIM files, export lines, safe-search list files, request targets and posted forms (in `src/http/query.zig`, which is a module of its own), and the legal readers with citations and CSV. The run at 100,000 found a crash in the Texas reader (a paragraph tag that never closes), fixed; a run at 300,000 then found nothing. The head of an HTTP request is parsed by Zig's standard library and is not fuzzed here.

## Routine

After adding or changing a reader of outside input, and before a release: `zig build test --fuzz=300K` (about five minutes). On a crash the input is in `.zig-cache/f/crash`; add it as a seed or a test case with the fix.
