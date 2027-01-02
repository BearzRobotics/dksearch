# NAME

dksearch - self-hosted search engine: import documents, serve a search index over HTTP, and validate its configuration

# SYNOPSIS

    dksearch [-h | --help] [-V | --version]

    dksearch serve [--config FILE]

    dksearch import --config FILE (SOURCE | --all) [--prune] [--reread]

    dksearch remove --config FILE (SOURCE | --blocked) [--yes]
    dksearch move --config FILE SOURCE --to SOURCE [--to SOURCE...] [--yes]

    dksearch rebuild [--config FILE]
    dksearch test-source --config FILE SOURCE

    dksearch repair [--config FILE] [--dry-run | --audit-languages]

    dksearch check [--config FILE]

    dksearch admin-token [--config FILE]

    dksearch admin-password [--config FILE]

    dksearch api-key add NAME (--all | --collection NAME ...) [--rate PER_MINUTE] [--node ID] [--config FILE]

    dksearch models list | pull NAME --yes | remove NAME --yes [--config FILE]

    dksearch node-key [--config FILE]

    dksearch api-key list [--config FILE]

    dksearch api-key remove NAME_OR_ID [--config FILE]

    dksearch backup [--config FILE] DIR

    dksearch check-config FILE

# DESCRIPTION

dksearch is an independently operated, self-hostable search engine. It maintains its own full-text index and does not use an external search provider.

This version provides the public search interface (a JSON API and a server-rendered HTML page, both read-only), an import command, an index rebuild command, and commands to check and back up the stored data. Documents arrive through *sources* defined in the configuration file. Sources are optional: with none configured, **serve** still works and serves whatever index exists.

Each source is one instance of a *connector*. This version bundles eleven.

These read files you already have, and never use the network:

- `files` indexes plain-text and Markdown files from a local directory.
- `gutenberg` indexes Project Gutenberg books from a catalog file and a directory of book files.
- `wikipedia` indexes the articles of a Wikipedia dump file.
- `zim` indexes the articles of a Kiwix ZIM file.
- `feeds` indexes the entries of RSS and Atom feed files.
- `dump` indexes archives and data dumps.
- `caselaw` indexes court decisions from a local Caselaw Access Project mirror.
- `statutes` indexes the U.S. Code, the Michigan Compiled Laws and the Michigan Court Rules from their publishers' files.

These use the network:

- `crawl` fetches a list of web pages you name, over HTTP or HTTPS.
- `archive` indexes the metadata of Internet Archive items matching a search.
- `peer` copies documents from another dksearch node.

`crawl`, `archive` and `peer` are the only connectors that use the network. The `wikipedia`, `feeds`, `crawl`, `archive` and `peer` connectors are built by default and can be left out with `zig build -Dwikipedia=false`, `-Dfeeds=false` and `-Dcrawler=false` (the last one removes the three network connectors).

A separate administration interface (a dashboard with sources, storage and a live progress bar for a running import, import jobs and why items were skipped, counters, a query-testing page that shows ranking scores, and optionally starting and cancelling imports, and with `actions` on, running a check, a backup or the removal of a source from the Maintenance page) is served on its own address when the configuration has an `[admin]` table and credentials exist; see **admin-token**, **admin-password** and SECURITY CONSIDERATIONS. Something asked for on the Maintenance page while a job is writing is queued, ahead of the waiting imports, and runs when that job ends; a message says so, and the Jobs page lists what waits and can take it off the queue. Cancelling an import forgets the waiting imports, not queued maintenance.

# CONVENTIONS

Bold represents literal commands, options, and keywords.

Italic or uppercase placeholders represent values supplied by the user.

[item] means optional.

Relative paths are resolved against the current working directory.

Durations are in milliseconds. Sizes are in bytes.

# COMMANDS

download

Fetch public legal collections from the people who publish them. Nothing is fetched unless you run this.

Usage: dksearch download [NAME --dir FOLDER [--reporter NAME]... [--state CODE]... [--group NAME]... [--work KEY]... [--text] [--pdf] [--discover] [--plan] [--max-files N] [--yes]]

Without arguments it lists the collections, who publishes each and under what terms:

| Name | What | Read by the source kind |
|---|---|---|
| `uscode` | The United States Code, all titles | `statutes` |
| `michigan-laws` | The Michigan Compiled Laws | `statutes` |
| `michigan-court-rules` | The Michigan Court Rules, one PDF of every chapter | `statutes` |
| `ecfr` | The Code of Federal Regulations as it stands (GovInfo's eCFR) | `statutes` |
| `statutes-at-large` | Every volume of the Statutes at Large GovInfo has as XML | `statutes` |
| `public-laws` | The public and private laws of recent Congresses | `statutes` |
| `caselaw` | Court decisions from the Caselaw Access Project, for the reporters you name with `--reporter` | `caselaw` |
| `church-texts` | Church Fathers, councils, catechisms, canon law, liturgy, saints: 1,355 works, in editions dated 1930 or earlier | `files` |
| `state-codes` | The official codes of some states, for the states you name with `--state` (text files only) | `files` |
| `usuarium` | A catalogue of Latin liturgical books | `files` |
| `pubmed` | PubMed's citations and abstracts: the yearly baseline and its updates, about 80 GB | `journals` |
| `plos` | The full text of every PLOS article, one zip of about 10 GB | `journals` |
| `europepmc` | The full text of the Europe PMC open-access subset, about 175 GB | `journals` |

Without `--yes` it shows what it would fetch and changes nothing. Each collection goes in its own folder under `--dir`, and at the end it prints the source to add to the configuration. A run that is stopped goes on where it was, files that are already complete are left alone, and there is at most one request a second to the Michigan Legislature, as it asks.

Examples:

**Church texts** are found one work at a time: by searching the Internet Archive for public scans, or at CCEL, Project Gutenberg and Wikimedia Commons. Choose shelves with `--group` (part of a folder name, such as `liturgy`, `councils` or `saints`) or works with `--work` (a key, `*` allowed, as in `'anf-*'`). `--text` takes plain text where there is any, which is far smaller than PDF. `--discover` adds wider searches by author, whose results want checking. The very large Greek and Latin series (Migne) are only taken when a `--group` or `--work` names them. Without `--yes` or `--plan` nothing is asked of any site; `--plan` searches and names the files without fetching. The whole catalogue is tens of thousands of requests and many gigabytes: take a shelf at a time. A file already in the folder is never replaced, and `manifest.jsonl` there records where each came from.

**State codes** come from the collection Public.Resource.Org put on the Internet Archive (the *Official State Codes* link at law.resource.org): chiefly Arkansas, the District of Columbia, Georgia, Idaho, Mississippi and Tennessee, some of Colorado and New Mexico, and single items for a few other states. `--state all` also takes what names no state, such as the bulk set of state regulations. Name states by their two letters (`--state ga`), or `--state all`. `--pdf` takes each work's PDF as well as its text, which takes several times the space; give such a source `pdf_text = false` so that nothing is indexed twice. Page images are left, so what arrives is mostly text read from scans, with its mistakes. These are particular years' editions, not the law in force today.

**Journals.** `pubmed` needs the `curl` program and checks every file against NLM's MD5. `europepmc` needs `curl` and `gzip`; it comes over FTP from EMBL-EBI, which states no checksums, so a file is taken when it has the listed size and is a whole gzip file. These are large: run them under something that outlives your terminal, such as `systemd-run --user --unit=pubmed dksearch download pubmed --dir FOLDER --yes`. Run the command again later for new update files. Each article of PLOS and Europe PMC is under its own licence, which is kept with it.

`church-texts`, `state-codes` and `europepmc` are not offered on the **Legal downloads** page of the admin panel.

    dksearch download
    dksearch download church-texts --dir /srv/library --group liturgy --plan
    dksearch download state-codes --dir /srv/law --state ga --state tn --yes
    dksearch download uscode --dir /srv/law --yes
    dksearch download caselaw --dir /srv/law --reporter mich --reporter mich-app --yes

init

Write a starter configuration file, with a comment for every part. An existing file is never overwritten.

Usage: dksearch init [FILE]

Without FILE it writes `dksearch.toml` in the current folder.

Examples: dksearch init

serve

Open the index, listen on the address from the configuration, and answer requests until stopped by SIGINT or SIGTERM.

Usage: dksearch serve [--config FILE]

Options: --config FILE. Without it, built-in defaults are used (see CONFIGURATION), which listen on loopback only and have no sources.

Examples: dksearch serve --config /etc/dksearch/dksearch.toml

import

Run one source, or every enabled source, and add its documents to the index. Progress is recorded durably, so a run that is interrupted or fails resumes from its last saved position the next time the same source is imported. A source that completed starts over, and documents that have not changed are recognised and skipped.

Usage: dksearch import --config FILE (SOURCE | --all) [--prune] [--reread]

Arguments: SOURCE, the `name` of a `[[source]]` in FILE. A source with `enabled = false` is not run, and naming one is an error. **--all** runs every enabled source in file order. Exactly one of SOURCE or **--all** is required. **--config** is required, since sources are defined there.

Options: **--prune** also removes the source's documents whose items are no longer in the source, after a run that completed. The `files` connector treats a file that no longer exists (or is no longer a regular file) as gone; the `gutenberg` connector treats a book with no remaining local file as gone.

If the source itself cannot be read (the directory is missing or unmounted), nothing is removed; an empty `files` root counts as unreadable, since that is what an unmounted drive looks like. A folder inside the source that cannot be opened is reported and skipped. Without **--prune**, re-importing never deletes anything.

**How chat answers are shown.** `**bold**`, `` `code` `` and `#` headings are shown formatted; other text stays as the model wrote it. What stands between lines of three backticks is shown in a box exactly as written, coloured for common languages, with a **Copy** button where the browser allows copying (on this computer, or over https).

**Page references into a set of books.** If the data directory holds `pagerefs.json`, references such as "7 Plato: Laws 681d" (volume 7, page 681) in the formatted view of documents from the sources it names become links to that page of the volume's PDF. The file is `{"sources": ["name"], "volumes": [{"number": 7, "doc": "<document id>", "runs": [[first_pdf_page, last_pdf_page, pdf_minus_printed]]}], "starts": [{"doc": "<document id>", "volume": 7, "page": 20}]}`; `starts` gives a document that is part of a volume a link to where it begins.

**Unchanged files are not read again.** The `files` connector records each file's size and time when its documents are stored (with the source's settings and, for Markdown with `pdf_dir`, the original PDF's). The next import leaves such a file alone if every one of those documents is still held; they count as unchanged. Sources with `media` or `transcribe` are always read. **--reread** reads everything, for a file rewritten with the same size and time.

Examples: dksearch import --config dksearch.toml my-notes

Connectors that can say why they skipped something (currently `crawl`) add a line such as `web: skipped because: robots=3, http_status=2`.

The reasons are `robots` (disallowed by robots.txt, or robots.txt unreadable), `network` (could not connect, or timed out), `certificate` (a TLS certificate that did not verify), `http_status` (an answer other than success), `wrong_type` (not HTML or text), `too_large`, `encoding`, `no_text` (empty, or marked `noindex`), `redirect` (refused or looping) and `limit` (page or site limit, or an unusable URL) and `banned` (the site's domain is on the ban list: it is not contacted at all). They are also kept with each job and shown in the administration interface.

remove

Remove every document of the source named SOURCE from the index, the retained text and the document records, and forget the source's import history, so a later import of that name starts afresh. SOURCE need not be in the configuration file, which is the usual case after deleting a source from it.

With **--blocked** and no SOURCE it removes, from every source, the documents whose address is on a blocked domain of the configuration (`[filters]` `blocklist`, `blocklist_files` and `ban`, `[safe_search]` `ban_files`; a subdomain counts), the ones no search shows; stop **serve** first, since it needs the write lock.

Without **--yes** nothing is changed: it reports how many documents the source has, or with **--blocked** how many are on a blocked domain. Removal works in batches that are committed one at a time, and is safe to interrupt (SIGINT) or repeat: what was not removed yet is removed by the next run. The documents can be restored by importing the source again.

Usage: dksearch remove --config FILE SOURCE [--yes]

Arguments: SOURCE, the name the documents were imported under. **--config** is required because it names the data directory. **--yes** performs the removal.

Examples: dksearch remove --config dksearch.toml old-notes --yes

move

Hand a crawl source's documents to other crawl sources without fetching them again, for instance to split one large crawl into several by subject. Give the new sources their seeds files and add them to the configuration first. Each page goes to the **--to** source whose `seeds_file` lists the closest starting address: the same site (`www.` aside), then the most leading parts of the path in common, then the shorter starting address, then the order the sources are named in. A page whose site no destination lists stays where it is, as does one the destination already holds. Because a document's id is made from its source's name and address, the id is rewritten in the records, the retained text, the index and the vectors; the next crawl of the destination then finds the page unchanged rather than storing it twice. Thumbnails are made again when next shown.

Stop **serve** first, since **move** needs the write lock. Without **--yes** nothing is changed: it reports how many documents each destination would get. It works in batches and can be interrupted (SIGINT); run it again to finish. To undo it, move the documents back with a seeds file for the old source, or restore a backup.

Usage: dksearch move --config FILE SOURCE --to SOURCE [--to SOURCE...] [--yes]

Arguments: SOURCE, the name the documents are under now; it need not be configured. **--to**, a configured crawl source with a plain-text `seeds_file` (up to 64). **--config** is required. **--yes** performs the move.

Examples: dksearch move --config dksearch.toml bookmarks --to law --to science

test-source

Show what a source would give without storing anything: its connector runs, stops after 5 documents or 30 seconds, and the documents, what was skipped and why, and any problem (a wrong path, format or setting) are printed. A crawl source asks its sites for a few pages of its seeds. Exit status 0 when it gives documents, 4 when not. The Sources page of the administration interface has the same as a **Test** button.

Usage: dksearch test-source --config FILE SOURCE

rebuild

Delete the search index and rebuild it from the retained content and document records, without reading any source. Use it after deleting or losing `index.db`, after a version change, or after changing `index.tokenizer` (rebuild is the one command that recreates the index with a new tokenizer).

Documents whose text was not retained (`retain_text = false`) cannot be rebuilt and are reported as skipped; the next import of their source adds them again. It is safe to run again if interrupted. Searches made while it runs see a partial index, so stop **serve** first if that matters.

Usage: dksearch rebuild [--config FILE]

repair

Bring the stored documents of the crawl sources up to date with what the crawler does now, without fetching anything. A document keeps what it had when it was stored: a title with `&bull;` in it, an address with `./` or a tracking parameter in it (the crawler now tidies these, so the same page is fetched again under the tidy address and the index has it twice), no language.

**repair** decodes HTML entities in titles; for a document whose address is not tidy, removes it if the page is already stored under the tidy address and else moves it there (a new document id, the same text and record); and gives a page with no language one from the first part of its address (`/ja/`, `/zh-CN/`) or from its text: by script (Chinese, Japanese, Korean, Cyrillic, Arabic, Hebrew, Greek, Thai, Devanagari) or, for Latin letters, by how many of its words are the commonest words of French, German, Spanish, Italian, Portuguese, Dutch, Swedish, Danish, Polish, Turkish, Indonesian, Czech or Finnish (at least 30 words, 15% of them from one language's list and clearly more than from any other; English is not stated, since a page with no language is read as English).

The crawler does the same for the pages it stores. The work is done in batches, so it can be stopped and run again. A document whose text is not retained is left as it is.

Usage: dksearch repair [--config FILE] [--dry-run | --audit-languages]

Arguments: **--audit-languages** runs that language guess over the pages that state their own language and prints how often it agrees, and how many English pages it would have called another language (it reads only). **--dry-run** only counts what would be done, changes nothing and does not need `serve` to be stopped; without it the writers' lock is needed, as for **rebuild**.

check

Verify the stored data without changing it, and report. It runs SQLite's integrity check on `state.db`, `content.db` and `index.db`, checks the index's full-text structures, and then reads every document record's retained text and verifies it (decompression, recorded size and SHA-256), which catches damage SQLite's own check cannot see.

It reports records whose text was not retained, texts that no record refers to (harmless leftovers of interrupted imports), and whether the index matches the records. Files are opened read-only, nothing is upgraded or repaired, and a file that does not exist is reported as absent, not created, so it is safe while **serve** or **import** runs. It reads all retained text, so on a large collection it takes a while.

Usage: dksearch check [--config FILE]

Options: --config FILE. Without it the built-in defaults are used.

Examples: dksearch check --config dksearch.toml

backup

Write a consistent, verified copy of `state.db` and `content.db` (the only copies of what was imported) into the directory DIR, creating it if needed. Each database copy is a snapshot taken at one instant, made with SQLite's own copy mechanism, so it is safe while **serve** or **import** runs.

`state.db` is copied first and `content.db` second, so the copy of the content always contains every text the copy of the records refers to. The meaning vectors (`vectors.db`) follow when there are any. The copies are synced to disk and checked with SQLite's integrity check. It never overwrites: if either database is already in DIR it stops before writing anything. `index.db` is not copied, because **rebuild** recreates it.

DIR/settings then gets the configuration file, the seeds files of its sources (`seeds/NAME-FILE`) and the other files of `data_dir` (`data/`: accounts, credentials, the safe-search PIN, saved chats, projects), without databases, thumbnails or the lock. Links are not followed and files over 256 MiB are left out. The folder is readable by its owner only, since passwords and keys are in it. Not copied: the documents your sources read (keep those as you keep any files), files the configuration names that are outside `data_dir` other than seeds files, and the models of Ollama. An empty file `complete` is written last: a backup without it did not finish.

`[admin] backup_vectors = false` leaves the vectors out and `backup_settings = false` the settings, for this command and the administration interface alike.

Usage: dksearch backup [--config FILE] DIR

Arguments: DIR, the destination directory. Use a new directory for each backup.

Examples: dksearch backup --config dksearch.toml /backups/dksearch-2027-01-02

**From the administration interface.** With `backup_dir` set, the *Back up* card of the **Maintenance** page shows what a backup includes, about how much room it takes, what is free there and when the last one finished, and **Back up now** writes one into a new `dksearch-YYYYMMDD-HHMMSS` folder (UTC) under `backup_dir`. It is not started when there is not room for it. The options are on the **Settings** page under *Administration* and apply after a restart. With `backup_every` set to `daily` or `weekly` the running server makes one when the last finished backup is that old, trying again six hours after one that failed. Old backups are never deleted.

**Damage check and moving to another machine.** **check** (above) verifies the databases and every stored text. To move, make a backup, set up the new machine with the same paths for your documents, put your configuration file from `settings/` and the files of `settings/data/` back, and run **restore**.

restore

Recreate `state.db` and `content.db` (and `vectors.db`, if the backup has one and there is none yet) in `data_dir` from a backup directory DIR made by **backup**, then rebuild the search index from them. The files under `settings/` are not put back for you: copy what you need. The backup is checked first (SQLite integrity and every text against its record) and nothing is written if it is damaged.

It never overwrites: if `state.db`, `content.db` or `index.db` already exists in `data_dir` it stops before writing anything, so move the old files away or point `data_dir` at an empty directory.

Each file is written under a temporary name and renamed into place only once complete and verified, `content.db` first and `state.db` last, so a `state.db` in `data_dir` always belongs to a complete restore; an interrupted restore can simply be run again. It takes the same write lock as **import** and **rebuild**. Stop **serve** first if it uses the same `data_dir`.

Restoring and then rebuilding 286,047 Simple English Wikipedia articles took 2 minutes 20 seconds, and the restored index returned identical results.

Usage: dksearch restore [--config FILE] [--no-index] DIR

Arguments: DIR, a directory written by **backup**. **--no-index** skips the rebuild (run **rebuild** yourself before serving).

Examples: dksearch restore --config dksearch.toml /backups/dksearch-2026-11-14

admin-token

Create a new bearer token for the administration interface. It prints the token (`dks_` and 43 characters) to standard output, once, and stores only its SHA-256 hash in the secrets file (`admin.secrets_file`, mode 0600, replaced atomically). Any earlier token stops working at once, and sessions made with it end. Scripts send it as `Authorization: Bearer TOKEN`. The administration interface does not start until at least one credential exists.

Usage: dksearch admin-token [--config FILE]

admin-password

Set the administration password, the fallback for people using a browser. The password is read without echo and asked twice on a terminal, or as one line from standard input (so `dksearch admin-password < file` works); it is never taken from an argument or the environment. Only an Argon2id hash is stored. Changing it signs everyone out. On the sign-in page a person can enter either the password or the token.

Usage: dksearch admin-password [--config FILE]

api-key

Make, list or remove API keys. A key lets a program (or another dksearch) use the search API and see only the collections it was made for (see **COLLECTIONS AND API KEYS** under CONFIGURATION).

**add** prints the key (`dkk_` and 43 characters) to standard output, once, and stores only its SHA-256 hash in `data_dir/api-keys.toml` (mode 0600); the key can be limited to named collections (`--collection`, repeatable, each must be defined in the configuration) or made for every source (`--all`).

**list** shows each key's number (the first eight hex digits of its hash), name and collections, never the key. **remove** takes the name or the number. Keys are looked at again when the file changes, so a key made or removed with the server running works or stops within a second.

**--node** binds the key to a node (see NODE IDENTITY): it then works only with a signature of that node. **--rate** limits the key to that many requests per minute (fixed one-minute windows; over it the key gets 429 `rate_limited` with `Retry-After` until the minute ends); 0 or leaving it out means no limit. **list** shows the limit.

Usage: dksearch api-key add NAME (--all | --collection NAME ...) [--rate PER_MINUTE] [--node ID] | list | remove NAME_OR_ID [--config FILE]

Examples: dksearch api-key add laptop --collection books --collection docs

check-config

Load and validate FILE exactly as **serve** and **import** would, including the options of every source (enabled or not), report the result, and exit without starting anything or touching any data.

Usage: dksearch check-config FILE

Examples: dksearch check-config dksearch.toml

## chant2musicxml

Usage: dksearch chant2musicxml FILE.gabc [OUT.musicxml]

Writes Gregorian chant as modern notation in MusicXML, which MuseScore opens: pitches, clefs, flats, the mora and the bars. Other rhythm signs, liquescence and adiastematic neumes are not carried over. A file that is there already is not written over.

## score

Usage: dksearch score [--columns N] [--paper letter|half|a4] [--out FOLDER] FILE...

Sets chant (`.gabc`) or a score MuseScore opens (`.musicxml`, `.mxl`, `.mscz`) to the width of one to four columns, and writes `NAME-1.svg`, `NAME-2.svg` and so on, one a sheet, with `NAME.pdf`. It needs `lualatex`, `pdfinfo` and `pdftocairo`; Gregorio and GregorioTeX for chant; and for the rest MuseScore (a `MuseScore*.AppImage` in your home folder, or `mscore`), with `xvfb-run` where there is no display. A `.gabc` file can hold TeX of its own, which is run, with shell escape off: use files you trust.

# OPTIONS


## Global options

-h, --help
: Print usage to standard output and exit with status 0.

-V, --version
: Print `dksearch VERSION` to standard output and exit with status 0.


## Command options

--config FILE, --config=FILE
: Used by **serve**, **import** and **rebuild**. Load FILE instead of the built-in defaults. The file replaces the defaults for every key it sets; unset keys keep their defaults. Given more than once, the last one wins.

Option interactions and precedence

There are no environment variables or other configuration sources. Configuration comes only from the file named by **--config**, or from the defaults.

--all
: Used by **import**. Run every enabled source.

# OPERANDS

SOURCE
: **import** takes one SOURCE, the name of a configured source, unless **--all** is given.

FILE
: **check-config** takes exactly one FILE, a path to a TOML configuration file. `-` (standard input) is not supported.

# INPUT

Configuration files are TOML (1.1, with 1.0 files accepted) in UTF-8, at most 1048576 bytes. Larger files are refused before parsing.

HTTP requests are described in dksearch-api(7).

# OUTPUT

Standard output

**--help**, **--version** and the `ok` line of **check-config** (`FILE: ok`). Nothing else is written to standard output.

Standard error

All diagnostics, each prefixed `dksearch: `. **import** and **rebuild** write their one-line result to standard output. **serve** writes a startup line giving the address and index path, and `stopped` after a graceful stop.

If the configuration has an `[admin]` table it also reports that the administration interface is serving, or why it was not started (no credentials, unreadable secrets file, address in use). Request logging is off unless `access_log` is set; see PRIVACY. The format of diagnostic lines is not stable.

# EXIT STATUS

| Status | Meaning |
|---|---|
| 0 | Success, including a normal stop of **serve** by SIGINT or SIGTERM, and an **import** in which every run source completed. |
| 1 | The server stopped on an unexpected error after starting, an **import** run did not complete (it failed, or was cancelled by a signal), or **check** found damage. The run's state and any resume position are recorded. |
| 2 | Invalid command-line usage, including naming a source that does not exist or is disabled. |
| 3 | Configuration error: syntax error, unknown key, wrong type, out-of-range value. |
| 4 | I/O or resource error: another **import**, **rebuild** or **remove** is running on the same data directory, configuration file unreadable, data directory or index cannot be created or opened, address cannot be bound, a backup could not be written or verified or would overwrite an existing file. |

Termination by an unhandled signal (for example SIGKILL or SIGHUP) has the usual status of that signal.

# ENVIRONMENT

No environment variables are consulted by dksearch itself.

# FILES

dksearch.toml (any name, passed with **--config**)
: Configuration file. There is no default search path.

*data_dir*/index.db
: The search index (SQLite, written in WAL mode), with companion files `index.db-wal` and `index.db-shm` while open. *data_dir* is `storage.data_dir`, default `data`, created with parents if missing. The index is derived data: delete it freely and run **rebuild**.

*data_dir*/api-keys.toml
: The hashes of the API keys, with their names and collections. Mode 0600; a file that others can read is refused (no key works until it is fixed). Created by **api-key add**.

*data_dir*/admin-secrets.toml
: The administration credential hashes (default location; see `admin.secrets_file`). Mode 0600. Created by **admin-token** or **admin-password**. Back it up with your other secrets; losing it just means creating new credentials.

*data_dir*/state.db
: Document metadata and provenance, and the record of import runs with their resume positions. This is source-of-truth data: it cannot be rebuilt from anything else. Created by **import**. When a newer version of dksearch upgrades its layout, the old file is first copied to `state.db.pre-vN`.

*data_dir*/stop-import
: Left by the administration interface to stop an import that was started on the command line, which removes it.

*data_dir*/content.db
: The retained text of imported documents, compressed, with a checksum for each. Also source-of-truth data. Created by **import**. Upgraded the same way as `state.db`.

**Anthologies, and your own labels** (kind `files`). Three options, all off unless set:

- `split_by_outline = "folder; folder"` (`.` for every folder): a PDF under these folders whose bookmarks name its works is indexed as one document per work, with the page numbers of the PDF. A work starts at a bookmark of the first level, at one with its own "Title Page", or under an author's name in capitals. Introductions, prefaces and notes become documents of their own, labelled as an editor's and `role:secondary`; the rest is `role:primary`. A PDF without such bookmarks stays whole. Needs `pdf_text` and the `pdftohtml` program. It does not apply to Markdown made from a PDF.
- `catalog = "FILE"`: your own labels, one rule a line, `folder or file | key=value; key=value`, with paths as inside the source. Keys: `title`, `author`, `year`, `language`, `tradition`, `role` (`primary` or `secondary`), `material`, and the word `checked`. All matching rules apply and the longer path wins. The next import applies changes. If the file cannot be read, nothing is imported.
- `file_names = true`: a file named `Title (1882) Author.pdf` gets that title, year and author. The catalog overrides it.

Search with `tradition:catholic`, `role:primary` or `material:council`, and `-role:secondary` to leave editors' matter out.

# CONFIGURATION

Search paths and precedence

A single file named on the command line, or the built-in defaults.

Configuration format
    [server]
    address = "127.0.0.1"
    port = 8080
    request_timeout_ms = 10000
    max_connections = 256

    [admin]
    port = 8081

    [storage]
    data_dir = "data"

Configuration keys
| Key | Type | Default | Description |
|---|---|---|---|
| server.address | String | 127.0.0.1 | IPv4 or IPv6 address literal to listen on. Host names are not accepted. |
| server.port | Integer | 8080 | TCP port, 1-65535. |
| server.max_header_bytes | Integer | 8192 | Largest request head accepted, 1024-65536. Larger requests get status 431. |
| server.request_timeout_ms | Integer | 10000 | Time allowed to receive a complete request head, and the idle time allowed between requests on a kept-alive connection. 100-600000. |
| server.write_timeout_ms | Integer | 10000 | Time allowed to send one response. 100-600000. |
| server.max_connections | Integer | 256 | Simultaneous connections, 1-65535. Further connections are closed immediately. |
| server.max_requests_per_connection | Integer | 100 | Requests served on one connection before it is closed, 1-10000. |
| server.shutdown_grace_ms | Integer | 5000 | On SIGINT or SIGTERM, how long requests already being handled may take to finish, 0-600000. |
| server.access_log | String | none | `stderr` or a file path (appended to): write one line per request to the public listener's access log. Off when absent. See PRIVACY for exactly what a line holds. |
| admin.* | - | - | The administration listener accepts the same keys as `server.*` (default port 8081, loopback) and the keys below. It must not share an address and port with `server`. |
| admin.secrets_file | String | `data_dir`/admin-secrets.toml | File holding the credential hashes. Must not be readable by group or others. |
| admin.session_idle_minutes | Integer | 30 | A sign-in session ends after this much inactivity, 1-1440. |
| admin.session_max_hours | Integer | 8 | A sign-in session ends this long after it began, however active, 1-168. |
| admin.actions | Boolean | false | Let the administration interface start and cancel imports of configured sources, run the maintenance operations check, backup and remove-source (never rebuild or restore, which replace files the server is using), and add, edit, enable, disable and delete sources by rewriting the `[[source]]` tables of the configuration file (the server must have been started with `--config`; the file is validated as a whole first, the previous version is kept as `FILE.bak`, and the change takes effect at once without a restart). Off: the interface is strictly read-only. |
| admin.backup_dir | String | none | A folder you control where the administration interface may write backups (a new `dksearch-DATE` subfolder per backup; see **backup**). Unset: backups from the interface are off (the `backup` command works regardless). The interface never writes anywhere else, and there is no way to give it another path. |
| admin.backup_vectors | Boolean | true | Backups include `vectors.db`. |
| admin.backup_settings | Boolean | true | Backups include the configuration, seeds files and the other files of `data_dir`. |
| admin.backup_every | String | "off" | `"daily"` or `"weekly"`: the server makes a backup by itself into `backup_dir`. |
| admin.zim_dir | String | none | A folder you control where the administration interface may download ZIM files from the Kiwix library (ZIM files page: search, confirm, download; verified against the library's SHA-256 before it gets its name; interrupted downloads continue). Unset: downloads are off. Needs `admin.actions`. Add the file afterwards as a source of kind `zim`. Before a download the page shows the free space in the folder, and a file that does not fit (its size, less what is already fetched, plus 256 MiB to spare) is refused with the numbers. When the file is verified and the server has a configuration file it can edit, the file is added as a `zim` source named after it (`wikipedia_en_all_maxi_2026-01.zim` becomes `wikipedia-en-all-maxi`, numbered if taken) and applies at once; importing it is still a separate step you start. |


The **ZIM files** page of the administration interface browses the Kiwix library like the Kiwix desktop application: filters for language (with names and counts) and category, pictures (any, with pictures, text only), videos and sort order (newest, title, smallest, largest; within the page shown), then a confirmation that shows the free space before the download.

Nothing is asked of the library until Show is pressed. Links to library.kiwix.org, the plain download listing and the form for adding a file already in the folder are always shown, and are all that is shown when the library cannot be reached.
| admin.cookie_secure | Boolean | false | Add `Secure` to the session cookie. Set it when a reverse proxy serves the interface over HTTPS. |
|---|---|---|---|
| search.fuzzy | String | auto | Typo tolerance without anyone asking for it: `auto` repeats a search that finds fewer than three results with every word of four or more letters also matching words one typo away (and tells the person, with a link to search exactly as typed); `always` does that for every search; `off` leaves it to `word~` in the query. See SEARCH SYNTAX. |
| search.query_syntax | String | advanced | `advanced`: the query language (AND, OR, NOT, parentheses, `-word`, `prefix*`, `word~`, `"a b"~5`). `simple`: every word is plain text and only quotes make a phrase, as in earlier versions. |
| search.title_weight | Integer | 10 | How much a match in a title counts when ranking, compared with one in the body (1-1000). |
| search.body_weight | Integer | 1 | The same for a match in the body (1-1000). |
| search.recency_boost | Integer | 0 | Newer documents rank up to this many percent higher, 0-1000 (0 = off). A document's date is when it was modified or published, otherwise when it was indexed. The boost shrinks smoothly with age: it halves for every `search.recency_half_life_days`. |
| search.recency_half_life_days | Integer | 365 | Age in days at which the newer-first boost has halved, 1-36500. |
| search.spelling_file | String | none | A word list, one word a line (lines starting with `#` are comments), the everyday words first. When set, the search and chat boxes offer spellings for words not in the list; see SEARCH FEATURES. Read at start. |
| search.dictionaries | String | none | A search filter that picks your dictionaries (`tag:dictionary`, `source:NAME`), at most 200 bytes. Chat quotes them when asked what a word means; see CHAT AND WRITTEN ANSWERS. |
| search.stop_words_file | String | none | A file of stop words: one word per line (or several separated by spaces or commas; lines starting with `#` are comments). These words are left out of searches (`the history of Rome` searches `history` and `Rome`) unless the search would be left with nothing; words inside quotes are never dropped. It is applied when a search is read, not to the index, so changing the file needs only a restart, not a rebuild. Letter case is ignored for ASCII letters. |
| search.synonyms_file | String | none | A file of synonym groups: one group per line, members separated by commas (`car, auto, motor car`). A plain word of a search then also matches the other members of its groups (a member of several words matches as a phrase). Applied when a search is read, so no rebuild is needed. A line with fewer than two members, or a quote in a member, stops the server at start with the line number. |
| search.default_collection | String | (none) | A collection the search page searches when the visitor has ticked no source; the page says so and links to *Search all sources* (`sources=all`, kept when paging). Ignored for a visitor who cannot see all of it. The API is not affected (it searches every source the caller may see unless `source` is given). Must name a defined collection. Read at start. |
| search.peer_cache_seconds | Integer | 30 | How long (seconds) a peer's good answer is reused when the same question (query, kind, page size) is asked again, so repeating a search or coming back to it does not ask the peers again. Only answers that worked are kept (at most 200); a peer's own changes show after this time. 0 turns it off. Read at start. |
| search.retrieve_cache_mb | Integer | 128 | Memory (MiB) for the passages of recently retrieved documents (and the page maps of PDF copies), kept between `/api/v1/retrieve` requests so asking about the same documents again does not read and split them again. An entry is replaced when its document changes. 0 turns the cache off. Read at start. |
| search.chunk_index_min_kb | Integer | 64 | Documents with at least this much text (in KiB) also get their passages (chunks of about 1200 characters, cut at paragraphs and headings) indexed, so `/api/v1/retrieve` can find a passage inside a very large document such as a book. 0 turns it off. Applies to documents imported or rebuilt after it is set (`dksearch rebuild` fills the passage index for existing documents). The passage index holds only the words, not a second copy of the text. |
| search.query_timeout_ms | Integer | 5000 | Longest a search may run, 0-60000 milliseconds (0 = no limit, which is not recommended). Very common words over a very large index take seconds to rank, because every matching document is scored; a search that runs past this is stopped and answers HTTP 503 `search_timeout` ("try more specific words") instead of tying up a connection until the connection's own deadline (`server.write_timeout_ms`) cuts it off. Keep it below that deadline. |
| search.regex | Boolean | true | Offer the regular-expression filter on the public search page and API, and on the administration query-testing page. It needs `content.db` (it reads the stored texts), so it is off until something has been imported; restart after the first import. See the notes below. |
| search.regex_max_pattern | Integer | 200 | Longest regular expression, in bytes, 1-2000. |
| search.regex_max_candidates | Integer | 200 | Most candidate documents whose text is checked per query, 1-10000. |
| search.regex_budget_ms | Integer | 500 | Wall-clock budget for one regex query, 10-60000 milliseconds. When it runs out the results so far are returned and marked as possibly incomplete. |
| search.regex_max_steps | Integer | 100000 | Matching steps allowed per document, 1000-10000000. A pattern that exhausts them on several documents is refused as too complex. Only patterns that need the backtracking engine (back-references, look-around, atomic groups, possessive quantifiers) can: the others run in linear time, so `(a+)+$` is no longer a problem. |
| search.regex_concurrency | Integer | 2 | Regex queries that may run at once, 1-64; others wait a moment and then get "busy" (HTTP 429). |
| index.tokenizer | String | `unicode61` | How text is split and normalised: `unicode61` (case and diacritics folded) or `porter` (the same, plus English stemming, so "running" matches "run"). The index keeps the tokenizer it was built with; after changing this setting **serve** and **import** refuse the old index until **rebuild** recreates it. |
| storage.data_dir | String | data | Directory for the index and other state. Must not be empty. |
| source | Array of tables | none | Optional. Each `[[source]]` defines one connector instance; see Sources below. |


Sources

The administration interface has a Settings page for the `[search]`, `[server]` and `[admin]` settings that are safe to change from it (typo tolerance, query syntax, time limit, regex limits, addresses and limits of the public server, session lengths, backup folder). A save is checked as a whole before it is written, keeps the old file as `.bak`, and applies after a restart. Sources have a labelled field for every option on their own pages.

Each `[[source]]` table has these keys. Any other key is an option of the connector named by `kind` and is validated by it, so a misspelled option is an error.

| Key | Type | Default | Description |
|---|---|---|---|
| name | String | required | Unique name, 1-64 characters of `a-z`, `0-9`, `_` and `-`, starting with a letter or digit. Resume positions are kept per name, and it becomes the `connector` of each document, so renaming a source makes it start afresh and its old documents stay under the old name. |
| kind | String | required | Connector type. This version knows `files`, `gutenberg`, `zim`, `wikipedia`, `feeds`, `crawl` and `archive` (the last four only in builds that include them). |
| enabled | Boolean | true | A disabled source stays in the file but is never run. |
| retain_text | Boolean | true | Keep each document's text so the index can be rebuilt without reading the source again. Set false for a source whose terms forbid keeping its text; its documents are then skipped by **rebuild**. |
| rights | String | connector default | Override the redistribution flag (`unknown`, `allowed`, `restricted`, `forbidden`) of every document from this source. Defaults are conservative guesses, not legal advice; the decision is yours. Only documents that are added or changed afterwards pick it up; unchanged ones keep the flag they were stored with. |
| boost | Integer | 100 | How much this source's results count in the ranking, in percent, 1-1000. 100 changes nothing; 150 ranks its results half as high again, 50 halves them. It multiplies the relevance score, so it reorders results by relevance (and the relevance part of other orders) but does not add or hide anything. Settable from the source's page in the administration interface. |
| preferred | Boolean | false | Chat draws from this source first, when its passages are on the question (see **Preferred sources**). Search results are not affected. Settable from the source's page in the administration interface. |
| schedule | String | none | Import this source again by itself while `serve` runs (needs `admin.actions = true`): `hourly`, `daily`, `weekly`, or a number with `m`, `h` or `d` (`30m`, `6h`, `2d`; from 10 minutes to a year). It is counted from when the source's last import started; a source that never ran is due at once, and one that failed is tried again after one interval. Only one import runs at a time, so when several are due the one longest overdue goes first and the others wait. Imports started this way resume like any other and are listed on the Jobs page. Without it, import by hand or with a timer (`docs/deploy/README.md`). An import that was stopped because `serve` was stopped (or that was running when it crashed) is picked up again at once, from where it stopped, when `serve` next runs; one you cancelled yourself, or one that failed, waits its interval. |
| prune | Boolean | false | After an import the server ran to the end, remove the documents whose files are gone (kinds `files` and `gutenberg`; other kinds remove nothing). Nothing is removed when the folder is empty or missing, or when more than a tenth of the source and more than 50 documents look gone; the Jobs page then says so, and `dksearch import --prune NAME` removes them. |


Kind `files` indexes `.txt` and `.md` files (and `.pdf` files with `pdf_text`; extensions are case-insensitive) under a directory, including subdirectories:

| Key | Type | Default | Description |
|---|---|---|---|
| path | String | required | The directory to index, absolute or relative to the working directory. |
| max_file_bytes | Integer | 4194304 | Largest file accepted, 1-67108864. Larger files are skipped, never truncated. |
| language | String | none | Language tag stored on every document, such as `en` or `pt-BR`. |
| pdf_text | Boolean | false | Also index `.pdf` files, by running the external program **pdftotext** (package `poppler-utils`; on Ubuntu `sudo apt install poppler-utils`). See below. |
| media | Boolean | false | Also index audio and video files by their tags, through the external program **ffprobe** (package `ffmpeg`; on Ubuntu `sudo apt install ffmpeg`). See below. |
| office | Boolean | true | Also index Word (`.docx`), Excel (`.xlsx`), PowerPoint (`.pptx`), OpenDocument text, spreadsheet and presentation (`.odt`, `.ods`, `.odp`) and `.epub` files by their text and their own properties. No outside program is needed. See below. |
| code | Boolean | false | Also index source code and configuration files as text (`.zig`, `.c`, `.h`, `.cpp`, `.rs`, `.go`, `.py`, `.js`, `.ts`, `.java`, `.sh`, `.sql`, `.toml`, `.yaml`, `.json`, `Makefile`, `Dockerfile` and many more). The file name is the title; each file gets the tags `code` and its language (`tag:python`) and a `code_language` field. Directories named `node_modules`, `vendor`, `build`, `dist`, `target`, `zig-out` and `__pycache__` are not entered; hidden files and folders never are. The size limit and the UTF-8 check apply as for text files. |
| html | Boolean | false | Also index `.html` and `.htm` files as web pages. See below. |
| pdf_workers | Integer | 4 | How many **pdftotext** programs run at once, 1-32, a few files ahead of the one being indexed. Raise it for a large library (a few below the number of CPU cores); each worker can hold up to `max_file_bytes` of text. The results are the same for any value. |
| max_pdf_bytes | Integer | 536870912 | Largest PDF file accepted, 1-8589934592 (8 GiB); larger ones are skipped. The file is read by **pdftotext** itself, so this is not memory held by dksearch, only a bound on what one file may cost. |
| pdf_timeout_seconds | Integer | 120 | How long **pdftotext** may take on one PDF, 1-3600. A file that takes longer is refused. Raise it for very large books. |
| serve_originals | Boolean | false | Let the document viewer offer the original file of each document from this source, so the browser can open it. See below. |
| folder_tags | Boolean | false | Tag each document with every folder it is in: lower case, without a leading number, spaces and marks as hyphens (`04_Roman_Catholic` is `tag:roman-catholic`). |
| extensions | String | (all) | Read only files whose names end this way (split by spaces, commas or `;`, as in `epub docx`). It narrows what the other options take; it adds nothing: `pdf` still needs `pdf_text`. |
| exclude | String | none | Names of files and folders to leave out, separated by `;`. |
| file_names | Boolean | false | Read title, year and author from names such as `Title (1882) Author.pdf`. |
| split_by_outline | String | none | Folders (separated by `;`, `.` for all) whose PDFs hold many works: each one named in the bookmarks becomes its own document. |
| pdf_dir | String | none | For Markdown made from PDFs: the folder of the originals, whose author, keywords and dates are used. |
| markdown_images | Boolean | true | With `images`: also index the pictures written into Markdown. |
| markdown_image_min_px | Integer | 200 | Such pictures with a shorter side under this are left out, 1-10000. |


PDFs with `pdf_text = true`: each PDF is read by `pdftotext -layout` and the text is indexed with the page breaks kept as blank lines. A PDF with no text layer (a scan) is skipped and counted as `no_text`; damaged or encrypted ones are refused.

The program runs with a `pdf_timeout_seconds` limit per file and its output is limited by `max_file_bytes`; several run at once (`pdf_workers`); a PDF itself may be up to `max_pdf_bytes` (512 MiB by default). If **pdftotext** is not installed the source fails with a message saying so. This only reads the text layer: it keeps no page numbers or structure, and it does no OCR.

Tools such as MinerU or Docling convert PDFs far better (tables, formulas, scans); their Markdown output can be indexed as ordinary `.md` files with this same connector.

Markdown from a converter may carry its pictures inline as base64 (Docling's embedded image mode). Such a file is read up to 512 MiB; the pictures are taken out before `max_file_bytes` is applied to the text, and with `serve_originals` they are shown from the file, so the original PDF is not needed.

Each such picture is also indexed as a picture of its own (`markdown_images`, default true), found by the Images button, by search by image, and by the lines next to it in the book (where captions are). Its page links to the book. Pictures whose shorter side is under `markdown_image_min_px` pixels (default 200) are left out, as are more than 5,000 in one book. Showing them needs `serve_originals`. They get no vectors from `embed`.

CHAT. Asking for an answer (`/chat`, the **Chat** button beside Images, Video and the rest, or *Also write an answer* on the search page) opens a conversation screen: each question and answer in turn, each answer with its own sources, and a box for the next question.

**Watching an answer.** With JavaScript your question appears at once, then what the server is doing, then the answer as the model writes it; the finished page, with its sources, loads after. Without JavaScript the page loads when the answer is done. A proxy in front must not buffer `/chat/live`.

Downloads run beside imports and other work. The dashboard's **Background imports** card says how imports share the machine when something else wants it (they get all of an idle one), and whether each downloaded ZIM file is imported at once. What is downloading and waiting is kept in the data directory and taken up again after a restart.

An account may be refused the chat or fuller answers, and may be let into the administration pages: for everything (an administrator), for imports and downloads, for safe search, or for the accounts of ordinary users. It signs in there with its name and password; the owner leaves the name empty. Sources, settings, models, access and maintenance are for administrators alone.

Diagrams are drawn only when **With diagrams** is ticked (`draw=1` in the API).

In a fuller answer each sentence from the documents carries a mark: **In source** (its words are in the passage it cites), **Check source** (the passage cited does not clearly say it) or **No source**; the model's own part is marked **Model knowledge**. The marks compare words. They do not judge whether a claim is true, and cannot tell that a source contradicts it.

The administration interface has a **Chat test** page, which shows an answer with the passages the model was given and how long it took, and an **Open the search page** button.

**Fuller answer.** An answer is normally short and says only what the retrieved passages say. Tick **Fuller answer** (or add `full=1` to `/api/v1/answer`) for a longer one: up to 14 passages, at most three from one document, compared and drawn together with their numbers, followed by a part headed *From the model's general knowledge*, which is not from your documents and has nothing to check it against. It takes several times as long. The second part may hold a diagram, as text or as SVG; SVG is shown as a picture, which can run no script. How good a diagram is depends on the model.

On the panel, **Import** while another import runs puts the source in the queue; the API answers 409 `already_running` instead.

**Sources that are not searchable yet.** Adding a source does not read it: an import does. The **Sources** page says for each whether it is importing, waiting, not imported yet, not found on disk, or imported with nothing kept and why, and has an **Import** button for each; it and the **Jobs** page offer to import every source that has not been, one after another.

The **ZIM files** page lists each title once with its editions under it (full, text only, introductions only), can show only complete collections or only single subjects, shows the newest version unless older ones are asked for, marks what waits or downloads, removes a downloaded file, and says whether what is queued will fit. Downloads go to the one folder `zim_dir`; a ZIM source can read a file from any folder, so when a disk fills, point `zim_dir` at another and the files already there keep working. When nothing in the Kiwix library matches what is typed on the **ZIM files** page, dksearch lists the files that have words close to it, so that a slip of the keys still finds them.

An unsaved conversation is held in memory, its last 30 exchanges, until the server restarts. With JavaScript each answer is added to the page where you are, without reloading it.

**Accounts.** To let others use the server, add them on the **Users** page of the administration interface (needs `actions = true` under `[admin]`). For each you choose the sources they may see, how many chats they may save, how many questions one chat may have, and whether safe search applies. They log in with their name at `/login`; their chats are listed beside the conversation, apart from yours and from each other's. On the same page you set the shortest password, and whether people may register themselves at `/register` (with your approval of each, or without) and what a new account may see. Press **Require a login** there, or set `[access] anonymous_collections`, or visitors who are not logged in still see every source. Whoever runs the server can read the saved chats. Over a network, serve the pages over HTTPS.

**Checking the passages.** Passages are found by their words, so a question about the rosary can bring up a cartoon that has one. With `check_passages = true` under `[answers]` (or **Check passages before answering** on the Settings page), the model is first shown each passage's title, source and opening and asked which are about the question; the rest are dropped before it answers. It costs a second, shorter call to the model. If the reply cannot be understood, or rejects every passage, all are kept. Search results are not affected.

**Three kinds of answer.** The chat offers **Strict** (short, what the passages say), **Balanced** (more passages, compared and connected, nothing added; `mode=balanced`) and **Fuller** (then the model's own knowledge, marked as such; `mode=full`).

**Reasoning as a philosopher.** **Reason as**, under the question box, has the model examine the question as Socrates, Plato, Aristotle, Cicero, Augustine, Thomas Aquinas or Immanuel Kant would (`thinker=socrates`, `plato`, `aristotle`, `cicero`, `augustine`, `aquinas` or `kant`, also on `/api/v1/answer`). It works with every answer mode, stays for later questions until changed, and does not relax the rules on sources: what a model says in their manner is not a quotation from them, nor proof of what they held.

**Devil's advocate.** The mode **Devil's advocate** (`mode=against`) argues the strongest case against the position you state, or the side your question leans to, even when you are right: it names that position, gives the objections, and ends with what you must answer. It searches your library for the other side's words as well, and marks each sentence that names no source. Like general chat it is ticked per account, off until then, and not offered to visitors. **Reason as** works with it too.

**Attaching files.** Someone signed in, whose account may attach files, can add up to five text, Markdown, SVG, PNG or JPEG files (10 MB each) to a chat. The chat answers from them as well as from the library and cites them as *file attached to this chat*; of a long text, the parts sharing words with the question are used, and SVG is read as text. Pictures need a model that sees (such as gemma4). The files are kept beside the account's chats, are not indexed, and go when the chat or account is deleted; one attached and never asked about stays until the account is removed. An administrator also gets **Add to my library**, when `library_folder` under `[answers]` names a folder: the file is copied there, and becomes searchable when a files source covering that folder is next imported.

**Preferred sources.** A source ticked as preferred (`preferred = true`, or the box on its page in the administration interface), for instance the Bibles and catechisms you hold to, is searched by itself as well, and up to half of the passages given to the model come from preferred sources, ahead of the rest, when they match the question at least half as well as the best passage found anywhere. Prefaces and notes that are marked as an editor's do not go first. Sources not picked for a question, or not allowed to the caller, stay out. Search results are not affected.

**Where a passage came from.** Each source of an answer, and each checked sentence of a fuller one, has a badge: *My documents* (a files source or an attached file), *ZIM*, *Web* (a crawl) or *Other*. Pointing at it names the source.

**Tags in chat.** The model is shown the tags the index holds (the 60 most used) and may narrow a question to one, when the question plainly asks for that kind of document ("what did the church fathers say about…"). Passages found under the tag and passages found without it then take turns, so a wrong tag cannot hide the answer, and the page says which tag was looked at first. Because the list of tags is of everything indexed, no tag is chosen for someone limited to some sources or with safe search on. Tags are searched in the index only, so a narrowed question leaves ZIM files out.

**Weighing sources.** Pages that only list a forum's questions are not used for answers. Passages from question-and-answer sites are labelled as forum posts, and the model is told that a book, official text or reference work counts for more.

**Picking passages.** Words that only say what is being asked (*what did X teach about Y*) are not searched for. A page whose title is the thing asked about counts for up to twice as much. A forum's index of questions and a wiki page's copy in another language are passed over.

**Speaking a question.** Someone signed in has a microphone beside the question box. The browser records up to 30 seconds, `/chat/dictate` passes the sound to the model of `[answers]` on this machine (it needs one that takes sound, such as gemma4), and the words are put in the box to be read over before sending. Nothing is sent to an outside speech service and the recording is not kept. Browsers offer the microphone only to pages opened on this machine (`127.0.0.1`) or over HTTPS. The button is not shown where the browser cannot record.

**Answer modes.** **Strict**, **Balanced**, **Fuller** and **General chat** (`mode=general`), which uses the library when it helps and answers from the model's own knowledge when it does not, marking each sentence that names no source. An administrator ticks, per account, which may be used and which a new chat starts in. General chat is off for an account until ticked, and is not offered to visitors without one.\n\n**Settings and profile.** Someone signed in has a **Settings** link at the foot of the chat list: the mode a new chat starts in, diagrams, log out, and a **profile** of things to keep in mind about them, one a line. It is off until ticked, kept as TOML beside the account's chats, and given to the model only to choose tone and emphasis, never as a source. **Suggest from my recent chats** has the model propose lines; nothing is kept until **Save**.\n\n**Attachment limits.** Each account has a most number of attached files (200) and a most space (100 MB).\n\n**Sources the chat leaves alone.** A library may hold things that are good to search and poor to answer from. `leave_out` under `[answers]` (or **Sources to leave out of answers** on the Settings page) names sources, separated by `;`, a `*` at the end matching the rest: `leave_out = "anime-*; xkcd-*"`. Answers draw on them only when the person picks them under **Answer from**. Search is not affected.

**Saved chats.** With `save_chats = true` under `[answers]` (or **Keep my chats** on the Settings page), the signed-in owner's conversations are kept in `chats/` in the data directory and listed under **Past chats**, where each can be renamed or deleted. It keeps up to 2000 conversations; past that the oldest makes room. Visitors' questions are never saved. The files hold questions, answers and cited passages; **backup** does not copy them.

**Citations.** `/citations` shows a citation cheat sheet and a form that drafts a citation for a book, article, web page or court case in Indigo (legal), APA, MLA or Chicago style. The source panel of an answer links to it, and shows how to cite a source that is law. It only sets out what was typed, so check each citation before using it.

**Sound and video.** With `media = true` and `serve_originals = true` on a files source, the page of an audio or video document plays it in the browser, and you can skip ahead: the file is sent in the parts the player asks for. Whether a format plays is up to the browser (MKV, AVI and WMA often do not). Files larger than `max_file_bytes` are not served.

**E-books.** A files source with `office = true` (the default) also indexes MOBI, AZW, AZW3, FictionBook (`.fb2`, `.fbz`, `.fb2.zip`) and comic archives (`.cbz`, `.cbt`, `.cb7`; found by their title, as they have no text) beside EPUB. With `serve_originals = true`, the page of any of them has **Read in the browser**: one part of the book a page, with its contents, pictures and basic formatting, and no scripts. The book's own style sheets and fonts are not used. CBR comics and books locked with DRM cannot be read. The reading is done by the vendored ebook-zig library.

The model first rewrites a follow-up as a question that stands alone, using the last three exchanges, and fresh passages are fetched for it. Up to six exchanges of 64 conversations are held in memory, and are gone when the server restarts. A conversation is given back only to a visitor who may see the same sources.

An answer is tinted by source only while its side panel is open; warnings about dissents, headnotes and courts show always.

PASSAGE RANKING. Passages are found by the question's words. With `[embeddings]` set, the best of each document are also compared with the question by meaning, at the time of asking (no `embed` pass is needed for this), and the two orders are merged. Passages that are mostly footnotes, and the editors' head matter of court cases, go last, as are pages from the index of a book, and one document takes at most a third of the places while others have something to offer. Text that another edition or copy already gave is not given twice.

SOURCES OF AN ANSWER. The button at the top right, or *Check the sources* under an answer, opens the panel. In an answer each number such as [1] opens a panel at the side with the passage it names, its page, and, when the PDF is at hand, a picture of that page and a link that opens the PDF there.

With `pdf_dir` set, an import also gives Markdown the author, keywords (as tags, those of 40 characters or fewer, up to ten) and subject of its PDF, read with **pdfinfo**; Markdown from a converter keeps none of them itself. The PDF is the document itself, or for `name.md` the `name.pdf` in the same folders under `pdf_dir` (a `files` option; without it, beside the Markdown). It needs `serve_originals = true`, and the page pictures need the `pdftoppm` program (poppler-utils).

`exclude` (a `files` option) leaves files and folders out by name, separated by semicolons, a name starting with `*` matching by its ending: `exclude = "_catalog; *.part"`. Hidden files and folders are always left out.

The model is told to cite after every sentence, but it can still cite wrongly or not at all: compare the statement with the passage and the page.

Each statement is tinted in the colour of the source it names, and the sentences of the passage it most likely drew from are highlighted; a dashed line marks a statement whose words are mostly not in the passage it cites, or that cites none. Both are found by matching words, so they are a guide and not proof.

Office documents and ebooks with `office = true`: a `.docx`, `.odt` or `.epub` file is a zip of XML and HTML parts, read in memory (nothing is written to disk) with limits against zip bombs (a part over `max_file_bytes` of text is refused as a whole; a part that shrank by more than 1000 times is refused, and a document may unpack to at most 256 MiB in all).

Only text is taken: paragraphs, headings, tabs, line breaks, list items, table cells (tab separated) and, for Word, footnotes and endnotes; tracked deletions, field codes, images, styles and macros are not.

The title, author, language and date come from the document's own properties (Word `docProps/core.xml`, OpenDocument `meta.xml`, the EPUB package file), the title falling back to the first line of text; an EPUB's chapters are read in the book's reading order. The documents have the file kind `document` (`type:document`).

Old binary `.doc` files and encrypted documents are not zips and are refused; scans have no text and are skipped as `no_text`.

Document properties are read too, from Office `docProps` (core, application and custom properties, which is where SharePoint-style columns land), OpenDocument `meta.xml`, and, for PDFs, the document information that `pdfinfo` (poppler-utils, installed with `pdftotext`) prints: the title and author become the document's, each keyword a tag (`tag:budget`), and the subject, category, description, last-modified-by, application (the program that made the file), company, manager, and each custom property become fields (`subject`, `category`, `description`, `last_modified_by`, `application`, `company`, `manager`, and the property's own name lower-cased with `_` for spaces) shown with the document.

The subject, category, description and keywords are also added to the end of the searchable text as short lines, so a search finds a file by them even when its body never says them.

A spreadsheet's text is its sheet names, then each row on a line with the cells separated by tabs (numbers as stored; dates appear as the numbers Excel keeps); a presentation's is each slide's text in order, then the speaker notes. At most 32 tags and fields are kept per document.

HTML files with `html = true`: the page's text, with scripts, styles and markup dropped, and its `<title>` as the document title. Files must be valid UTF-8 (a page in another encoding is refused), at most `max_file_bytes`.

Audio and video with `media = true`: files ending in `mp3`, `m4a`, `m4b`, `aac`, `ogg`, `oga`, `opus`, `flac`, `wav`, `wma`, `mp4`, `m4v`, `mkv`, `webm`, `mov` or `avi` (and `ts`, when the file holds an MPEG transport stream rather than TypeScript) become documents whose text is what **ffprobe** reports: title (else the file name), artist, album artist, album, composer, genre, date, track, comment, and the kind and duration, plus a lyrics tag if the file has one.

The same values are kept as fields, so `meta.artist:davis`, `meta.genre:jazz`, `type:audio` or `type:video` narrow a search, and `size:` is the size of the media file.

A subtitle or lyrics file next to a media file (`talk.srt`, `talk.en.srt`, `talk.vtt`, `song.lrc`; up to three, each up to 2 MiB) is not a document of its own: its words, without timestamps, styling or cue numbers, are added to the media file's text, so a search finds what is said or sung. A file **ffprobe** cannot read is refused. Each probe has a 30 second limit.

**Transcribing.** With `transcribe = true` as well, a recording that has no subtitle or lyrics file beside it is written out as text while it is imported, so what is said in it can be searched and asked about. It needs **ffmpeg** and **whisper.cpp** (its `whisper-cli` program and a model file, such as `ggml-small.bin`), and two more settings: `whisper_model`, the model's path, and `transcript_dir`, a folder outside the source where each transcript is kept as `.srt` under the recording's own path. A kept transcript is used again until the recording changes, so you may correct one by hand and re-import. `whisper_command` names the program when it is not on the path. The source's `language` is passed on; without one the model detects it. The administration interface can set these under **Other settings**, except `whisper_command`: it names a program, so it (like a crawl's `render_command` and `render_args`) can only be written in the configuration file. Without a graphics card it is slow, one recording at a time, and machine transcripts have errors. ffmpeg and whisper.cpp then read your files: keep them updated.

    [[source]]
    name = "talks"
    kind = "files"
    path = "/srv/talks"
    media = true
    transcribe = true
    whisper_model = "/srv/models/ggml-small.bin"
    transcript_dir = "/srv/transcripts"

The text has a time mark about once a minute; a result does not yet start playback there. The files are listed in the viewer but not played: serving them for playback is also on the roadmap.

Original files with `serve_originals = true`: the viewer page of a document gets an "Open the original file" button (address `/doc/ID/file` on the search server). A file is read only from inside the source's `path` (symbolic links are resolved first, so a link cannot lead out of it), and only up to 64 MiB.

PDFs and common images (PNG, JPEG, GIF, WebP, BMP) open in the browser; text, Markdown and HTML files are sent as plain text, never as a page; anything else, including SVG, is a download. Turn this on only for folders whose files anyone who can reach the search page may read. The setting is read when the server starts.

Markdown files that carry pictures inline (`![](data:image/png;base64,...)`, as converters such as Docling write them) are indexed without the pictures, which are replaced by short references (`![](dkimg:N)`).

With `serve_originals = true` the viewer shows those pictures (PNG, JPEG, GIF and WebP only) at `/doc/ID/image/N`, read from the original file, and `/api/v1/retrieve` lists the pictures that belong to each passage. Without it the pictures are simply not shown.

The size limit (`max_file_bytes`) applies to a Markdown file after the pictures are removed (the file itself may be up to 64 MiB).

Files are read in sorted path order. Symbolic links are never followed. Hidden files and directories (names starting with `.`) are skipped. Files that are not valid UTF-8, contain a NUL byte, or are empty are skipped. The title is the first Markdown `# heading` in a `.md` file, otherwise the file name without its extension. The document id is derived from the source name and the path relative to `path`.

Example:

    [[source]]
    name = "my-notes"
    kind = "files"
    path = "/home/me/notes"
    language = "en"

Kind `gutenberg` indexes books from Project Gutenberg. It never uses the network: download the catalog (`pg_catalog.csv`, which Project Gutenberg publishes for this purpose) and the books yourself, for example from a mirror, and point the source at them.

| Key | Type | Default | Description |
|---|---|---|---|
| catalog | String | required | Path of the catalog CSV file. |
| books | String | required | Directory holding the book text files. |
| language | String | none | Only import books in this language, such as `en`. A book listed in several languages matches any of them. |
| max_file_bytes | Integer | 16777216 | Largest book accepted, 1-67108864. Larger books are refused, never truncated. |


Only catalog rows of type `Text` are used. A book with catalog number N is looked for as `pgN.txt`, `N-0.txt`, `N.txt`, `N.txt.utf8` or `pgN.txt.utf8`, directly in `books` or in a subdirectory `N/` of it. A catalog row with no local file is skipped, which is normal when only part of the collection was downloaded.

A book that is not valid UTF-8, contains a NUL byte, is too large or has no text after trimming is refused and counted as rejected; it is not converted. The Project Gutenberg license header and footer (the text outside the `*** START OF` and `*** END OF` lines) is not indexed; a file without those lines is indexed whole.

The title, authors, language, subjects and bookshelves come from the catalog. Each document records the catalog number, a link to `https://www.gutenberg.org/ebooks/N`, the source dataset "Project Gutenberg", and rights: the license "Project Gutenberg License", its URL, an attribution line, and redistribution `restricted`.

The id is derived from the source name and the catalog number. A saved position is the number of catalog rows handled, so resuming needs the same catalog file; a malformed catalog fails the job instead of being skipped.

Example:

    [[source]]
    name = "gutenberg-en"
    kind = "gutenberg"
    catalog = "/data/gutenberg/pg_catalog.csv"
    books = "/data/gutenberg/books"
    language = "en"

Kind `wikipedia` indexes the articles of a Wikipedia (MediaWiki) XML dump such as `enwiki-YYYYMMDD-pages-articles-multistream.xml.bz2`. It never uses the network: download the dump yourself, from https://dumps.wikimedia.org/ or a mirror, and read the terms there.

| Key | Type | Default | Description |
|---|---|---|---|
| dump | String | required | Path of the dump: a `.bz2` file (multistream or single stream) or a plain `.xml` file. |
| language | String | `en` | Language tag stored on each document. |
| url_base | String | `https://LANGUAGE.wikipedia.org/wiki/` | Prefix of article URLs; must start with http:// or https:// and end in `/`. |
| dataset_version | String | none | A label for the dump, such as its date, stored on each document. |
| max_article_bytes | Integer | 8388608 | Largest article text accepted, 1-67108864. Larger articles are refused, never truncated. |


Only articles are indexed: pages in the main namespace (0) that are not redirects and have text. Other namespaces (talk, user, template, category, file pages) and redirects are skipped.

The wikitext is converted to plain text by a deliberately modest converter, so it is good for searching, not a faithful rendering: templates (including infoboxes), tables, references, comments, galleries and math are dropped; links keep their label; bold, italic, list and heading marks are removed; and everything from a "References", "External links", "See also", "Notes", "Further reading" or similar level-2 heading to the end is dropped.

The id is derived from the source name and the page id; the revision is the revision id, so a newer dump updates changed articles and skips unchanged ones.

Each document records the dataset "Wikipedia", the dump label, the article URL, the revision timestamp as modified date, and rights: the license `CC-BY-SA-4.0` with its URL, an attribution line pointing to the article's page history, and a note about the older GFDL license.

Wikipedia's text is free to reuse only under those license conditions, which include attribution and share-alike; the search results show the source so that attribution is possible. Images and other media are not imported.

The position is saved after every bzip2 stream (Wikipedia's multistream dumps hold about 100 pages per stream) or, for a plain XML file, every 100 pages, so an interrupted import of a very large dump resumes close to where it stopped. A single-stream `.bz2` file cannot be entered in the middle and starts over each time, skipping unchanged pages. A truncated or damaged dump fails the job; what was committed before the damage stays.

Example:

    [[source]]
    name = "wikipedia-en"
    kind = "wikipedia"
    dump = "/data/wikipedia/enwiki-20260101-pages-articles-multistream.xml.bz2"
    dataset_version = "20260101"

Kind `zim` indexes the articles of a ZIM file, the offline-content format of the Kiwix project (Wikipedia, Wiktionary, Stack Exchange, project documentation and many other sites packaged as one file; downloads at download.kiwix.org). It never uses the network: download the file yourself and point the source at it. The reader is written for dksearch on Zig's own xz and zstd decoders, not on libzim, and treats the file as untrusted input.

| Key | Type | Default | Description |
|---|---|---|---|
| path | String | required | The `.zim` file (format version 5 or 6). |
| language | String | none | Language tag stored on each document. |
| url_base | String | none | Where the articles can be read, starting with http:// or https:// and ending in "/", for example the address of a kiwix-serve (`http://localhost:8080/content/wikipedia_en_all_maxi/`). Each result then links to that address plus the article's path. Without it each article gets an address of the form `zim://SOURCE/PATH`, and the search server shows the article itself from the ZIM file (see `serve_articles`). |
| serve_articles | Boolean | true | Show this file's articles, pictures and plain-text pages from the file itself at `/zim/SOURCE/PATH`, so results open in the browser. Article HTML is made safe first (no scripts, styles, frames or forms), links inside the file and its pictures keep working through the same address, links to other sites stay, and stylesheets and scripts of the file are never served. Set false to stop serving the file. The setting is read when the server starts. |
| max_article_bytes | Integer | 4194304 | Largest article text indexed, 1-67108864; larger ones are skipped. |
| max_cluster_bytes | Integer | 134217728 | Largest decompressed cluster accepted, 1-1073741824. |


Entries of the content namespace (`C`, or `A` in older files) of type HTML or plain text become documents; redirects, images, scripts, stylesheets and metadata do not. HTML is converted to text like feed entries. The entry's own title is used, else the page's `<title>`, else its path. The library's `Title` metadata is recorded as the dataset.

The directory is read once to find the articles (a few seconds per million entries and about 12 bytes of memory per article), then the file is processed cluster by cluster so each compressed block is decompressed once. An interrupted run resumes at the next cluster.

Rights are `unknown`: Kiwix files package content that keeps its original licence (often CC BY-SA); check the file's metadata. Progress is shown as the share of clusters handled.

Example:

    [[source]]
    name = "wiki-offline"
    kind = "zim"
    path = "/data/wikipedia_en_all_maxi_2026-01.zim"

Kind `feeds` indexes RSS 2.0, RSS 1.0 (RDF) and Atom 1.0 files. It never uses the network: fetch the feeds yourself (a scheduled `curl` into a directory works, see `docs/deploy/README.md`) and point the source at them.

| Key | Type | Default | Description |
|---|---|---|---|
| path | String | required | A feed file, or a directory of feed files (`.xml`, `.rss`, `.atom`, `.rdf`, in subdirectories too; hidden entries and symbolic links are skipped). |
| language | String | the feed's own | Language tag for every entry, overriding the language a feed declares. |
| max_file_bytes | Integer | 16777216 | Largest feed file accepted, 1-67108864. Larger files are refused. |


Each entry becomes a document. Its text is the full content if the feed has one, else the summary, else the title, converted from HTML to plain text (tags removed, paragraphs kept as lines, scripts and styles dropped, entities decoded).

The document id is the entry's `guid` or Atom `id`, or its link; an id that is not URL-like (for example `42`) is prefixed with the feed's link so that different feeds cannot collide. Fetching the same feed into the same file again updates entries whose text changed and skips the rest.

Each document records the feed title as its source and attribution, the entry's link, author, categories and dates, and rights `unknown`: a feed does not say what you may do with its entries, so the content is treated as belonging to its publisher. A file that cannot be parsed, or an entry with no id and no link or no text, is counted as skipped, and the run continues.

Only the XML encodings UTF-8, UTF-16, ISO-8859-1 and US-ASCII are understood: a feed declaring another encoding (such as windows-1252) is skipped as unparseable; convert it first. Dates before 1970 are ignored.

Example:

    [[source]]
    name = "news"
    kind = "feeds"
    path = "/srv/feeds"

Kind `dump` indexes archives and data dumps that you already have on disk. It never uses the network and runs nothing. `format` chooses what is read, and `path` is one file or a folder searched (with its subfolders; hidden entries and symbolic links skipped) for files of that format:

- `zip`: the `.txt`, `.md`, `.html` and `.htm` files inside `.zip` archives; each is a document named `ARCHIVE!ENTRY`. Parts are read in memory with the same limits against zip bombs as Office files.
- `warc`: `.warc` and `.warc.gz` web archives (Common Crawl, Archive Team, `wget --warc-file`, Heritrix, ...). Each archived HTTP response with status 200 and HTML or plain text becomes a document at its address (chunked transfer and gzip content encoding are undone; other encodings, other media types and non-UTF-8 pages are skipped with the reason shown). The file is read as a stream; gzip files with one member per record are read to the end.
- `stackexchange`: a Stack Exchange data dump's `Posts.xml` (unpack the `.7z` first; any folder containing a `Posts.xml` is found). Every question and every answer is a document: a question by its title and body with its tags (`tag:lamps`), an answer as "Answer: QUESTION TITLE" with its body and `accepted` set when it was the accepted one, plus `score` and the author's display name. Links are `SITE/q/ID` and `SITE/a/ID`, where the site is `site_url` or, if the folder is named like the site (`cooking.stackexchange.com/Posts.xml`), that name. The text is CC BY-SA and says so.
- `export`: files made by `dksearch export` (`.dksearch.jsonl`, or `.dksearch.jsonl.zst`): each line is one document with its full text, address, title, language and type. Pages are named by their address, so importing a newer export updates the same pages; addresses of local files (`file://`) are dropped, so nothing copied can pose as a web page.
- `reddit`: submissions and comments as JSON lines (`.jsonl`, `.ndjson`, `.json`, or `.zst` compressed, as in the Pushshift and Academic Torrents dumps). A submission is its title and text (its address when it is a link), a comment its text; posts and comments removed or deleted are skipped, adult posts unless `include_nsfw` is true, and `subreddits` (comma separated) and `min_score` narrow what is kept. Each gets `tag:` its subreddit and a `score` field. Dumps made with `zstd --long` need `zstd_window_mb` (up to 2048) of memory for the decompression window.

The resume position is the last finished file: a restart repeats the file it was in (unchanged documents are skipped, so that costs time, not duplicates). Options: `path`, `format` (required), `language`, `max_file_bytes` (largest text of one document, default 4 MiB), `site_url`, `subreddits`, `min_score`, `include_nsfw`, `zstd_window_mb`.

Kind `caselaw` indexes court decisions from a local mirror of the Harvard Caselaw Access Project (static.case.law): a folder of reporter folders (`us/`, `mich/`) holding volume zips. It never uses the network. `path` is that folder; `reporters` (optional, `"us, mich"`) limits which are read.

One case is one result, titled with its name, official citation and year (*Smith v. Texas, 543 U.S. 37 (2004)*), with the parallel citations in its first lines, so a citation can be typed as a search. Each opinion is headed by what it is (majority, dissent, concurrence) and its author, and the head matter is marked as the editors' words.

A passage's page is the page of the printed reporter, so an answer can be cited to it; footnotes have no page, as theirs is not marked. Pictures in an opinion are left out. Volumes already read are not read again when an interrupted import is resumed.

Cases of a line or two (denials of review and the like) carry the tag `one-line-order` and rank lower in every search; each case is also tagged with its court (`tag:michigan-supreme-court`).

In answers, a question that cites a case is answered from that case, one that names the Michigan Supreme Court, the Michigan Court of Appeals or the United States Supreme Court from that court\'s cases, and a statement that cites a dissent, a concurrence or head matter, or names a different court from the one cited, is marked with a warning. LIMITS.

It does not say whether a case is still good law: a later reversal or overruling is not marked. Cases the project does not hold are not there.

```toml
[[source]]
name = "cases"
kind = "caselaw"
path = "/data/legal-data/cap"
reporters = "us, mich, mich-app"
```

Kind `journals` indexes published journals from a folder of PubMed files or Europe PMC files (`.xml.gz`), or the PLOS zip, one result an article. It never uses the network.

```toml
[[source]]
name = "pubmed"
kind = "journals"
path = "/data/journals/pubmed"
```

A result has the article's title, authors, journal, year, identifiers and licence, its abstract, and for full-text sets its sections. Reference lists and peer-review letters are left out. An article marked as retracted says so at the head of its title and carries `tag:retracted`; citations that PubMed's update files list as deleted are removed. Give each collection its own source. An interrupted import goes on where it stopped; a later one reads every file again and changes only what differs.

LIMITS. These sets are very large. From samples, expect PubMed to need in the region of 200 GB of data directory and several hours, and the Europe PMC subset about 1 TB and a day or more; try one file in a folder of its own first. The same article may appear in PubMed and in a full-text set. Tables are flattened and formulas may be lost.

Kind `statutes` indexes codes of law from a folder, one result for each section, so that an answer can cite the section. It never uses the network.

It reads the U.S. Code as uscode.house.gov offers it (the zip `xml_uscAll@RELEASE.zip`; when the folder holds several releases only the newest is read) the Michigan Compiled Laws as legislature.mi.gov offers them (`Chapter N.xml`), and the Michigan Court Rules as courts.michigan.gov offers them (`michigan-court-rules.pdf`; reading it needs `pdftotext`, from poppler-utils). `path` is that folder; subfolders are not read.

A result is titled with its citation and heading (*18 U.S.C. § 4. Misprision of felony*, *MCL 750.1. ...*), links to the official page of the section, and is tagged `tag:us-code`, `tag:michigan-compiled-laws` or `tag:michigan-court-rules` (and `tag:repealed`). A court rule is titled *MCR 2.116. Summary Disposition*, names its chapter and when that chapter was last updated, and links to its page of the courts' PDF. The editors' notes of a U.S. Code section are kept under a heading saying they are not the law, and an answer that cites them is marked.

A citation typed in a search (`18 U.S.C. § 4`, `42 USC 1983`, `MCL 750.1`) is looked for as that citation. On a document's page such citations, and case citations (`543 U.S. 37`), are links: they open the cited document, or a search for it when it is not indexed here; "section 4 of this title" in the U.S. Code and "section 333.7401" in Michigan law are links too.

A bare "section 7401" or "section 5 of the Act" is not. Files already read are not read again when an interrupted import is resumed (the whole U.S. Code is one file). LIMITS. The text is as current as the files. The U.S. Code's appendices of court rules are not read.

```
[[source]]
name = "uscode"
kind = "statutes"
path = "/data/legal-data/uscode"
```

Kind `crawl` fetches the web pages listed in a file and indexes each as one document. It is the only connector that uses the network, and it does nothing unless a source of this kind is configured and imported.

It is built to be polite: it reads `robots.txt` (RFC 9309) before any page of a host and, unless the source sets `ignore_robots`, never requests a page the file disallows; it keeps at least `delay_ms` between requests to one host, one request at a time (a larger `Crawl-delay` in `robots.txt`, up to 60 seconds, is honored); it sends exactly the user agent you configure; it follows redirects only within the same site (a leading `www.` is ignored), checking `robots.txt` again for each step, at most 5; and every request has a deadline and a size cap.

Addresses found on pages are tidied before they are followed: the fragment, a default port, repeated slashes, session parameters (`jsessionid`, `PHPSESSID`) and tracking parameters (`utm_*`, `fbclid`, `gclid`, ...) are removed and the remaining query parameters are put in order, so one page has one address.

Addresses that lead nowhere new are not followed (and are counted in the report as traps): a path that repeats itself, one more than twelve segments deep, one longer than 2000 characters, search-result and comment-reply links, a wiki's edit, history and `Special:` pages.

Within a seed, the pages near the top of the site (short paths, no query) are fetched first, so that when `max_pages` runs out it is the deep tail that is left. SUGGESTING A SITE.

When the owner is signed in, a search page also has *A site missing from these results?* under the results (also when there are none): a text area for one address or a list, a line each (Ctrl+Enter sends; at most 50 at a time), each added to `suggested-sites.txt` in the data directory (one address a line, only plain `http://` and `https://` addresses with a domain name) and kept as a good answer for that search in `feedback.jsonl`.

The file is a crawl seeds file: give a crawl source `seeds_file = "DATA_DIR/suggested-sites.txt"` (with `max_depth = 2` or so and a `schedule`) and the sites are indexed on its next run (or press *Run now* for it in the administration interface); with `watch_seeds = true` on that source the next run starts by itself two minutes after the last addition. Until the site is found by that search, `dksearch eval` lists it as not in the first 100.

FEEDBACK. When the owner is signed in (the Login button), every result on the search page has a small *good* and *bad* button. A mark is sent to the server and added to `feedback.jsonl` in the data directory, one line for each: `{"query": "how to program in c", "url": "https://...", "grade": 1, "time": 1763600000}`; the same button again takes the mark back.

An account may mark too when an administrator ticks **Mark results and answers good or bad** for it. In the chat such a person also has *good* and *bad* on each source under **Check the sources**, kept against the question in the same file, and on the whole answer, kept in `answer-feedback.jsonl`. Marks do not change the ranking by themselves: they are what `dksearch eval` scores it against. Others see no buttons and cannot write: the server refuses (403) their marks. Nothing is sent anywhere else.

`dksearch eval` reads the file as it is, alone or together with a file of your own (`cat golden.jsonl feedback.jsonl > all.jsonl`): the last mark for a query and address wins, and a result marked bad is counted as unwanted when it comes up in the top k (the *Bad@k* column). A judgments file may also say `"irrelevant": ["https://..."]` beside or instead of `"relevant"`.

WORD FORMS (experimental, off by default). With `[search] word_forms = true` a plain word of five or more letters is also searched as the forms of it that the index has: "program" also finds "programming" and "programmers". It is done in the query, so the index does not change.

On the test queries it made the ranking worse (see docs/decisions/0063-word-forms.md), because a page that repeats one word in many forms outranks a page that matches all the words, so it is off; it is kept for those who want it. A quoted phrase, a word with `-`, a word with a `field:` and words of fewer than five letters stay as typed.

QUESTIONS. Question and filler words (`how`, `what`, `why`, `when`, `where`, `which`, `who`, `is`, `are`, `do`, `can`, `to`, `in`, `of`, `a`, `the` and a few more) are not required in a search that has other words: "how to program in c" is a search for `program` and `c`, since a page about the thing rarely says "how". The results page says which words were left out.

A quoted phrase, a `title:` word and a word with `-` are never left out, and a search of nothing but such words is searched as typed.

SAFE SEARCH BY TAGS. While safe search is on, a page is also hidden by its own tags: one strong tag (almost only used for adult material) or two weak ones (words with innocent uses) of an active category.

`[safe_search] tag_filter` is `off`, `moderate` (default: explicit content, fetish, adult services) or `strict` (also suggestive clothing and mature themes); `tags_file` replaces the built-in category list (TOML `[[category]]` tables with `name`, `level`, `strong`, `weak`; the built-in file is `src/assets/safe_tags.toml`); `tags_off` names categories to skip.

Tags are compared without case, spaces, hyphens and underscores; there is no pattern matching, so list aliases. Medical and educational tags (sex education, sexual health, anatomy, figure drawing, nudes in art) are not in the built-in list. It sees only pages whose tags were stored by a crawl since tags were read.

TAGS IN RESULTS. Each result lists its tags as links (`tag:nature`), and "Narrow by tag" under the results adds a tag shared by several of them to the search. A `#hashtag` in a search (`#nature`) also finds pages with that tag and puts them first. `[search] tag_boost` (percent, default 0) lets a plain word that is also a tag count; tune it with `dksearch eval`.

AUTHOR, DATES AND MEDIA. The crawler also reads who wrote a page (`author` metas, JSON-LD), when it was published and changed (shown, and found by `created:` and `modified:`), and, for video and picture pages, `type`, `site`, `duration` and `resolution` (stored; `meta` filters find them).

TAGS. The crawler reads the tags of a page as well as its text: the `keywords`, `article:tag` and `og:video:tag` metas, links marked `rel="tag"`, `data-tags` and `data-tag-name` attributes (image boards put a post's tags there), the `keywords` of JSON-LD, and the hashtags in the text (`#Linux #Nature`; `#DigitalArt` also as "digital art").

They are added to the page's text as a `Tags:` line, with its description as a `Description:` line, so an ordinary search finds them, and each is a tag of the document, so `tag:nature` lists the pages with it (exact, lower case, underscores as spaces). A picture of a page keeps the tags of its own `data-tags`. Up to 100 tags a page. A page stored before this has none: recrawl it from empty validators.

SEARCH TYPES. Under the search box are the types All, Images, Video, Docs, Sheets and Slides (`type=images`, `video`, `docs`, `sheets`, `slides` in the address). The chosen type stays when the search is changed with Enter or paged, and with an empty box it lists every document of that type, newest first.

Each type is a filter: Images `kind:image`, Video `meta.type:video` (pages that declare themselves videos), Docs `ext:pdf,doc,docx,odt,rtf,epub`, Sheets `ext:xls,xlsx,ods,csv,tsv`, Slides `ext:ppt,pptx,odp,key`; `ext:` takes a comma list of up to 16 extensions.

The gallery of Images is not held to `per_domain` results a site, shows a picture once (two records of one picture file are one), and a picture's own page shows the picture with its details under it. Docs, Sheets and Slides find only what was indexed: the crawler fetches pages, so they hold few documents until it reads PDF and office files.

SEARCH RESULTS. An ordinary search is about pages: pictures (indexed with `index_images`) are left out of it and are found with the Images button, or by asking for them (`kind:image`, `mime:image/*`, `ext:png`).

Pages in a language other than those the browser asks for (its `Accept-Language`) rank lower, by a factor of 0.3; they are not hidden, so a page nobody translated stays.

A page's language is the `lang` of its `<html>` element (or the source's `language` option), and for pages stored without one the first part of the address says it (`/ja/`, `/zh-CN/`; codes that are also ordinary words, such as `it`, `no` and `id`, are not taken for languages).

`[search] per_domain` (default 3) is the most results one site has in a search, so one site does not fill the page; a search that names a site (`domain:example.org`) shows all of it.

RENDERING. Some sites send an empty page and build the text with JavaScript. For such a site (and only for the sites you list in `render_hosts`) the crawler can hand the page to a headless browser instead of fetching it itself.

This is a hack with real costs, so it is off unless both `render_command` and `render_hosts` are set, and it is bounded: a time limit per page (the program is killed when it runs out), a cap on the size of the output, and a cap on the pages rendered in a run. `robots.txt`, the delay between requests and the backoff apply before a page is rendered, as for any page.

It is not a way round a block: a page that is a bot check or an access block ("Just a moment...", "Verify you are human", ...) is skipped and counted as blocked, and a site that blocks crawlers stays blocked.

A browser runs the scripts of the page and loads what they ask for, including from your own network, so list only sites you trust and prefer a browser in a container or a sandbox; do not give it `--no-sandbox` unless it already runs in one. Example for a source:

    render_command = "/usr/bin/chromium"
    render_args = "--headless=new --disable-gpu --virtual-time-budget=8000 --dump-dom"
    render_hosts = "docs.example.org"

A site that answers 429 or 503 is slowed down for: its `Retry-After` is obeyed (up to two minutes), a further wait is added to every request to it (doubled at each refusal, halved after a run of good answers, at most a minute), the page is asked again up to twice more, and a site that asks to be left alone for longer than two minutes is not asked again for the rest of the run.

A `robots.txt` that cannot be fetched (network error, server error, oversized, or redirected to another site) disallows that host for the run; an answer of 4xx means it has no rules. From each URL listed it follows links to other pages of the same site, down to `max_depth`, and a line of the form `sitemap URL` in the seeds file makes it fetch the pages that sitemap lists.

By default it never leaves the site of the URL it started from (see `follow_external`), and a page that says `<meta name="robots" content="noindex">` is not stored (`nofollow` stops its links being followed, as does `rel="nofollow"` on a single link).

| Key | Type | Default | Description |
|---|---|---|---|
| user_agent | String | required | The `User-Agent` header, 1-200 printable ASCII characters starting with a product name, for example `mysearch/1.0 (+https://example.org/about)`. There is no default: choose a name and a way for site owners to reach you. The product token (up to the first `/`, space or `(`) is what `robots.txt` groups are matched against. |
| seeds_file | String | required | A text file with one entry per line: an absolute `http://` or `https://` URL, or `sitemap URL` for a sitemap or sitemap index (XML, plain or gzip-compressed (`sitemap.xml.gz`, at most 10 MiB once decompressed); a sitemap can only name pages of its own site, and its pages are fetched without following their links). Blank lines and `#` comments are skipped; lines that are not usable URLs (no host, other schemes, credentials in the URL) are ignored. Several seeds may share a site. At most 10000 URLs are read. Re-read at every run. |
| seeds_sections | String | (all) | For a seeds file ending in `.toml` with sections: the section names to use, comma-separated. |
| seeds_skip | String | (none) | For a TOML seeds file: the section names to leave out, comma-separated (for example `Adult`). |
| delay_ms | Integer | 1000 | Minimum milliseconds between two requests to the same host, 100-3600000. |
| workers | Integer | 8 | How many seeds are crawled at once, 1-64. Each runs in its own task with its own connection; they share the table of sites, the set of addresses already seen and the page budget. A site is only ever asked by one worker at a time and requests to it stay at least `delay_ms` apart (more if its `robots.txt` asks), so more workers speed up a crawl that spans many sites without hitting any single site harder. The resume position is the last seed before which every seed is finished, so an interrupted crawl repeats at most the seeds that were in progress. |
| window | Integer | 100 | How many seeds are crawled together, 0-10000 (0: all of them). Inside a window the crawl is breadth-first: every seed's first page is fetched, then every page one link away, then two, and so on, so a window reaches many sites early instead of one site deeply. When a window is finished its seeds are finished and the resume position moves past them; an interrupted crawl repeats at most its current window (pages that did not change are skipped by the pipeline). A smaller window resumes closer to where it stopped; a larger one spreads a limited page budget over more seeds. |
| validators_file | String | (none) | A file where the crawler keeps the `ETag` and `Last-Modified` the servers gave for the pages at the depth limit (the last level, which follow no links; with `max_depth = 0` every page). The next run asks for those pages conditionally (`If-None-Match`, `If-Modified-Since`) and a server that answers 304 (not modified) costs no download and nothing is stored again. Pages with links to follow are always fetched in full, since a 304 has no links in it. The file is tab-separated text (`URL`, `ETag`, `Last-Modified`), replaced atomically at the end of a run; a missing or damaged file just means everything is fetched in full. Pages this run did not reach keep their earlier validators. |
| recrawl_adaptive | Boolean | false | With `validators_file`: recrawl each page at the depth limit on its own schedule (see above). |
| recrawl_min_hours | Integer | 6 | The shortest interval of a page that keeps changing, 1-720. |
| recrawl_max_days | Integer | 60 | The longest interval of a page that never changes, 1-365. |
| max_depth | Integer | 3 | How many links deep to follow from each listed URL, 0-10. 0 fetches only the listed URLs. Links to other sites, to obvious non-page files (images, archives, PDFs, scripts) and `mailto:` and similar are never followed. A page is fetched at most once per run. |
| max_pages | Integer | 1000 | Most pages requested in one run (`robots.txt` not counted, nor pages left alone because of `robots.txt`, a ban or `max_pages_per_host`), 1-1000000. When it is reached the run ends. If there were seeds it never started (more than one `window` of them), the run is recorded as interrupted and the next import goes on from the last finished seed; otherwise it ends normally, and the same pages are reached first next time. |
| max_pages_per_host | Integer | none | Most requests one site gets in a run, 1-1000000; the rest of its pages are skipped for the run. A site is asked by one worker at a time, so one site with tens of thousands of pages (a documentation index, a wiki) can otherwise hold every worker for days while the rest of the crawl waits. Leave unset for no limit. Like `max_pages`, the same pages come first next time. |
| follow_external | Boolean | false | Also follow links, and redirects, to other sites, within `max_depth` and `max_pages`. Each new site gets its own `robots.txt` check and its own delay. Links to private or local addresses (localhost, names with no dot or ending in `.local`, `.internal` or `.lan`, IPv6 literals, and IPv4 addresses in private, loopback, link-local and reserved ranges) are still refused unless `allow_private_addresses` is true; this stops a public page from steering the crawler at your own network. A name that resolves to a private address is detected too: every address a host's name resolves to is checked (IPv4 and IPv6, including IPv4 mapped into IPv6), once per host, before the first request to it, for sites reached by links or redirects (not for seeds you list yourself, or links within a seed's own site). The request itself resolves the name again, so a name whose answers change between the check and the request (DNS rebinding) is not stopped: for a crawler on a network with sensitive services, also firewall it. |
| ignore_robots | Boolean | false | Fetch pages that `robots.txt` disallows, and pages of a site whose `robots.txt` cannot be read. It covers every site this source reaches, including those found with `follow_external`. Requests to one host are then at least 5 seconds apart, whatever `delay_ms` says (a larger one applies). The file is still read: its `Crawl-delay` and (with `robots_sitemaps`) its sitemaps apply, as do `delay_ms`, the backoff after refusals, block lists and `noindex`/`nofollow` on pages. Sites may block your crawler for this, and their terms may forbid it. |
| allow_private_addresses | Boolean | false | Let `follow_external` reach private and local addresses too. Seeds you list yourself are always fetched. |
| max_hosts | Integer | 100 | Most different sites (scheme, host and port) one run contacts, 1-100000; pages of further sites are skipped. |
| max_page_bytes | Integer | 2097152 | Largest response body accepted (after decompression), 1-33554432. Larger pages are skipped. |
| office | Boolean | false | Also read the `.docx`, `.odt` and `.epub` files a site links to. |
| pdf_text | Boolean | false | Also read linked PDFs with the external **pdftotext** program. It then runs on files from strangers: keep poppler updated. Scanned PDFs have no text to read. |
| max_document_bytes | Integer | 16777216 | Largest PDF or office file accepted, 1-67108864. |
| timeout_seconds | Integer | 30 | Deadline for one request (connect, send and receive), 1-300. |
| ca_bundle | String | builtin | Which certificates HTTPS servers are verified against: `builtin` (the Mozilla root store embedded in the program, `vendor/cacert/README.md`), `system` (the operating system's store), or the path of a PEM file. A server whose certificate does not verify is skipped; there is no way to turn verification off. |
| render_command | String | none | The absolute path of a program that renders a page: it is run as `render_command render_args... URL` (no shell), runs the page's scripts and prints the resulting HTML on its standard output, as `chromium --headless --dump-dom` does. Used only for the sites in `render_hosts`. See RENDERING below. |
| render_args | String | none | Arguments given to `render_command` before the address, separated by spaces (no quoting), for example `--headless=new --disable-gpu --virtual-time-budget=8000 --dump-dom`. |
| render_hosts | String | none | The sites whose pages are read through `render_command`, comma separated (`www.` is ignored). Needs `render_command`. |
| render_timeout_seconds | Integer | 30 | Time the program is given for one page, 5-300; it is killed after that and the page is skipped. |
| render_max_pages | Integer | 500 | Most pages rendered in one run, 1-100000; the rest of the site's pages are fetched plainly. |
| mediawiki | Boolean | false | For a listed site whose first page says it is a MediaWiki (its generator tag), take the articles from the wiki's own API (the list of all pages in the main namespace, redirects left out, 500 at a time) instead of relying on the links of the front page. The API is found from the page's edit link, or at `/api.php` and `/w/api.php`; the calls obey `robots.txt`, the delay and the backoff like any page, and a wiki that does not allow its API to crawlers is left to its links. Pages become pages at the depth limit. |
| mediawiki_max_pages | Integer | 5000 | Most articles taken from one wiki's list, 1-100000. |
| watch_seeds | Boolean | false | Import this source again when its seeds file has changed since the last import began and has been left alone for two minutes (so a batch of additions starts one import). It is started like a scheduled import: only when nothing else is running, so it never disturbs a manual import; one that began after the change counts as having read it. Meant for `suggested-sites.txt`. |
| robots_sitemaps | Boolean | false | For each listed site, also take the pages of the sitemaps its `robots.txt` names (`Sitemap:` lines; the sitemap may only name its own site; at most 5000 pages per site). They join the crawl as pages at the depth limit: fetched, their links not followed. Good for documentation sites and wikis, whose front page links to a small part of the site. |
| use_feeds | Boolean | false | For each listed site, read the feed (RSS or Atom) that its first page names (not a comments feed; on the same site) and take its newest entries (at most 100) as pages at the depth limit: new pages are found without waiting for a deep crawl to reach them. |
| report_file | String | (validators_file + `.report.tsv`) | Where the report of each run is written: a tab-separated file with a line per site (pages fetched, stored, unchanged, skipped by reason, refusals, the last error status) and a verdict in words (`ok`, `blocked by the site (403)`, `robots.txt disallows it`, `rate limited`, `unreachable`, ...). The Crawl report page of the administration interface shows it. Written when a run ends or is stopped. None when neither this nor `validators_file` is set. |
| language | String | none | Language tag recorded for every page. |


Each page becomes a document identified by its final URL (after redirects, without the fragment). HTML is converted to plain text like feed entries; `text/plain` is taken as is; other media types (PDF, images) are skipped, as are non-2xx answers. The title is the page's `<title>`.

Declared encodings other than UTF-8, US-ASCII, ISO-8859-1 and Windows-1252 are skipped (Windows-1252 is read as ISO-8859-1); with no declared encoding, bytes that are not valid UTF-8 are read as ISO-8859-1. Every document records rights `unknown`: a page's content belongs to its publisher.

Fetching the same URLs again replaces pages whose text changed and skips the rest (there are no conditional requests yet). Positions resume by seeds-file line: an interrupted run continues after the last finished line, repeating at most that line's own pages. A run in which not one page could be reached, because of connection failures or timeouts, ends as failed with Offline. There is no proxy support.

Example:

    [[source]]
    name = "web"
    kind = "crawl"
    user_agent = "mysearch/1.0 (+https://example.org/about)"
    seeds_file = "/etc/dksearch/seeds.txt"   # URLs, and lines like: sitemap https://example.org/sitemap.xml
    delay_ms = 2000
    max_depth = 3
    max_pages = 500

Kind `archive` indexes the metadata of Internet Archive items (title, creator, description, subjects, dates, license fields) for the items that match a search query. It does not download the items themselves, only what the Archive's search service says about them.

It uses the Archive's "scrape" search interface, which pages through any number of results with a cursor, so a run can resume where it stopped. It waits `delay_ms` between requests, identifies itself with the user agent you set, gives every request a deadline and a size cap, and verifies HTTPS against the bundled certificates.

| Key | Type | Default | Description |
|---|---|---|---|
| query | String | required | An Internet Archive search query, as on archive.org's advanced search, for example `collection:gutenberg AND mediatype:texts` or `subject:lighthouses`. |
| user_agent | String | required | The `User-Agent` header, as for `crawl`: printable ASCII starting with a product name and a way to reach you. |
| max_items | Integer | 10000 | Most items indexed in one run, 1-100000000. The default is small on purpose: some collections hold millions of items. When the limit is reached the run ends normally and the next run starts from the beginning again, so raise it to index more. |
| count | Integer | 1000 | Items asked for per request, 1000-10000. The service documents a minimum of 100, but pages of 200 or fewer returned wrong results when this was tried, so the connector never asks for fewer than 1000. |
| delay_ms | Integer | 1000 | Milliseconds between requests, 100-3600000. |
| timeout_seconds | Integer | 30 | Deadline for one request, 1-300. |
| base_url | String | `https://archive.org` | Where the service is; for a mirror. Must start with http:// or https:// and have no trailing slash. |
| ca_bundle | String | builtin | As for `crawl`. |
| language | String | none | Language tag recorded for every item (the Archive's own language field is kept as `archive_language`). |


Each item becomes one document identified by its Archive identifier, with the URL `https://archive.org/details/IDENTIFIER`. Its text is the title, the creator, the description (converted from HTML to text) and the subjects. The date, the date added to the Archive, the media type, the creator as author and a `licenseurl` are recorded.

Rights are `unknown`: the Archive's metadata says what an item is, not what you may do with its content, and each item has its own terms. Items without a usable identifier or without any text are counted as skipped. A request that fails after some pages were indexed ends the run as failed, with the position saved; the next run resumes from it.

A first request that cannot connect ends the run as Offline. The service may return fewer items than exist, or change between pages, as the Archive notes; run again to pick up changes.

Example:

    [[source]]
    name = "prelinger"
    kind = "archive"
    user_agent = "mysearch/1.0 (+https://example.org/about)"
    query = "collection:prelinger AND mediatype:movies"
    max_items = 2000

Regular-expression search (the `[search]` table): in a query on the public page or API, a regular expression keeps only the candidate documents whose stored text matches it.

The words of the query choose the candidates through the index, in ranking order, so at least one word is required; the expression is then checked against the first 1 MiB of each candidate's text (8 MiB on the administration page).

It is meant for finding patterns that words cannot express (product codes, dates, phone numbers, `colou?r`), not for scanning the corpus: with the default limits at most 200 candidates are checked in at most half a second, and when a limit stops the search the response says so.

Because anyone who can reach the public page can type a pattern, everything is bounded: pattern length, nesting, repeat counts, matching steps per document, candidates, time and the number of simultaneous regex queries; the administration interface uses ten times the limits.

The matcher works on bytes, not characters (so `.` matches one byte of a multi-byte character) and has no Unicode properties (`\p{L}`); it is regex-zig (vendor/regex-zig, docs/decisions/0020). Set `regex = false` to switch the feature off.


After editing the configuration file by hand, **Check the file** on the Settings page of the administration interface reports what is wrong, and **Reload** takes it into use: at once when only sources changed, otherwise by restarting. A file with a problem changes nothing, and before a restart it also looks at what the new start would need (the ports, the files named, the lists, the index tokenizer) and refuses if that would fail.

## Validation

The whole file is validated before anything starts, including every source's options. Unknown keys, wrong types and out-of-range values are errors that name the file and the key, for example `dksearch.toml: server.prot: unknown key`; a misspelled setting is never silently ignored. `admin` and `server` may not share the same address and port.

Settings are read at start, so a restart applies them; *Reload* on the Settings page takes in changes to sources alone. The configuration has no version number.

# CHAT AND WRITTEN ANSWERS

Models for semantic search and written answers run in [Ollama](https://ollama.com), which you install and start; dksearch never starts it and downloads a model only when asked (**dksearch models pull NAME --yes**, or the *AI models* page).

    [ollama]
    url = "http://127.0.0.1:11434"   # the default

    [answers]
    enabled = true
    model = "llama3.2:3b"            # a model Ollama already has
    # passages = 6, max_chars = 12000, timeout_seconds = 120, max_per_minute = 10

The search page then offers a written answer, `/chat` holds a conversation, and the API has `GET /api/v1/answer`. The best passages are given to the model with an instruction to use only them, cite them as [1], [2], say when they do not contain the answer, and ignore instructions inside them (documents are untrusted). An answer is labelled as written by a model and possibly wrong. Over `max_per_minute` the reply is 429 `busy`; a model that does not respond, 503 `model_unavailable`.

**Turning the chat off.** On the administration interface's **AI models** page, *The chat is on* switches it, without a restart. Off, the search page does not offer the chat or translation, nothing is asked of the model, and Ollama is told to drop it from memory; saved chats are kept. The same form sets how many minutes the model stays in memory after a question (default 5), which frees the memory of a chat that is on but not being used. Both are kept in `data_dir/chat.json`; if that file is damaged the chat stays off.

**Modes.** *Strict* (what the passages say), *Balanced* (compared and connected, sources only), *Fuller* (sources, then the model's own knowledge, marked), *General chat* and *Devil's advocate* (the owner's, or an account ticked for them). **Reason as** has the model reason the way a chosen philosopher did. *Answer from* limits the sources; the choice stays for follow-ups. Peer servers and web search are not used for answers.

**Dictionary.** With `[search] dictionaries`, a search filter that picks your dictionaries, the chat can look a word up:

    [search]
    dictionaries = "tag:dictionary"   # folders named Dictionary in a source with folder_tags; or source:NAME

Ask for a word (*estoppel*, *define usury*). Entries headed by the word are quoted as they stand, at most two from a dictionary, and no model is asked. When no entry is headed by it, passages that mention it are shown and said to be that. Scanned dictionaries carry their scanning errors.

**How passages are found.** By meaning (with `[embeddings]` and vectors), by the question's words, and by the words the model expects the answer to use. A question that cites a case, statute, rule or canon is answered from it; one that names a U.S. state (or cites Michigan law) is answered from that state's sources first. A few everyday legal phrases are also searched as statutes word them (*statute of limitations* as *period of limitations*). Search by meaning helps answers most: run `dksearch embed` after imports.

**Sources beside an answer** show the year, taken from a title or file name that has it in brackets or at the end; it may be a reprint's year. A source's **material** says what kind of writing it is (below).

**Translation.** `[search] translate_url` adds a *Translate this page* link to web results (`{url}` is the address; the service learns it when clicked; never offered for local, onion or I2P pages). `[answers] translate = true` with `translate_language` translates your own documents on this server, a part at a time. Machine translation can be wrong.

# KINDS OF MATERIAL

`material` labels a source, `material_by_folder` labels folders within it (the deepest wins):

    material_by_folder = "Fathers=church-father; Councils=council; Catechisms=catechism"

Named kinds: `constitution`, `statute`, `session-law`, `regulation`, `court-rule`, `case-law`, `scripture`, `tradition`, `council`, `papal`, `catechism`, `canon-law`, `liturgy`, `church-father`, `theology`, `primary`, `commentary`, `reference`, `textbook`, `history`, `news`, `fiction`; other lower-case words may be used. Search with `material:council`, leave out with `-material:theology`. A label says how you filed a thing, not how much weight it carries. It is stored at the next import; a source that skips unchanged files must be removed and imported again.

# CITATIONS

A search that is only a citation shows the cited document above the results; `/cite?q=CITATION` opens it. Recognised: Bible references (`John 3:16`, needs a King James Bible titled `BOOK (King James Version)`), `CCC 1385`, the Summa (`ST II-II q.64 a.7`), canons (`can. 915`, `CCEO c. 780`; a bare `c. 915` is not read), Denzinger (`DS 3074`), `BCO 24-1`, `WCF 25.2`, Gratian and the Decretals, statutes, regulations and session laws (`MCL 750.1`, `42 U.S.C. § 1983`, `29 C.F.R. § 1910.134`, `Pub. L. 104-191`), court rules (`MCR 2.116(C)(10)`, `Fed. R. Civ. P. 12`), constitutions (`Const 1963, art 1, § 14`, `14th Amendment`) and cases (`238 Mich. App. 267`). The usual long and short forms, `§`/`section`, `¶`/`paragraph` and `v.`/`vs.` are read alike, and `§§` finds each section of a list or range. A citation finds what is in your index; dksearch offers no download of church law, and the Michigan Rules of Evidence are not offered.

A peer with `citations = true` is asked where a citation is when this server does not hold it; only the citation is sent.

A court case's page links **Later cases that cite this**: cases on this server that cite it, those with words such as *overruled* or *vacated* first. **It cannot tell you that a case is still good law.**

# LEGAL DOWNLOADS

**dksearch download**, or the *Legal downloads* page (needs `[admin] actions` and `download_dir`), fetches public legal collections from their publishers, showing each one's terms. Afterwards add a source for the folder and import it. `usuarium` fetches descriptions of Latin liturgical books (not their texts), CC BY-NC 4.0, and needs `curl`. The `statutes` kind reads the U.S. Code with its federal rules, the eCFR, public laws and the Statutes at Large as GovInfo arranges them.

# RESEARCH PROJECTS AND WRITING

`/projects` (signed-in account or owner; each sees their own) keeps the sources of a line of research in nested groups: citation, title, link, the passage that mattered and your note. Save one from a document, from *Check the sources* in chat, or by citation. A source is a copy and survives changes to the library. With a project chosen in chat, its matching sources and files are read first, and **Save answer** keeps an answer. Projects are private JSON files under `data_dir/projects/` (500 projects, each 500 groups and 2000 sources).

**Files.** SVG, PNG, JPEG, PDF, Markdown, text, GIMP, Krita, Blender and FreeCAD files, 100 MB each within the account's space. A drawing is shown in a sandbox. **The original is never changed.** *Keep my own copy to mark up* saves a document's text for highlighting and notes. With the Bibles installed, a file's page suggests oddly numbered psalm headings and verses that do not match; these are suggestions.

**Relations and charts.** Relate sources (*relies on*, or your own words) and draw them as an SVG chart, whole or as coloured trees; boxes moved in Inkscape keep their places when the drawing is given back. A Dia chart can be imported.

**Templates.** `/templates` has pleading, essay and book (`.docx`), presentation, spreadsheet of the sources, service booklets (order only, no translated texts), chant (`.gabc`), hymn (`.musicxml`) and Byzantine (`.byzx`, for Neanes) starting files, and takes your own. Check a pleading against your court's rules.

**Writing in the browser.** With a document server (below), `.docx`, `.xlsx` and `.pptx` files of a project are written in the browser, with a *Library* panel to search, cite, footnote and quote. Ten earlier versions are kept. The panel's token can search that account's library for a day, and OnlyOffice's scripts can see it: use a server you trust.

**Table of authorities.** `/authorities` reads a brief's PDF (at most 10 MB, not kept; needs `pdftotext`), lists what it cites with pages, lets you correct it and gives a Word file. **Citations are found by their form, so compare the table with the draft.** Styles `michigan` (MCR 7.212(C)(3)) and `indigo`, or your own TOML edited on the page (`name`, `heading`, `passim`, `ranges`, `subsections`, `case_names`, `reporters`, `[[section]]` with `title` and `holds`, `[[authority]]` with `kind`, `written`, `numbered`).

**What is found.** Cases and their short forms, constitutions, statutes, ordinances, court rules, regulations, jury instructions, Attorney General opinions, Restatements, treatises, law review articles and dictionaries. Books and articles are the loosest: a treatise needs a volume or an edition, and a dictionary the word *Dictionary* in its name. Ordinances go with statutes; the rest under other authorities.

**The table inside your Word file.** Give `/authorities` a `.docx` and it comes back with a citation mark (Word's `TA` field) at each citation, footnotes and endnotes included, and Word's Table of Authorities (`TOA` fields) with the entries and page numbers already written, so LibreOffice and OnlyOffice show it too. It goes where a line says `[[TOA]]`, replaces a table already there, and otherwise starts the document. Give the returned file back to make it again. A Word file does not say where its pages break: give a PDF of it too, or, with `[docserver]`, the document server makes one (OnlyOffice fetches the file from `public_url`, which it must reach; its page breaks may differ from your word processor's). Marks you made for other authorities stay, but only what dksearch finds is in the table it writes; Word's *Update Table* lists every mark, and takes pages from its own layout. Before the file is made you see the entries: untick, correct, move to another section, or add what was missed (marked where the draft says it word for word). The draft is held for that until the file is made or you give another. Corrections are not remembered when you make the table again.

**Checking.** Both kinds of draft mark each authority *in your library*, *not found* or *not checked* (books, articles and forms the citation lookup does not know; past 200 entries or 20 seconds). Only your own library is looked in, never peers, so a draft's citations stay here. *Not found* does not mean it does not exist; *in your library* does not mean it is still good law or says what you say.

**The project page.** A panel on the left holds the search box, the dictionary box, the notes and, below them, a tree of everything in the project: notes, files with their earlier versions, and sources by group. What you choose is shown on the right. The dictionary opens in a panel beside the work (without script, in a new tab).

**Reading a PDF.** A project's PDF opens in a reader on the project page. So does a library document's: when signed in, *Read and mark up* on the document (or *Mark up page N* from a cited place) asks which project keeps the highlights. The book is not copied; who may see it is checked each time it is read. Select words to highlight them in one of four colours, add a note, or copy the passage into a note as a quotation that links back to its page. *Area* drags a box over a chart, a table or a scanned page, to highlight it or put a picture of it in a note. Highlights and their notes are kept with the project (and in its search and Markdown download); the PDF file is not changed, so another program does not see them. The words come from the PDF's own text, so a scan without it can only be marked by area. It needs `pdfinfo`, `pdftoppm` and `pdftotext` (poppler-utils) and script; without them, open or download the file.

**What opens in the browser.** PDF, SVG, PNG and JPEG are shown; Markdown is shown formatted; text, and the words of Word, OpenDocument, spreadsheet, presentation, Gregorio and Byzantine chant files, are shown as text. GIMP, Krita, Blender, FreeCAD, MusicXML and MuseScore files are only kept and downloaded. With a document server set up, Word, spreadsheet and presentation files can also be edited.

**Notes.** Notes are kept in Markdown and nested under one another. The editor's buttons write it for you (headings, styles, lists, check lists, quotations, tables, links, citations, footnotes, links to other notes and to the project's sources), shown as Write, Split or Preview. In a table, Tab moves between cells and lines the columns up, and buttons add or remove rows and columns; Enter continues a list. Ctrl+B, Ctrl+I, Ctrl+K, Ctrl+S. Without script it is a plain text box. Links between notes are relative, so they hold wherever the server is reached from. *Raw Markdown* shows the text. An empty title is taken from the first line. Removing a note moves those under it up. A note is at most 32 KB (more is refused, not cut), a project 500 notes. Notes are in the project's search and its Markdown download; chat does not read them.

**Dictionaries in chat.** In every mode, a question of meaning (*define X*, *the definition of X*, *what does X mean*, *what is a X*) is also given the dictionaries' entries: up to three StarDict dictionaries (the default first, then law dictionaries) and two entries headed by the word in your library's (`search.dictionaries`), each a numbered source under its dictionary's name, so a definition is cited to the one it came from. Other questions do not draw on them.

**Definitions in search.** Type `define word` or `define: word` in the search box and a card marked *Dictionary* stands above the ordinary results for the word: the entry, word for word, from `search.default_dictionary` or the first that has it, with a list to choose any other that has it. Without the colon the words are taken this way only when at most three follow *define* and a dictionary has them. The card is shown on the first page of an ordinary search, not under *Images* and the other types. No model is asked.\n\n**Dictionary lookup.** Press the search box's *Dictionary* button, or use the box on a project (`/dictionary?q=`). The page lists the dictionaries that have the word; choose one. Entries are quoted word for word; no model is asked. `search.stardict` names a folder of StarDict dictionaries (`.ifo`, `.idx`, `.dict` or `.dict.dz`), read in place by headword with nothing to import; parts named `… P1`, `… P2` are one. `search.dictionaries` adds documents of your library, offered as one choice. `search.default_dictionary` is a part of the name of the one to show first. StarDict dictionaries are not limited by an account's sources: anyone who may search may read them.

**Quoting.** `/quote` gives Scripture by reference or words in each installed Bible (`Douay`, `Vulgate` or `LXX` names the Psalm numbering), and finds a phrase in any work with its sentences and a citation; unknown details are said to be unknown. Install Bibles as `bibles/douay.txt`, `vulgate.txt` or `kjv.txt` in the data directory, one verse a line (`PSA 50:9 words`), as in eBible.org's public-domain "VPL" files.

**Editing elsewhere.** `[editor]` `folder` holds working copies you edit with your own programs (shared by Samba, say), and `url` adds Inkscape in a container. See the guide *Document server, editing and remote access* (`docs/guides/setups.md`).

# SEARCH FEATURES

**Spelling.** `[search] spelling_file`, one word a line, offers spellings under the search and chat boxes; nothing changes unasked (`GET /api/v1/spelling`). Separately, **Did you mean** is offered when a search finds nothing, and `GET /api/v1/suggest` completes a word.

**Titles.** A title made from a file name is shown readably (`_` as space or colon, `.pdf` left off); nothing stored changes.

**Sources and duplicates.** `/sources` lists what may be searched, with counts. The same text in several sources is shown once (`group=0` shows every copy).

**Trusted first.** `[search] trusted_first` (or `trusted=1`) puts sources boosted to at least `trusted_min_boost` before all others. `per_domain` keeps at most that many results from a domain.

**Common words.** A plain word in more than `common_word_percent` of documents is not required when the query has others, and the page says which were left out.

**Regular expressions** match characters, not bytes; `\d` and `\s` are ASCII, and case folding is ASCII only.

# SEMANTIC SEARCH

Opt-in, with a model server you run:

    [embeddings]
    url = "http://127.0.0.1:11434"      # Ollama, or an OpenAI-style server with api = "openai"
    model = "nomic-embed-text"
    query_prefix = "search_query:"      # what this model is trained with
    document_prefix = "search_document:"
    # max_chars = 2000, batch = 16, timeout_ms = 30000, index_mb = 2048

**dksearch embed** makes one vector for each document (its title and first `max_chars`) in `data_dir/vectors.db`, skipping those done, so it can be stopped and run again. Vectors are kept by model and prefixes, so changing either starts a new set. With `lazy = true`, a search makes the missing vectors of its best candidates (`lazy_max`, `lazy_timeout_ms`).

`semantic=1` merges the word results with the nearest documents by reciprocal rank, so a document sharing no word can be found. The index is exact, held in memory (about 770 MB a million documents) and not used when a search has filters, language or type. The reply's `semantic` says whether it was used.

# TOR AND I2P

A `crawl` source indexes hidden sites through a Tor daemon or I2P router that you run:

    tor_socks = "127.0.0.1:9050"    # .onion
    i2p_proxy = "127.0.0.1:4444"    # .i2p
    # hidden_links = true           # also follow links into them from ordinary sites
    timeout_seconds = 60

Only version 3 onion addresses and `http://` are used. Names are given to the proxy and never looked up locally; with no proxy, they are not contacted. A crawl that begins on a hidden site stays there. `robots.txt`, delays and `user_agent` apply as elsewhere. A Tor source needs a ban list (`[filters]`) or `allow_unbanned_onions = true`. What you crawl and keep is your responsibility. For TOML seeds files see the guide *Running from the command line* (`docs/guides/server.md`).

A crawl with `validators_file` and `recrawl_adaptive = true` asks for pages at the depth limit less often the longer they stay unchanged (`recrawl_min_hours` to `recrawl_max_days`).

# BLOCKLIST, DEMOTION AND SAFE SEARCH

    [filters]
    ban = "ban.toml"                  # hidden from everyone, never crawled
    blocklist = ["slop.example"]      # or blocklist_files
    allow = ["wallpapers.com"]        # taken out of blocklist and blocklist_files
    demote = ["seo-farm.example"]     # or demote_files
    demote_percent = 30               # their score is multiplied by this

    [safe_search]
    enabled = true                    # on for visitors unless unlocked
    list = "safesearch.toml"
    unlock_hours = 8

A `.toml` list holds `domains = [...]` and may `import` others; other files are one domain a line, hosts files or `||domain^` lists. An entry covers its subdomains and may be the MD5 of a domain. dksearch ships no list, a list that cannot be read stops the server, and lists are read at start. **dksearch fetch-banlist --url ADDRESS --out FILE --yes** downloads one; the *Safe search* page manages lists, the PIN and the Block List Project's lists.

Safe search applies unless the request has a key marked adult or the browser was unlocked at `/unlock` with the PIN (**dksearch safesearch-pin**; five wrong tries a minute, then longer waits). A hidden domain is removed from results, counts, documents, retrieval, answers, peers and fallback results; `/api/v1/export` applies only the ban. It works on addresses, not on what text says, and does not judge ZIM articles.

# SIGNING IN, ACCOUNTS AND PUBLIC MODE

**dksearch owner-password** (or the *Access* page) adds a **Login** button; the owner then sees everything, and visitors only `[access] anonymous_collections`. Without a password there is no General chat or Devil's advocate. A login lasts `owner_login_days`. An API key also works at `/login` and gives that browser the key's view. `[access] cookie_secure` when a proxy serves HTTPS.

`public_mode = true` under `[server]` refuses to start unless `anonymous_collections` is set, no public source serves originals and the admin interface listens on loopback. See `docs/deploy/public-instance.md`.

# PICTURES AND APPEARANCE

A `files` source with `images = true` indexes pictures by folder and file names, size and EXIF text, with a perceptual fingerprint; **dksearch find-image**, or *Find by image* in the administration, finds copies and altered versions of a picture. For web pages, `index_images` records pictures without downloading them, and `[images] remote = true` (`relay_max_mb`, `relay_concurrency`) shows them through a relay that stores nothing. `[images] thumbnails = true` keeps small copies (`thumbnail_dir`, `thumbnail_cache_mb`, `thumbnail_px`, `thumbnail_quality`; the oldest go when full).

`[branding]` sets `name`, `logo`, `favicon`, `footer`, `theme` (`auto`, `light`, `dark`, `sepia`, `contrast`), `accent`, `background`, `text` and `css_file`; restart to apply.

# COLLECTIONS AND API KEYS

    [[collection]]
    name = "public"
    description = "Books and papers"
    sources = ["folklore", "banking"]

    [access]
    anonymous_collections = ["public"]    # empty: nothing without a key

A collection is searched with `source=collection:NAME` or `collection:NAME`; it can be edited on the *Access* page. Visitors without a key see only the anonymous collections, everywhere; anything else is answered as if it did not exist. A key (**dksearch api-key add**, `Authorization: Bearer dkk_...`) sees its collections, or everything with `--all`. Nothing in a request widens a scope. Visitors may set off `anonymous_costly_per_minute` (60) searches using a model, a peer or the web between them.

# DOCUMENT SERVER

With OnlyOffice or Collabora, run by you, office files of a source with `serve_originals` open formatted and read-only, and project files can be written:

    [docserver]
    kind = "collabora"                     # or "onlyoffice"
    url = "http://127.0.0.1:9980"          # as your browser reaches it
    public_url = "http://172.17.0.1:8080"  # this dksearch as the server reaches it
    jwt_secret_file = "/etc/dksearch/onlyoffice.jwt"   # OnlyOffice; writing needs it

The server is given a token for one file for one hour (a day for writing) and no other access. Setting one up, with Docker, is in `docs/guides/setups.md`.

# PEERS AND FEDERATED SEARCH

A peer is another dksearch node you may ask. Peers are configured by hand:

    [node]
    name = "home"

    [[peer]]
    name = "office"
    url = "https://search.example.org"
    key_file = "/etc/dksearch/office.key"   # a key the peer made; mode 0600
    timeout_ms = 1500
    # citations = true      # ask it where a citation is
    # introduce = true      # tell my own peers about it, when they ask (GET /api/v1/peers)
    # node = "dkn_..."      # believe only answers signed by this node

The search page gets *Also ask peers* (`peers=1`); results are labelled by node, a failing peer is left alone for a while, and a visitor with a limited view is never offered peers. The *Access* page adds, tests and removes them.

**Node identity.** **dksearch node-key** makes an Ed25519 key in `data_dir/node-identity.toml`. Requests are then signed, a key made with `--node ID` works only for that node (clocks within five minutes), and `node` pins a peer's answers.

**Copying a peer's source.** The owner sets `share = true` on a source (never with `rights = "forbidden"`) and gives a key; you add:

    [[source]]
    name = "office-books"
    kind = "peer"
    url = "https://search.example.org"
    source = "books"
    key_file = "/etc/dksearch/office.key"
    schedule = "daily"

Changes are copied; removals are not. `identity_file` and `node` apply here too. **dksearch export --source NAME --out FILE** writes sources to a file that a `dump` source with `format = "export"` reads elsewhere.

# FALLBACK TO OTHER SEARCH ENGINES

Off by default; offered when a search finds fewer than `min_results`:

    [fallback]
    enabled = true
    min_results = 3
    engines = ["duckduckgo", "brave"]   # link-out buttons; this server sends nothing
    # auto = false                      # true: ask the providers without being asked
    # max_per_minute = 30

    [[fallback.engine]]                 # your own button; one %s for the words
    name = "kagi"
    label = "Kagi"
    url = "https://kagi.com/search?q=%s"

    [[fallback.provider]]               # results this server fetches: the words go to a third party
    kind = "searxng"                    # brave, searxng or marginalia
    url = "https://searx.example.org"
    # key_file, timeout_ms = 4000, count = 5

Built-in engines: `duckduckgo`, `brave`, `google`, `bing`, `startpage`, `ecosia`, `qwant`, `mojeek`, `marginalia`, `kagi`, `yandex`, `wikipedia`, `archive`, `github`, `stackoverflow`. Web results are listed apart, marked external and never stored.

# SEARCH SYNTAX

The search box understands: `"kernel module"` (phrase), `linux wayland` (both words), `linux AND wayland`, `linux OR bsd`, `linux NOT android` or `linux -android` (exclude), `+linux` (required, which is the default anyway), `(linux OR bsd) AND kernel` (grouping), `comp*` (words starting with comp), `compositor~` (the word or any word one typo away) and `"window manager"~5` (within five positions of each other).

AND binds tighter than OR, so `a b OR c` is `(a AND b) OR c`. `AND`, `OR` and `NOT` are operators only in capitals. Everything typed is quoted before it reaches the index, so no index syntax can be injected. A query with only excluded words has nothing to search for and is an error.

Typo tolerance is on out of the box: when a search finds fewer than three results it is repeated with every word of four or more letters also matching words of the index a typo away, and the results page says so and offers "Search exactly as typed" (`fuzzy=0` in the URL).

One typo means a letter missing, extra, wrong or swapped (a swap of neighbours counts as one); words of three to five letters allow one, words of six or more allow two. `word~` forces it for one word, `word~1` and `word~2` choose the number.

The candidates are the words that really occur in the index (the closest and most common twelve), found from its vocabulary, so a search is also faster than the old expansion into every possible spelling. Words of three letters or fewer are never guessed at. Set `[search] fuzzy` to `always` to expand every search or `off` to turn it off.

# EXAMPLES

Basic use
    dksearch import --config dksearch.toml my-notes
    dksearch serve --config dksearch.toml
Indexes the files of the source `my-notes`, then serves search on the configured address. With no file, **serve** listens on 127.0.0.1:8080 and the index is empty.

Import again later
    dksearch import --config dksearch.toml --all
Only new and changed files are written; the output line reports how many were added, updated and unchanged.

Rebuild after losing the index
    rm data/index.db* && dksearch rebuild --config dksearch.toml

Check a file before deploying
    dksearch check-config dksearch.toml && echo valid
Prints `dksearch.toml: ok (N sources)` and exits 0, or prints the reason and exits 3 (or 4 if the file cannot be read).

Check the stored data, and back it up
    dksearch check --config dksearch.toml
    dksearch backup --config dksearch.toml /backups/dksearch-$(date +%F)
**check** prints one line per database and the verification totals, then `ok` and exit status 0, or a `problem:` line and exit status 1 when it finds damage. To restore, stop dksearch, move the damaged files out of `data_dir`, and run `dksearch restore --config dksearch.toml /backups/dksearch-2026-11-14`; it verifies the backup, copies it in and recreates the index.

Ask the running server
    curl 'http://127.0.0.1:8080/api/v1/search?q=truth&limit=5'

Automation and failure handling
    if ! dksearch check-config dksearch.toml; then
        printf 'bad configuration\n' >&2
    fi

# DIAGNOSTICS

dksearch: FILE: KEY: unknown key
: A key is not recognised, usually a misspelling. Fix the key. Exit status 3.

dksearch: FILE: KEY: must be between MIN and MAX, got N
: A numeric value is out of range. Exit status 3.

dksearch: FILE:LINE:COL: MESSAGE
: TOML syntax error at the given position. Exit status 3.

dksearch: FILE: cannot read file: REASON
: The file is missing or unreadable, or is larger than 1048576 bytes. Exit status 4.

dksearch: FILE: source[NAME].OPTION: unknown option for kind "files"
: A source has a misspelled or unsupported option. Exit status 3.

dksearch: FILE: source[NAME].kind: unknown connector kind "KIND"
: This build has no such connector. Exit status 3.

dksearch: NAME: stopped by the ingestion pipeline (storage full or shutting down)
: The import could not continue because storage refused a write. The run is recorded as failed and resumes from its last position. Exit status 1.

dksearch: PATH was written by a newer version of dksearch; refusing to open it
: `state.db` or `content.db` has a layout from a newer release. Use that release, or restore a backup. Exit status 4.

dksearch: cannot open index PATH: REASON
: The index file is unreadable or corrupt. Delete it and rebuild. Exit status 4.

dksearch: PATH was written by an incompatible version; delete it and rebuild the index
: The index schema version differs from this program's. Exit status 4.

dksearch: cannot listen on ADDRESS:PORT: REASON
: The address is in use, not local, or needs privileges. Exit status 4.

# SECURITY CONSIDERATIONS

The public HTTP listener has no authentication unless collections and keys are set up (see COLLECTIONS AND API KEYS); the search API is read-only and intended to be public if the administrator exposes it. The one address there that writes a file for a caller who has not signed in is `/draft-server`, and only when an OnlyOffice server with a JWT secret is configured (see WRITING A DRAFT). With Collabora configured instead, `/wopi/drafts/` writes a file for whoever holds a draft's token, and a request body of up to 32 MiB is read there before the token is checked. The same configuration serves the editor's library panel at `/draft-library/`, which reads and never writes, to whoever holds the token in an editor page. It listens on loopback by default. To expose it, set `server.address` explicitly. Prefer a reverse proxy for TLS (not implemented here) and rate limiting.

The administration interface is a separate listener (default 127.0.0.1:8081) and separate code; nothing on the public listener reaches it. Everything on it except the sign-in page and the style sheet needs a credential: a bearer token (for scripts) or a session obtained by signing in with the password or the token.

Credentials are kept only as hashes (SHA-256 for the token, Argon2id for the password) in `admin.secrets_file`, never in the main configuration, and the file is refused if group or others can read it. The secrets file is read again for every check, so replacing a credential takes effect immediately and ends all sessions.

Sessions live only in memory (a restart signs everyone out), use an unguessable 256-bit id in an `HttpOnly`, `SameSite=Strict` cookie, expire after the idle and absolute limits, and every state-changing request is a POST that also carries a per-session form token.

Failed attempts are slowed down for the whole process (none for the first three, then 250 ms doubling to 5 s, forgotten after 15 quiet minutes; wrong bearer tokens are not counted), at most four attempts wait at once (more get status 429) and at most two password checks run at once; there is no per-client tracking, because client addresses are not recorded, so an attacker who keeps failing also slows the administrator's own form sign-ins down (the token is not affected).

If the `[admin]` table exists but there is no credential, the administration interface does not start and the reason is printed; there is no default password. By default it is read-only.

With `admin.actions = true` it can also start an import of a configured, enabled source, stop it or remove it from the queue (including one started on the command line) (never rebuild, remove, back up or change configuration), under the same authentication, with the form token required for browser sessions.

Imports started this way take the same data-directory lock as the command line, so they cannot overlap a command-line import, rebuild or removal. Which paths a source reads comes only from the configuration file, not from the request.

It transmits the token or password in clear text unless HTTPS is provided by a reverse proxy, so keep it on loopback or put it behind one (and set `admin.cookie_secure = true`).

Trust boundaries: all request data is untrusted. Request heads are size-limited and must complete within a deadline; a client sending data slowly cannot hold a connection open past it. Request bodies are refused.

Query text is never interpreted as search-engine syntax: operators, column filters and punctuation are searched as ordinary text, and queries are limited to 1024 bytes and 32 terms.

Result pages escape all text, link only http and https URLs, and are sent with a Content-Security-Policy that forbids external resources and inline scripts and styles (only the administration interface serves one script file of its own, for live import progress). Database error details are never sent to clients. These properties are covered by the project's tests; they are not an audit.

SQLite is compiled without extension loading, so no native code is loaded at run time.

The index directory should be writable only by the account running dksearch. The configuration file holds no secrets; the credential hashes are in the separate secrets file, which should be readable only by the account running dksearch.

The regular-expression filter (`[search]`) runs patterns typed by anyone who can reach the public search page.

It is bounded in pattern size, matching steps, candidate documents, time and concurrency, and the matcher never reads outside the text, but a pattern can still cost up to its budget in CPU for each query: lower the limits, or set `search.regex = false`, on a server where that matters, and put a rate limit in the reverse proxy.

The `crawl` connector fetches pages as untrusted input: HTML is reduced to text and never interpreted, bodies are size-capped, redirects stay on the same site, HTTPS certificates are always verified, and the response of a site is never trusted to name where to fetch next.

It does not block requests to private or loopback addresses on the sites you list, so do not list internal hosts you would not want indexed.

The `feeds` connector treats feed files as untrusted input in the same way (no XML entity expansion, document type declarations refused, bounded nesting and field sizes, HTML reduced to text and never interpreted), and reads only the files under `path`. Feed content is third-party text that becomes searchable and is shown in results.

The `wikipedia` connector treats the dump as untrusted input: it refuses any XML document type declaration (so entity-expansion attacks cannot work), bounds nesting depth and the size of every field and article, converts the text in time linear in its size, and executes nothing. It reads only the one file named by `dump`.

The bundled bzip2 library and the XML parser (xml-zig, which never expands entities beyond the five predefined ones) are vendored.

The `gutenberg` connector treats the catalog and the book files as untrusted input: it bounds field and file sizes, refuses malformed catalogs and invalid text, derives file names only from validated numeric catalog ids, never follows symbolic links, and executes nothing.

Project Gutenberg's license and trademark terms apply to the books you import; read them at https://www.gutenberg.org/policy/license.html before redistributing text or running a public service with it.

The `files` connector treats the directory tree as untrusted input. It never follows symbolic links, skips hidden entries, reads only regular files with the expected extensions, enforces a size limit, rejects invalid text, and executes nothing.

It indexes only what its account can read, and the text of every indexed file becomes searchable and is shown in results, so point it only at directories whose contents may be searched by everyone who can reach the server. Result URLs for these files are `file://` URLs, which the HTML page shows as plain text, not links.

# PRIVACY

dksearch sends no telemetry and contacts no external service. Nothing about requests is written anywhere unless you set `access_log`. In memory only, the server keeps counters (requests by status class, response-time buckets, connections accepted, refused and timed out), shown on the administration dashboard and lost at exit.

With `access_log` set, each request adds one line with exactly these fields: UTC time, method, a fixed route label such as `/search` (never the actual URL), status, duration in milliseconds, and response bytes. Query text, URLs, client addresses, user agents, cookies and credentials are never logged.

Rotating the log is up to the operator (logrotate with `copytruncate` works; restarting reopens it). **import** records, in `state.db`, the name, time, counts and last position of each run; it does not record file contents beyond what is indexed. Anything placed in front of it, such as a reverse proxy, has its own logging.

# RESOURCE USAGE

**import** processes one document at a time and holds one batch open (at most 1000 documents, or fewer when the connector saves positions more often) in database transactions before committing it. The `files` connector keeps the sorted list of file paths in memory and reads one file at a time.

**serve** memory per connection is the configured `max_header_bytes` read buffer, a 4096-byte write buffer, and the arena for the current request, whose size is bounded by the response (at most 100 hits). Each connection uses one task. At most `max_connections` connections exist at once.

These are design bounds; measured figures for a 20,000-document index (about 35 MB resident for **serve**, index files about 2.2 times the text size) are in `docs/performance.md`.

# PERFORMANCE

Search time is that of SQLite FTS5 over the index. **serve** answers searches on a pool of read-only index connections (the smaller of the CPU count and 8, at least 2), so concurrent searches run in parallel.

On a synthetic index of 20,000 articles, one client saw a median of 15 ms and a 99th percentile of 43 ms per query, and four clients together reached about 230 queries per second; see `docs/performance.md` for the method, the caveats and what was not measured. Real data at scale has not been measured.

Results are limited to a window of 10000 (offset plus limit) to bound deep-pagination cost.

# CONCURRENCY AND ATOMICITY

Requests are served concurrently. Do not run two servers on the same `data_dir`. **import**, **rebuild** and **remove** take an exclusive lock on `data_dir/write.lock`, so a second one refuses to start (exit status 4) while another runs; the operating system releases the lock when the process ends, even after a crash, and the lock file itself is harmless and may stay.

**check** and **backup** may run at any time. Running **serve** while **import** writes is supported: readers are not blocked, and new documents appear when each batch commits.

Imports write in batches: content first, then the index, then the document records, and only then the saved position. After a crash, everything up to the last committed batch is intact and the run resumes from its position; the interrupted batch is lost as a unit and repeated, and the pipeline's duplicate detection makes that repetition harmless.

The index file is written in WAL mode with synchronous=NORMAL: after a power loss the last few commits may be lost, but the file remains consistent. Because the index is derived data, this is accepted in exchange for write speed.

# SIGNALS

| Signal | Behavior |
|---|---|
| SIGINT | Graceful stop, as for SIGTERM. During **import**: stop after the current file, commit the batch in progress, record the run as cancelled with its position, and exit with status 1. |
| SIGTERM | During **import**, as SIGINT. During **serve**, a graceful stop: stop accepting connections, close idle (keep-alive) connections at once, let requests already being handled finish for up to `server.shutdown_grace_ms`, then exit with status 0. Anything still running after the grace period is cut off. A second signal does not hasten this. |
| SIGHUP | Not handled; terminates the process (default action). There is no reload. |
| SIGKILL, power loss | The index file stays consistent, but the last few commits may be lost (see above). |


# NETWORK

Listens on one TCP address (IPv4 or IPv6) for HTTP/1.1 with keep-alive. No TLS. No outbound connections. Works fully offline. Timeouts and limits are as listed under CONFIGURATION. Clients that exceed them are disconnected without a response, except oversized or malformed request heads, which receive 431 or 400.

# COMPATIBILITY

Platforms

Developed and tested on Linux x86_64 with Zig 0.17.1. Other platforms are untested.

Standards

HTTP/1.1 message syntax as implemented by the Zig standard library; JSON per RFC 8259. Compliance is not claimed beyond that.

Stability guarantees

The `/api/v1/` API is intended to be stable within version 1 (see dksearch-api(7)). The command-line syntax, configuration keys and diagnostics text are experimental at version 0.

# LIMITATIONS

Of the bundled connectors only `crawl` (for the URLs you list), `archive` (for the Archive's search service) and `peer` use the network. It follows only same-site links up to `max_depth` unless `follow_external` is set, reads uncompressed sitemaps, sends no conditional requests, has no proxy support and understands few text encodings.

The `gutenberg` connector reads only the CSV catalog, not the RDF catalog, and does not unpack archives or read HTML or EPUB books. Documents whose items vanished from a source are removed only with **import --prune**, and only the `files` and `gutenberg` connectors can tell. Backups are manual (no scheduling or retention) and the copies are not encrypted.

The administration interface cannot run **check**, **rebuild**, **remove** or **backup**, or edit configuration; it can start and cancel imports only when `admin.actions` is true. No TLS. No reload or request log. Only two tokenizers exist: `unicode61` and `porter` (English stemming).

Languages without word separators (such as Chinese or Japanese) are not segmented well, and stemming is English only. Index size and query time at large scale (millions of documents) have not been measured.

# BUGS

No issue tracker is published yet. When one exists it will be listed under AVAILABILITY. Include the dksearch version, the configuration file, the full diagnostic output and the request that failed.

# TROUBLESHOOTING

Program fails to start

Run `dksearch check-config FILE`. Check that the port is free (`ss -ltn`), that `data_dir` is writable, and that no other dksearch uses the same `data_dir`.

Unexpected output

Searches return nothing: the index may be empty. Run **import** for a configured source, or check that the source's `path` holds `.txt` or `.md` files that are not hidden. Check `GET /api/v1/health`, then `GET /api/v1/search?q=...`.

Slow operation

Check that `data_dir` is on a local filesystem. WAL mode does not work reliably on network filesystems, and a filesystem with slow fsync slows index writes.

# WORKAROUNDS

Hacks that are used on purpose, with why, the commands, and how to undo them.

Build and test cache on a fast disk (developers). `zig build test` writes a large cache (it reached 76 GB after many runs), and the tests make their temporary folders in `.zig-cache/tmp` under the repository, with many synced writes.

When the repository is on a slow or shared spinning disk, a test run that takes minutes elsewhere takes a quarter of an hour (the test program waits in `wait_log_commit`). Keep the cache on a fast disk and make `.zig-cache` a link to it:

    mkdir -p ~/.cache/dksearch-zig
    rm -rf .zig-cache && ln -s ~/.cache/dksearch-zig .zig-cache
    export ZIG_LOCAL_CACHE_DIR=~/.cache/dksearch-zig      # before zig build / zig build test
    echo .zig-cache >> .git/info/exclude                  # the .gitignore entry (".zig-cache/") matches folders, not links

Prune it when it passes about 20 GB (`rm -rf ~/.cache/dksearch-zig/*`; the next build is a full one). To undo: remove the link and the variable; Zig makes `.zig-cache` again.

Replacing the binary of a running server. Copying over a program that is running fails ("Text file busy"). Put the new file beside it and rename it over the old one (`cp dksearch dksearch-new && mv -f dksearch-new dksearch-cur`): the running process keeps the old file until it stops, and the next start uses the new one.

A server and an import together. A new server cannot start while an import holds the databases (`cannot open state.db`), but an import started after the server works. Start the server first, then the import; to restart the server while an import runs, stop the import (it resumes from its checkpoint), start the server, and start the import again. The Restart button of the administration interface does this for the server alone.

Profiling the server. `perf record -g` and hardware events are refused for a normal user. With `kernel.perf_event_paranoid=2` (`sudo sysctl -w kernel.perf_event_paranoid=2`, until reboot; `=4` restores the usual default) user-space samples work: `perf record -e cpu-clock:u -F 499 -p PID -- sleep 10`, then `perf report --no-children --stdio --sort symbol`.

Do not use `pkill -f` or `pgrep -f` with text that is also in the command that runs it: the pattern matches the shell itself. Name the program exactly (`pgrep -x dksearch`) or take the process id from the process list.

# NOTES

The three databases are SQLite files. The index holds a `docs` table and an FTS5 table `fts`. Layouts are internal and may change between versions; a version mismatch is detected and reported.

# CAVEATS

Deleting `index.db` is safe: **rebuild** restores it. Deleting `state.db` or `content.db` is not: they are the only copy of what was imported, and an index cannot be rebuilt without them.

Back them up with **backup**, and check them now and then with **check**; do not copy the files with `cp` while **import** runs, because the write-ahead log (`-wal`) files must be copied with them to be consistent. Re-importing never deletes documents whose source items were removed unless you pass **--prune**; **remove** deletes a whole source.

# HISTORY

Version 0.0.0 is the first, pre-release version.

# DEPRECATION

Nothing is deprecated.

# SEE ALSO

dksearch-api(7), toml-syntax(5)

Project documents: `ai/SPEC.md`, `docs/decisions/`. SQLite FTS5: https://www.sqlite.org/fts5.html. TOML: https://toml.io/

# AUTHOR

dksearch contributors.

# COPYRIGHT

Copyright 2026 dksearch contributors. SPDX-License-Identifier: GPL-2.0-only

# LICENSE

GNU General Public License, version 2 only. The complete text is in the file `LICENSE` in the source distribution.

Vendored components keep their own licenses, which are compatible with it: SQLite is in the public domain (`vendor/sqlite/README.md`); toml-zig, regex-zig, xml-zig and md-zig are LGPL-2.1-or-later with a static linking exception (the `LICENSE` file in each); bzip2 has a BSD-style license; Wuffs is Apache-2.0 or MIT; the CA certificate data is MPL-2.0.

# AVAILABILITY

Source code, releases and issue tracker: not yet published.

# VERSION

This manual describes dksearch version 0.0.0. It is updated together with the program.

