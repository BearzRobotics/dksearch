# 0100: Opt-in search statistics

Status: accepted; on the roadmap

## Decision

- Off by default. With `[server] statistics = true`, one line a day in `statistics.txt`: searches, searches that found nothing, API searches. The first page of a search counts, later pages do not. 400 days are kept.
- Numbers only, in keeping with 0012: no query text, address, key or time of day.
- Counts are held in memory and written at most once a minute and at shutdown, since a write for each search would be slow; a crash loses up to the unwritten part.

## Not done

Traffic counters since start (requests by status and time taken) already existed and are not stored.
