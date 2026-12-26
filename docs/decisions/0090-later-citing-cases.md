# 0090: Later cases that cite a case

Status: accepted (2026-12-26)

## Context

Before relying on a case, a reader needs to know whether it was overturned. Commercial citators answer that with
editors. dksearch has only the texts.

## Decision

`/doc/ID/cited-by` searches for the case's official citation, keeps cases of the same year or later, and shows the text
around each citation, those near a warning word first. Spaces and full stops in a citation are ignored (courts print
`410 U. S. 113`). Since a much-cited case has more citing cases than are looked at (100), those using a warning word
are asked for separately. It is computed when asked; nothing is stored. The page says plainly that it does not decide
whether a case is good law.

## Checked

On the U.S. Reports and Michigan reports (Caselaw Access Project): Bowers v. Hardwick lists Lawrence v. Texas with
"overruled"; Austin v. Michigan Chamber lists Citizens United; Plessy v. Ferguson lists cases saying it was overruled
by Brown, though not Brown itself, which does not use the word.

## Limits

Short forms and parallel citations are missed, so is a case overturned without being named, and the mirror ends where
the Caselaw Access Project's volumes end.
