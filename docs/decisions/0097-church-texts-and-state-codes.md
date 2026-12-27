# 0097. Downloading church texts and state codes

- Status: Accepted
- Date: 2026-12-26

## Context

The owner's church texts were gathered by a script of their own, and dksearch may be set up on a machine without it. The owner also asked for the state codes linked from law.resource.org, which are on the Internet Archive.

## Decision

Two more collections for `dksearch download`. The church catalogue is the script's own, kept as data (`src/assets/church_texts.json`), and `src/librarydl.zig` follows its rules for choosing a file: public items only, an edition date of 1930 or earlier, the named author, one scan of a work, one of each volume of a series. Folder and file names follow the script, except the digest that tells editions apart, so files the script fetched under those are not fetched again.

For state codes, only text is taken (HTML, ODT, EPUB or the scan's text, the first there is), because the collection is about 2.4 TB, nearly all page images. `--pdf` adds the PDFs, which the owner asked for. A download that is redirected is followed, at most three times, and only over HTTPS.

Both are command-line only. A file already present is never replaced.

## Tested

Unit tests with canned answers. Live: a plan for five church works (eight files) and six Idaho files, and one Idaho text fetched. The full catalogue has not been run.

## Not done

Choosing by saint as the script does (`--work` takes its keys). Its coverage reports and saint index. Admin panel support. Checking the archive's checksums.
