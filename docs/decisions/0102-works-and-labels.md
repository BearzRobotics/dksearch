# 0102. The works inside an anthology, and the owner's own labels

- Status: Accepted
- Date: 2026-12-27

## Context

A volume of the Church Fathers holds dozens of works by different hands, with an editor's introductions between them. Indexed as one document, a passage of an 1885 preface reads as if a Father wrote it. The first step of the research-engine design (docs/design/research-engine.md) is to separate them and to label documents without guessing.

## Decision

Works come from the PDF's bookmarks, by fixed rules, only in folders the owner names. No model is asked. Editorial matter is split off and labelled, and the folder's `material` label does not override that. A book whose bookmarks do not show at least three parts stays whole.

Labels the owner knows are kept in a file of their own, so an import never loses a correction. Tradition and role are tags, like the kind of material (ADR 0094), so no schema changed. What nothing says stays unlabelled.

Backups now carry `vectors.db`, which takes days to make again.

## Not done

Splitting Markdown from Docling. A page on which one work ends and the next begins goes to the second. Nothing yet measures whether answers got better; that needs the owner's questions.
