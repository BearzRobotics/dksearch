# 0083: a connector for case law

Date: 2026-12-25. Status: accepted.

## Context

The owner keeps a mirror of the Caselaw Access Project. Answers from PDF copies cited a file and a PDF page, could not tell a dissent from a holding, and could not be cited as law is cited.

## Decision

A `caselaw` connector reads the volume zips directly. From the JSON it takes the name, citations, court and date; from the HTML the opinions, read with the vendored xml-zig after dropping `<img>` and `<br>`, which the files leave unclosed. One case is one Markdown document. Opinions are headed by their kind, so the kind travels with every passage, and the answer's prompt is told what it means. `<!-- page N -->` marks, which retrieval now understands, give the reporter's page.

## Consequences

Pinpoint citations without any PDF or OCR step. Left out for now: the list of cited cases (`cites_to`) and the reverse list, statutes (Michigan MCL and U.S. Code XML), and any notion of whether a case is still good law, which the data does not carry. A resumed import skips finished volumes, so a volume replaced by the downloader is picked up only by a later full run.
