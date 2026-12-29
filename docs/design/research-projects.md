# Research projects and relation charts

Status: **the first part is built** (projects, groups, sources; docs/decisions/0116). Files (0118), quoting (0119), relations and charts (0120), templates (0121) and tables of authorities (0117) are
built. Editing through a shared folder (0122), a project in chat, search inside a project, copies to mark up and import
of Dia charts (0123) are built. Writing in the document server is built (0124), and coloured, overlaid trees (0125), and the library panel beside a draft (0126). Writing with Collabora, spreadsheets and presentations are built (0128). The owner's idea, written down on 27 December 2026. It starts after answers from the
chat are good enough: the chat is first of all a research tool.

## What it is for

While researching, save the sources that matter into a project, say how they relate, and draw the relations as a chart
(SVG or PNG). The owner's model is a hand-drawn chart for a book on the right to travel: each box is a case with its
citation, court and address, and each arrow is one case relying on another.

## Projects

- Groups and sub-groups, to any depth.
- A source added to a project is kept in the project file: its citation, the passage that mattered, the person's note,
  and where it came from. The project stays readable if the library changes.
- Belongs to one account.

A possible format is a zip of XML files, as office documents are. Undecided: whether whole documents go inside or only
the passages cited, and whether to follow an existing format.

## Own copies, to mark up

A person can keep their own copy of a source in their storage space and highlight and annotate it, without touching the
library's original. Web pages too: the page is kept as it was when saved, with its address and date. The copies count
against the account's space limit.

## Relations and charts

- A node can be anything that can be cited: a case, statute, constitution, scripture, work of philosophy, and so on.
  What a box shows depends on its kind and is configurable.
- An arrow says how two nodes relate. Citations between cases can be proposed from their texts; the person accepts,
  removes or adds arrows, and nothing is drawn on a model's word alone.
- A project may have several starting points whose trees later join.
- The whole chart or a chosen part of it can be drawn (a group, or what is reachable from chosen nodes).
- Export as SVG and PNG. Layout must cope with many crossing arrows; hand adjustment has to survive a redraw.

## Writing

The owner's end goal (27 December 2026): research projects lead into writing, with the knowledge base at hand.

- **Templates** for the document server: books, essays, legal pleadings and others. Also spreadsheets that lay a
  project's sources out (one row a source: citation, what it holds, the person's note).
- **Tables of authorities** (built, docs/decisions/0117), generated from the citations in a draft. Office suites other than Microsoft's do this
  poorly. dksearch already reads citations (`src/cited.zig`), so it can find them without hand marking.
- **The library while writing**: search, citations and project sources as an aid to documents, spreadsheets and
  presentations.

dksearch already opens documents in OnlyOffice and Collabora Online (`docserver`). A project would hold the draft
being written, edited there, with its citations taken from the project.

## Open questions

1. What goes in the project file, and how large may it grow?
2. Shared projects, or one account each?
3. Draw charts with an existing layout program or our own code?
4. Import of existing charts (the owner's are Dia files)?
