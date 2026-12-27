# 0099. A fuller answer, asked for per question

- Status: Accepted
- Date: 2026-12-26

## Context

The chat says only what its passages say, briefly. The owner wants that for first research, and also a way to have the model draw the material together.

## Decision

A tick box, off by default. A fuller answer reads up to 14 passages (at most three of one document), within 18,000 characters so that the answer fits the model's 8192-token context, and writes two parts: a synthesis of the passages with their numbers, and, under its own heading, the model's general knowledge. The time limit is three times the usual one.

The second part gives up the rule that every statement has a source. It is named as such; the marking of sentences no passage supports applies to it too.

The model may add a diagram, between lines of three backticks. SVG is put on the page only as an `<img>` with a `data:` address (the page's policy allows `data:` pictures), where browsers run no script and load nothing; anything else is shown as text.

## Not done

A larger context for larger cards. Reading whole chapters. A check that the model kept its two parts apart: it is instructed to, and may not.
