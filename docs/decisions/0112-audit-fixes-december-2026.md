# 0112: Choices made while fixing the audit of 27 December 2026

Status: accepted

## Context

An audit of retrieval, imports and the web surface found faults. Fixing some of them meant choosing a behaviour.

## Decision

- Only plain files in a known format count as "the same work in several formats". Every other address is its own document.
- A tag the model picks reorders passages and never removes them: tagged and untagged results take turns. No tag is picked for a caller who may not see everything.
- A preferred source is searched only when the caller's choice of sources includes it.
- "In source" also requires every number of a statement to be in the cited passages, and the same count of denials as the passage sentence that says nearly the same.
- Prefaces and notes are ranked behind the text they belong to.
- "Make a citation" no longer fills in a page: the page known may be the PDF's sheet, not the printed one.
- Opening `state.db` no longer marks running jobs interrupted. Only a holder of the data directory's writer lock does that, so the server starts while an import runs.
- Export and the peer list need a key or the owner, not merely an account.

- Before a restart the server tries what the new start needs (ports, named files, domain lists, the tokenizer) and refuses if that would fail.
- A thumbnail of a local file is made again when the file's change time is newer than the thumbnail.
- The tags offered to the model are those of documents the caller may see. Accounts are throttled like visitors while registration is open.
- Passages are cut to the model's memory by a cost that counts non-ASCII bytes twice.
- A browser without `Sec-Fetch-Site` is judged by the host of its `Referer`.
- A partial download is resumed only against the same version (`If-Range`), and only for zips.
- A damaged `users.json` is never written over.
- One document may unpack to at most 256 MiB.

A second audit covered parsers, downloads and connectors, and sign-in, browser code and embeddings.

## Not fixed

- The check of a statement against its passage is still word matching: a reason to look, not proof.
- Wrong passwords are counted for the whole server, not per address, so someone who can reach the sign-in page can keep the owner out for as long as they keep trying.
- A link from another site can still ask a question in an old browser that sends neither `Sec-Fetch-Site` nor a `Referer`.
- The crawler saves what it learned about a page before the run's last batch is committed; if that commit fails the page may not be fetched again until the validators file is deleted.
- A reload's check cannot foresee every failure of a start (the data directory's databases on another disk, for one).
