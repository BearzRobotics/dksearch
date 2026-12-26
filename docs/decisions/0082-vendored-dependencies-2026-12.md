# 0082. Vendored dependencies brought up to date

- Status: Accepted (2026-12-25), at the owner's request
- Date: 2026-12-25

## Decision

| Dependency | Was | Now |
|---|---|---|
| toml-zig | revision 910d645 | 0.4.0 |
| regex-zig | 0.4.0 | 0.9.0 |
| xml-zig | 0.1.0 | 0.5.0 |
| md-zig | 0.6.0 | 0.8.0 |
| SQLite | 3.54.1 | 3.55.0 |
| Mozilla CA bundle | 2026-11-05, 118 certificates | 2026-12-03, 113 certificates |
| Wuffs | 0.4.0-alpha.12 | 0.4.0-alpha.13 |
| bzip2 | 1.0.8 | unchanged (current) |

The four Zig libraries are copied as released, with no local patches. Each records its revision in `VENDORED_REVISION`. The SQLite amalgamation's SHA3-256 matches the value published on sqlite.org, and the CA bundle and Wuffs hashes are in their READMEs.

No dksearch code changed except the test that pins the SQLite version.

## Licences

toml-zig, regex-zig, xml-zig and md-zig moved from the MIT licence to LGPL-2.1-or-later with a static linking exception. LGPL-2.1 allows its code to be distributed under GPL version 2, so they remain usable in dksearch (GPL-2.0-only).

## Consequences

The new CA bundle trusts fewer roots. A site whose chain ends at a removed root now fails verification; `ca_bundle = "system"` is the override. regex-zig and xml-zig gained features (a PCRE dialect, more input encodings) that dksearch does not turn on.
