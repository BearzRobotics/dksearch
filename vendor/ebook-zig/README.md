# ebook-zig

A Zig library for reading digital publications (EPUB, DAISY, MOBI, AZW3/KF8,
FictionBook, comic archives),
independent of any GUI toolkit. Scope and goals: `ai/SPEC.md`. Engineering
rules: `ai/AGENT.md`.

**Status: 0.1.0-rc.9, a release candidate for feedback; no stability promise.** No format is claimed to be
completely implemented. `docs/standards.md` says what is covered and how it was
tested.

## What it does

| | |
|---|---|
| Read | EPUB 2 and 3, DAISY 2.02 and 3, MOBI (and PalmDOC), AZW3/KF8, FictionBook 2, CBZ, CBR, CB7 and CBT comics; EPUB and DAISY also unzipped |
| One model | metadata, cover, resources, reading order, contents, page list, landmarks |
| Content | any text document as a flat list of blocks: headings, paragraphs, lists, tables, notes, pictures, links, anchors; language and direction |
| Saved places | reading positions and highlights that survive a new version of the library |
| Audio books | media overlays and DAISY timing as a timeline and a player state machine; you supply the audio output |
| Styles | CSS syntax; computed styles for a small set of properties (`docs/decisions/0007-blocks-and-styling.md`); the book's embedded fonts |
| Check | a subset of EPUB's rules; basic checks for the other formats |
| From C | an optional, unstable interface (`include/ebook.h`) |

It does **not** lay out or draw pages, apply CSS beyond that small set, shape
text, play audio, run scripts, or open DRM-protected content.

Reading CBR comics compiles a vendored part of libarchive and links libc. It is
on by default for Linux; `-Dcbr=false` (or `.cbr = false` given to
`b.dependency`) leaves a pure Zig library
(`docs/decisions/0009-libarchive-for-rar.md`).

## Use

```zig
const ebook = @import("ebook");

// `bytes` is the whole file and must outlive `book`.
var diag: ebook.Diagnostic = .{};
var book = try ebook.Publication.open(gpa, bytes, .{}, &diag);
defer book.deinit();

for (book.sections) |section| {
    const index = section.document orelse continue;
    var doc = try book.blocks(gpa, index, &diag);
    defer doc.deinit();
    for (doc.blocks) |block| {
        const text = doc.text[block.start..block.end];
        // Use block.kind, block.style, and block.runs for emphasis and links.
        _ = text;
    }
}
```

- `book.read(gpa, index, &diag)` gives a resource's bytes (XHTML, pictures,
  style sheets); `book.resolve(index, href)` follows a reference from it;
  `book.cover` is the cover picture's index, if the book names one.
- `doc.text` keeps the book's soft hyphens (U+00AD): skip them when searching,
  and show them only where a line breaks.
- `run.font` is the book's own font for a run, if it has one: an index into
  `doc.fonts`, whose `resource` you `read` to get the file.
- `run.decoration` holds the lines to draw (links are underlined unless the
  book says otherwise); `run.vertical_align` marks super- and subscripts.
- `run.typography` and `block.style` carry spacing, line height, small
  capitals, list markers (`ebook.style.marker`) and so on; draw backgrounds and
  borders from `doc.containers`.
- Text a style sheet adds is in `doc.text` in runs marked `generated`.
  `block.marker` is a list item's bullet or number; `first_letter` and
  `first_line` carry drop capitals and first-line styles.
- Set `book.viewport` (CSS pixels) to your page size, so that style sheets
  with size conditions (`@media (max-width: ...)`) apply.
- A run with `noteref` links to a footnote or endnote: `note(fragment)` on the
  target's blocks gives its range. Do not show a note's blocks in place when it
  is `hidden`.
- A contents entry is a resource and a fragment: `doc.anchor(fragment)` is its
  offset in `doc.text`. (A fragment from `Publication.resolve` is as written in the link, percent escapes included.)
- **Do not save offsets**: a new version of the library may change them. Save a
  position instead (`docs/decisions/0010-saved-positions.md`):

  ```zig
  var point = try ebook.position.capture(gpa, &book, index, &doc, offset, .forward);
  defer point.deinit(gpa);
  const line = try point.encode(gpa); // one line of text to store

  var saved = try ebook.position.Point.parse(gpa, line);
  defer saved.deinit(gpa);
  const place = try ebook.position.resolve(gpa, &book, saved); // resource, offset, quality
  ```

  A highlight is two points, its end captured with `.backward`. To exchange
  passages with other readers, `position.quote` and `position.fromQuote` give and
  take the Web Annotation text quote (prefix, exact, suffix).
- After `open`, `read`, `blocks` and `resolve` may be called from several
  threads at once.
- On failure the error says what kind it is. `diag.code` is **optional**: it is
  null when the failure has nothing more to say, such as running out of memory.

      if (diag.code) |code| std.log.err("{s} {s}: {s}", .{ code.id(), diag.resource(), code.message() });

To depend on a release from another Zig project:

    zig fetch --save https://github.com/BearzRobotics/ebook-zig/releases/download/v0.1.0-rc.9/ebook-0.1.0-rc.9.tar.gz

then in `build.zig`:

    const ebook = b.dependency("ebook", .{ .target = target, .optimize = optimize });
    module.addImport("ebook", ebook.module("ebook"));

## Build

    zig build test              # Zig 0.17.1; offline, all dependencies are in the tree
    zig build -Dcapi            # also the C libraries (libebook.so, libebook_static.a) and header
    zig build -Doptimize=ReleaseSafe

    zig-out/bin/ebookcheck FILE...    # report faults (docs/manpages/ebookcheck.1.md)
    tests/survey.sh DIR               # counts-only check over a library of real books
    tests/fetch-corpus.sh             # public test books (about 2 GB, not in the repository)

## Documentation

- `docs/architecture.md` — current structure.
- `docs/standards.md` — standards coverage matrix.
- `docs/security.md` — what is bounded, how it was tested, what is left.
- `docs/performance.md` — measured time and memory.
- `docs/dependencies.md` — dependencies, versions, licenses.
- `docs/decisions/` — architectural decisions.
- `docs/roadmap.md` — what is next.

## License

LGPL-2.1-or-later with a linking exception, so a program may link ebook-zig
statically and be distributed under its own terms; changes to ebook-zig itself
stay under the LGPL (`LICENSE`). Releases up to 0.1.0-rc.4 were
GPL-2.0-or-later. Each source file carries an SPDX identifier. The vendored
xml-zig keeps its MIT license; the Unicode tables in `src/unicode` are under the
Unicode License V3. libarchive (only with `-Dcbr`) is under BSD licenses, whose
notices must go with binaries (`vendor/libarchive/COPYING`).
