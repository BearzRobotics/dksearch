# 0118: Files in projects, drawings shown sandboxed, originals never changed

Date: 2026-12-27

## Context

The owner's charts and posters are Inkscape SVG files, one of 65 MB.

## Decision

- A project keeps SVG, PNG, JPEG, PDF, Markdown and text files, numbered on disk, never under the name sent.
- An SVG can carry script: it is sent with `Content-Security-Policy: sandbox` and `default-src 'none'`.
- Files up to 100 MB; only two bodies over 16 MB are held at once.
- The text of an SVG is read from its text boxes (`src/svgtext.zig`); embedded pictures are skipped.
- dksearch never changes a file kept.

## Consequences

Text drawn as paths is not found. A large upload is held in memory while it is saved.
