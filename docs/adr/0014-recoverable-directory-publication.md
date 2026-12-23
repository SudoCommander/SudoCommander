# ADR 0014: Recoverable remote file-to-directory publication

- **Status**: Accepted
- **Date**: 2026-09-22
- Extends ADR 0013 to its explicitly excluded folder-on-file operation.

## Context

A directory cannot be atomically renamed over a non-directory with portable
POSIX rename. The old backup/move/rollback sequence could move an original into
the newly published folder after a lost reply, or delete staging without telling
the user where the original had gone. A concurrent folder could be treated as
an implicit `mv` container, or moved aside and deleted.

## Decision

Keep the existing file-to-directory feature, but publish an explicitly
recoverable, non-atomic transaction without speculative rollback. Existing
directory destinations remain merges and are never removed by this transaction.

## Rationale

1. Build a cancellable source manifest before remote mutation. Follow source
   file/directory links consistently with uploads, reject cycles and special
   files, and capture source modes.
2. Exclusively create a private same-parent recovery container. Preserve a copy
   of the original file or symlink, checking numeric owner/group for both.
   BSD recovery-container ACLs are cleared before storing the snapshot; GNU
   mode 0700 restricts the ACL mask. An unacknowledged preparation is not proof
   of ownership, so report paths instead of deleting an unknown entry.
3. Stage every manifest entry. Directories remain 0700; reserve each regular
   leaf with noclobber before SCP. Name-equivalence collisions therefore fail
   before retirement, instead of overwriting earlier staged data.
4. Probe the required SFTP operations and prepare staged file modes before the
   final destination fingerprint check. Per-file network round-trips must not
   unnecessarily enlarge the check-to-retirement window. Missing capabilities
   or failed preparation leave the destination untouched.
5. Publish in a second sequential SFTP batch: REMOVE the original entry, MKDIR
   the exact target exclusively, create descendants, hardlink completed leaves,
   and set directory modes deepest-first/root-last. REMOVE rejects directories;
   MKDIR and hardlink do not clobber an existing entry or interpret it as a
   container. A nonempty tree requires `hardlink@openssh.com`; empty trees do not.
6. Honor cancellation between acknowledged requests. In-flight requests receive
   their bounded acknowledgement window. A later rejection, missing reply or
   cancellation retains original and staged data, with actionable untruncated
   recovery paths. Never infer that a missing reply means nothing happened.
7. Clean owned recovery data only after complete acknowledgement. Cleanup
   failure is a success warning. Never chmod staged hardlinked leaves during
   cleanup, because that would change the published files too.

## Consequences and limits

This is the explicit type-changing exception to the atomic-rename part of the
write-first rule. The full upload and original snapshot exist before retirement.
Before publication, failures preserve the original destination. After retirement
begins, the final path can be absent or partially populated: recovery is manual,
not automatic rollback or an automatic retry. The alert names the original
snapshot and staged tree. Already existing destination folders stay protected.

Fingerprint validation is not compare-and-swap. Concurrent writes after final
validation can still race; ancestor rebinding is not descriptor-confined.
SETSTAT follows paths, so exact protocol names do not provide a no-follow
guarantee against concurrent replacement. There is no crash-durability/fsync
guarantee. Other writers can modify published hardlinks and therefore the staged
aliases after publication begins; retained staging is not an immutable snapshot.

Original metadata support depends on remote `cp`/`stat`. New leaves inherit from
the private staging container rather than necessarily from the final parent;
default ACL/group-inheritance equivalence is not claimed. Required extra disk
space and parent-directory write permission remain explicit. No remote Python
runtime is introduced. Unsupported operations fail visibly without a truncating
fallback. GNU/Linux and real network acceptance remain separate from local
BSD shell/system-SFTP fixtures.

## References

- [POSIX rename type constraints](https://pubs.opengroup.org/onlinepubs/9799919799/functions/rename.html)
- [OpenSSH SFTP server operations](https://github.com/openssh/openssh-portable/blob/master/sftp-server.c)
- [BSD cp preservation and ownership limits](https://man.freebsd.org/cgi/man.cgi?query=cp&sektion=1)
