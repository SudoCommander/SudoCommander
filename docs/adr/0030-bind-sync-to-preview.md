# ADR 0030 — Bind synchronization to the entries in the preview

- **Status** Proposed
- **Date** 2026-12-19

## Context

The user can leave a preview open while other apps edit files. A file edited
in place still has the same path, kind and file number. The newer-file rule
in ADR 0020 only affects the initial selection. With a stale preview, an
approved replacement could move a more recent edit to the Trash.

## Decision

Capture both sides when scanning, before a direction is chosen. Before
copying and again before publishing, check identity, kind, size, modification
and change timestamps at filesystem precision and the stored bytes of links.
Track the identity of the containing directories. Check all descendants of
a folder that is acted on as one unit. For a mirror deletion, recheck both
the target and the absence of its counterpart. Reject a stale action, report
the path and continue with independent selections.

## Rationale

Comparing only the file number misses in-place edits. Comparing only the
size and modification date misses replacements that preserve both. Reading
the metadata keeps quick comparison independent of the file contents.
Timestamps of shared parent directories change during ordinary sibling
operations, so the parent check uses identity alone.

## Consequences

Whole-folder actions require memory proportional to the scanned tree and
additional checks during execution. Concurrent changes may require another
comparison. Filesystem metadata can have limited precision. These checks
cannot guarantee an atomic snapshot of a changing directory tree. A writer
can still race the final check and the filesystem operation.
