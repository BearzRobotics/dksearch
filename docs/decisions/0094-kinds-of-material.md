# 0094: Kinds of material, and GovInfo's files

Date: 2026-12-26

## Context

A passage from a council's decree, a theologian's book and a catechism look alike in a list of results, and so do a
statute and an article about it. The owner asked for the difference to be shown, for church sources first and then
generally.

## Decision

A document may carry one kind of material, kept as the tag `material-<name>`, so it needs no new column and is found
with `material:<name>`. It is set by the source (`material`), by folder inside a source (`material_by_folder`), or by
a connector that knows (the law sources and case law). It is never guessed from a title or an author: a wrong label
on a religious or legal text is worse than none. A label says what a thing is, not what weight a statement in it
carries. Passages given to the model name the kind, and the model is told not to present one kind as another.

"Sacred Tradition" is offered as a name (`tradition`) for those who file documents under it, though in Catholic
teaching it is handed on through several of the other kinds more than it is a kind of document.

The `statutes` source also reads GovInfo's eCFR, Statutes at Large and Public Law files, and `dksearch download`
fetches them from GovInfo's bulk data listings. GovInfo gives different acts the same public law number in some
volumes, so a law is identified by its page, title and text.

## Consequences

Relabelling takes effect at the next import of a source that submits its documents again. The Statutes at Large keeps
a list of each law's pages in its text, so that a citation to a page inside a law finds it. Old Michigan compiler
numbers (`MSA`) are still not understood: no table of them is among the files read.
