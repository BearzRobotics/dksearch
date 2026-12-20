# 0082: Updating the vendored dependencies (December 2026)

Status: accepted

## Context

All vendored dependencies except bzip2 had newer releases. Records 0001, 0003, 0018, 0026, 0027 and 0077 describe the earlier versions.

## Decision

| Dependency | Before | After |
|---|---|---|
| SQLite | 3.54.1 | 3.55.0 |
| Wuffs | 0.4.0-alpha.11 | 0.4.0-alpha.13 |
| Mozilla CA bundle | 2026-11-05, 118 certificates | 2026-12-03, 113 certificates |
| md-zig | 0.6.0 | 0.8.0 |
| regex-zig | 0.4.0 | 0.8.0 |
| toml-zig | revision 910d645 | 0.4.0 |
| xml-zig | 0.1.0 | 0.5.0 |
| bzip2 | 1.0.8 | unchanged (latest) |

The four maintainer libraries are copied from their release tags; `VENDORED_REVISION` records each. xml-zig is built with its default `-Dencodings=core`, so the encodings read are those of 0.1.0 plus windows-1252.

## Licence

md-zig, regex-zig, toml-zig and xml-zig are now `LGPL-2.1-or-later` with a static linking exception (before: MIT, or no licence file). LGPL 2.1 code can be combined with GPL-2.0-only code, so the licence of dksearch (0005) is unchanged.

## Consequences

- Regular expressions: regex-zig 0.5.0 changed some syntax in the two dialects offered. Perl: `{,n}` is a quantifier, not literal text, and `\\10` and up are octal unless that many groups are open. ERE: an unmatched `)` is literal and `{,n}` is an interval.
- Markdown and XML input has tighter limits and more checks (node and table-cell limits in md-zig; XML errors that were accepted before).
- The only source changes are the SQLite version pinned by a test.
