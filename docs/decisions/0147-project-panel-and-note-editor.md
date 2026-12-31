# 0147: A panel for the project page, and an editor for notes

Date: 2026-12-30. Status: accepted. Extends 0142.

## Context

The project page was one long column, and a note had to be typed in Markdown by hand.

## Decision

- A panel on the left lists notes as a tree, files, sources and the chart; the right side shows one of
  them. The pages stay ordinary pages, each drawn with the panel.
- The editor keeps Markdown as the note and adds buttons that write it, with a preview rendered by the
  server, so what is shown is what will be saved. No what-you-see editor: turning edited HTML back
  into Markdown loses things.
- Notes keep relative links; an address with a scheme or another host is treated as before.

## Consequences

- The buttons need script; the text box and saving do not.
- A table stays Markdown; Tab and row and column buttons edit it.
- A project's PDF is shown in a frame of its page, so it may be framed by this server only, and that
  one page allows a frame from itself.
- The document server's editor is still its own page.
