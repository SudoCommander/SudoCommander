# ADR 0008: AppViewModel file split along the verified coupling map

Date: 2026-08-08
Status: accepted

## Context

`AppViewModel.swift` had grown to 2,856 lines with a net type body of
~2,070 lines against a `type_body_length` error ratchet of 2,300 — about
230 lines of headroom before the check chain would have blocked any further
feature work in the coordinator. ISSUES #1 committed to a mechanical file
split when the ratchet was introduced (v0.7.056); stage 1 (ten extracted,
headless-tested decision types, ADR 0007 context) was completed first so
the split would move already-testable code.

A coupling analysis (six parallel section analysts, every `private` access
checked in both directions) established two facts that shaped the design:

1. **The MARK comments in the file were misleading.** The "Archive" region
   contained the entire F5/F6 copy/move/transfer engine; the "Remote"
   region contained the local file commands. Splitting along MARKs would
   have produced incoherent files.
2. **`perform()` is the coupling hub** — it calls ~16 private functions
   across all regions, and `runAsyncOperation` (14 call sites) plus
   `makeConflictResolver` (5) are used from archive, copy/move, remote and
   remote-mutation code alike.

The split concept was cross-engine reviewed (Codex + Antigravity, six
consolidated findings, all fixed in the concept before execution — chief
among them: `CopyMoveTarget`/`askCopyMoveDestination` had to widen to
internal because an internal method cannot return a private type, and
three remote-mutation helpers had to widen in tranche 3, not 5).

## Decision

Split `AppViewModel.swift` (2,856 → 761 lines) into 13 new files along
the **verified cluster map, not the MARKs**, in 5 independently shipped
tranches, each a **pure move** (no logic changes, no renames, no
reformatting) plus the minimal set of `private → internal` widenings.

**The core file keeps the coordinator spine:** all stored properties
(Swift extensions cannot hold stored instance state), `init`,
activation/path binding, the `perform()` dispatcher, directory
sync/compare, and the operation infrastructure (`runAsyncOperation`,
`makeConflictResolver`, `cancelCurrentOperation`). Keeping the operation
infrastructure file-local preserves `private` on the most invariant-laden
state (task slots, generation counters) and `private(set)` on all five
cross-section `@Published` properties — zero `internal(set)` was needed.
`refreshInstalledDevTools` and `setSourceViewerDirty` also stay: both are
small writers of `private(set)` properties.

New files: `DevToolCatalog.swift`, `CopyMoveTargetParser.swift` (top-level
types) and the extensions `+GuidedTour`, `+Alerts`, `+KeyHandling`,
`+Viewers`, `+Archive`, `+CopyMove`, `+RemoteBrowse`, `+Clipboard`,
`+FileCommands`, `+RemoteMutations`, `+DevTools`. Read-only remote
browsing and destructive remote mutations are deliberately **separate
files** — different review sensitivity. `showError`/`prompt` were
repatriated from `+SmartRename` (misplaced by the first split) into
`+Alerts`.

Every tranche was verified three ways before push: a multiset
byte-identity proof (every removed line reappears verbatim in a new file;
the only deltas are blank-line separators and the documented widenings),
`just check`, and `just prepush`. A final whole-split proof compared the
pre-split state against all 15 result files.

## Consequences

- File ratchet lowered 3200 → **1850**, type-body ratchet 2300 → **1000**
  (`.swiftlint.yml`). NOT to the 1000/800 goal: the ratchet is repo-wide,
  and `FileOperationService.swift` (1,814 lines / 986 body) is now the
  limiting file. The original concept over-promised here; the measured
  values are what the ratchet principle allows. Remaining reduction is
  ISSUES #1 debt (FileOperationService, PanelViewModel,
  NativeFileTableView, ContentView, FilePanelView, SudoCommanderApp).
- **33** members widened `private → internal` (31 functions, the nested
  `CopyMoveTarget` struct, and the stored `remoteOpenGeneration` counter —
  the "25" first stated here was the concept-phase estimate; the executed
  diff count is 33, verified by the post-execution cross-engine review).
  This is a real encapsulation cost, traded for file-local `private` on
  the operation-state invariants and documented per tranche in the commit
  messages — note the tranche-3 message omits `makeConflictResolver` and
  `runAsyncOperation`, which were widened there per the concept. Within a single app
  target, internal ≈ module-visible; the boundary returns when the core
  package (SudoCommanderKit) is extracted.
- The split does **not** by itself improve testability (extensions are
  the same type). Testability continues to come from stage-1-style
  headless extractions; the analysis surfaced the next candidates
  (RemoteOpenRouter, ClipboardPastePlanner, TrashRoutePlanner,
  ArchivePackPreflightPlanner).
- `git blame` on moved lines now points at the move commits; the
  byte-identity proofs in the tranche commit messages are the audit trail.
