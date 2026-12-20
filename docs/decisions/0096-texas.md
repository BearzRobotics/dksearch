# 0096: The Texas codes and constitution

Status: accepted; asked for by the owner ("other states, one at a time")

## Decision

- Dump format `texas` reads the Legislature's ZIPped chapter pages, one ZIP for each code (`path`: the folder of `*.htm.zip`). HTML is taken over PDF and Word as it marks each section.
- One document for each section: `meta.cite` such as `Tex. Penal Code § 19.02`, `Tex. Const. art. 1, § 1`, `Tex. Code Crim. Proc. art. 1.01` or `Tex. Rev. Civ. Stat. art. 6077h-3`; the headings above it, its history, and its address on the Legislature's site. A chapter that exists in several versions (`bc.121.v2.htm`) keeps each, marked in title and identifier. Files left as `_old` are skipped.
- `fetch-legal texas` reads the list the site's download page reads and fetches from the Legislature's file server. No sizes or checksums are published, so the files (39 MB) are fetched again each time.

## Tried (2026-12-20)

31 files, 39 MB; 123,373 documents, one for each bold section link in the files, imported in 65 to 85 s.

## Not done

Effective dates are only in the history text. References in Texas wording ("Section 1.02 of this code") are not recorded as citations. Read the site's terms before passing the text on.
