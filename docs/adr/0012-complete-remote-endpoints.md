# ADR 0012: Preserve complete SSH endpoint identity

- **Status**: Implemented locally; cross-engine review before merge outstanding
- **Date**: 2026-09-22

## Context

Remote locations accepted SFTP URLs with explicit ports but reconstructed them
as a host-only string. Navigation, listing and mutations could consequently use
a different SSH endpoint. Same-folder and same-server checks also ignored ports.

## Decision

Pass a typed `RemoteEndpoint` (hostname, optional user, optional port) through
all remote operations and URL reconstruction. Keep a missing port missing:
an SSH-config alias may select a non-default port, so `nil` is not equivalent
to an explicit port 22.

SSH and SCP receive explicit ports as separate `-o Port=...` arguments before
the operand separator. SCP brackets IPv6 hosts; SSH uses its ordinary target
operand. Display labels are not executable arguments. Editable addresses use
full SFTP URLs, while terminal hints quote the target and use a port option.

Reject embedded passwords, malformed hosts and invalid ports at URL and service
boundaries. Authentication remains owned by OpenSSH and the existing agent /
configuration; the application stores no credentials of its own.

## Verification and limitations

Regression tests cover endpoint round-trips, distinct ports, IPv6, omitted alias
ports, path editing and host-key hints. An injected command runner captures all
transport calls without starting SSH/SCP or contacting any server. It also
permits generated mutation snippets to be exercised against disposable local
fixtures. These tests prove command construction, not live server acceptance.

This decision does not resolve transactional upload, merge semantics or stale
asynchronous navigation; those remain explicit work items in the review report.
