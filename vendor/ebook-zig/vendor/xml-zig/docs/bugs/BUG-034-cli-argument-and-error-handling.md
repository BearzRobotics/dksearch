# BUG-034: xml-parse handles arguments and file errors badly

- **Severity:** Low
- **Status:** Fixed in 0.2.0 (7d06c0d)
- **Location:** `bench/xml_parse.zig:23-45`

## Problem

* `check` with no files exits 0, so a script with an empty file list "passes".
* Extra arguments to `text` and `events` are silently ignored.
* File errors are printed as parse positions, with an empty message.
* `--help` exits with status 2 and writes to stderr, as a usage error.

## Evidence

* `check` exits 0.
* `text ok.xml /nonexistent` exits 0.
* A missing file prints `/nonexistent.xml:0:0: : FileNotFound`.

## Suggested fix

Require at least one file, reject extra arguments, print I/O errors without a position, and consider a real `--help`.

## Effect of the fix on existing behaviour

Scripts that depend on the lenient behaviour would see non-zero exits.
