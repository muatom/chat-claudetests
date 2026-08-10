---
name: proofread
description: Review a piece of writing in the workspace for clarity, correctness and consistency, and apply fixes as tracked edits. Use when the user asks to check, tighten, proofread or edit a document.
---

# Proofreading

## Do this first

`read_file` the whole document before changing anything. A fix that reads well
in isolation often breaks a parallel structure or repeats a point made two
paragraphs earlier — you can't see either without the full text.

## What to change without asking

- Spelling, grammar, punctuation.
- Inconsistent capitalisation of names and product terms — pick whichever form
  the document uses most and make the rest match.
- Duplicated words, broken list parallelism, mismatched heading levels.
- Sentences that are ambiguous because of word order or a dangling modifier.

Apply these with `edit_file`, one edit per fix. Separate edits produce separate
diffs, which the user can scan and reject individually; one giant rewrite is
all-or-nothing.

## What to raise instead of change

- Anything that alters meaning, claims, or numbers.
- Voice and register. If the author writes in short declaratives, don't smooth
  them into long ones because it reads more formally.
- Cuts longer than a sentence.

List these at the end with the line they refer to and a one-line reason. Let the
user decide.

## Reporting

Lead with the shape of what you found: "Fixed 11 mechanical issues. Three places
where the meaning is unclear — listed below." Then the list. Don't enumerate
every comma you moved; the diffs already show that.

If the document is already clean, say so plainly and stop. Inventing changes to
look useful wastes the user's attention, and it is worse than doing nothing
because they have to evaluate every one.
