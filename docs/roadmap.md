# Roadmap

What is built is described in the manual (`docs/manpages/`) and the decision records (`docs/decisions/`). This page lists what has been built since the last update, then what is agreed but not built, roughly in the order planned. It records intent, not a promise of dates; items move when the maintainer decides. Last updated 2026-12-20.

Standing rules that shape every item: the core stays lexical and works with no AI involved; anything that calls an external program or service (pdftotext, ffprobe, Docling, MinerU, Ollama, whisper, a headless browser, other search engines) is optional, off by default and documented; one search page that works without JavaScript; the admin panel should reach feature parity with the configuration file. Nothing is tuned by eye any more: a ranking change is measured with `dksearch eval` against the golden queries and the owner's marks (ADRs 0064, 0065).

## Built since ADR 0051

**Search quality and speed**
- Pictures stay out of ordinary results (the Images button finds them), pages in languages the browser did not ask for rank lower, three results a domain by default (ADR 0061); question and filler words are not required (0062); a search of only common words is a phrase, or not ranked, and answers in milliseconds instead of seconds (0069); common words and excerpts made fast on a 414,000-document index (0056).
- The title weight chosen against the owner's marks (0065). Spelling: only words the index lacks are respelled, and "Did you mean" no longer rewrites words that are right; filenames-as-titles rank lower; more HTML entities decoded.
- Tried and measured, not adopted: other forms of a word by query (kept as the option `word_forms`, 0063) and a stemming index (mixed result, 0063).
- `dksearch repair` brings stored crawl documents up to date without fetching: entities in titles decoded, untidy addresses merged or moved (166 duplicates removed on the playground), languages from the address or the script (0071).
- A results page with "Page N" and links back to earlier pages; the gallery uses the width of the window.

**The owner's tools**
- Owner login with a password and a Login button, public mode, the export file (0053, 0054); a multi-line search box.
- Good/bad marks on results, kept in `feedback.jsonl` and read by `dksearch eval`, which now measures what the page shows (0064); a box to suggest a missing site, one address or a list, crawled by a source that starts by itself after a change without disturbing a manual run (0066).
- A thumbnail cache, opt-in, with a size cap (0055); pictures of the web shown through a relay that stores nothing (0052); admin buttons: restart, ZIM importer with queue and progress, block lists with Off/Ban/Hide per list.

- Search types under the box (All, Images, Video, Docs, Sheets, Slides) that Enter and the pager keep, listing everything of a type when the box is empty; a picture's page with the picture and its details; a gallery that fills the page and shows a picture once; visited results in another colour; safe-search buttons that return to the search (0080).

**Crawler**
- A site that refuses six times in a row is given up for the run; `max_pages_per_host` caps one site's requests in a run (0078); a level ends two minutes after its queue empties when only a few busy sites remain, and the rest goes on into the next level (0079); `dksearch remove --blocked` deletes the documents of blocked domains, and a hosts file works as a block list (0081).
- Per-site crawl report and polite backoff (0057); tidy addresses, trap avoidance, link priority, robots.txt sitemaps and feeds (0058); MediaWiki sites listed through their API (0059); optional rendering of script-built pages with an external program, enabled for DevDocs only (0060); dot segments and session parameters removed from addresses; the page's own language recorded.
- Sites behind a bot check (the OSDev wiki and forum, brokenthorn.com) are reported as blocked and not worked around.

**Semantic search**
- Embedding prefixes (for `nomic-embed-text`) and lazy vectors made as searches need them, so no multi-hour first pass is needed (0068). Built and tested against a fake server only.

**Tags and page details**
- Tags are indexed from meta keywords, `article:tag`, `rel=tag`, `data-tags`, JSON-LD and `#hashtags`; `tag:x` filters and `#word` searches (ADRs 0073, 0074). Results show tag chips and a "Narrow by tag" line; `tag_boost` ranks tagged pages higher (default 0 until measured with `dksearch eval`); author, dates, duration and resolution are read from metas and JSON-LD (0075).
- Related searches (0073).
- Safe search by tags: one strong tag or two weak ones of an active category hide a page; categories live in an editable TOML file; modes off/moderate/strict; medical and educational tags are never listed (0076).

**Engineering**
- All vendored dependencies updated (0082).
- A crawl source can ignore `robots.txt` rules (`ignore_robots`, off by default; 0083).
- regex-zig 0.4.0 (faster DFA loop, 0077), with its own UTF-8 mode and linear-time engines (0067). Fuzz targets for the parsers of outside input, two bugs found and fixed (0070). `zig build test` also builds the program. The manual pages in dkman layout, installed by `zig build` (`-Dman=false` to skip); the Docs page reads them. The decision index is complete.

## Work plan

Suggested order: 1, then L1, L2 and L7; R1 can run alongside. Sizes: S a single change, M several, L needs a design record first. The sections below give the detail.

| ID | Item | Size | Status |
|---|---|---|---|
| 1 | Fix out-of-date documentation | S | done |
| 2 | Common Crawl WET files | S | done |
| 3 | Rebuild from the admin panel | M | done (ADR 0086) |
| 4 | Logs and diagnostics page | M | done (ADR 0087) |
| 5 | Test a source before importing | M | done (ADR 0088) |
| 6 | Seed bank | L | done (ADR 0089) |
| 7 | Configuration checks through the API, and reload | L | done (ADR 0090) |
| 8 | Fetch chosen sites from Common Crawl | L | done (ADR 0091) |
| L1 | Legal: design of fields, section splitting, overlaps | M | done (ADR 0084) |
| L2 | Legal: Harvard case law reader | M | done |
| L3 | Legal: United States Code and GovInfo XML reader | L | done (ADR 0085) |
| L4 | Legal: Michigan statutes XML reader | M | done (ADR 0085) |
| L5 | Legal: CourtListener CSV reader | M | done (ADR 0092); whole import not run |
| L6 | Legal: Michigan PDFs, a sample first | S | sampled: not needed |
| L7 | Legal: measure index size and import time | S | done for case law (sample), federal (sample), Michigan, California, Texas; CourtListener not measured |
| L8 | Legal: download from the admin panel | L | done (ADR 0093) |
| L9 | Legal: other states, one at a time | L | California and Texas done (ADRs 0095, 0096); others need their sources checked |
| L10 | Legal: citation links between cases, statutes and regulations | L | done (ADR 0094) |
| R1 | Library: inventory what needs Docling | S | done (ADR 0097) |
| R2 | Library: sample run and estimate | M | waiting: a Docling run needs the owner's yes |
| R3 | Library: resumable conversion script | M | done (ADR 0097), tested with a stand-in converter |
| R4 | Library: link converted files to originals, for page citations | M | done (ADR 0097) |
| R5 | Library: decide where the index lives, measure its size | S | size measured (about 40 to 50 GB); the place is the owner's choice |
| R6 | Library: check retrieval quality on real questions | M | needs converted files and the owner\'s questions |

## Missing against the specification

From a comparison with `ai/SPEC.md` on 2026-12-20 (documentation and targeted code searches, not a full audit). Listed in the order proposed. Size is relative: S a single change, M several, L needs a design record first.

### 1. Documentation that is out of date (S)
- [x] Manual LIMITATIONS: connector list, conditional requests, compressed sitemaps, and what the admin panel can do. Check every sentence against the code.
- [x] `README.md`: which connectors use the network, the list of connectors, the test and size figures.
- [x] `docs/decisions/README.md`: the status of multi-collection and federation trust (SPEC 16, items 9 and 10).
- [x] The crawl connector's module comment, which still says it follows no links and reads no sitemaps.

Done when the manual, README and decision index agree with the program.

### 2. Common Crawl WET files (S) — SPEC 4.1
- [x] The `warc` reader of the `dump` connector reads `conversion` records (extracted text) as well as `response` records.

Done when a small WET fixture gives one document per record, with its address, and WARC results are unchanged.

### 3. Rebuild from the admin panel (M) — SPEC 3.2 (Indexing)
- [x] Rebuild as a job with progress; searches use the old index until it commits (ADR 0086).

Done when a rebuild started in the panel finishes without stopping `serve`, or the decision not to is recorded.

### 4. Logs and diagnostics page (M) — SPEC 3.2
- [x] An admin page of recent operational events and errors: failed jobs, scheduler and peer errors, failures of external programs.
- [x] No search queries and no client details (the privacy rule of ADR 0012).

Done when a failed import can be understood from the panel alone.

### 5. Testing a source (M) — SPEC 3.2 (Sources)
- [x] A "Test" button and command: check a source's settings and reach, and show a few documents it would give, storing nothing.

Done when a wrong path, seeds file or dump format is reported before an import.

### 6. Seed bank (L) — SPEC 4.3
Today: seeds files (text, or TOML of which only `url`, `sitemap` and the section name are read) and suggested sites.
- [x] Design record: where seeds live (a file the program edits, or operational state), and how this relates to crawl sources.
- [x] Per seed: name, description, category, enabled, depth and domain limits, priority, schedule hint.
- [x] Admin page to list, add, change and disable seeds.
- [x] Export and import of collections. An import never sets `ignore_robots`, private addresses or network limits.

Done when a collection can be exported from one install, imported on another and crawled.

### 7. Configuration through the API, and reload (L) — SPEC 3.3, 9
Today: `check-config` on the command line; the panel's own edits apply at once; a file edited by hand needs a restart.
- [x] Validate a configuration through the admin API.
- [x] A controlled reload that applies all of a valid file or none of it. Design record first: which settings can change while running.

Done when a bad file leaves the running configuration untouched and says why.

### 8. Selective Common Crawl retrieval (L) — SPEC 4.1
- [x] Look up chosen sites in Common Crawl's URL index and fetch only those records. It uses the network, so it is opt-in like the crawler. Measure size and time on a few sites before going further.

## Public legal collections (asked for by the owner, not in the specification)

Fetching United States and Michigan law from the admin panel, as ZIM files are fetched, and searching it. The owner has a downloader script (Python) and a partial copy of the data; the readers come first, so that what is already on disk can be searched.

- [x] Design record: document fields (citation, court, jurisdiction, decision date, current or historical), how large acts and codes are split into sections, overlap between collections.
- [x] Reader: Harvard Caselaw Access Project volume ZIPs, from the JSON (the `dump` connector's `zip` format reads only the HTML and loses the case data).
- [x] Reader: United States Code and the GovInfo XML collections (USLM and the other schemas).
- [x] Reader: Michigan Compiled Laws XML (UTF-16).
- [x] Reader: CourtListener bulk CSV (bzip2).
- [x] Michigan PDFs, looked at on 2026-12-20: of 299,938 files, judging by their names all but one are copies of whole acts (`mcl-Act-N-of-YEAR.pdf`) in monthly folders from 2019 to 2026. The current chapters' XML should hold the same law (not compared text by text), so they are not imported; they matter only for how an act read in a given month.
- [x] Measure index size and import time on a sample of each before a full import.
- [ ] Other states (L9), when the federal and Michigan readers are done. Bills (LegiScan, Open States) are not codes and are not planned. Checked on 2026-12-20:
  - California, done (ADR 0095): the official site has yearly and daily database ZIPs (tab-delimited tables, section text as XML), https://downloads.leginfo.legislature.ca.gov/.
  - Texas, done (ADR 0096): the official site offers each code as ZIPped chapter files (PDF, HTML or Word), https://statutes.capitol.texas.gov/download/.
  - Reported by a vendor's blog and not checked at the source: XML or JSON in Virginia, Utah, New York (API with a key), Iowa and Wisconsin; fixed files only in several others; Colorado through a commercial publisher. https://www.vaquill.ai/blog/state-statutes-in-bulk-which-states-publish-xml-json-or-an-api
  - Read each state's terms before fetching.
- [x] Citation links (L10). The sources hold them in different forms: CAP lists what each case cites (`cites_to`), USLM marks references to statutes (`<ref href>`), Michigan has citations only as plain text. Read into `meta.cites` (ADR 0094).
- [x] Download from the admin panel, in Zig, as for ZIM files (ADR 0028): pick a collection, see its size, confirm; resume, free-space check, one request a second to the Michigan Legislature. Most of these publishers give no checksum, so verification is by size and format, and the record must say so.

## The owner's library as a RAG source (asked for by the owner)

The goal: the documents under `/mnt/ebooks` that need converting are run through Docling, indexed, and offered to a RAG client through the retrieval API (ADR 0030). dksearch never starts Docling; a run is started with the owner, each time.

- [x] Inventory the library by type: what is read as it is (text, Markdown, HTML in archives, office files, ebooks, PDFs with a text layer), what needs Docling (scans, tables, several columns), what has a reader of its own (the legal collections above) and must not be converted.
- [ ] A sample run: time, output size and quality for each kind of document, then an estimate for the whole.
- [x] A conversion script outside dksearch: Markdown with page breaks, into a separate folder, originals untouched, resumable, unchanged files skipped, failures listed.
- [x] Link each converted file to its original, so that a passage cites the book and the page.
- [ ] Decide where the index lives and measure its size before the full run.
- [ ] Check retrieval quality on real questions, with and without semantic search.

## Next

**Check what was built but never run for real**
- **Semantic search with a real model:** pull `nomic-embed-text`, embed a few hundred documents at low priority and time it, then compare `semantic=1` with plain search on the golden queries and the owner's marks; decide between the full pass and lazy mode, and whether question-shaped queries should use it by default. A reranker over the top 20 is the next step after that.
- **Live checks by the owner:** the ZIM importer and its queue, the block-list Hide/Ban switches (the `porn` list set to Hide), the crawl report page, the thumbnail cache filling, rendering of DevDocs (does it index the documents?), and the suggested-sites source after a suggestion.
- **More marks:** the golden set is small (11 queries) and partly chosen by the author. Marks on many different searches are what lets the weights (title weight, language factor, per-domain limit) be tuned and the project defaults changed (title weight is 10 in the project, 100 on the owner's instance).

**Search quality**
- Near-duplicate collapse beyond the same address or text; related searches; the score breakdown on the results page (`explain=1` exists); opt-in browser-side session context.
- Typo correction now offers only words in five or more documents (in an index of a thousand or more), which is quicker and stops one-off garbage tokens being offered ("sourdough strater" finds the Sourdough article first). The cost of searches that match many documents is addressed by ranking from the best 2,000 candidates (ADR 0072): "language" 607 ms to 120 ms.
- The language of Latin-script pages that did not say it (a French page without `lang`) is still unknown, so the language factor cannot demote it; a small statistical guess from common words is the next step.
- Other languages: question words, word forms and the language-of-address list are English only.

**Engineering**
- More fuzz targets: the zip reader (office files, EPUB), the HTTP request head and forms, the importers (export file, ZIM), the blocklist parser; a routine for running them; the "corrupted coverage file" message that ends a Zig 0.17.1 fuzz report.
- Big files: `admin.zig`, `handler.zig`, `crawl.zig` and `index_sqlite.zig` are 3,000 to 5,000 lines each, much of it tests; split when touching them.
- The test suite takes several minutes, mostly writing to a slow disk (see "Build and test cache on a fast disk" in the manual).

- **Crawler, next:** reading PDFs and office files (pdftotext and the office readers exist; Docs, Sheets and Slides are empty until the crawler uses them; ask the owner first); a pipelined frontier with no levels (0079 is the smaller fix); video files and their duration and resolution; the crawl keeps running on the owner's playground and should be left running (restarts send a running job back to level 0, so avoid them).
- **Playground notes (owner's machine, not part of the code):** the old `curated-images` source's ~1,200 documents are left in the index on purpose (the gallery folds their repeats); the Anti-Porn HOSTS list is in `[filters] blocklist_files`, deviantart.com allowed; kink.com is not in `safesearch.toml` (asked, no answer).
- **Tags, next:** measure `tag_boost` once the crawl has re-fetched tagged pages; a `/tags` browse page; anchor-text and heading weighting; duration and resolution shown on results.

## Then

- **Management:** saved searches and opt-in statistics (no query logging by default).
- **Playing media in the browser:** an embedded player in the viewer, with HTTP range requests and streaming for original files (today an original is sent whole, up to 64 MiB), and a start time taken from the result.
- **Speech-to-text (opt-in):** transcribe spoken-word audio and video with an external program (whisper.cpp or faster-whisper), producing timestamped chunks so a result can start playback at the right moment. Off by default; slow on a CPU, so tried on a sample first.
- **Public instance:** the guide for a small hosted server and the three ways to reach the home server (WireGuard, dynamic DNS, a static address) are written (`docs/deploy/`); putting `dksearch.org` online is the owner's step.
- **Import `/stuff/Pics`** when the owner asks (the safe-search PIN is set).

## Later, optional

- **A public network:** discovery, reputation and abuse handling for nodes that do not know each other. Needs the signed node identity (ADR 0040) to have been used first.
- **Serving dksearch as a hidden service** (crawling Tor and I2P sites is built, ADR 0044): an onion service (Tor) and an I2P tunnel pointing at the search or admin address; configured in the router, with dksearch refusing to expose the admin interface that way unless asked.
- **Replication details:** removing from a copy the documents the owner removed (a deletion feed).
- **OCR for scanned PDFs** through Docling or MinerU (started by the owner, never by dksearch), on the drive planned for the PDFs.

## Known limits (see the manual and the decision records)

A hostname is checked for private addresses before the first request but a DNS answer that changes in between (rebinding) is not stopped; the crawler schedules and conditionally requests only pages at the depth limit (ADRs 0036 and 0051), the others are always fetched; regex over characters has Unicode simple case folding and properties but not full folding, and look-behind needs a fixed width in bytes (regex-zig, ADR 0067); ZIM support is tested on small real files only; Wuffs (image decoding) is alpha upstream; the vector index is an exact scan held in memory (ADR 0043), fine to millions of documents, a graph index would be the step beyond; the results of a search for a word too common to rank are unranked, newest first (ADR 0069); semantic search, its prefixes and lazy mode have been tested only against a fake embedding server (ADR 0068); the ranking weights rest on about a dozen judged queries (ADR 0065).
