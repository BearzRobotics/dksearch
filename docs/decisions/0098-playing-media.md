# 0098: Playing audio and video in the browser

Status: accepted; on the roadmap

## Decision

- The document page of a recording from a source with `serve_originals = true` has the browser's own `<audio>` or `<video>` player, with `?t=SECONDS` to start part-way.
- `/doc/ID/file` answers `Range` requests for media with 206 and at most 4 MiB; a player asks for the next piece itself. No streaming code, and a file of any size plays. Without a `Range` header a file is served whole up to 64 MiB, as before.
- The same checks as for any original: inside the source's folder after symbolic links, and in the caller's collections. The page policy gains `media-src 'self'`.

## Not done

No transcoding: a format the browser cannot play (often `mkv`) is only offered. Results do not yet link to a time, which needs transcripts.
