# 0095: California's codes and constitution

Status: accepted; asked for by the owner ("other states, one at a time")

## Decision

- Dump format `california` (`src/connectors/dump/california.zig`) reads the Legislative Counsel's `pubinfo_YYYY.zip`. `path` is the file or its folder; in a folder only the newest session is read, which holds the law as it stands.
- One document for each version of a section: `meta.cite` such as `Cal. Penal Code § 187` or `Cal. Const., art. XIII B, § 5`, the headings above it, its history and effective date. Where a section has two versions (one operative later), both are kept and named by the act that wrote them.
- Citations of federal law are recorded (0094). References in California's own wording ("section 5 of this code") are not.
- `fetch-legal california` fetches the newest session's file. The site publishes no size or checksum; the directory's date says when a newer week has replaced the one on disk.

## Tried (2026-12-20)

The session 2027 file (128 MB, written 2026-12-13): 163,467 sections imported in 103 s, 172 MB of memory, 995 MB of index. Downloaded with `fetch-legal`; a second run skipped it.

## Not checked

The addresses given to sections follow the Legislature's usual form, but its site refused an automated request (403), so none was opened. Bills, analyses and votes in the same file are not read. Read the site's terms before passing the text on.
