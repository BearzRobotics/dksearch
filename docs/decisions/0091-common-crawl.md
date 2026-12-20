# 0091: Fetching chosen sites from Common Crawl

Status: accepted; asked for by the owner (SPEC 4.1)

## Decision

- A connector kind `commoncrawl`, built with the crawler. A source names sites; the connector asks Common Crawl's URL index (`index.commoncrawl.org`) for their captures with status 200 and HTML content, and fetches each record from `data.commoncrawl.org` by byte range. Nothing else of a crawl is downloaded.
- It is opt-in like the crawler: nothing happens without such a source. A user agent is required and `delay_ms` applies to every request.
- Records are read by the `dump` connector's WARC reader, so an archived page is handled the same whether it came from a file or from here.
- Only file names under `crawl-data/` from the index are requested. Domain block lists apply. The sites' `robots.txt` is not read: the sites are not contacted, and Common Crawl obeyed it when capturing.
- One crawl per run (`collection`, default the newest). Resuming is by index page within that crawl.

## Measured (2026-12-20)

40 pages of ziglang.org from CC-MAIN-2026-47: 229 seconds, 23 MB of memory, 6.6 MB of data on disk. A record fetch took 0.2 to 0.5 seconds; most of the time was waiting for the index service, which answered 504 to several queries. A query for sqlite.org in the newest crawl failed that way repeatedly. One site and one run: an indication, not a rate to plan by.

## Consequences

The pages are up to some weeks old and a crawl holds only part of a site. Sites with many pages need many index pages and a long run; `max_records` limits it.
