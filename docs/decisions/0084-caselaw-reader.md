# 0084: Reading the Caselaw Access Project

Status: accepted; asked for by the owner

## Context

The owner holds a copy of Harvard's Caselaw Access Project (CAP): one ZIP per reporter volume, in a folder per reporter, each with the same cases as JSON (`json/`) and HTML (`html/`). The `dump` connector's `zip` format reads the HTML and loses the citation, court and date.

## Decisions

- A `cap` format of the `dump` connector reads `json/*.json`, one document per case. The other legal collections get readers of their own.
- **Id:** `cap:` and CAP's case id, so a re-downloaded volume updates its cases.
- **Title:** short name, official citation and year (`May v. Rumney, 1 Mich. 1 (1847)`), so a search for a citation finds the case.
- **Text:** name, citations, court, date and docket number; the head matter; then each opinion under a `## ` heading naming its kind and author, so that retrieved passages say which opinion they come from.
- **Dates:** the decision date is the publication date (`created:1850`, sorting by date). A month or year alone counts as its first day. The query language accepts years from 1000; before it began at 1970.
- **Filters:** `meta.court`, `meta.jurisdiction`, `meta.cite`, `meta.docket`, `meta.reporter`, `meta.volume`, `meta.decision_date`.
- **Address:** `https://static.case.law/REPORTER/VOLUME/html/NAME.html`, taken from the folder and file names. A document may say it is not one page of a website (the extra field `domain_limit` = `none`); it then has no domain in the index, so the limit of results per domain (0061) does not apply. The price: `site:static.case.law` finds nothing; use `source:NAME`.
- **Rights:** `unknown` unless the source sets `rights`.
- **Sections of acts and codes** (the later readers): one document per section, under the same id, date and filter rules.

## Not done

A case printed in two reporters, or also held by CourtListener, is two documents. The citations are stored, so they can be grouped later. Citation links between cases (`cites_to`) are not read.
