# BUG-011: A valid DTD comment beginning `<!-->` makes the document fail

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (f5321e0)
- **Location:** `src/reader.zig:664-671`

## Problem

Comment end is detected as `>` preceded by `--`, and the two dashes may be those of the opening `<!--`. So `<!-->` closes the comment immediately. The rest of the comment is then scanned as markup, where an apostrophe or quote opens a string that swallows the document.

## Evidence

`<!DOCTYPE a [ <!--> it's fine --> ]><a/>` returns `UnexpectedEof`. `xmllint` accepts it: the comment text is `> it's fine `, which is legal under production 15.

## Suggested fix

Record where the comment body starts, and only match `-->` within the body.

## Effect of the fix on existing behaviour

None. Only valid input is newly accepted.
