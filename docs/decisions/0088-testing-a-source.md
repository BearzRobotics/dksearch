# 0088: Testing a source before importing from it

Status: accepted; asked for by the owner

## Decision

- `dksearch test-source NAME`, a **Test** button on the Sources page and `POST /api/v1/admin/sources/test` run the source's own connector into a sink that keeps nothing. It stops after 5 documents or 30 seconds and reports the documents (title, id, address, excerpt), what was skipped and why, and what is wrong: invalid settings, a missing path or program, or no documents at all.
- No index, stored data, job history or writer lock is involved, so it works while an import runs.
- A crawl source is tried on its seeds only (`max_depth` 0, a few pages) without `validators_file` and `report_file`, so it writes nothing. It does ask the sites, politely as configured.
- In the web interface it needs `[admin] actions = true`: it reads the paths of the configuration and uses the network.

## Consequences

Only a configured source can be tried (add it disabled first). The web request waits for the test, up to the time limit; a connector that does not notice the stop may take longer.
