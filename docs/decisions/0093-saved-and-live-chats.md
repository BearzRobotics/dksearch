# 0093: Answers shown as they are written, and the owner's chats saved

Status: accepted (2026-12-26)

## Context

An answer takes from seconds to minutes, and the page showed nothing until it was done. Conversations were held in memory
only (six exchanges, 64 conversations), with no list of them, and a restart lost them.

## Decision

1. `/chat/live` takes what `/chat` takes and sends lines of JSON while it works: the stage, the model's words, then the
   conversation's identifier. `search.js` shows them and then loads `/chat`, which shows the kept exchange without asking
   again, so the finished page is still written by the server alone. Without the script, or if nothing arrives, the form
   loads the page as before.
2. With `[answers] save_chats = true` (off by default) the signed-in owner's conversations are kept in `data_dir/chats/`,
   one file each, readable by the server's user alone: up to 200 conversations of 100 exchanges, the oldest removed
   first. `/chat` lists them; `/chats` renames and deletes.
3. Nobody else's are saved. Their questions can be sensitive, and the server cannot reliably tell one visitor from
   another. Saving for other people waits for sign-in with accounts (see the roadmap).

## Consequences

The files hold the questions, the answers and the passages cited, so they are as private as the library. The
`backup` command does not copy them: back up `data_dir/chats/` with the rest of your files; deleting a conversation removes its file. A live answer holds a connection for as long as the model writes,
and one that is left part way is not kept. A proxy in front must not buffer `/chat/live` (nginx honours the
`X-Accel-Buffering: no` sent with it).
