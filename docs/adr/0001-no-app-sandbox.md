# ADR 0001: No App Sandbox

- **Status**: Accepted
- **Date**: 2026-05 (documented retroactively)

## Context

SudoCommander is a file manager. Its purpose is to browse, compare and edit
arbitrary locations in the user's file system — including external drives,
network shares and hidden folders.

Under App Sandbox the app would only get access to folders explicitly granted
via a dialog (security-scoped bookmarks). For a dual-pane manager, where the
location changes several times per minute, that means one permission dialog
per folder.

## Decision

The app ships **without** App Sandbox (no entitlements file).

## Rationale

- The core workflow — jumping quickly between arbitrary locations — would not
  be usable under the sandbox.
- Established file managers of the same class do the same.
- Doing without it grants **no** elevated rights: the app runs with the rights
  of the logged-in user, without root and without `setuid`. The name alludes
  to the Norton Commander style, not to privileged execution.
- The Mac App Store is not a distribution target (direct distribution via
  GitHub Releases), so the Store's sandbox requirement does not apply.

## Consequences

- **No distribution via the Mac App Store** as long as this stands.
- For protected folders (Desktop, Documents, Downloads) users must grant the
  app access once via TCC dialogs; the usage descriptions live in
  `Info.plist`.
- Responsibility for safe file operations rests entirely with the app —
  hence the rules in METHODIK §8 and ADR 0003.
- A sandboxed variant as a separate target would remain possible, but is not
  planned.
