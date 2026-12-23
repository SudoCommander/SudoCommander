# ADR 0003: Folder conflicts are merged, not replaced

- **Status**: Accepted
- **Date**: 2026-07-21

## Context

When copying or moving a folder onto an existing folder of the same name, the
conflict dialog offered "Overwrite". That replaced the destination folder
**completely**: everything that existed only in the destination was gone
afterwards (in the Trash, if the volume has one).

That matches the expectation of "overwrite file" — but for folders it is data
loss: users expect a merge there, the way the Finder offers to combine folders.

## Decision

An existing folder or its content is **never deleted**. When a folder meets a
folder of the same name, they are merged:

- files of the same name are replaced (old version to the Trash, where
  available),
- new files and subfolders are added,
- everything that exists only in the destination stays untouched,
- subfolders of the same name recursively, by the same rules.

In addition: a **file never replaces an existing folder** (folder protection) —
neither at the top level nor nested.

## Rationale

- The destructive case was not recognisable to users; "Overwrite" reads as
  per-file, but acted on the whole tree.
- The merge semantics are lossless: every state the user wanted to keep is
  preserved. Anyone who really does want to replace can delete the destination
  folder beforehand — that is a deliberate, visible step.
- The dialog is now called "Merge" and explains the rule instead of giving a
  misleading assurance.

## Scope

This decision concerns the **conflict dialog when copying and moving**. The
"Synchronize Directories" function is deliberately not covered: a sync must be
able to remove destination-side leftovers, otherwise it would not be a sync.
There the rule is instead: delete and replace entries are visible in the dialog
and **deselected up front**, and everything removed goes to the Trash, where
the volume has one.

## Consequences

- "Replace the entire folder" is no longer available as a one-click action.
  Deliberately so — it was the dangerous default.
- The merge operation is not atomic: on abort, the part already merged remains.
  That is the right direction (nothing is lost), but it has to stay
  understandable in the progress display.
- When moving, the source folder is removed only if it is completely empty
  after the merge; on partial failures the remainder stays put.
