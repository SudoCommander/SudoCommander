# ADR 0004: No external dependencies

- **Status**: Accepted
- **Date**: 2026-05 (documented retroactively)

## Context

The project could fall back on libraries for archives, SSH, diffing or UI
components (such as ZIPFoundation, Citadel, SwiftTerm).

## Decision

SudoCommander uses **only** system frameworks and system tools.
There are no SwiftPM dependencies and no `Package.resolved`.

## Rationale

- **Attack surface**: A file manager with full user access should not bring
  along a third-party supply chain. Supply-chain risks disappear entirely.
- The required capabilities already exist on macOS: `NSBrowser`,
  `NSTableView`, Quick Look, `/usr/bin/ssh`, `/usr/bin/zip`, `mount_smbfs`,
  `copyfile`, Spotlight (`NSMetadataQuery`), Foundation Models.
- Third-party SSH implementations would have to manage keys and configuration
  themselves; the system client uses the existing `~/.ssh/config` and the
  ssh-agent — which means the app stores **no** credentials.

## Consequences

- No dependency audit needed (`osv-scanner` from the template is dropped —
  there would be no lockfile to check).
- Features a library would supply ready-made are written and tested ourselves
  (e.g. recursive copying with byte progress).
- External processes must be invoked carefully: always with an argument array
  instead of a shell line, argument list terminated with `--`,
  host names validated against a leading `-`.
