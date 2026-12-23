# ADR 0018: Panels follow external changes through a per-folder kqueue watcher

- **Status**: Accepted
- **Date**: 2026-10-07

## Context

A panel listed its folder once and showed that state until ⌘R, a navigation
or one of the app's own operations. Files created by Terminal, a download or
another app did not appear (first Sonoma test report, finding 3; ISSUES #15).
Since the previous round the app reloads every panel that shows a folder it
changed itself; external changes still needed a reload. A file manager that
shows stale listings misleads: the user copies onto a file that no longer
exists, or misses one that does.

Options: FSEvents for the whole volume, a kqueue vnode source per shown
folder, or polling. FSEvents reports paths for entire trees and needs an
event stream per volume; polling costs the same whether anything changes.

## Decision

Each panel opens its current local folder with `O_EVTONLY` and watches it
through a `DispatchSource` file-system object source (`DirectoryWatcher`).
Events are coalesced: the panel reloads 0.5 s after the last event, with the
same code path as ⌘R (the cursor stays on its item). Archives and remote
locations are not watched. While the coordinator's own operation runs, a
load is in flight, a recursive search is active, a deep comparison is
hashing or compare marks are shown, the reload is deferred and retried
after the debounce — never dropped. The watcher is armed before the listing
and re-armed when the folder at its path is replaced (device/inode check).

## Rationale

A vnode source costs one file descriptor per panel and fires only when an
entry of that folder changes, which is exactly the listing's scope. It works
on APFS, HFS+ and most local volumes without configuration; where a file
system delivers no events (some network mounts) the panel behaves as before.
The debounce turns a burst — a copy of 200 files fires 200 events — into one
reload. Suspending during the app's own operations keeps the staged
temporary names (`_sudocommander-inprogress-…`) out of the listing; the
operation's own completion reload is authoritative anyway.

## Consequences

- External changes appear within about half a second on local volumes.
- A panel with compare marks keeps them: its reload waits until the marks
  are cleared. A folder with constant churn reloads every 0.5 s while it is
  shown (listing cost only).
- Network mounts may still need ⌘R; the README says so.
- Two file descriptors stay open while the app runs (one per panel).
