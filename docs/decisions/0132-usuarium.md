# 0132: The Usuarium catalogue

Date: 2026-12-29

## Context

The owner wants dksearch to fetch Usuarium itself. It offers a read-only API (CC BY-NC 4.0, one request every five
seconds).

## Decision

A `usuarium` collection of `dksearch download` follows the list of sources page by page and writes one Markdown file a
book, each with the credit. Scans are elsewhere, under their libraries' terms, and are only linked.

## Consequences

The site asks for a client certificate over TLS 1.2, which Zig's TLS does not handle, so these pages are fetched by
running `curl`.

The items of each book's contents (some 1.4 million, hours to fetch) are not fetched.
