# 0139: Recordings are transcribed while being indexed

Date: 2026-12-30

## Context

0051 indexed audio and video by their tags and subtitle files only. The owner wants the words spoken in them found.

## Decision

- A files source with `media = true` may set `transcribe = true`, `whisper_model` and `transcript_dir`.
- A recording with no subtitle or lyrics file beside it is turned into a WAV by ffmpeg and written out as `.srt` by
  whisper.cpp (`whisper-cli`, or `whisper_command`), an external program as pdftotext is.
- The `.srt` is kept under `transcript_dir`, by the recording's own path. It is reused until the recording changes, so a
  re-import is quick and a correction by hand stays.
- The document's text has a time mark about once a minute.
- A recording that cannot be transcribed is still indexed by its tags, and the failure is logged.
- `whisper_command` names a program, so the administration interface cannot add or change it (nor a crawl's
  `render_command` and `render_args`, which it could until now).

## Consequences

Slow without a graphics card: a long collection takes days, one file at a time. Machine transcripts have errors,
and names and terms in other languages most. A time mark does not yet start playback there.
