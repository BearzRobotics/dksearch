# xml-zig

XML 1.0 parser and writer for Zig 0.17, with no dependencies. It reads from any `std.Io.Reader` one event at a time and never needs the whole input in memory; a small in-memory tree is built on top for documents that fit (office-document parts, configuration). It writes to any `std.Io.Writer`. See `ai/SPEC.md` for requirements and known deviations (DTD entities are not expanded but you can supply your own; UTF-8, UTF-16, US-ASCII, ISO-8859-1 and windows-1252 input, and by default the other WHATWG single-byte encodings, Shift_JIS and EUC-JP, all converted to UTF-8 (the build option `-Dencodings=core` leaves the tables out; see below); the XHTML named entities are available as `xml.entities.xhtml`).

```zig
// zig fetch --save https://github.com/BearzRobotics/xml-zig/releases/download/v0.5.0/xml-0.5.0.tar.gz
// (or, from a checkout, in build.zig.zon: .xml = .{ .path = "../xml-zig" })
// build.zig:     exe.root_module.addImport("xml", b.dependency("xml", .{}).module("xml"));
//                (the module takes the target and optimize mode of the program that imports it)

// Streaming: events borrow their data until the next call.
var diag: xml.Diagnostic = .{};
var rd = xml.Reader.init(gpa, &reader.interface, .{}, &diag);
defer rd.deinit();
while (true) switch (try rd.next()) {
    .start_element => |e| std.debug.print("<{s}> in {s}\n", .{ e.name.local, e.name.uri }),
    .text => |t| _ = t,
    .end_of_document => break,
    else => {},
};

// A tree, for documents that fit in memory:
var doc = try xml.Document.parse(gpa, bytes, .{}, &diag);
defer doc.deinit();
const body = doc.root.childNs(ns, "body");
try doc.write(gpa, &out, .{}); // and back out, comments included
```

- Checks well-formedness (matching tags, one root, unique attributes, legal names and characters, valid references), UTF-8, and namespace prefixes; errors carry the line and column of the fault.
- Safe on untrusted input: nesting depth, name length, attribute count, namespace declarations, token and tag size and total input are bounded (`Options`); external entities and DTDs are never fetched or expanded, so entity-expansion attacks do not apply; `.doctype = .reject` refuses a DOCTYPE outright.
- The writer refuses anything that would not read back as written.
- `docs/api.md` — a tutorial for reading, building trees and writing.
- `docs/manpages/` — `xml-zig(3)` (library reference) and `xml-parse(1)`. Render with `pandoc -s -t man FILE.md -o FILE`.
- `docs/architecture.md` — how it is put together; `docs/decisions/` — design decisions.
- `zig build cli` — builds `zig-out/bin/xml-parse` (`check`, `events`, `text`; the limits can be raised with `--max-token-bytes`, `--max-depth` and `--max-input-bytes`).

`zig build test` runs the tests; `zig build conformance -Dsuite=DIR/xmlconf` runs the W3C conformance suite (`scripts/fetch-conformance.sh` downloads it).

**Input encodings and size.** The tables for the other WHATWG single-byte encodings (windows-1250 to 1258, ISO-8859-2 to 16, KOI8-R, ...), Shift_JIS and EUC-JP cost about 50 KB in a program that reads XML (13 KB for the single-byte ones, 43 KB for Shift_JIS and EUC-JP). `-Dencodings=` chooses what is built in: `core` (the default since 0.5.0: UTF-8, US-ASCII, UTF-16, ISO-8859-1 and windows-1252, which is exactly what 0.4.0 read; a document that declares another encoding is `error.UnsupportedEncoding`, and the label `UTF8` and the other labels of UTF-8 work), `single-byte`, `japanese`, or `all`. A consumer that needs Windows or ISO-8859 code pages, KOI8, Shift_JIS or EUC-JP must ask for them, for example `b.dependency("xml", .{ .encodings = .all })`; the tables are under the BSD 3-Clause License (`NOTICE`), a duty that applies only to a build that includes them. As a dependency: `b.dependency("xml", .{ .encodings = .all })`. See `docs/api.md` and `docs/decisions/0003-more-input-encodings.md`.

## License

Copyright (c) 2026 Dakota James Owen Keeler.

xml-zig is free software under the GNU Lesser General Public License, version
2.1 or (at your option) any later version, with the Simple Library Usage
Exception (`LGPL-2.1-or-later WITH Simple-Library-Usage-exception`).
The exception lets you link it, also statically, into a program under terms of
your choice, if you give prominent notice that the program uses xml-zig, and
include its copyright notice among any the program displays. It comes with no
warranty. See `LICENSE`. Releases made before this change were published under the MIT License.

The XHTML entity names in `src/entities.zig` come from the W3C's XHTML 1.0
entity sets. `src/encoding_data.zig` (in every build except `-Dencodings=core`) holds data of the
WHATWG Encoding Standard under the BSD 3-Clause License; see `NOTICE`.
