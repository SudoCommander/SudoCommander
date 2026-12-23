# ADR 0013: Stage remote regular files and acknowledge exact-path publication

- **Status**: Accepted
- **Date**: 2026-09-22

## Context

SCP uploads previously opened the final file for writing. A partial transfer,
connection loss or cancellation could destroy its previous contents. Shell `mv`
can instead nest a file inside a concurrently created directory. A missing SSH
reply does not establish whether a remote mutation happened.

## Decision

Stage regular-file uploads beside their destination, preserve a private recovery
snapshot, and publish through an exact-path SFTP extension with a typed outcome.

## Rationale

- Preparation exclusively creates a recovery directory and a staging sibling.
  Cleanup is permitted only after preparation acknowledges ownership; unknown
  preparation outcomes retain named recovery evidence rather than deleting an
  entry that might predate this operation.
- Existing regular files are cloned using GNU or BSD metadata-preserving `cp`.
  Numeric owner/group checks reject silent ownership loss. Final ordinary mode
  bits are restored, but setuid/setgid/capabilities cleared by ordinary content
  writes are not reintroduced. New files use source mode filtered by server umask.
- The selected hardlink/symlink entry is replaced, not its other aliases or link
  referent. Existing destination folders remain protected by the service and by
  the final file-to-directory rename rejection.
- `posix-rename@openssh.com` publishes replacements. For an absent destination,
  `hardlink@openssh.com` publishes without clobbering a concurrent entry; client
  cleanup later unlinks the staging name. Plain SFTP RENAME was rejected because
  OpenSSH's implementation can fall back to a check-then-rename sequence.
- Only matching SFTP STATUS success is committed. A refusal is definitive; a
  missing, malformed or mismatched reply after dispatch is uncertain. Do not
  retry or roll back uncertain commits. Keep recovery paths visible through
  nested batch failures, cancellation and the routine-error display limit.
- Cancellation before commit cleans owned staging. Dispatch is cancellation-
  shielded until a reply or deadline. Nonblocking pipe reads/writes use a
  monotonic deadline; child cleanup uses bounded termination and kill, without
  waiting for inherited stderr/stdout pipes to reach EOF. Process launch itself
  is managed by Foundation and is outside that protocol-I/O deadline.
- A committed write with failed cleanup remains a successful write with a
  recovery warning, including in the remote editor. It is not a failed save.

## Consequences and limits

Uploads require the relevant advertised SFTP extension and server filesystem
support. Unsupported atomic publication fails visibly; there is no truncating
or racy fallback and no new remote Python dependency. Staging requires parent
directory write permission and enough space for both snapshot and staged bytes.

The destination fingerprint includes subsecond times, but is **not** a lock or
compare-and-swap. Concurrent edits after final validation, low-resolution server
filesystems and ancestor-path rebinding are not fully confined. There is no
crash-durability/fsync guarantee. Metadata support is server-dependent; this is
not a universal guarantee for every ACL/xattr implementation or default ACL.
The separate legacy folder-on-file replacement is not covered by this decision.

Tests run the actual system SFTP server over local pipes and generated shell
commands in disposable fixtures. Fault peers exercise reply loss and deadlines.
These tests do not replace real GNU/Linux, remote-network or macOS 14 acceptance.

## References

- [OpenSSH server extension implementations](https://github.com/openssh/openssh-portable/blob/master/sftp-server.c)
- [OpenSSH SFTP extensions](https://github.com/openssh/openssh-portable/blob/master/PROTOCOL)
- [GNU stat timestamp precision](https://www.gnu.org/software/coreutils/manual/html_node/stat-invocation.html)
- [BSD stat formatting](https://man.freebsd.org/cgi/man.cgi?query=stat&sektion=1)
