# 0089: Downloading public legal collections

Status: accepted (2026-12-26)

## Context

The owner fetched legal sources with a separate Python script. dksearch should be able to fetch what it reads, without
bundling any of it, and say who publishes it and on what terms.

## Decision

`dksearch download NAME --dir FOLDER` fetches one collection, only when run, and only lists what it would do without
`--yes`. The collections are those dksearch can read today: the U.S. Code, the Michigan Compiled Laws and the Caselaw
Access Project. A file is written as `NAME.part`, resumed with a `Range` request, checked (the size the server gives,
the closing record of a zip, not a web page) and renamed. A complete file of the server's size is not fetched again.
Only https. Michigan is asked at most once a second.

Publishers give no checksums for these files, so a file of the right size with wrong contents would not be noticed.

## Not yet

GovInfo and CourtListener (dksearch has no readers for them yet), and starting downloads from the administration pages.

The admin panel offers the same collections (`[admin] download_dir`), as a background job: fetched only on a button press, with the publisher and terms beside it.

## Added: the Michigan Court Rules (2026-12-26)

The courts publish every chapter as one PDF at an address that stays, so there is no listing to read. It is read with
`pdftotext -layout` (already used for PDFs): a rule's heading starts at the left margin after an empty line, its text is
indented, and each page's footer names the chapter and its date. The first import of the September 2026 file gave 558
rules, the number of headings in it. A change of the publisher's layout would break the reading, and a PDF in which no
rule is found is rejected. The Michigan Rules of Evidence are a separate document and are not fetched.
