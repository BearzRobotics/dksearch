# 0092: Reading CourtListener's bulk CSV files

Status: accepted; asked for by the owner

## Decisions

- A `courtlistener` format of the `dump` connector reads the folder of bulk files (`courts-`, `dockets-`, `opinion-clusters-`, `citations-` and `opinions-DATE.csv[.bz2]`), the newest of each.
- **One document per opinion**, id `courtlistener:` and its id, titled with the case name, first citation and year, and `dissent` or `concurrence` where it is one. Fields follow 0084: `meta.court`, `meta.court_id`, `meta.cite`, `meta.docket`, `meta.decision_date`, `meta.status`, `meta.opinion_type`.
- **Text** is `html_with_citations` with the markup removed, else the plain or other forms.
- **The join** of the tables is made in a scratch SQLite database in `work_dir`, so memory does not grow with the data. It is kept and reused until a file or the court list changes.
- **Selection:** `courts` limits to some courts; `skip_harvard` leaves out opinions that came from the Caselaw Access Project, for an install that reads that collection too.
- The CSV is PostgreSQL's with `ESCAPE '\'` (their export script, and a sample of each file, 2026-12-20).

## Tried

The first 2 MB of each real file of 2026-09-30, cut at a record boundary: 709 opinions imported, none skipped, 19 MB of memory. Their cases were joined by renumbering sample clusters, and their dockets were not in the sample. A whole import has not been run: the opinions file alone is 55 GB compressed, so time, the size of the scratch database and of the index are unmeasured.

## Consequences

A stopped run reads the opinions file again up to where it stopped, without indexing, which for the whole file takes long. `test-source` builds the scratch database, so on whole files it reaches its time limit first.
