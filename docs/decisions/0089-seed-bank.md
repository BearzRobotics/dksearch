# 0089: A seed bank over the crawl's seeds file

Status: accepted; asked for by the owner

## Decision

- The seed bank is the TOML seeds file of a crawl source, not a second store: each `[[site]]` entry may carry `name`, `description`, `enabled`, `sitemap`, `depth`, `max_pages`, `priority` and `schedule`; a category is a section. The file stays hand-editable and comments are kept.
- The crawler leaves out disabled seeds and takes higher priorities first. `depth` and `max_pages` can only narrow the source's `max_depth` and `max_pages_per_host`. Two seeds on one site share the smaller page limit. `schedule` is a note for people; sources are what is scheduled.
- The admin page (Seed bank) and `/api/v1/admin/seeds` list, add, edit, switch off, delete, import and export. Editing needs `[admin] actions = true` and works only on a `.toml` seeds file.
- Importing copies only the keys above, so a shared collection cannot set `ignore_robots`, private addresses or network limits; those are settings of the source, not of a seed. A plain list of addresses can be imported too.

## Consequences

A plain-text seeds file has no categories or limits and is not edited here: point the source at a `.toml` file and import the list. A saved file is rewritten by the TOML writer (the previous one is kept as `.bak`).
