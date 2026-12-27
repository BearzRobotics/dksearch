# 0098. Reading e-books in the browser with ebook-zig

- Status: Accepted
- Date: 2026-12-26

## Context

The owner asked for more formats to be readable in the browser, using their library ebook-zig. dksearch indexed EPUB only and offered every e-book as a download.

## Decision

Vendor ebook-zig 0.1.0-rc.9 (`vendor/ebook-zig`, LGPL-2.1-or-later with a linking exception; its own xml-zig and libarchive come with it), built with `-Dcbr=false` so no C library is added. MOBI, AZW3, FictionBook and comic archives are indexed through it. EPUB stays with `officetext` for indexing.

`/doc/<id>/read` writes its own HTML from the library's blocks, one section a page. The book's markup, styles and scripts never reach the browser. Pictures are served only when their first bytes are PNG, JPEG, GIF or WebP.

## Tested

Unit tests with a FictionBook, including markup typed into its text. The library has its own tests. No MOBI or comic was tried through dksearch.

## Not done

Table columns (a row is shown as a line), the book's styles and fonts, remembering the place read, CBR, and reusing a parsed book between pages.
