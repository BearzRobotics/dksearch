# BUG-006: max_token_bytes does not bound what the reader holds

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (a3d24be)
- **Location:** `src/reader.zig:713-729`, `:727`, `:809-813`

## Problem

`max_token_bytes` is applied to each attribute value separately. All values of a start tag then accumulate in `tag_buf`. All namespace URIs of all open ancestors accumulate in `ns_bytes`. With the defaults, one tag can buffer 256 x 16 MiB = 4 GiB, and open ancestors can hold more. `Span.off` and the `uo`/`po` offsets are `u32`, set with `@intCast` (697, 809, 811), which panics past 4 GiB. XML-4 and the "holds only the current token" claim overstate the bound.

## Evidence

With `max_token_bytes = 1000`, one tag with 200 attributes of 1000 bytes each is accepted and `tag_buf` holds **200,691 bytes**. The 4 GiB cast panic follows from the code and was not run.

## Suggested fix

Add limits on the total bytes of one tag and on the total namespace bytes in scope.

## Effect of the fix on existing behaviour

New limits need defaults high enough for real documents.
