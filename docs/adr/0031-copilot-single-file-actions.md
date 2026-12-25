# ADR 0031: Single-file copy and suggested filenames in Copilot

- **Status**: Proposed
- **Date**: 2026-12-25

## Context

A file under the blue cursor is already the source of a normal F5 copy.
Requiring Space for that same file in Copilot caused an unnecessary
question. Asking to use a name from the conversation could open folder
analysis, where the model had no access to the prior suggestion.

## Decision

Amend [ADR 0026](0026-optional-copilot.md) and
[ADR 0027](0027-copilot-direct-actions.md) for single files. Resolve
the source locally, bind it to a visible regular file, and require an
explicit user action for every copy or rename.

## Rationale

Local Copy can use a real cursor row when there are no marks. Explicit
marks take precedence. A singular request stops at multiple marks.
A model cannot select the cursor row. A request to move, copy a marked
selection, create a ZIP from marks or rename a batch retains its existing
selection rule.

A plain chat answer can supply one candidate name. The user reviews the
original and proposed names together. A local follow-up can show this
same choice. The click or explicit submission of that preview is the
approval in both modes. Keep the source identity and candidate in memory
on the Mac. Use the existing rename checks and exclusive filesystem
operation. No folder inventory or additional model call is needed.

## Consequences

The name must be a visible path component with the original extension.
Conflicting names, ambiguous proposals and changed files require a new
choice. A file explicitly named in the question may already be visible
in the opposite panel. Activating that panel can make the original file
eligible for review without carrying chat history to a new panel.
A reload or navigation invalidates the association.
