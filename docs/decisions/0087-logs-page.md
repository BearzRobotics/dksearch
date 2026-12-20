# 0087: A logs page

Status: accepted; asked for by the owner

## Context

A failed job, a peer that does not answer or a missing external program showed only on the server's error output, if at all.

## Decision

- `events.zig` keeps the newest 200 events of the server process in memory: finished jobs, scheduled starts and refusals, peers that failed, external programs that could not be run or failed. Messages hold names from the configuration, file paths and error names. Never a search query or anything about a client (0012).
- The admin interface's Logs page and `GET /api/v1/admin/events` show them. The page also lists the jobs in `state.db` that failed, stopped or skipped items, which survive a restart and include command-line imports.

## Consequences

Events are lost when the server stops, and a command-line run's events (other than its job) never reach the page. Nothing is written to disk, so there is no log to rotate or to leak.
