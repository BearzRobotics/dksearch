# 0086: Statutes, one section a document

Status: accepted

## Context

An answer about law should cite the section it rests on. The U.S. Code (USLM XML) and the Michigan Compiled Laws (XML)
are published free in machine-readable form.

## Decision

One connector, `statutes`, reads both and tells them apart by their root element. Each section is one document, titled
and tagged with its citation and linked to the official page. Editors' notes are headed as not being the law and are
treated like a case's head matter in answers. Of several releases of the whole U.S. Code only the newest is read. It
reads local files only; fetching them is a separate matter. Its sections have no domain in the index, so that the
limit of results from one website does not leave three sections of a code on a page; `domain:` therefore does not
find them (`source:` and the tags do).

## Consequences

The checkpoint is a file, so an interrupted import of the U.S. Code starts that file again. Sections removed from a
newer release stay in the index until `dksearch import --prune`.
