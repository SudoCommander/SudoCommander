# ADR 0025: Handle an interrupted in-place hex write as an uncertain write

- **Status**: Accepted
- **Date**: 2026-11-24
- **Extends**: [ADR 0017](0017-hex-editor-overwrite-in-place.md)

## Context

A positional write can change a prefix before throwing, even on the first
run. Undo cannot recover original bytes by reading them from the old mapping;
the editor's own write may have changed it. Another program can also replace
the file or preserve its modification time while changing the contents.

## Decision

Keep and name any requested backup from the first write attempt onward.
Record actual previous byte values at edit time. Check the regular file's
device, inode, size and subsecond modification and change times before saving,
including on the open descriptor. After an interruption, resume only if the
path still names the same regular file of the same size, its read-back stamp
is stable, and touched bytes are original or intended. Keep edits pending
until a confirmed save; otherwise disable further writes and require reopening.

## Rationale and consequences

A retry or undo must act on the intended file. Additional metadata changes
can now require a fresh open even if the contents are unchanged. No backup
is silently invented when the user declines one. In-place writes preserve
file identity but are not atomic: these checks neither lock out other writers
nor guarantee that every filesystem reports changes with fine time resolution.
