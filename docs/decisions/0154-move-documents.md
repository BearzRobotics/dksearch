# 0154: Moving a crawl's documents to other sources

Date: 2027-01-02. Status: accepted.

## Context

A large list of starting addresses run as one crawl source takes hours, holds up the jobs queued behind it and cannot be searched or weighted by subject. Splitting it into several sources afterwards should not mean fetching every page again, and a document's id is made from its source's name.

## Decision

`dksearch move SOURCE --to NAME...` rewrites the id and source of each document in the records, the retained text, the index and the vectors. Full-text rows are keyed by row number and are not touched. The destination is read from the destinations' own seeds files, so no second list of which page belongs where is needed.

The databases have no common transaction. In each batch the records are committed last and every earlier step does nothing when repeated, so an interrupted move is finished by running it again. Without `--yes` it only counts.

A page whose site no seeds file lists, or which the destination already holds, is left where it is: the command deletes no documents.

## Consequences

Only plain-text seeds files can route pages. A crawl's remembered validators are not moved, so the first crawl of a destination asks for each page again and then finds it unchanged.
