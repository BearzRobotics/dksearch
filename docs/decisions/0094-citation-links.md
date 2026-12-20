# 0094: Citation links

Status: accepted; asked for by the owner

## Decision

- A legal document records each citation it makes as `meta.cites`, in the forms used for a document's own `meta.cite`: `410 U.S. 113`, `275 Mich. App. 1`, `42 U.S.C. § 1983`, `40 CFR § 60.1`, `MCL 750.81`. So `meta.cites:"MCL 24.201"` finds what refers to a section, and `meta.cite:` finds what a document cites. No separate graph or table.
- Case law from CAP takes its own `cites_to` list. The U.S. Code and other USLM files take their marked references (`<ref href="/us/usc/...">`) and the words; the other readers (Michigan, CourtListener, the C.F.R., the Federal Register) read the words (`src/citations.zig`). The Michigan unpunctuated style (`275 Mich App 1`, `750 NW2d 1`) is stored in the punctuated form.
- `meta.cites` matches a whole citation, ignoring case (other `meta.` filters match a part). Up to 200 per document, apart from the 32 other fields.
- A document's own citation is left out.

## Seen on real data (2026-12-20)

The current Michigan statutes and two CAP volumes: 23,336 links in 9,706 documents.

## Not done

Short forms (`section 81 of this act`, `id.`, `supra`), ranges, rarer reporters and administrative codes are not recognized, so a list of citing documents is not complete. Subsections are dropped. The links are searched, not shown as links on result pages. Documents imported before this need importing again.
