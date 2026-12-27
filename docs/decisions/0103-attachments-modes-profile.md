# 0103: Attached files, chat modes per account, and a profile

Status: accepted, 2026-12-27.

## Context

The owner wanted to give the chat a file, to have a general chat beside the answers from the library, to decide which
kinds of answer each account may have, and to let the assistant keep a person's preferences.

## Decision

- **Attached files** belong to a chat, are kept beside the account's chats, and are not indexed. They are checked by
  their content, never served as pages (SVG and text go out as plain text), and limited in number and space per account.
  Only an administrator copies one into the library folder.
- **General chat** searches the library like the other modes but answers when nothing is found, and marks each sentence
  that names no source. It is off for an account until ticked and is not offered to visitors: it would make the server an
  open assistant.
- **Modes** are ticked per account, with the one a new chat starts in. A mode asked for and not allowed falls back.
- **The profile** is a TOML file per account, off until its owner turns it on. It is given to the model for tone and
  emphasis only. The model proposes lines only when asked, and the person saves them or not.

## Consequences

- A file attached and never asked about stays until the account is removed.
- The model does not learn by itself in the background.
- A larger request body is accepted on the public listener at `/chat/attach` alone, and only with a cookie.

## Added later: the question bar and dictation

The question bar is one rounded line (attach, question, mode, microphone, send) that grows as it fills and then scrolls. Dictation goes to the local model's transcription endpoint rather than the browser's speech recognition, which in several browsers sends the sound to an outside service.
