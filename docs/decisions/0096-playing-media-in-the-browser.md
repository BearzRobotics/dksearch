# 0096. Playing sound and video in the browser

- Status: Accepted
- Date: 2026-12-26

## Context

Audio and video were searchable (tags, details, subtitles) but could only be downloaded. The roadmap asked for a player with streaming.

## Decision

The document page of an audio or video file whose original is served holds the browser's own `<audio>` or `<video>` element, so no script and no player library. `media-src 'self'` is added to the content security policy. The server answers a single `Range` request with 206, for every served file. Nothing is converted on the server.

## Tested

Unit tests for reading the header; a generated MP3 on a scratch instance, where a requested range matched the file's bytes. Not tried in a graphical browser.

## Not done

Transcoding, adaptive streaming, starting at a time named in the address, and serving files larger than the source's `max_file_bytes`.
