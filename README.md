# dksearch

A self-hostable search engine written in Zig. It keeps its own full-text index, serves a small public search page and JSON API, and can import documents from local files, downloaded datasets (Project Gutenberg, Wikipedia, ZIM, feeds, dumps) and, if you turn them on, the web. It works offline: after you have downloaded a dataset, nothing needs the network.

Status: version 0.0.0, pre-release. It works end to end and is tested (over 770 offline tests plus runs with the real binary), but search speed has been measured only up to indexes of a few hundred thousand documents (`docs/performance.md`, ADRs 0056 and 0072) and its interfaces may still change. See `docs/manpages/dksearch.1.md` for what is and is not implemented.

## Build

Needs Zig 0.17.1 and nothing else. All dependencies are vendored (SQLite, TOML, regular-expression, XML, Markdown, e-book and SVG libraries, the Mozilla CA certificates, the Wuffs image decoders and, for Wikipedia, bzip2). The web crawler uses Zig's own HTTP and TLS client.

    zig build -Doptimize=ReleaseSafe     # binary: zig-out/bin/dksearch
    zig build test                       # all tests; they run offline
    zig build test --fuzz=300K           # fuzz the parsers of outside input (src/fuzz.zig; docs/decisions/0070-fuzzing.md)
    zig build -Dwikipedia=false -Dfeeds=false -Dcrawler=false   # leave out those connectors and what they need

## Help

`dksearch --help` lists the commands; `dksearch help COMMAND` explains one; `dksearch help start`, `dksearch help config` and `dksearch help admin` cover a first run, the configuration file and the steps to set up the administration interface.

## Try it

Index a directory of text and Markdown files and search it:

    dksearch init        # writes dksearch.toml (commented; never overwrites)
    # edit it: add a source, e.g.
    #   [[source]]
    #   name = "notes"
    #   kind = "files"
    #   path = "/home/me/notes"

    dksearch import --config dksearch.toml notes
    dksearch serve --config dksearch.toml
    # then open http://127.0.0.1:8080/ or:
    curl 'http://127.0.0.1:8080/api/v1/search?q=lighthouse'

The generated file also holds the administration interface, commented out with the three steps to turn it on (remove the `#`, run `dksearch admin-password`, restart `serve`); `dksearch help admin` has the details.

Sources are optional. With none configured, `serve` still works and serves whatever index exists, and documents can arrive through any connector that uses the same interface.

## What is in it

- **Search**: SQLite FTS5 with title and body weighting, phrase and multi-term queries, snippets, filters and stable paging; optional English stemming (`[index] tokenizer = "porter"`). User text is never interpreted as query syntax. Searches run on a pool of read-only connections, so concurrent queries scale across CPU cores.
- **Public interface**: a server-rendered HTML page that works without JavaScript (small scripts add conveniences such as the owner's good/bad marks) and a versioned JSON API.
- **Connectors** (all optional). These read local files and never use the network: `files` (`.txt` and `.md`; optionally PDF, office documents and ebooks), `gutenberg` (catalog CSV plus book files you downloaded), `wikipedia` (a `pages-articles` dump, bzip2 or plain XML), `zim` (Kiwix), `feeds` (RSS and Atom files), `dump` (archives and data dumps) `caselaw` (court decisions from a Caselaw Access Project mirror), `journals` (PubMed, PLOS and Europe PMC files) and `statutes` (the U.S. Code and Michigan Compiled Laws). These use the network: `crawl` (web pages), `archive` (Internet Archive metadata) and `peer` (another dksearch node). Imports resume where they stopped and skip unchanged documents.
- **Operations**: `rebuild` the index from retained content, `check` the stored data (including every text's hash), `backup` it safely while running, `remove` a source, `import --prune` documents that left a source.
- **Administration**: a separate listener with a dashboard, an import-jobs page, counters, a query-testing page that shows ranking scores, and a JSON API, behind a bearer token or a password (credentials are kept only as hashes). Read-only unless you set `admin.actions = true`, which lets it start and cancel imports.
- **Privacy**: no telemetry, no request log by default; the optional access log never records queries or client details.
- **Portability**: builds for Linux (including a static musl binary), macOS and FreeBSD on x86_64 and ARM; only Linux x86_64 has been run. Windows is not supported.

## Documentation

- `docs/manpages/dksearch.1.md` is the full reference: commands, configuration, files, security, limitations. `docs/manpages/dksearch-api.7.md` describes the HTTP API.
- `docs/guides/server.md` shows how to run a server from the command line and its configuration file, crawl seeds included; `docs/guides/setups.md` how to set up a document server, editing and remote access.
- `docs/deploy/` has the systemd units, example configuration, reverse-proxy and backup guide.
- `docs/decisions/` (start with its README) holds the decision records (storage, index backend, API, connectors, authentication and so on) with the reasons behind them.
- `ai/AGENTS.md` and `ai/SPEC.md` hold the project rules and specification.

## License

GPL-2.0-only, see `LICENSE`. Vendored code keeps its own licenses (SQLite: public domain; toml-zig, regex-zig, xml-zig and md-zig: LGPL-2.1-or-later with a static linking exception; svg-zig: LGPL-2.1-or-later with the Simple Library Usage Exception; bzip2: BSD-style; Wuffs: Apache-2.0 or MIT; the CA certificate data: MPL-2.0), recorded in `vendor/*/README.md`. Data you import (Project Gutenberg books, Wikipedia text) has its own terms, which you must follow.
