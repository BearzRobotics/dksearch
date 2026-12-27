# 0107: An override for robots.txt

Status: accepted, as asked by the owner; brought to `main` on 2026-12-27 (it was 0083 on the `deps-robots-roadmap` branch)

## Context

The crawler always obeyed `robots.txt` (0017, 0018). The specification now says to respect it by default.

## Decision

A crawl source may set `ignore_robots = true` (default false; also in the administration interface). The allow and disallow rules are then not applied, including the "disallow all" that stands for an unreadable file. `robots.txt` is still fetched, so `Crawl-delay` and sitemaps work. `delay_ms`, backoff, block lists, private-address refusal and page `noindex`/`nofollow` are unchanged.

It is a source option only. A seeds file cannot set it, so importing a seed collection grants no bypass (SPEC 4.3).

## Alternatives

- A list of hosts to ignore the rules for: narrower, but more to maintain. A separate source with its own seeds file and `follow_external` off gives the same effect.

## Consequences

With `follow_external`, the override reaches sites the administrator never listed. Site owners may block the crawler, and a site's terms may forbid the fetching.
