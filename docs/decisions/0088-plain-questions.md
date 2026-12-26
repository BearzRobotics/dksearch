# 0088: Plain-language questions, and the ways a citation is written

Status: accepted (2026-12-26)

## Context

Written answers were found by the words of the question. People do not use the words of the document ("can my boss
fire me for jury duty" against "discharge a juror"), and a citation split into loose words found unrelated sections.
Six everyday questions over the U.S. Code and Michigan laws got one answer.

## Decision

1. A citation is read in its common spellings (`USC`, `U.S. Code`, `MCL`, `Mich. Comp. Laws`, `Michigan Compiled
   Laws`) and kept whole; a question that cites a statute is answered from that section.
2. `§`, `sec.` and `section` are one thing, as are `¶` and `paragraph`, `art.` and `article`, `cl.` and `clause`, and
   `v.`, `vs.` and `versus`. The index drops the symbols themselves, so a document writing only `§ 5` is found by the
   number, ranked after those that spell it out.
3. Words the index lacks are searched with their likely spelling as well.
4. The answer model is asked for the words the answer would be written in. They are searched on their own and the two
   passage lists are taken in turn. The model's words only choose passages; they are never shown as fact. If it cannot
   be asked, the search is as before.

5. With `[embeddings]` and stored vectors, the passages of the documents nearest the question in meaning are a third
   list, taken first. Each document gives the chunk nearest the question; of a long one, only the 16 chunks sharing
   most words with it are compared. Results found this way are held to the caller's collections, the block lists and
   safe search. The same safe search check now applies to the search page's `semantic=1`.

## Measured

Nine everyday questions against a random 4,000 of 103,634 statute sections plus the right ones: by meaning alone the
right section was first for five and in the first six for seven. By words, with or without the model's suggestions,
chat answered about one in six.

With vectors for all 103,634 sections, six everyday questions were asked in chat (answers judged by reading them):
three were answered from the right sections (security deposit, firing a juror, time to sue for an injury), one was
answered from sections on a narrower subject than the question (failing to report a crime), and two were not found
(secretly recording a call, suing the police). The sections wanted for those last three (MCL 750.539c,
42 U.S.C. 1983, 18 U.S.C. 4) are in the index. Searching by meaning with the question as asked put MCL 750.539c
seventh and neither of the other two in the first ten, so finding sections is still the weak part.

## Consequences

One more short model call for each question; on a server without a graphics card that is noticeable. Meaning search
needs `dksearch embed` over the whole library, which takes hours on a processor (about 8 sections a second on a
12-core desktop that was also converting books).
