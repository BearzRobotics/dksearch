# 0135: Published journals: downloading and reading them

Date: 2026-12-29

## Context

The owner asked for PubMed and the other open journal sets (docs/design/research-engine.md, sections 19 and 20).
What each publisher offers was checked on the day.

## Decision

`dksearch download` gained three collections:

- `pubmed`: NLM's baseline and update files. Each is checked against its published MD5. Fetched with `curl`, since
  Zig's TLS does not get through to ftp.ncbi.nlm.nih.gov.
- `plos`: the zip of every PLOS article (JATS).
- `europepmc`: the Europe PMC open-access subset (JATS), over their FTP server with `curl`. The web address of the
  same folder asks visitors to prove they are people, and is not used. No checksums are published: a file is taken
  when it has the listed size and `gzip` finds it whole.

A source of kind `journals` reads those files: one record an article, with its identifiers, authors, journal,
licence, abstract and, from JATS, its sections. Reference lists and peer-review letters are left out. Retracted
articles say so in the title. Citations PubMed lists as deleted are removed, for which a connector's sink gained
`remove`.

Not done: arXiv; bioRxiv and medRxiv (their bulk files charge the reader); DOAJ (needs an account); links between
articles and what cites them.

## Consequences

An import after new update files arrive reads every file again (unchanged records are recognised). The same article
can be in PubMed and in a full-text source, as two results. Tried: one PubMed file (30,000 records, 15 s, 116 MB of
data directory) and the first 38 MB of one Europe PMC file (3,354 articles, 17 s, 220 MB). Scaled up, PubMed is in
the region of 200 GB of data directory and Europe PMC 1 TB; neither has been imported whole, so whether search stays
quick at that size is not known.
