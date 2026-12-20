# 0086: Rebuilding the index while the server runs

Status: accepted; asked for by the owner

## Context

Record 0014 kept rebuild on the command line: it emptied the index and filled it again, so a running server answered from a partial index.

## Decision

- A rebuild is one transaction of `index.db` (clear and refill, then commit). The database is in WAL mode, so searches read the old index until the commit. A rebuild that fails, is stopped or crashes is rolled back. This holds for `dksearch rebuild` too.
- The maintenance page and `POST /api/v1/admin/maintenance` (`op=rebuild`) start it as a job with progress and a stop button, under the writer lock. Only with `[admin] actions = true`.
- The write-ahead log is emptied after the commit.

## Consequences

The log grows to about the size of the index, so a rebuild needs that much free disk in addition to the index. A change of tokenizer or of the index's layout still needs the command line, which creates the index file afresh with `serve` stopped.

## Alternative

Building a second file and swapping it in. The server would have to reopen its connections, and renaming a WAL database that is open is unsafe.
