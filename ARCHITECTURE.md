# ARCHITECTURE.md

Overview of how SudoCommander is put together. Features from the user's
point of view: `README.md`. Decisions with rationale: `docs/adr/`.

## Baseline

- **Platform**: macOS 14.0+, arm64, Swift 5 (toolchain 6.x)
- **UI**: SwiftUI, with AppKit where SwiftUI falls short (`NSViewRepresentable`)
- **Build**: one app target `SudoCommander` plus the XCTest bundle
  `SudoCommanderTests`, **no external dependencies** (ADR 0004)
- **Sandbox**: deliberately disabled (ADR 0001)
- **Languages**: English (default) / German, switchable (restart)

## Pattern: MVVM with one coordinator

```
                ┌───────────────────────────────────┐
                │           AppViewModel            │  @MainActor
                │      Coordinator + commands       │
                │    activeSide, statusMessage      │
                └──┬──────────────┬──────────────┬──┘
                   │              │              │
        ┌──────────▼─────┐ ┌──────▼─────────┐ ┌──▼──────────────────────┐
        │ PanelViewModel │ │ PanelViewModel │ │ FileOperationService    │
        │     (left)     │ │    (right)     │ │ RemoteFileService       │
        └──────────┬─────┘ └──────┬─────────┘ │ SyncSession →           │
                   │              │           │   DirectorySynchronizer │
                   └──────┬───────┘           └─────────────────────────┘
            ┌─────────────▼──────────────┐
            │ DirectoryLister (local),   │
            │ RemoteFileService (SSH)    │
            │ async, off the main actor  │
            └────────────────────────────┘
```

**`AppViewModel`** is the single entry point for keyboard input and commands.
It owns both `PanelViewModel`s (both `@MainActor`), knows the active side,
runs local file operations via `FileOperationService` and remote ones via
`RemoteFileService`, starts the synchronization (`SyncSession` drives
`DirectorySynchronizer`), drives dialogs (`NSAlert`-based) and writes
`statusMessage`. The core file (`AppViewModel.swift`, ~1000 lines
including comments) keeps the coordinator spine: stored state, `init`, the
`perform()` dispatcher, sync/compare and the async-operation infrastructure.
All feature flows live in extensions in their own files (ADR 0008):
`+Alerts`, `+Archive`, `+Checksum`, `+Clipboard`, `+Conflicts`, `+CopyMove`,
`+DevTools`, `+FileCommands`, `+FindText`, `+GuidedTour`, `+KeyHandling`,
`+Links`, `+NewFile`, `+PatternSelection`, `+RemoteBrowse`,
`+RemoteMutations`, `+TypeAhead`, `+Viewers` — read-only remote browsing and
destructive remote mutations deliberately separate.

**`PanelViewModel`** holds the state of **one** side: current directory,
`items`, `cursorID`, multi-selection, tabs with their own back/forward history,
sorting, search, comparison state.

**Optional Copilot** ([ADR 0026](docs/adr/0026-optional-copilot.md)).
`CopilotWorkspace` keeps both panels visible. `CopilotSession` owns the
draft, bounded conversation, service selection and outstanding task.
`CopilotParser` recognizes local commands. `CopilotClient` can return text or
one typed suggestion. It receives no file manager object. `CopilotOAuth`
isolates ChatGPT credentials and refreshes. `CopilotActions` binds a preview
to the current panels, checks local filesystem identities off the main actor
and rechecks the context after suspension. A recognized selection by name
is resolved against visible local files. Ambiguous names require a choice.
Selection alone can work with a remote pane opposite. Approved actions
use the existing coordinator. F5/F6 retain their own dialogs and share
the transfer engine with Copilot. `TransferSource` retains entry identity
across callbacks. Copilot also supplies its approved source stamps. Local
transfers recheck pending entries after waits and report partial results
through `FileOperationBatchError`. See [Data safety](ISSUES.md#data-safety).

For search and quick filter, `CopilotFilenameSearch` accepts a single
literal filename or extension pattern and builds the panel query locally.
The model cannot supply raw search syntax. An approved search can replace
a completed recursive result on the active side. The ordinary restrictions
on consuming recursive results remain in force for other actions.

[ADR 0027](docs/adr/0027-copilot-direct-actions.md) describes the optional
direct mode for five actions. The menu exposes 32 actions.
[ADR 0032](docs/adr/0032-copilot-file-intents.md) adds a typed file
request to the 27 existing model actions. `CopilotFileIntent` maps both
local input and structured suggestions to `CopilotPlan`. File identity,
destination, operation results and approvals stay local. Opening a named
folder or path is local only. The session owns the Direct mode setting and
discards pending proposals when it changes. Local listings include the
inode used to detect replacements before the first approval. `CopilotDirect`
binds folder creation and ZIP publication to open directory descriptors.
`CopilotRenameRequest` validates the batch shown in a separate sheet and
checks each source again before its exclusive rename. Synchronization
continues through the ordinary comparison and confirmation dialog.

[ADR 0028](docs/adr/0028-copilot-inventory-plans.md) defines separate
approvals for metadata sharing and multi-step changes. `CopilotAnalysis`
owns the sheet and its short-lived scope, inventory, plan and report.
`CopilotInventoryScanner` bounds local enumeration and produces numbered
entries. Folder requests use a relative metadata projection.
`CopilotPlanEngine` checks the same limits and local identities
for offline and model proposals. Execution uses `runAsyncOperation` while
the sheet blocks competing panel commands.

[ADR 0029](docs/adr/0029-copilot-document-evidence.md) adds an explicit
document workflow. `CopilotDocuments` owns the local reading selection,
text reductions, one-use disclosure and reports for one sheet.
`CopilotDocumentReader` checks local identity and reads a bounded snapshot
off the main actor. PDFKit and Vision handle PDF text and optional OCR.
The Office readers use the existing ZIP reader, system zlib and
`XMLParser` for selected package parts. `CopilotDocumentProtocol`
projects approved text into a strict request and resolves the reply
against the submitted passage IDs. The view and follow-ups use that
same snapshot. `CopilotReportExport` renders findings and references into
a new file. `CopilotReportPlan` resolves file IDs against the original
inventory and routes proposals through the existing plan approval.

## Input handling

```
keyDown → KeyEventCatcher (invisible NSView)
            │  (not when a text field is focused)
            ▼
        CommanderKey  ──►  AppViewModel.handleKey(_:)
                                 │
                                 ├─ cursor movement in the active panel
                                 └─ CommanderAction ──► perform(_:)
```

A local key monitor handles Tab before AppKit can advance focus through
main-window controls. The Copilot editor delegates its panel shortcut to
the same coordinator. Ordinary text fields, composition, sheets and menu
tracking retain their own keyboard behavior.

`CommanderKey` and `CommanderAction` are the seam between raw event and
behaviour — extend **both** when a command is added. Menu commands
(`AppCommands`) and the function-key bar reach the same actions through
`perform(_:)` or `panelCommand { … }`; invariant 6 applies to all three paths.

## Core components

| Component | Purpose |
|---|---|
| `DirectoryLister` | Async listing; two engines (Spotlight for indexed paths, FileManager otherwise), recursive search cancellable via a generation counter |
| `SearchProgress` | Each recursive search owns its counters. The pane samples them independently of matches. Content progress uses the filtered file count once discovery finishes. |
| `DirectoryWatcher` | kqueue vnode source on a panel's current folder; coalesced into one reload per burst, suspended during the app's own operations (ADR 0018) |
| `POSIXFileSystem` | Byte-exact create/rename calls (`renamex_np`, `mkdir`, `open`, `symlink`) so names keep their Unicode form; `FileManager` decomposes to NFD. Lifts a Finder lock and delete-deny ACL entries of the app's own staged copy for the final rename and restores them |
| `PlainFieldEditor` | Field editor of every `NSTextField` (installed via `NSTextField.cellClass` at launch, one instance per field): intercepts macOS's double-space period substitution and keeps smart substitutions off, so names and paths arrive as typed; SwiftUI's own text fields are not covered |
| `SourceEditorHandle` | Editor sheet ↔ `NSTextView` link: the text stays in the text view while typing; the handle tracks the dirty state (length first, then `isEqual`) and hands the text back on save |
| `FileOperationService` | Copy/move/duplicate/rename/Trash; byte progress, temp sibling + atomic rename, conflict resolution incl. merge |
| `NativeFileTableView` | `NSTableView` wrapper: native multi-selection, reorderable/sortable columns (layout persisted) |
| `ColumnNavigator` | Transient `NSBrowser` popover for fast depth navigation (ADR 0005) |
| `RemoteFileService` | SSH/SFTP via the system OpenSSH, ControlMaster multiplexing |
| `SMBMountService` | Network drives via the macOS mount, eject |
| `ArchiveService` | ZIP and tar archives (also `.tar.gz`, `.tgz`, `.tar.bz2`, `.tar.xz`) via the system `tar` (bsdtar), single `.gz` files via `gunzip`; cancellable |
| `DirectoryComparator` / `DirectorySynchronizer` / `SyncSession` | Comparison (quick/deep), sync planning and execution; `SyncSession` holds the sync dialog's state and selection rules |
| `HexEditBuffer` / `FileInspectorView` | Hex/text inspector (⇧F3) with text and byte search; edits overwrite bytes in place, optionally with a `.bak` backup (ADR 0017) |
| `UnchangedFileCheck` | One rule for "unchanged file" (regular files, same size, dates ≤ 2 s apart), shared by the folder merge and the sync quick mode (ADR 0019) |
| `LanguageManager` | Language choice, overrides `AppleLanguages`, restart-based |
| `UpdateChecker` | Optional launch check against the GitHub releases API |

## View tree

```
Window toolbar: PathBreadcrumb (path of the active panel, click to edit)
ContentView
├── CopilotWorkspace
│   ├── HSplitView
│   │   ├── FilePanelView (.left)     ── tabs, navigation, Places, search,
│   │   └── FilePanelView (.right)       table or tiles, panel status
│   └── CopilotView (optional sidebar on the right)
├── FunctionKeyBar
└── Status bar + OperationProgressBanner + OnboardingOverlay
```

## Persistence

Preferences live in `UserDefaults`. Tabs and legacy sort settings use
`Codable` JSON payloads without a schema version. Saved settings include

- `SudoCommander.PanelTabs.{left,right}` — tabs per side
- Column layout per view mode (`ColumnLayoutScope`)
- Language, hidden files, onboarding flag, update-check switch
- Copilot provider, endpoint, model preferences, Direct mode and folder scope

ChatGPT registrations, sessions and API keys use the local macOS Keychain.
Opening the sidebar with ChatGPT selected defers loading the saved account
until requested. See [Copilot and privacy](SECURITY.md#copilot-and-privacy)
for access and disclosure rules.

## Invariants

1. **The `..` entry** is a synthetic `FileItem` with `kind == .parent` and
   must be filtered out via `isParentEntry` when iterating selections.
2. **A panel has exactly one current directory.** The column navigator does
   not change that either — it commits on "landing" (ADR 0005).
3. **`activeSide` determines the target of every command**; operations run
   from the active panel into the opposite one.
4. **Copying and moving never delete existing folders** (ADR 0003) —
   overwriting is a merge there. The **synchronizer** is exempt: it may
   replace a destination folder on a type conflict and delete
   destination-exclusive entries (`deleteExtra`). Such entries start
   deselected in the dialog, and "All" never selects a folder replacement.
   A replacement over a newer destination file starts deselected too, but
   "All" ticks it (ADR 0020). A selection covers the observed versions
   of both entries. The synchronizer skips a changed pair and reports
   it for review (ADR 0030).
5. **User-visible strings** go through the string catalog; the English
   literals are the keys, German is the translation (ADR 0009).
6. **No panel command behind a sheet.** While a viewer, editor or dialog
   sheet is open, `commandsBlockedBySheet` makes `handleKey`, `perform(_:)`
   and `panelCommand` refuse panel and file commands — menu key equivalents
   would otherwise reach the panels behind the sheet. `⌘⌫` goes to a focused
   text view first. The View menu's display commands (Show Hidden Files,
   Reload Active Panel, Appearance) stay available.

## Known debt

The biggest item is the size of the core files:
`PanelViewModel.swift` still sits above the targets (1067 code lines against
1000, a class body of 851 lines against 800); the lint ratchet only moves
down and is lowered step by step.
