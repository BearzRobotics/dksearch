# BUG-005: Linear namespace lookup lets a small document burn many seconds of CPU

- **Severity:** High
- **Status:** Fixed in 0.2.0 (5a90b54)
- **Location:** `src/reader.zig:743-753` (`lookupPrefix`), called at `:821-822`, `:829`, `:860`

## Problem

Every element looks up its prefix at start and again at end by scanning all in-scope bindings backwards. An unprefixed element with no default namespace scans them **all**. The limits allow `max_depth` x `max_attributes` = 256 x 256, about 65,000 live bindings. The cost is elements x bindings.

## Evidence

255 nested elements, each with 255 `xmlns:` declarations (1.18 MB header), then 100,000 `<b/>` (400 KB). ReleaseFast:

* no declarations: 100k elements in **6 ms**
* with declarations: **14,662 ms**

The time grows linearly with the number of `<b/>`, so a few MB of input can hold a core for minutes.

## Suggested fix

Either add an option capping the total number of live namespace bindings (the smallest change), or index bindings by prefix with a per-prefix stack. Cache the default namespace.

## Effect of the fix on existing behaviour

A new cap could reject unusual documents. Choose a generous default. An index changes nothing visible.
