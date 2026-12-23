# ADR 0017: Hex editor — overwrite only, saved in place

- **Status**: Accepted
- **Date**: 2026-09-24

## Context

The hex view (⇧F3) was read-only. Repairing a header byte or changing a flag
in a binary file needs an editor. Two design questions follow: which edits to
allow, and how to write them back. Files in the hex view can be very large;
the view maps them into memory and renders only the visible lines.

## Decision

The hex view gets an edit mode that only **overwrites** bytes. Inserting and
deleting are not offered. `HexEditBuffer` keeps the memory-mapped file plus a
sparse map of changed bytes. Saving writes only the changed bytes, grouped into
contiguous runs, into the existing file (`FileHandle(forUpdating:)`), after a
confirmation. A backup copy (`name.bak`) is on by default and can be switched
off in the confirmation. Saving is refused if size or modification date of
the file changed since it was opened. Remote files (temporary copies) stay
read-only.

## Rationale

- Inserting or deleting shifts every following offset and breaks almost every
  binary format; the typical use case (patching a byte) does not need it.
- Writing in place costs time proportional to the changed bytes, not to the
  file size, and keeps the file's identity: hard links, permissions, extended
  attributes and Finder metadata stay untouched.
- The write is not atomic. The backup copy (on APFS a clone, i.e. instant) and
  the refusal after external changes cover that risk.

Not chosen:
- Writing a complete new file and replacing the old one atomically — needs
  time and space proportional to the file size (gigabyte files) and changes
  the file's identity.
- Saving remote files back via SFTP — a separate upload step with its own
  conflict handling; later, if needed.

## Consequences

- Undo exists only until saving; after saving, the backup copy is the way back.
- A later insert/delete mode would need a different buffer (piece table) and a
  full rewrite on save.
