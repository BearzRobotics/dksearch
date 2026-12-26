# Using xml-zig

The examples here are compiled and run by `zig build test` (`src/api_examples.zig`).

## Read events

```zig
var src: Io.Reader = .fixed("<doc><p>Hello</p><p>wor<b>ld</b></p></doc>");
var diag: xml.Diagnostic = .{};
var rd = xml.Reader.init(gpa, &src, .{}, &diag);
defer rd.deinit();

var text: std.ArrayList(u8) = .empty;
defer text.deinit(gpa);
while (true) switch (try rd.next()) {
    .text => |t| try text.appendSlice(gpa, t), // borrowed: valid until the next call
    .end_element => |e| if (std.mem.eql(u8, e.name.local, "p")) try text.append(gpa, '\n'),
    .end_of_document => break,
    else => {},
};
```

Every event borrows its strings from the reader; copy what you keep. A start tag `<a/>` is followed by its end event, so you never have to handle empty elements separately. `Name` has `qualified` (`w:p`), `prefix`, `local` and `uri`; `name.is(uri, local)` compares the resolved name.

## Build a tree

```zig
var doc = try xml.Document.parse(gpa, bytes, .{ .trim_blank_text = true }, null);
defer doc.deinit();
const p = doc.root.childNs(ns, "body").?.childNs(ns, "p").?;
const text = try p.textContent(gpa); // you own the result
defer gpa.free(text);
```

`xml.DocumentOptions` (the argument of `Document.parse`; `xml.Options` is the reader's): `keep_comments` (default true: comments and processing instructions are kept, inside the root and in `doc.prolog` / `doc.epilog`; CDATA sections stay CDATA nodes; the DOCTYPE is kept either way), `trim_blank_text` (drop whitespace-only text, except under `xml:space="preserve"`; a run is judged whole, and whitespace written as `&#32;` counts as whitespace), and `reader` for the reader's options. The types of the tree are `xml.Element`, `xml.Node`, `xml.ElementAttribute` (an entry of `Element.attributes`; `xml.Attribute` is the reader's type), `xml.ElementIterator`, `xml.Misc` (an entry of `prolog` or `epilog`) and `xml.Declaration`.

## Write a tree back, with its comments

```zig
var doc = try xml.Document.parse(gpa, bytes, .{}, null);
defer doc.deinit();
// ... read or look things up ...
try doc.write(gpa, &out, .{});   // comments, processing instructions, CDATA, DOCTYPE and the declaration survive
```

What is normalized: quote style and spaces inside tags, how a character was written (`&#65;` comes back as `A`), and `<a></a>` versus `<a/>` is kept. Whitespace between elements is kept as text unless `trim_blank_text` was set; `WriteOptions.indent` re-indents elements that hold no text, leaving elements with text, and everything inside them, as they are (every level adds `indent` spaces to each line below it, but only `WriteOptions.max_indent_levels` levels, default 256: an element nested deeper is written at that level's indentation, so the output of a very deep document grows with its size, not with the square of its depth; only whitespace between elements is affected, and the output reads back to the same tree). A document already in the writer's own style comes back byte for byte.

## Errors

A failure returns an error and fills the `Diagnostic` you passed. `line` and `column` (both `u64`, from 1; columns count bytes) are where the fault is: the offending byte, the start of a bad name or reference, or just past the last byte if the input ends too soon. A reader that has failed stays failed: `next` returns the same error again.

```zig
const result = xml.Document.parse(gpa, "<a>\n  <b>\n</a>", .{}, &diag);
// error.MismatchedTag, diag.line == 3, diag.message says why
```

## Limits for untrusted input

The source may be any `std.Io.Reader`, buffered or not (a buffer makes it much faster).

`Options` bounds `max_depth` (256), `max_name_bytes` (1024), `max_attributes` (256), `max_namespace_bindings` (512), `max_token_bytes` (16 MiB), `max_tag_bytes` (32 MiB), `max_namespace_bytes` (1 MiB) and `max_input_bytes` (unlimited). `max_input_bytes` counts the bytes of the source, before any decoding. Set `doctype = .reject` for formats that never have a DOCTYPE. Declared entities are never expanded.

## Documents that rely on the XHTML DTD, and legacy encodings

Many XHTML documents use `&nbsp;` or `&eacute;` and leave the declaring to the DTD they name. This library never reads DTDs, so such a document is `error.UndefinedEntity` unless you supply the names; `xml.entities.xhtml` is the complete set of XHTML 1.0 (Latin-1, symbols and special characters; the five predefined XML entities are not repeated).

```zig
var doc = try xml.Document.parse(gpa, "<?xml version=\"1.0\" encoding=\"windows-1252\"?><p>caf\xe9&nbsp;\x93ok\x94</p>", .{
    .reader = .{ .entities = &xml.entities.xhtml },
}, null);
defer doc.deinit();
const text = try doc.root.textContent(gpa); // "café\u{a0}“ok”", as UTF-8
defer gpa.free(text);
```

### Input encodings

The result is always UTF-8. The encoding is found from the byte order mark (UTF-16) or the first characters (UTF-16 without a mark), and otherwise from the `encoding` of the XML declaration, which is the only place a declared encoding takes effect (a document without a declaration is UTF-8). The name is matched without regard to case against the labels of the [WHATWG Encoding Standard](https://encoding.spec.whatwg.org/#names-and-labels), so `UTF8`, `utf8`, `cp1251`, `latin2`, `koi8` and `sjis` are understood.

| Read | Declared as (examples) |
|---|---|
| UTF-8 | `UTF-8`, `UTF8` |
| UTF-16 | `UTF-16`, `UTF-16LE`, `UTF-16BE` (the order of the document is detected; a declared order that contradicts it is an error) |
| US-ASCII | `US-ASCII`, `ASCII`: a byte of 0x80 or more is `error.InvalidCharacter` |
| ISO-8859-1 | `ISO-8859-1`, `latin1`, `l1`: every byte is the code point of the same value (not windows-1252, as browsers read it) |
| single-byte, from the standard's tables | `windows-1250` to `windows-1258`, `windows-874` (also `iso-8859-11`), `ISO-8859-2` to `ISO-8859-8` (also `-8-I`), `iso-8859-10`, `-13` to `-16`, `iso-8859-9` (the standard reads it as windows-1254), `KOI8-R`, `KOI8-U`, `IBM866`, `macintosh`, `x-mac-cyrillic` |
| Shift_JIS, EUC-JP | `Shift_JIS`, `sjis`, `windows-31j`; `EUC-JP` (JIS X 0208 and, in EUC-JP, JIS X 0212) |

A byte that the standard leaves undefined in its table (a few in ISO-8859-3, -6, -7, -8, windows-874, -1253, -1255 and -1257), any invalid Shift_JIS or EUC-JP sequence, and a byte of 0x80 or more in a US-ASCII document are `error.InvalidCharacter` at that position, not a replacement character; a document that ends inside a multi-byte character is `error.UnexpectedEof`. Columns and limits count the bytes of the UTF-8 form, except `max_input_bytes`, which counts the source's bytes.

`error.UnsupportedEncoding` ("unsupported or conflicting encoding (see the list in docs/api.md)") is any other encoding: Chinese and Korean ones (GBK, gb18030, Big5, EUC-KR), the stateful ISO-2022-JP, UTF-32, EBCDIC, and names that are not labels of the standard; and a declaration that contradicts how the document was found to be encoded (UTF-16 or a UTF-8 byte order mark with a declaration of another encoding, or a declared UTF-16 in a document that is not). The Chinese and Korean encodings are added when a real document needs them (decision 0003).

### Choosing what is built in: `-Dencodings=`

The tables cost about 50 KB (13 KB single-byte, 43 KB Shift_JIS and EUC-JP). The build option `encodings` (`zig build -Dencodings=all`, and in `build.zig` of a program that depends on xml-zig `b.dependency("xml", .{ .encodings = .all })`). The default is `core` (since 0.5.0), so a program that needs more than 0.4.0 read asks for it; one that does not gets what it had selects:

| `encodings` | Read |
|---|---|
| `all` | everything in the table above |
| `single-byte` | UTF-8, US-ASCII, UTF-16, ISO-8859-1, windows-1252 and the other single-byte encodings |
| `japanese` | the first five, Shift_JIS and EUC-JP |
| `core` (default) | UTF-8, US-ASCII, UTF-16, ISO-8859-1 and windows-1252 (exactly what 0.3.0 and 0.4.0 read; the labels `UTF8`, `utf8`, `unicode-1-1-utf-8` and the other UTF-8, UTF-16 and windows-1252 labels work) |

An encoding that the build leaves out is `error.UnsupportedEncoding` with the message above, found where the declaration names it; a document is never decoded with another encoding's table. The generated tables (`src/encoding_data.zig`, under the BSD 3-Clause License, see `NOTICE`) are not compiled into a `core` build at all, so the BSD duty applies only to a consumer that chooses a level with tables.

## Write

```zig
var w = xml.Writer.init(gpa, &out, .{ .indent = 2 });
defer w.deinit();
try w.declaration();
try w.start("catalog");
try w.start("book");
try w.attribute("id", "b1");
try w.text("Fish & Chips");
try w.end();
try w.finish();
```

The writer escapes everything, rejects invalid names and characters, undeclared prefixes and repeated attributes (`.namespaces = false` turns the namespace checks off, for example to write a fragment), and indents only around elements that hold no text. With an indent, call `mixedContent()` right after `start` and the attributes for an element whose text will follow a child element or comment; otherwise that later `text` is `error.InvalidState` rather than silently altered.
