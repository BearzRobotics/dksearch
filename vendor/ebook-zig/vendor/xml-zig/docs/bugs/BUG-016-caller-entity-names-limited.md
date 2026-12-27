# BUG-016: Some caller-supplied entities can never match

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (c2920c9)
- **Location:** `src/reader.zig:541-555`

## Problem

The reference-name scanner accepts only ASCII letters, digits and `_ - . :`, in a 64-byte buffer. `Options.entities` has no such restriction, and XML names may be non-ASCII. An entity configured with such a name fails, and the message suggests writing `&amp;`, which is misleading. The scanner also does not apply the Name start rule.

## Evidence

With `é` supplied, `<a>&é;</a>` gives `UndefinedEntity`, "a & that does not start a reference". With a 65-byte name supplied, the result is `UndefinedEntity`, "an entity name that is too long".

## Suggested fix

Read the name as UTF-8 up to `;`, bounded by `max_name_bytes`, then validate it with `chars.isName`.

## Effect of the fix on existing behaviour

Only newly accepts references. Some error codes for malformed ones may change.
