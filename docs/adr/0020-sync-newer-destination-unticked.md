# ADR 0020: The sync leaves a replacement over a newer destination file unticked

- **Status**: Accepted — supersedes the preselection of such entries in ADR 0019
- **Date**: 2026-11-07

## Context

ADR 0019 made the sync quick mode list a same-size pair with other dates as
"Modified date differs", with a note when the destination is the newer side.
A one-way replacement over a newer destination file stayed preselected: "a
one-way sync mirrors the source, the direction is the user's call" (CHANGELOG
0.8.4). Deep mode named no newer side at all.

The F5 merge decides the other way: before it overwrites a destination file
that is more than two seconds newer, it asks, and it proposes Skip
(`FileOperationService.isNewer`). In the in-app test of 2026-11-07 a left-to-
right sync preselected two such replacements; one press of Synchronize would
have replaced both newer files. They would have gone to the Trash, but nothing
on the way asked.

## Decision

A one-way replacement that would overwrite a destination file more than two
seconds newer than its source starts unticked, its note says "destination is
newer" in quick and in deep mode, and "All" ticks it.

## Rationale

- One rule for both routes: the merge's newer-file question and the sync's
  preselection use the same comparison and the same tolerance
  (`UnchangedFileCheck.dateTolerance`, FAT/exFAT keep two-second steps).
- A newer file in the destination of a one-way sync is the exception in a
  backup — often an edit made in the backup by mistake. Protecting it by
  default costs one click when the overwrite is wanted.
- Alternatives:
  - Keep the preselection (status quo): a newer file is replaced on one click.
  - Leave it out of "All" as well, like a replacement that removes a folder:
    too strict. Overwriting newer files is a legitimate bulk choice in a
    mirror; removing a folder with its contents is not.
  - A separate confirmation dialog: more friction, and the plan already lists
    every entry with its note.

## Consequences

- A mirror run that is meant to overwrite newer destination files needs one
  "All" click; a replacement that removes a destination folder still needs its
  own tick (ARCHITECTURE invariant 4).
- Within the tolerance there is no note any more: two writes milliseconds
  apart no longer read as "destination is newer".
- Both-ways conflicts are unchanged: they start unticked anyway, and their
  note names the newer side with the same tolerance.
