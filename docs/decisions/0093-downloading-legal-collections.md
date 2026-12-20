# 0093: Downloading the legal collections

Status: accepted; asked for by the owner

## Decision

- `src/legaldl.zig`, `dksearch fetch-legal` and the **Legal collections** page fetch: `uscode`, `michigan` (current statutes), `govinfo:NAME[:YEAR]`, `cap:REPORTER` and `courtlistener` (the five tables of the newest set).
- **Two steps, as for ZIM files (0028):** listing saves what a collection holds and its size; downloading fetches that list. Nothing large starts unseen.
- The page needs `[admin] legal_dir` and `actions = true`; the interface writes only below that folder. File names from publishers are checked and may not leave it.
- One file at a time, a pause between requests, and at most one a second to the Michigan Legislature, as it asks.
- A part-fetched file is continued only if the publisher's copy is still the same (`If-Range`). A file already there with the listed size is skipped.
- 5 GB of disk is kept free.
- **No checksums:** the publishers give none for these files (CAP has them for its tar files only, which are page scans). A file is checked by listed size, where there is one, and by its first bytes (an HTML error page is refused). `downloads.jsonl` in the folder records address, size, time, what was checked and `"checksum": null`.
- Adding a source for what was fetched is left to the administrator: which format and options is theirs.

## Tried (2026-12-20)

Listing: U.S. Code 1 file; Michigan 241 files, 452 MB; eCFR 92 files, 1.1 GB; `cap:mich` 499 files (sizes not published); CourtListener 5 files, 60 GB; Public Laws 10 files, 45 MB. Public Laws were downloaded, and a second run skipped all of them. The larger ones were not downloaded this way.

## Not done

Michigan's archive of earlier years, court rules and opinions, which the owner's script also fetches. Comparing a saved file with a newer edition of the same size.
