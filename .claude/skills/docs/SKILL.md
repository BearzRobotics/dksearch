---
name: docs
description: Tell where all of dksearch's documentation is, and check that it still matches what the program does. Use when the user asks where the docs are, asks for the docs, or asks whether they are accurate or up to date.
---

# Where the documentation is, and whether it is true

## 1. List it and run the automatic check

    python3 -I contrib/check-docs.py

It lists every document with its first line, then reports broken links and any command, setting or source kind that
the manual never mentions. Give the user the locations, grouped like this:

- **To use it:** `README.md`, then the manual `docs/manpages/dksearch.1.md` and the HTTP API
  `docs/manpages/dksearch-api.7.md`. The same manuals are in the program (`man`, and the admin Docs page).
- **To run a server:** `docs/deploy/` and `docs/guides/`.
- **Why it works this way:** `docs/decisions/`.
- **What is planned, and background:** `docs/roadmap.md`, `docs/research/`, `docs/performance.md`.
- **Rules for contributors:** `ai/AGENTS.md`, `ai/SPEC.md`.

## 2. Check what a program cannot

Passing the script does not mean the documents are right. Compare them with the code:

- Read `git log` and `git diff` for behaviour that changed, and search the manual for each changed feature.
- Check numbers and lists ("eleven connectors", test counts, default values) against the source.
- For a guide, run its commands where you safely can, and say which ones you could not run.

## 3. Report

Say what you fixed, what you found but did not fix, and what you did not check. Do not say the documents are accurate
when you only ran the script.

## Writing style

Write for a person: short paragraphs, spaced code blocks, a sentence or two that says what a thing is for before how to
set it. Follow `docs/manpages/template.md` for manual pages.
