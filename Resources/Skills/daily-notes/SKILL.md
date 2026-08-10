---
name: daily-notes
description: Capture, organise and search dated notes in Notes/. Use when the user wants to jot something down, review what they wrote on a day, or find a note they can't place.
---

# Daily notes

Notes live in `Notes/YYYY-MM-DD.md`, one file per day. Everything below assumes
that layout.

## Adding to today's note

1. Work out today's date from the system prompt.
2. `read_file` the note for that date. If it doesn't exist, create it with
   `write_file` starting with a `# YYYY-MM-DD` heading.
3. Append the new entry with `edit_file`, anchored on the last line you saw.

Entries are bullets under a section heading. Keep the user's own wording — you
are transcribing, not rewriting:

```markdown
# 2026-03-14

## Work
- Shipped the retry fix. Still need to add a test for the 429 path.

## Ideas
- Try a weekly digest instead of daily reminders.
```

Only add a section heading when there is something to put under it.

## Reviewing

For "what did I do last week" style questions, `glob` `Notes/*.md` to see which
dates exist, read the relevant ones, and answer from them. Don't read every note
in the folder when the question is about a specific stretch of time.

## Searching

Use `grep` before reading. When the user half-remembers something — "the thing
about the deploy script" — search for the distinctive word, not the whole
phrase, and search case-insensitively.

Report which note a fact came from, with its date. A recalled note the user
can't locate is barely more useful than no note at all.

## Two things not to do

Don't reorganise or rewrite past notes unless asked — they are a record, and
tidying them destroys what the user actually wrote at the time. And don't create
a note for a day that has no content just to keep the sequence unbroken.
