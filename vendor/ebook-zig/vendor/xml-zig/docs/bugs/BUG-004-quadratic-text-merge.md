# BUG-004: Merging adjacent text uses quadratic memory (denial of service)

- **Severity:** High
- **Status:** Fixed in 0.2.0 (002841a)
- **Location:** `src/dom.zig:293-303` (`addText`)

## Problem

Each merge allocates a new `prev + new` buffer in the arena and copies into it. The arena cannot reclaim the old one. Text runs become adjacent whenever the node between them is dropped: with `keep_comments = false` (comments or processing instructions), or with `trim_blank_text`. K runs cost O(K^2) bytes and time. No limit bounds the merged size.

## Evidence

`<a>` + `x<!---->` repeated + `</a>`, with `keep_comments = false`, built ReleaseFast:

| input | arena capacity |
|---|---|
| 16 KB | 2.7 MB |
| 32 KB | 9.4 MB |
| 64 KB | 47.9 MB |
| 128 KB | 162 MB |

Doubling the input multiplies memory by about 3.4 to 5. At that rate an input of about 1 MB needs several GB or more (extrapolated, not run).

## Suggested fix

Collect the current run in a growable scratch buffer held in the frame, and copy it into the arena once, when the run ends.

## Effect of the fix on existing behaviour

None.
