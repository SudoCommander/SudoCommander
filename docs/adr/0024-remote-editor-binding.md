# ADR 0024: Bind remote text edits to the regular file that was opened

- **Status**: Accepted
- **Date**: 2026-11-24
- **Related**: [ADR 0013](0013-remote-file-publication.md)

## Context

F4 downloads a temporary copy. A link can have a different name from its
referent or change where it points while the editor is open. Publishing an
ordinary upload at the selected name would replace the link, not edit the file
whose text the user saw. A second editor save must not blindly reuse an old
binding after the first save has replaced the remote inode.

## Decision

Verify the selected endpoint, entry kind, physical path and the entry and
target stat fingerprints before and after downloading a regular file. These
contain device, inode, numeric owner/group, mode, byte size and subsecond
modification/change times. The local byte count must agree. F3/F4/inspector
downloads never request recursive transfer. If the server does not supply a
usable realpath and stat, a preview may be read but not written back.

Before saving, re-inspect the selection, check it inside the staging
transaction before creating recovery data, and check again before publishing
to the physical target. Use the ordinary recoverable file transaction for
that target. After an acknowledged publication, grant another save only if
the selected link (if present) still matches, and the referent matches the
staged device, inode, owner, group, mode, size and modification time. The
rename itself can change ctime. A confirmed save without a provable next
binding is success with a warning, not failure. A lost reply is an uncertain
outcome: keep recovery evidence, disable further writes, leave the text
selectable and require a fresh open. A transient preflight transport failure
does not change the selected identity or bypass its check on retry.

## Rationale and limits

The panel's listing alone can be stale. Resolving a path just at save time
can select a file the user never read. Conversely, changing ordinary upload
semantics would prevent intentional replacement of a link entry. This decision
therefore changes F4 only, not F5/F6. Stat fingerprints are not content hashes,
and standard SFTP does not combine the final check with rename into a single
compare-and-swap. Concurrent writers are not excluded; a real server and a
Sonoma GUI run are separate practical checks.
