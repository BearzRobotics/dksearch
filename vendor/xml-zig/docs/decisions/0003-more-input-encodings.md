# 0003: More input encodings, from the WHATWG Encoding Standard

Status: accepted by the maintainer (implemented in 0.5.0). The maintainer decided:
(a) the marking of the encoding tables as BSD-3-Clause is accepted; (b) the default of
`-Dencodings` is `core`, so a consumer who does nothing gets exactly what 0.4.0
read and carries no BSD duty; (c) BUG-062 (unbounded indentation) is fixed by a cap
(`max_indent_levels`, 256); (d) release 0.5.0. The BSD duty applies only to a
consumer that chooses a level with tables (`single-byte`, `japanese`, `all`).

## Problem

0.4.0 reads UTF-8, US-ASCII, UTF-16, ISO-8859-1 and windows-1252; any other
declared encoding is `error.UnsupportedEncoding` (decision 0002 said others
would be added when real documents need them). The consumers (ebook-zig,
dksearch, dksh) meet documents whose declarations are none of these:

- spelling variants of what is supported: `UTF8`, `utf8`;
- ISO-8859-15, ISO-8859-2, windows-1251, KOI8-R (a real public feed,
  opennet.ru, declares `koi8-r`; another, gazeta.ru, `windows-1251`);
- Japanese DAISY 2.02 books in Shift_JIS, and EUC-JP documents (the W3C XML
  Conformance Test Suite's `japanese/` directory has both).

## Decision

1. **The reference is the WHATWG Encoding Standard**
   (https://encoding.spec.whatwg.org/, Living Standard last updated
   10 December 2026, retrieved 2026-12-11): its label table (section 4.2, as
   `encodings.json`) decides what a declared name means, and its index files
   (`index-*.txt`) are the character tables. They are the primary source, and
   the one that browsers, and so most producers of legacy documents, agree on.
2. **Labels.** A declared name is matched without regard to ASCII case against
   the standard's labels for the encodings below, so `UTF8`, `utf8`,
   `unicode-1-1-utf-8`, `cp1251`, `latin2`, `koi8`, `sjis`, `ms932` work.
   Not matched: names that are not labels of the standard (`utf_8`, names with
   white space). Two groups keep the meaning XML has always given them, where
   the standard folds them into windows-1252 because browsers must read
   mislabelled HTML:
   - `us-ascii`, `ascii`, `ansi_x3.4-1968`: US-ASCII, where a byte of 0x80 or
     more is an error (unchanged for `us-ascii`; the other two are new);
   - `iso-8859-1`, `iso8859-1`, `iso88591`, `iso_8859-1`, `iso_8859-1:1987`,
     `iso-ir-100`, `csisolatin1`, `l1`, `latin1`, `latin-1` (the last is not in
     the standard; the reader already took it), `cp819`, `ibm819`: ISO-8859-1,
     where every byte is the code point of the same value.

   `windows-1252`, `cp1252` and `x-cp1252` are windows-1252, as before. Where
   the standard folds a name the other way, it is followed, because that is
   what the world's software does with such documents: `iso-8859-9` is
   windows-1254, `iso-8859-11` and `tis-620` are windows-874.
   The UTF-16 labels of the standard (`utf-16`, `ucs-2`, `unicode`, ...) are
   accepted for a document detected as UTF-16; only `utf-16le` and `utf-16be`
   must agree with the byte order found. (The standard's `utf-16` means
   little-endian; XML's means "found from the byte order mark", which is kept.)
3. **Single-byte encodings** (all of the standard's except `x-user-defined`,
   which is not an encoding of text): IBM866, ISO-8859-2 to 8859-8, 8859-8-I,
   8859-10, 8859-13 to 8859-16, KOI8-R, KOI8-U, macintosh, windows-874,
   windows-1250 to windows-1258 and x-mac-cyrillic, as 128-entry tables for
   the bytes 0x80-0xFF (the bytes below are ASCII in all of them). Windows-1252
   is now one of these tables, generated like the others.
4. **Shift_JIS and EUC-JP** with `index-jis0208` and, for EUC-JP, `index-jis0212`,
   following the standard's decoders (sections 13.1.1 and 13.3.1) and its
   mapping of Shift_JIS pointers 8836-10715 to U+E000 onwards. Not added:
   ISO-2022-JP (stateful; it needs a mode in the decoder), GBK, gb18030, Big5
   and EUC-KR. **No Chinese or Korean encodings are added now**: their tables
   are large, and no document that needs them has turned up. They are added
   when a real document needs them. The W3C suite's ISO-2022-JP documents
   (`weekly-iso-2022-jp.xml`, `pr-xml-iso-2022-jp.xml`) stay
   `UnsupportedEncoding`.
5. **Invalid input is an error, never U+FFFD.** The standard's decoders
   substitute U+FFFD for a byte or sequence that is not valid, which suits a
   browser and not an XML processor: it would silently change a document, and
   U+FFFD is a legal XML character that nothing downstream would flag. So:
   - a byte that the table leaves undefined (a few in ISO-8859-3, -6, -7, -8,
     windows-874, -1253, -1255, -1257), and a Shift_JIS or EUC-JP sequence that
     is not valid or whose pointer has no character, is `error.InvalidCharacter`,
     reported where the character would have been (line and column of the UTF-8
     output, as for UTF-16);
   - a document that ends inside a multi-byte character is `error.UnexpectedEof`;
   - a decoded character must still be an XML `Char`, as for every encoding.

   The standard's rule that an ASCII byte in a trail position is pushed back
   and read again matters only for recovering after the error and is not needed.
   Bytes 0x80-0x9F that the windows pages leave unassigned are, in the
   standard's tables, the C1 control of the same value, so every byte of those
   pages decodes (as 0002 decided for windows-1252).
6. **Where an encoding takes effect is unchanged.** The only place a declared
   encoding is applied is the XML declaration, after it has been read as
   (ASCII-compatible) UTF-8, and only if the document so far is UTF-8 without a
   byte order mark. A UTF-8 byte order mark, or UTF-16, with a declaration that
   names another encoding is refused as before; a declared UTF-16 or UTF-8 that
   contradicts the detected encoding is refused as before. Positions and limits
   count the UTF-8 form of what was read; `max_input_bytes` counts source bytes
   (every byte still goes through `tossRaw` once).
7. **Generated data.** `scripts/fetch-encodings.sh DIR` downloads the files into
   a new directory; `scripts/gen-encodings.py DIR > src/encoding_data.zig`
   writes the tables and labels. Only the generated Zig is committed. Its header
   records the source, the retrieval date, the sha256 of `encodings.json` and
   the identifier and date of each index file. `scripts/compare-codecs.py`
   checks the reader against the index files (through an independent
   implementation of the standard's decoders) and against Python's codecs.
8. **A build option chooses the tables** (added after the maintainer approved
   the work and asked for it). `-Dencodings=` with four values:
   `all`, `single-byte` (core and the WHATWG
   single-byte encodings), `japanese` (core, Shift_JIS and EUC-JP) and `core`
   (UTF-8, US-ASCII, UTF-16, ISO-8859-1 and windows-1252, which is what 0.4.0
   read; **the default since 0.5.0**, decided by the maintainer). `build.zig` turns it into a generated module `xml_options` with two
   booleans, `single_byte` and `japanese`, which is attached to the library module;
   so it reaches a dependent the same way as `zig build test`:
   `b.dependency("xml", .{ .encodings = .core })`.
   In `src/encodings.zig` those booleans are comptime: `encoding_data.zig` is
   imported only if one of them is on, the lookups of the tables sit in
   `if (comptime ...)` branches, and a label whose table is absent is not found.
   The reader then reports `error.UnsupportedEncoding` at the declaration, as
   for any unknown name, and the message says that `-Dencodings` may have left
   it out. Nothing is decoded with another encoding's table. windows-1252 is in
   every build (a 32-entry table in `encodings.zig`, as in 0.4.0, checked by a
   test against the generated one), and so are the labels of UTF-8, UTF-16,
   US-ASCII, ISO-8859-1 and windows-1252, which are listed by hand so that a
   `core` build needs nothing generated. The tests that need tables are in files that
   `encoding_tests.zig` imports only for the levels that have them
   (`encoding_tests_single_byte.zig`, `_japanese.zig`, `_mixed.zig`); the
   always-compiled ones check, for each level, what is read and what is refused
   (`core` refuses Shift_JIS, KOI8-R and the rest with `UnsupportedEncoding` at the
   declaration's encoding name), and all four levels pass `zig build test`.

## Alternatives

- **Convert in the caller** (the ebook-zig way before 0.3.0 for windows-1252):
  every consumer would carry the tables and a converter that runs before the
  parser, and each would have to find the declaration first. Rejected, for the
  reason given in 0002.
- **No option; always link every table** (the first version of this record).
  Simplest, but about 50 KB in every program that parses XML, and the BSD notice
  duty (below) for every consumer. Replaced by item 8 when the maintainer asked.
- **A run-time option** (`Options.encodings`) instead of a build option.
  Would not keep the tables out of the binary: the reader would still reach
  them. Rejected.
- **One build flag per encoding.** More than anyone needs; the four levels
  split by what costs bytes (jis tables 36 KB, single-byte tables and labels
  about 13 KB). More levels can be added to the enum without changing the design.
- **Following the standard's U+FFFD replacement.** Rejected (item 5).
- **iconv, ICU, or a table-driven loader at run time.** Dependencies
  (SPEC XML-10) and file-system access (XML-6) for what a few arrays do.
- **Python's, or glibc's, tables** instead of the standard's: they differ in
  places (below), and the standard is what the documents were, in practice,
  tested against by browsers.
- **Compressing the JIS tables** (they are plain `u16` arrays: jis0208
  11104 entries, jis0212 7211). A run-length or two-level form would save
  perhaps a third of 36 KB at the price of a decoder that has to be right
  too. Not done.
- **Adding GBK, Big5, EUC-KR, gb18030 now** (item 4).

## Differences from Python's codecs

Measured over every byte (single-byte encodings) and every lead and trail byte
sequence of Shift_JIS and EUC-JP (`scripts/compare-codecs.py`; the reader agrees
with the standard in all of them). Where they differ the code follows the
standard.

- **windows-874, 1250, 1251, 1252, 1253, 1254, 1255, 1257, 1258:** Python's
  codecs raise an error for the bytes Microsoft left unassigned (5 in 1252, 1
  in 1251, 23 in 874, ...). The standard maps each to the C1 control of the same
  value (all in 0x80-0x9F), and so does the reader.
- **windows-1255, byte 0xCA:** U+05BA in the standard (added after Python's
  table); undefined in Python.
- **KOI8-U, bytes 0xAE and 0xBE:** U+045E and U+040E in the standard (the
  current KOI8-U); Python has the box-drawing characters U+255D and U+256C of
  RFC 2319's older table.
- **Shift_JIS:** Python's `shift_jis` is JIS X 0208 proper; the standard's is
  Windows-31J (code page 932). Six pairs differ in meaning (0x8160 is U+FF5E
  FULLWIDTH TILDE, not U+301C; 0x8161 U+2225, not U+2016; 0x817C U+FF0D, not
  U+2212; 0x8191 U+FFE0, 0x8192 U+FFE1, 0x81CA U+FFE2, not U+00A2, U+00A3,
  U+00AC), and 2725 pairs that Python refuses are mapped by the standard: NEC
  row 13 (lead 0x87, 83 characters), the NEC-selected IBM extension (0xED and
  0xEE, 374), the IBM extension (0xFA-0xFC, 388) and the user-defined area
  0xF040-0xF9FC (1880), which becomes U+E000 to U+E757. Byte 0x80 is U+0080 in
  the standard; an error in Python.
- **EUC-JP:** the same six differences (0xA1C1, 0xA1C2, 0xA1DD, 0xA1F1, 0xA1F2,
  0xA2CC) and a seventh, 0x8F 0xA2 0xB7 (JIS X 0212), which is U+FF5E in the
  standard and U+007E in Python; and 457 sequences Python refuses: NEC row 13
  (0xADA1...) and the IBM extension rows 0xF9-0xFC.
- Single-byte ISO-8859-x, IBM866, KOI8-R, macintosh and x-mac-cyrillic: no
  difference with Python's iso8859_x, cp866, koi8_r, mac_roman, mac_cyrillic.

## Licence and provenance

The standard says (https://encoding.spec.whatwg.org/#ipr): "Copyright (c) WHATWG
(Apple, Google, Mozilla, Microsoft). This work is licensed under a Creative
Commons Attribution 4.0 International License. To the extent portions of it are
incorporated into source code, such portions in the source code are licensed
under the BSD 3-Clause License instead." The generated tables and labels are
such portions. What was done about it:

- `NOTICE` (new) reproduces the BSD 3-Clause text with the WHATWG copyright
  line and the statement of changes; `src/encoding_data.zig`'s header says the
  same and carries `SPDX-License-Identifier: LGPL-2.1-or-later WITH
  Simple-Library-Usage-exception AND BSD-3-Clause`. `LICENSE` is unchanged.
- The files the script downloads are CC BY 4.0 and are not committed.

**Possible conflict with the project's licence, for the maintainer (nothing was
changed).** BSD-3-Clause is compatible with LGPL-2.1-or-later, and the tables
may be part of a library licensed that way. But LICENSE's exception promises
that a work that links the library statically may be distributed "under terms of
your choice" provided only that it gives prominent notice that the Library is used
(a) and shows the Library's copyright notice if it displays copyright notices
(b). BSD-3-Clause clause 2 requires that binary redistributions reproduce the
WHATWG copyright notice, conditions and disclaimer "in the documentation and/or
other materials provided with the distribution", and clause 3 forbids using the
names of the copyright holders to endorse. A consumer that links xml-zig
statically and ships only a binary therefore has one more duty than (a) and (b)
state, whenever the tables are linked in. With `-Dencodings=core` they are not:
`encoding_data.zig` is not imported then, so the BSD terms (and `NOTICE`) apply
to the builds that include it and to nothing else; `NOTICE` and the README say
so. A consumer that wants no extra duty builds with `core`. **The maintainer has
decided this question (0.5.0):** the BSD-3-Clause marking is accepted, and the
default is `core`, so a consumer that does not choose gets no tables and no BSD
duty; the duty applies only to a consumer that chooses `single-byte`, `japanese`
or `all`. (Hand-written labels for UTF-8, UTF-16 and windows-1252 and the 32-entry
windows-1252 table are in every build; the latter was in 0.3.0 and 0.4.0, the
former are names of the standard's label table, listed here because a core build
must not need the generated file. They are not treated as covered by the BSD terms.)
I am not a lawyer. `NOTICE` now reproduces the WHATWG's `LICENSE` file's
statement and its BSD 3-Clause section verbatim, read from
https://github.com/whatwg/encoding/blob/main/LICENSE on 2026-12-11; it agrees with
the standard's "Intellectual property rights" section (https://encoding.spec.whatwg.org/#ipr):
CC BY 4.0 for the work, BSD 3-Clause for portions incorporated into source code.

**Consequence of the default for consumers.** A consumer that relied on 0.4.0
gets exactly its behaviour. `UTF8`, `utf8`, `unicode-1-1-utf-8` and the other
labels of UTF-8, UTF-16 and windows-1252 work at `core` (tests in
`encoding_tests.zig` and `encodings.zig`). A consumer that wants windows-1250 to
1258, ISO-8859-2 to 16, KOI8, Shift_JIS or EUC-JP must ask:
`b.dependency("xml", .{ .encodings = .all })`; a document declaring such an
encoding is otherwise `error.UnsupportedEncoding`.

## Consequences

- Programs that use `Reader` (the tree parser too) grow, by the level chosen. Measured
  with Zig 0.17.1 on x86-64 Linux; `zig build cli -Dencodings=LEVEL` (`xml-parse`), and
  a small Reader-only program built as a dependent project with
  `b.dependency("xml", .{ .encodings = LEVEL })`; both `strip`ped, in bytes:

  | level | ReleaseSmall `xml-parse` | ReleaseFast `xml-parse` | ReleaseSmall Reader-only | ReleaseFast Reader-only |
  |---|---|---|---|---|
  | 0.4.0 (for comparison) | 193 392 | 644 824 | | |
  | `core` | 195 496 (+2 104) | 652 872 (+8 048) | 199 528 | 642 840 |
  | `single-byte` | 208 808 (+15 416) | 667 528 (+22 704) | 213 112 | 657 672 |
  | `japanese` | 238 664 (+45 272) | 697 208 (+52 384) | 242 824 | 687 272 |
  | `all` | 245 896 (+52 504) | 704 648 (+59 824) | 250 328 | 695 032 |

  A program that only uses `Writer` is 157 288 (ReleaseSmall) and 581 624
  (ReleaseFast) at every level, as in 0.4.0. `all` over `core`: +50 400 and
  +51 776 for `xml-parse`, +50 800 and +52 192 for the Reader-only program. What
  `core` costs over 0.4.0 is the decoders' code (Shift_JIS and EUC-JP stay in
  the reader and look up nothing) and the hand-written labels. The `japanese`
  level also links the label list of the standard, because it is searched at run
  time (about 6 000 bytes); `single-byte` does not link the jis tables
  (jis0208 22 208 bytes, jis0212 14 422); neither links what the other has.
  The 28 single-byte tables are 7 168 bytes. That the tables are not in a `core`
  build was checked by size and by the consumer program, which under `core` and
  `single-byte` answers a Shift_JIS declaration with `UnsupportedEncoding` and
  under `japanese` and `all` reads it.
- Speed: the new decoders are in `decodeNext`, which only runs for documents
  that are not UTF-8; UTF-8 parsing has the same code as before except that
  `takeByte` counts a CR's line before looking ahead (below).
- One behaviour changed besides the new encodings: the position of a fault found
  while looking ahead past a carriage return (an undecodable byte in a
  non-UTF-8 document, or the input limit) is now on the next line, where the
  character is; before, it was reported at the CR. No test depended on it.
- `iso-8859-9` and `iso-8859-11` are read as windows-1254 and windows-874, as
  the standard does, not as the strict ISO tables. For ISO-8859-9 the only
  difference is in 0x80-0x9F (C1 controls in ISO, printable characters in
  windows-1254); ISO-8859-11 and windows-874 differ in 0x80-0x9F too. A
  document that really uses those bytes as C1 controls is misread; that is
  the price of following the standard, and the same choice as for windows-1252.
- The new labels `ascii` and `ansi_x3.4-1968` are US-ASCII; a document that
  declared `ascii` and carried bytes of 0x80 or more was `UnsupportedEncoding`
  and is now `InvalidCharacter`.
- The encoding name in `Decl.encoding` is the document's own string, as before.
- Tests: `src/encoding_tests.zig` (every label; every defined byte of every
  table checked against the table and against hand-checked known characters;
  every undefined byte as an error with its position; Shift_JIS and EUC-JP
  documents with names, attributes, text, comments, CDATA, a processing
  instruction and ASCII-valued trail bytes; every two-byte sequence; malformed
  and truncated sequences; limits and columns on the UTF-8 form; allocation
  failure; 4000 random and damaged documents read whole, and one and three bytes
  at a time, which must fail alike), and the existing comparison of events
  across chunk and buffer sizes now includes every new encoding.
  `scripts/compare-codecs.py` (not part of `zig build test`; it needs Python and
  the downloaded index files) checks all 28 single-byte tables, 15 584
  Shift_JIS and 56 962 EUC-JP sequences against the standard's algorithm and
  Python's codecs; the reader differs from the standard in none.
- Real documents read: the W3C suite's `weekly-euc-jp.xml`,
  `weekly-shift_jis.xml` (events and text identical to `weekly-utf-8.xml`) and
  the first part of `pr-xml-euc-jp.xml` and `pr-xml-shift_jis.xml`; two public
  RSS feeds (KOI8-R and windows-1251) give the same events as their Python
  transcodings. The conformance suite's pass counts are unchanged (1445 pass,
  0 fail); the Japanese `error`-type tests are not judged by the runner.
- The build option is tested at all four levels (`zig build test -Dencodings=LEVEL`),
  and through a dependent project (`b.dependency("xml", .{ .encodings = ... })`),
  whose Reader-only program reads Shift_JIS under `all` and `japanese` and
  reports `UnsupportedEncoding` under `core` and `single-byte`.
- Open: the licence question above; ISO-2022-JP; GBK, gb18030, Big5, EUC-KR;
  legacy encodings for the writer (output is UTF-8 only, as before).
