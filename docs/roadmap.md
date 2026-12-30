# Roadmap

What is built is described in the manual (`docs/manpages/`) and the decision records (`docs/decisions/`). This page lists what has been built since the last update, then what is agreed but not built, roughly in the order planned. It records intent, not a promise of dates; items move when the maintainer decides. Last updated 2026-12-29.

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
- regex-zig 0.4.0 (faster DFA loop, 0077), with its own UTF-8 mode and linear-time engines (0067). Fuzz targets for the parsers of outside input, two bugs found and fixed (0070). `zig build test` also builds the program. The manual pages in dkman layout, installed by `zig build` (`-Dman=false` to skip); the Docs page reads them. The decision index is complete.

## Built 2026-12-26 to 2026-12-29 (ADRs 0082 to 0134)

- Statutes, case law, court rules, legal and church-text downloads, state codes; citations, later citing cases, taking a citation to its document and asking a peer for it.
- Chat: follow-ups, sources, live and saved answers, fuller answers, attached files, accounts and profiles, preferred sources, marking. Translation, branding, a logs page, rebuild while serving, reading e-books, playing media.
- Works split out of anthologies, the owner's labels, kinds of material, folder tags.
- Research projects: cited passages and notes, files, a table of authorities, quoting from public-domain Bibles, relation charts (coloured and overlaid), Dia import, Word templates and a templates page, drafts in a document server with the library beside them, editing drawings in Inkscape.
- Spelling suggestions, service booklets, chant and score tools, the Usuarium catalogue, SVG pictures drawn (svg-zig).

## Order of work

Set by the owner on 2026-12-29:

1. **Published journals:** download PubMed (baseline and updates), PLOS and the Europe PMC open-access full text, then a `journals` source that reads them, with updates, deletions and retractions. Then arXiv's metadata.
2. **Liturgy:** booklet and chant templates (0130) and Byzantine starting scores for Neanes (0136) are built; check the Byzantine ones in Neanes, and compare them and the booklets with the books.
3. Then chant from lyrics and a tone, and from a photo of a page (needs a vision model; proofread).

Earlier items still waiting: finding the right section (ADR 0088), a crawl frontier without levels, speech-to-text, saved searches and opt-in statistics, syncing deletions between copies, Tor or I2P serving, the public network, near-duplicates and other languages, a `/tags` page.

**A research engine that knows what kind of document it has** (added 2026-12-27; full proposal in [design/research-engine.md](design/research-engine.md)). A foundation for every subject, not a theology feature; meant to come before much more work on answer prompts. Relevance, authority, accuracy, applicability and support for a claim are kept apart.

1. Universal metadata for every document, and a classification registry in TOML.
2. Work, edition, document and passage levels, so that each work in an anthology is classified on its own.
3. Domain profiles: religion, law, medicine, science and journals, mathematics, computing, history, philosophy.
4. Manual and automatic classification, with confidence, "unknown" and overrides that last.
5. Retrieval that uses it: research modes, source filters, authority judged in context.
6. Checking each claim against its passage, contradictions, and relationships between documents.
7. Bibliographic import and export, and a test suite that measures all of it.

**Published journals** (added 2026-12-27): PubMed and PMC first (PMC through Europe PMC's FTP server; DOAJ needs an account and is left out), then open journals and preprints in every field, with bulk import of the published sets and cross-references between articles (sections 19 and 20 of the design).

**Built first** from the research-engine design: works split out of anthologies, a few metadata fields filled from folder and file names with lasting corrections, and filtering by them (section 21).

Planned with research projects and not yet built: a devil's advocate chat mode, which argues the strongest case against your position, even when you are right, from your library's sources for the other side.

Not yet placed in the order: GovInfo and CourtListener, US and other countries' sources, law reviews, a fuller citation test, two-factor and organisation sign-in.

## Next

**Check what was built but never run for real**
- **Semantic search with a real model:** pull `nomic-embed-text`, embed a few hundred documents at low priority and time it, then compare `semantic=1` with plain search on the golden queries and the owner's marks; decide between the full pass and lazy mode, and whether question-shaped queries should use it by default. A reranker over the top 20 is the next step after that.
- **Live checks by the owner:** the ZIM importer and its queue, the block-list Hide/Ban switches (the `porn` list set to Hide), the crawl report page, the thumbnail cache filling, rendering of DevDocs (does it index the documents?), and the suggested-sites source after a suggestion.
- **More marks:** the golden set is small (11 queries) and partly chosen by the author. Marks on many different searches are what lets the weights (title weight, language factor, per-domain limit) be tuned and the project defaults changed (title weight is 10 in the project, 100 on the owner's instance).

**Search quality**
- Near-duplicate collapse beyond the same address or text; related searches; the score breakdown on the results page (`explain=1` exists); opt-in browser-side session context.
- Typo correction now offers only words in five or more documents (in an index of a thousand or more), which is quicker and stops one-off garbage tokens being offered ("sourdough strater" finds the Sourdough article first). The cost of searches that match many documents is addressed by ranking from the best 2,000 candidates (ADR 0072): "language" 607 ms to 120 ms.
- Other languages: question words, word forms and the language-of-address list are English only.

**Engineering**
- More fuzz targets: the zip reader (office files, EPUB), the HTTP request head and forms, the importers (export file, ZIM), the blocklist parser; a routine for running them; the "corrupted coverage file" message that ends a Zig 0.17.1 fuzz report.
- Big files: `admin.zig`, `handler.zig`, `crawl.zig` and `index_sqlite.zig` are 3,000 to 5,000 lines each, much of it tests; split when touching them.
- The test suite takes several minutes, mostly writing to a slow disk (see "Build and test cache on a fast disk" in the manual).

- **Crawler, next:** reading PDFs and office files (pdftotext and the office readers exist; Docs, Sheets and Slides are empty until the crawler uses them; ask the owner first); a pipelined frontier with no levels (0079 is the smaller fix); video files and their duration and resolution; the crawl keeps running on the owner's playground and should be left running (restarts send a running job back to level 0, so avoid them).
- **Playground notes (owner's machine, not part of the code):** the old `curated-images` source's ~1,200 documents are left in the index on purpose (the gallery folds their repeats); the Anti-Porn HOSTS list is in `[filters] blocklist_files`, deviantart.com allowed; kink.com is not in `safesearch.toml` (asked, no answer).
- **Tags, next:** measure `tag_boost` once the crawl has re-fetched tagged pages; a `/tags` browse page; anchor-text and heading weighting; duration and resolution shown on results.

## Then

- **Two-factor sign-in (optional, off by default):** a six-digit code for the owner login and the admin password, using `deatil/zig-totp` to make and check codes. API keys are unchanged. dksearch writes the rest: backup codes, refusing a code already used, a command on the server to turn it off when a phone is lost. As read on 2026-12-26, the library's `generate` makes the secret from a fixed seed unless one is passed, and it does not compare codes in constant time: make the secret from the system's secure random source, and report both to the author (the first privately if possible).
- **Sign-in with an organisation's account (OpenID Connect, optional, off by default):** dksearch as the client only, using `pedronaugusto/clearance` with its libraries (`aegis`, `strand`, `cloak`, `uplink`) vendored at pinned versions; bugs are reported upstream. The admin decides which users or groups see which collections; anyone not mapped sees what an anonymous visitor sees. Not yet built or audited; it is young (0.x), so check it again before starting.
- **Management:** saved searches and opt-in statistics (no query logging by default).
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
