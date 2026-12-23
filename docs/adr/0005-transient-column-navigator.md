# ADR 0005: Column navigator as a transient popover, not a view mode

- **Status**: Accepted
- **Date**: 2026-07-05

## Context

For fast navigation in deep folder trees, a Finder-style column view (Miller
columns) was requested. The obvious approach would be a third view mode
alongside table and tiles.

That collides with the dual-pane model, however: a column view shows several
levels at once; "the panel's current directory" would no longer be
unambiguous. But copying (F5), moving (F6), comparing and synchronising rely
on exactly that unambiguity.

## Decision

The column navigator is a **transient popover** from the path bar
(`NSBrowser`), not a view mode. It serves navigation only; "landing"
(double-click or "Jump here") closes it and sets the panel to the chosen
folder.

## Rationale

- The invariant "a panel has exactly one current directory" stays untouched —
  all existing operations keep working unchanged.
- The benefit (navigating deep quickly) is fully achieved without altering the
  interaction model.
- The navigator never becomes a file-operation surface; there is no second,
  competing selection semantics.

## Consequences

- Files are shown in the navigator, but are leaves there (not expandable) —
  they aid orientation, not editing. Landing on a file switches the panel to
  its folder.
- Only available locally (disabled for remote/archive), because `NSBrowser`
  works synchronously against `FileManager`; columns load asynchronously to
  avoid freezes on slow volumes.
- The guided-tour step has to highlight the button visually, otherwise the
  feature is not discoverable.
