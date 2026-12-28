# 0119: Quoting from public-domain Bibles, and suggestions on citations

Date: 2026-12-27

## Context

The owner wants passages of the Douay-Rheims and Vulgate with correct citations, quotations from any work, and help
with wrong citations that is never forced. Their PDF copies extract with columns and headings mixed into verses; the
Vulgate is a scan.

## Decision

- Scripture is quoted from verse-per-line public-domain texts put in `data_dir/bibles`, not from the library's copies.
- A reference's numbering is King James unless it says otherwise; each Bible answers in its own (`cited::toGreek`).
  Verse numbers of titled psalms are shifted by the title's verses.
- Checking compares words, not meaning, and only suggests.
- Unknown author, year and page are reported as unknown.

## Consequences

Differences of versification outside the Psalms (parts of Joel, Malachi and others) are not converted.
