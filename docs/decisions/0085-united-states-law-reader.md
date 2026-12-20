# 0085: Reading United States and Michigan law

Status: accepted; asked for by the owner

## Context

The owner holds the United States Code and GovInfo's collections as XML, loose or zipped, in five schemas: USLM for the Code (`uscDoc`), USLM for public and private laws, statute compilations and Statutes at Large, the electronic CFR (`DLPSTEXTCLASS`), the annual CFR (`CFRDOC`) and the Federal Register (`FEDREG`). The record 0084 sets the common rules.

## Decisions

- A `uslaw` format of the `dump` connector reads `.xml` files and the `.xml` entries of ZIPs. The root element says which schema a file is, so one source covers all of them. Another root is counted as unreadable.
- **One document per:** section, court rule or reorganization plan (Code); section or appendix (CFR, both forms); rule, proposed rule, notice or presidential document (Federal Register); section of a law, or the whole law when it has none (statute collections). A heading with no text, such as a reserved section, gives nothing.
- **Id:** built from what the publisher assigns (`usc:/us/usc/t42/s1983`, `ecfr:1:2.1`, `cfr:2011:8:100.1`, `fr:2012-31500`), so a newer download updates its documents. The statute collections have no dependable per-section identifier: theirs is the file, the law's place in it and the section's.
- **Title** carries the citation. The text starts with the title and the headings of the enclosing divisions, so a passage says where it stands.
- **Dates:** the Federal Register's issue date, a law's approval date, the year of an annual CFR edition. The Code and the electronic CFR are current text and have no date (`meta.release`, `meta.amended`).
- **Filters:** `meta.cite`, `meta.title_number`, `meta.section`, `meta.status` (`current` or `historical`), `meta.agency`, `meta.law`, `meta.document_type`.
- **Left out:** tables of contents, page breaks, the margin notes of the Statutes at Large, graphics. The statutory and editorial notes of the Code are kept.
- **Size:** an XML file is held in memory (256 MiB at most); the largest title of the Code is about 115 MB.

## Michigan

The Legislature publishes one XML file per chapter (`MCLChapterInfo`, UTF-16), and dated ZIPs of earlier copies. The same `uslaw` format reads them (`dump/mcl.zig`). One document per section: id `mcl:750.3`, the chapter, act and divisions above the text, the history, editor's notes and commentary below it, and the Legislature's address. The first chapter file is the state constitution, cited as `Const 1963, Article I § 1`. A repealed section has no text but keeps its catch line and history, marked `meta.status` = `repealed`. A date in the archive's name makes it an archived copy, with ids, title and `meta.snapshot` of its own, so it never overwrites current law; every copy repeats most of the code, so point the source at the current chapters unless history is wanted. Nothing depends on how the files were downloaded. The PDFs are not read by this format.

## Not done

The same law is in Public Laws, Statutes at Large and, amended, in the Code: separate documents, told apart by `source_dataset`. Twenty-eight annual editions of the CFR repeat most sections each year; point the source at the years wanted. Table cells are separated by spaces only. Cross references are text, not links.
