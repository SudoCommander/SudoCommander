# ADR 0027: Local approval for Copilot shortcuts and bulk rename

- **Status**: Proposed
- **Date**: 2026-12-18

## Context

Repeated confirmations make routine transfers between two open folders
slow. The destinations, conflicts and effects must remain predictable.
An apparent selection may be stale while another application edits a folder.
Moving a selection and renaming many items can leave partial changes.

## Decision

Extend [ADR 0026](0026-optional-copilot.md) to 27 local actions. Keep
direct mode off initially. Let the Mac user enable it in Copilot settings.
Show the mode and transfer direction in the workspace. Invalidate pending
work on a mode change. This preference belongs to the local user across
providers and cannot be set by a model.

Only the following actions use the preference.

- A deliberate **Copy Now** click on an explicit selection approves that
  direction and those marks. An empty draft and an idle workspace are
  required. A typed copy or move needs approval of the preview. Conflicts
  still use the normal transfer service.
- A new folder takes one visible name in the active directory. Selecting
  files by pattern uses a single editable mask in the current listing.
- A new ZIP has a deterministic name in the opposite directory. Neither
  mode may replace a file to publish a Copilot ZIP.

A model may propose an action with a mask for selection or a single name
for a new folder. It cannot provide paths, archive names, rename rules or
execution options. Its suggestion always requires a separate local approval.
Synchronization and bulk rename keep their own review dialogs in both modes.

## Rationale

The selected item identifiers are paths. Compare the inode from the local
listing and, for files, size and modification time with the filesystem
before accepting those paths for a transfer, ZIP or rename. Validate again
after a dialog. Bind new-folder, ZIP publication and rename writes to opened
directories. Use exclusive creation or rename and reject occupied targets.
The rename dialog applies the volume's name rules before starting the batch
([ADR 0023](0023-protect-case-collisions.md)).

## Consequences

- The cursor alone never selects a transfer source. Pattern and named
  folder copies keep unrelated marks. Existing F5 and F6 remain available.
- The Mac uses the panel's native type sort. Swapping the displayed folders
  preserves each side's other tabs and history.
- Local tree checks add work. Filesystem changes after a check can still
  race an operation. Neither a transfer nor a batch rename is transactional.
  Completed renames survive a stop. A volume without exclusive rename cannot
  accept a Copilot ZIP through this workflow.
- Folder inventory disclosure, document excerpts and multi-step plans
  require their own decisions. Direct mode grants none of these permissions.
