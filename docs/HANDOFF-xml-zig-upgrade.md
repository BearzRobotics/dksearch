# Handoff: upgrading the vendored xml-zig

Written 2026-12-11 by the ebook-zig session. Local note: not committed, nothing in this
repository was changed. Do the upgrade when the maintainer asks for it.

## State

- `vendor/xml-zig` is xml-zig 0.1.0 (`VENDORED_REVISION` 411a0a4). xml-zig is at 0.4.0 and the
  maintainer's `main` has unreleased work on top (below). Per decision 0026 vendored code is not
  edited in place: replace the directory and update `VENDORED_REVISION`.
- xml-zig 0.5.0 is released (2026-12-11): https://github.com/BearzRobotics/xml-zig/releases/tag/v0.5.0
  (asset `xml-0.5.0.tar.gz`, hash `xml-0.5.0-qj7RM5ZSCgA_iz_aO9STADJ_2_kByiWt7oy6n3pFOg3F`).
  Vendor that tag (copy of the tarball contents, record the revision of tag v0.5.0).

## What you get over 0.1.0

0.2.0 fixed BUG-001 to BUG-036 (document arena leak, panic after an error, 4 GiB counters,
quadratic text merge, namespace lookup DoS, unbounded aggregate memory, recursive tree walks,
DOCTYPE checks, writer injection and order faults). 0.3.0 added windows-1252 input and the XHTML
entity set (`xml.entities.xhtml`). 0.4.0 changed the licence. 0.5.0 adds:

- Fixes from a new audit (BUG-037 to BUG-040, 060 to 063, 080 to 084): a text event can no longer
  end in half a UTF-8 character; caller entity values are whitespace-normalised in attribute
  values; a name check that was quadratic with a raised `max_name_bytes`; the tree no longer
  copies the namespace URI for every name (a 1 MB file could use 300 MB); `Writer` cost with many
  prefixed attributes; `xml-parse` options; the exported module follows the importer's
  optimisation mode.
- Writer indentation is capped at 256 levels (`max_indent_levels`).
- More input encodings (decision 0003): the WHATWG label table (`UTF8`, `utf8`), 28 single-byte
  encodings, Shift_JIS and EUC-JP. Useful for RSS feeds and sitemaps in `koi8-r`, `windows-1251`
  and so on. A bad byte is `error.InvalidCharacter`, never U+FFFD.
- Build option `-Dencodings=all|single-byte|japanese|core` (`b.dependency("xml", .{ .encodings = .core })`).
  The tables cost about 50 KB of binary (`all` against `core`). The default is `core` (what 0.4.0 read), so nothing changes unless you ask; use `.all` for koi8-r, windows-1251 feeds and the like.

## Check before upgrading

1. **Licence.** 0.1.0 is MIT. 0.4.0 and later are LGPL-2.1-or-later with a static linking
   exception, and the encoding tables carry BSD-3-Clause terms (see xml-zig `NOTICE`, decision
   0003, accepted by the xml-zig maintainer). Decide whether dksearch's own
   licence and its release notes can take that before replacing the directory. The default `.core`
   keeps the BSD duty out of the binary.
2. **Build.** Import name is `xmlzig` in this project's `build.zig` and `.xml` in
   `build.zig.zon`; the module API names are unchanged for the reader and writer. New in the
   tree: `Document` options are `xml.DocumentOptions`; `xml.Attribute` and `xml.Options` still mean
   the reader's types.
3. **Errors that can now appear:** `UnsupportedEncoding` for an encoding that is not built in or
   not read, `InvalidCharacter` for bytes that are not valid in the declared encoding.
4. **Use of the wrapper `src/xml.zig`** (feeds, sitemaps) and `src/connectors/dump.zig`: run the
   Wikipedia resume test and the Simple English Wikipedia measurement from decision 0026
   (286,047 articles; the reader was about 22 % slower than Expat) again. Not done by us.
5. **Not tested against dksearch.** Nobody ran dksearch's tests against 0.2.0 to 0.4.0.
6. Update `docs/decisions/0026-xml-zig.md` (it says MIT and release 0.1.0) with an addendum.
