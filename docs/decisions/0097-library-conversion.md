# 0097: Converting the owner's library for retrieval

Status: accepted for the tools and the link to originals; no conversion has been run (each needs the owner)

## Decision

- Two scripts in `tools/library/`, outside dksearch, in Python because Docling is: `inventory.py` (what is there and which PDFs have no usable text layer; reads only) and `convert.py` (Docling to Markdown with page breaks, into a separate folder, resumable, unchanged files skipped, each file in a worker process so that a crash or a hang loses only it, failures listed). dksearch never starts Docling.
- Files with a text layer are indexed as they are (`pdf_text = true`). Only scans and thin ones are converted.
- A `files` source with `converted_from` gives a converted file its original's address and name. Page numbers come from the page-break lines, which the retrieval API already reads (0030).

## Inventory (2026-12-20, `/mnt/ebooks` without the source trees and legal data)

30,017 PDFs, 397 GB; 55,000 files dksearch reads as they are, 3 GB. From a random sample of 1,000 PDFs (five pages from the middle): 80% have text (about 4.6 million pages), 4% thin (1,300 files), 16% scans (4,700 files, 1.2 million pages). So about 5,900 files of 1.3 million pages would need OCR. Tables and columns in files that do have text are not detected.

## Index size

From 200 random PDFs: about 36 GB of data for the files with text, perhaps 40 to 50 GB with the converted scans (`performance.md`). Where it goes is the owner's choice: `/mnt/ebooks` has room to spare and is slow, the NVMe drive is fast and had 85 GB free.

## Not done

A sample run of Docling and the estimate from it, the full run, and a check of retrieval quality.
