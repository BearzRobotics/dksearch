# 0095. A citations page, and provisions named by the model

- Status: Accepted
- Date: 2026-12-26

## Context

The owner asked for the citation guide and a citation generator beside the sources of an answer, with a note that the result must be checked. Separately, an everyday question often missed the statute that governs it, because it shares few words with it.

## Decision

`/citations` shows the cheat sheet (`docs/guides/citations.md`, built into the program) and a form that sets out a book, article, web page or case in Indigo, APA, MLA or Chicago style. It works without scripts, looks nothing up and changes no capitals, and says to check the result. The source panel links to it. A source whose title begins with its legal citation shows that citation ready to copy.

For a chat question the model is already asked for search words. It now may also name up to three provisions. They are looked up like citations a reader typed, and those found join the passages. One that does not exist finds nothing. One that exists but does not apply is read like any other passage, and it takes a place another passage could have had.

## Tested

Unit tests cover the styles, escaping, the law titles and reading the model's reply. Of four everyday questions against the statute index, three reached the governing provision. "Do I have to report a felony I know about?" did not reach 18 U.S.C. § 4.

## Not done

Looking a work up by ISBN or DOI. Styles beyond the four. Turning Michigan titles into the Michigan courts' own form.
