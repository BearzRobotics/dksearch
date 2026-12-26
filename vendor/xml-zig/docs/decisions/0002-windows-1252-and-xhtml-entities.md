# 0002: windows-1252 input and the XHTML entity set

Status: implemented in 0.3.0.

## Problem

ebook-zig (a library for EPUB, DAISY and other books) reads thousands of
XHTML, SMIL, OPF and NCX documents made by many tools. Surveying a private
library of 219 EPUB files and 8 DAISY sample books from daisy.org, parsing every
XML-like file with 0.2.0 as it was, 14 files failed, for two reasons only:

- 12 books use named entities such as `&nbsp;` that the XHTML DTD defines and
  the document does not declare: `error.UndefinedEntity`.
- 2 DAISY documents declare `encoding="windows-1252"`:
  `error.UnsupportedEncoding`.

Everything else parsed (220 documents declared UTF-8, 5 start with a UTF-8
byte order mark, 85 have no declaration). Callers can work around both, but
the work is generic: every consumer of XHTML would write the same entity table
and the same converter, and the converter has to run before the parser.

## Decision

1. **windows-1252 is a fourth input encoding**, chosen by its declaration
   (`windows-1252`, `cp1252`, `x-cp1252`), decoded exactly like ISO-8859-1 except
   for bytes 0x80-0x9F, which use the WHATWG Encoding Standard's table
   (https://encoding.spec.whatwg.org/#windows-1252). The five bytes Microsoft
   leaves unassigned become the C1 control of the same value, as in browsers,
   so every byte converts and no input is rejected for its bytes. ISO-8859-1
   keeps its strict XML meaning; it is not silently read as windows-1252.
2. **`xml.entities.xhtml`** is the complete XHTML 1.0 set (HTMLlat1, HTMLsymbol,
   HTMLspecial: 248 names, without the five predefined ones), generated from
   the W3C's own `.ent` files, each numeric reference checked against the code
   point the file's comment names. It is opt-in: `Options.entities = &xml.entities.xhtml`.
   Nothing changes for documents that do not ask.
3. The reader still never reads a DOCTYPE's declarations or fetches anything
   (SPEC XML-5). An opt-in table is not entity expansion: the values are fixed
   one-character strings, inserted as text.

## Alternatives

- **Automatic XHTML entities when the DOCTYPE names an XHTML DTD.** Rejected:
  it makes the DOCTYPE affect parsing, which this library avoids on purpose.
  A caller who knows the document is XHTML says so.
- **Keep both in each application.** Rejected: duplicated, and the encoding
  conversion must run before the parser, so applications had to patch the
  declaration's text and copy the whole document.
- **A general encoding library (ISO-8859-x, Shift_JIS, ...).** Not now. The
  survey found one encoding beyond the supported ones. More are added when
  documents need them, each from the WHATWG tables.

## Consequences

- API: one new public namespace (`xml.entities`) and one more accepted
  encoding. `error.UnsupportedEncoding` messages name the supported list.
  No existing behavior changes, so 0.3.0 is a minor release.
- Conformance suite results are unchanged (1445 pass, 0 fail; the 99 refusals
  for an entity or an encoding are still 99).
- Still unsupported: other 8-bit encodings, UTF-32, East Asian encodings.
