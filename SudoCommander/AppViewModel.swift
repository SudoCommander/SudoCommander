import Foundation
import SwiftUI
import AppKit
import Combine

/// Coordinates the two panels: routes keyboard and menu commands, runs file operations, drives the dialogs and owns the status line.
///
/// Runs on the main actor. Feature areas live in the `AppViewModel+*.swift`
/// extensions (ADR 0008).
@MainActor
final class AppViewModel: ObservableObject {
    /// Whether both panels show hidden files.
    ///
    /// Persisted under `SudoCommander.ShowHidden`: read in `init()`, written in
    /// `toggleHiddenFiles()`.
    @Published var showHidden: Bool
    private static let showHiddenKey = "SudoCommander.ShowHidden"
    private let showHiddenDefaults: UserDefaults?

    /// Display mode of both file lists (Standard, List, Tiles).
    ///
    /// Persisted in UserDefaults on every change. A change also re-applies the
    /// tile grouping to both panels.
    @Published var viewMode: FileViewMode {
        didSet {
            guard viewMode != oldValue else { return }
            UserDefaults.standard.set(viewMode.rawValue, forKey: Self.viewModeKey)
            syncGrouping()
        }
    }
    private static let viewModeKey = "SudoCommander.ViewMode"

    /// Whether the tile view groups its items ("Use Groups").
    ///
    /// Applies to both panels, but only in tile mode. Persisted in UserDefaults.
    @Published var gridUseGroups: Bool {
        didSet {
            guard gridUseGroups != oldValue else { return }
            UserDefaults.standard.set(gridUseGroups, forKey: Self.gridUseGroupsKey)
            syncGrouping()
        }
    }
    private static let gridUseGroupsKey = "SudoCommander.GridUseGroups"

    func toggleGridGroups() { gridUseGroups.toggle() }

    /// Pushes the effective grouping state into both panels.
    ///
    /// Grouping is active only in tile mode. The panels re-sort in response,
    /// so the item order matches the grouped display and the cursor keys
    /// follow it.
    private func syncGrouping() {
        let active = viewMode == .grid && gridUseGroups
        left.groupingActive = active
        right.groupingActive = active
    }

    /// Counter whose increment makes both panel tables reset column widths and order.
    ///
    /// Incremented by `resetColumnLayout()` ("Default View (Reset Columns)" in
    /// the sort menu).
    @Published private(set) var columnResetToken = 0

    /// Counter whose increment makes the active panel's table save its column layout as the personal default.
    ///
    /// Incremented by `saveColumnLayoutAsDefault()`.
    @Published private(set) var columnSaveToken = 0

    /// Column-layout scope of the current view mode, or `nil` in tile mode.
    ///
    /// Standard and List keep separate column layouts. Tiles have no columns,
    /// so the column actions are disabled there.
    var currentColumnScope: ColumnLayoutScope? {
        switch viewMode {
        case .standard: return .standard
        case .list:     return .list
        case .grid:     return nil
        }
    }

    /// Resets column widths and order of the current view mode to the default.
    ///
    /// The default is the user's saved layout if there is one, otherwise the
    /// shipped layout. The stored live layout is cleared at once, so the next
    /// table builds with the default even if no table is visible now. The
    /// token increment resets a visible table live.
    func resetColumnLayout() {
        guard let scope = currentColumnScope else { return }
        let store = ColumnLayoutStore.store(for: scope)
        store.reset()
        columnResetToken += 1
        statusMessage = store.hasUserDefault()
            ? String(localized: "Columns of this view reset to your saved default.")
            : String(localized: "Columns of this view reset to factory default.")
    }

    /// Saves the active panel's column order and widths as the personal default of the current view mode.
    ///
    /// "Default View (Reset Columns)" then restores this layout. The table's
    /// coordinator captures the live widths when the token changes.
    func saveColumnLayoutAsDefault() {
        guard currentColumnScope != nil else { return }
        columnSaveToken += 1
        statusMessage = String(localized: "Current column layout saved.")
    }

    @Published var showHelp = false
    /// Counter that "Go to Folder …" (⇧⌘G) increments to open the title-bar path editor.
    @Published var pathEditRequest = 0
    /// Test seam for prompt sheets: (title, message, default value) → the text, or `nil` for Cancel.
    var promptOverride: ((String, String, String) async -> String?)?
    /// Test seam for error sheets: receives the error instead of a sheet.
    var errorPresenterOverride: ((Error) async -> Void)?
    /// Test seam for yes/no sheets (title → answer).
    var confirmationOverride: ((String) async -> Bool)?
    /// Index of the current step of the guided first-launch tour; nil = inactive.
    @Published var onboardingStepIndex: Int?
    /// Active request for the source viewer or editor (F3 on text, F4).
    @Published var sourceViewerRequest: SourceViewerRequest?
    /// Active request for the rich document viewer (docx, doc, odt), shown as the `RichDocView` sheet.
    @Published var richDocViewerRequest: RichDocViewerRequest?
    /// Active request for the built-in PDF viewer (PDFKit, with zoom).
    @Published var pdfViewerRequest: PDFViewerRequest?
    /// Installed development tools for the "Open in …" context menu
    /// (cached; refreshed at launch and on app activation).
    @Published private(set) var installedDevTools: [DevToolMenuEntry] = []
    /// Active request for the hex/text inspector (⇧F3); its hex mode can overwrite bytes of local files (ADR 0017).
    @Published var inspectorRequest: FileInspectorRequest?
    /// Active "Connect to Server …" request, shown as the `ConnectServerSheet`.
    ///
    /// Holds the side whose panel opens the server location after connecting.
    @Published var connectServerRequest: ConnectServerRequest?
    @Published var copilotRenameRequest: CopilotRenameRequest?
    @Published var copilotAnalysis: CopilotAnalysis?
    /// Active "Synchronize Directories" dialog (sheet item).
    ///
    /// `SyncSession` holds the scan, plan and execute logic. This class only
    /// starts it and checks the folders (`startDirectorySync()`).
    @Published var syncRequest: SyncSession? {
        didSet {
            let suspend = syncRequest != nil || isFileOperationActive
            left.autoReloadSuspended = suspend
            right.autoReloadSuspended = suspend
        }
    }
    /// `true` while a panel's Column Navigator popover is open.
    @Published var isColumnNavigatorOpen = false
    /// Panel sides currently showing a Column Navigator popover (prevents left/right close/open races).
    var columnNavigatorSides: Set<PanelSide> = []
    /// Whether the source editor (F4) has unsaved changes.
    ///
    /// Set by `SourceCodeView` through `setSourceViewerDirty(_:)` and reset when
    /// the editor closes. Read by `confirmTerminateIfNeeded()`.
    @Published private(set) var sourceViewerDirty = false
    @Published var activeSide: PanelSide = .left
    @Published var statusMessage = String(localized: "Ready") {
        didSet { transientStatusWatch = nil }
    }
    private var transientStatusWatch: AnyCancellable?
    /// Folder the title-bar path shows: the active panel's `displayedFolderURL`
    /// (for a selected recursive search hit, the hit's folder).
    @Published private(set) var activePanelURL = FileManager.default.homeDirectoryForCurrentUser
    @Published private(set) var commanderFocusToken = UUID()
    /// Counter that `requestSourceViewerFind()` increments; the open viewer sheet (source, rich document, PDF or inspector) then opens its find bar.
    @Published private(set) var sourceViewerFindToken = 0
    /// Counter incremented when ⌘0 resets zoom in an open viewer sheet instead of triggering Quit.
    @Published var viewerZoomResetToken = 0

    /// Counters whose increment opens the left or right panel's "Places" pull-down (⌥F1, ⌥F2).
    ///
    /// A SwiftUI `Menu` cannot be opened programmatically. The `NSPopUpButton`
    /// in `PlacesMenu` observes the token and calls `performClick`.
    @Published private(set) var leftPlacesToken = 0
    @Published private(set) var rightPlacesToken = 0

    // OperationKind and OperationState live in OperationState.swift.
    // A stored property cannot live in an extension, so this
    // one stays here.

    /// State of the floating progress banner: a running file operation or a deep compare.
    ///
    /// Fields of `.running`:
    /// - `destinationName`: the target folder for the banner header
    ///   ("… to “Data”"); `nil` for operations without a target.
    /// - `startedAt`: wall-clock start, for the ETA (bytes per second from
    ///   `bytesDone` and the elapsed time).
    /// - `bytesTotal`: `nil` if no byte total is known; the banner then shows
    ///   an indeterminate bar.
    @Published private(set) var operationState: OperationState = .idle

    /// `true` while the progress banner shows: a file operation after its display delay, or a deep compare.
    var isOperationRunning: Bool {
        if case .running = operationState { return true }
        return false
    }

    /// Version label of the window title, e.g. "v0.8.6 beta (57)".
    ///
    /// The build number tells apart builds that share a version. A
    /// final release shows the plain version.
    var versionLabel: String {
        Self.versionLabel(displayVersion: Self.displayVersion, build: Self.buildNumber, stage: Self.releaseStage)
    }

    let left: PanelViewModel
    let right: PanelViewModel
    let systemPlaces: SystemPlacesStore
    let updateChecker: UpdateChecker

    let operations = FileOperationService()
    private let comparator: DirectoryComparator
    private var cancellables: Set<AnyCancellable> = []
    /// Task of the running file operation.
    ///
    /// Only one runs at a time: a second start is refused while one is active.
    /// Esc cancels it through `cancelCurrentOperation()`.
    private var currentOperationTask: Task<Void, Never>?
    /// Identifies each `runAsyncOperation` call.
    ///
    /// Late callbacks of an ended operation (display delay, progress
    /// snapshots, trailing progress flush) compare it and stay out of the next
    /// operation's state.
    private var operationGeneration: Int = 0
    /// `true` from the start of `runAsyncOperation` until its task has ended, completion included.
    ///
    /// Unlike `isOperationRunning`, it also covers the display delay, in which
    /// `operationState` is still `.idle`.
    private(set) var isFileOperationActive = false
    /// Kind of the active operation, named in the refusal hint.
    private var activeOperationKind: OperationKind?
    /// Prefix typed so far for "typing jumps to the file" (TypeAhead).
    var typeAheadBuffer = ""
    var typeAheadLastInput = Date.distantPast
    /// Status text of the last type-ahead jump; Esc resets it while shown.
    var typeAheadStatus: String?
    /// Task of the running deep compare.
    ///
    /// Separate from `currentOperationTask`: a compare (read-only) and a copy
    /// or move never cancel each other. Esc (`cancelCurrentOperation()`)
    /// cancels both.
    private var currentCompareTask: Task<Void, Never>?
    /// Retained even when a concurrent file operation is displaying its own progress.
    private var deepComparisonBanner: OperationState?
    /// A deep compare and a copy can overlap, so their pending banner updates are independent.
    private var comparisonFlushTask: Task<Void, Never>?
    var isDeepCompareActive: Bool { deepComparisonBanner != nil }
    /// Identifies each deep compare; a superseded compare discards its result.
    private var compareGeneration: Int = 0
    /// Both panels show the markers of one directory comparison (see `setupComparisonPairing`).
    private var comparisonActive = false
    /// Generation of the latest viewer, editor or inspector request, local or remote.
    ///
    /// A delayed remote download checks it, so it cannot replace a newer view.
    var remoteOpenGeneration: Int = 0
    /// Pending download of a server file for a viewer; a new viewer request cancels it.
    var remotePreviewTask: Task<Void, Never>?
    /// Downloads a server file into a local folder for a viewer and returns its local URL; tests replace it.
    var remotePreviewDownloader: @MainActor (FileItem, URL) async throws -> URL = { item, directory in
        try await AppViewModel.downloadRemotePreview(
            item: item, toDirectory: directory, using: RemoteFileService.shared)
    }
    /// The selected entry and physical regular file must still agree before and after the download.
    var remoteEditorInspector: @MainActor (URL) async throws -> RemoteEditorBinding = { url in
        try await RemoteFileService.shared.editorBinding(at: url)
    }
    /// Mounts an SMB share, or finds its existing mount point; tests replace it.
    var smbMounter: @MainActor (URL) async throws -> URL = { url in
        try await SMBMountService.shared.mountOrFind(url)
    }
    /// Temporary folder of the latest remote Quick Look preview.
    ///
    /// It stays while the Quick Look panel may still show the file. The next
    /// remote preview deletes it and takes its place. The system's temp
    /// cleanup removes the last one.
    var remotePreviewTempDir: URL?
    /// Latest item position of the running operation for the cancellation message.
    private var lastProgress: (current: Int, total: Int) = (0, 0)
    /// Latest engine snapshot not yet published (see `publishProgressIfDue`).
    private var pendingProgress: OperationState?
    private var fileBannerReady = false
    private var progressPublishedAt = Date.distantPast
    private var progressFlushTask: Task<Void, Never>?
    /// Delay before the progress banner appears, in seconds.
    ///
    /// Operations that finish sooner show only their result line, without a
    /// flashing banner. Tests set it to 0.
    var operationDisplayDelaySeconds: Double = 0.1
    var waitForOperationDisplay: @Sendable (Double) async throws -> Void = {
        try await Task.sleep(nanoseconds: UInt64(max($0, 0) * 1_000_000_000))
    }

    init() {
        self.comparator = DirectoryComparator()
        // One-time migration of the old global column layout into the per-view
        // stores (Standard, List). Must run before the first table is built.
        ColumnLayoutStore.migrateLegacyLayoutIfNeeded()
        // One-time removal of stale persisted Name-column widths; the Name
        // column always fills the remaining width.
        ColumnLayoutStore.cleanupAutofilledNameWidthsIfNeeded()

        // Restore showHidden (default: false). Both panels start with it, so
        // hidden files of the last session show from the first listing.
        let defaults = UserDefaults.standard
        self.showHiddenDefaults = defaults
        let restoredShowHidden = defaults.bool(forKey: Self.showHiddenKey)
        self.showHidden = restoredShowHidden

        // Restore the view mode (default: standard table).
        self.viewMode = UserDefaults.standard.string(forKey: Self.viewModeKey)
            .flatMap(FileViewMode.init(rawValue:)) ?? .standard
        // Restore tile grouping (default: off).
        self.gridUseGroups = UserDefaults.standard.bool(forKey: Self.gridUseGroupsKey)

        let home = FileManager.default.homeDirectoryForCurrentUser
        // URL lookup is non-blocking; existence is resolved by the panel's
        // asynchronous directory load instead of a startup `fileExists` call.
        let rightFallback = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first ?? home
        self.left = PanelViewModel(side: .left, fallbackURL: home, showHidden: restoredShowHidden)
        self.right = PanelViewModel(side: .right, fallbackURL: rightFallback, showHidden: restoredShowHidden)
        self.systemPlaces = SystemPlacesStore()
        self.updateChecker = UpdateChecker()
        setupActivePathBinding()
        setupComparisonPairing()
        setupAppActivationReload()
        // Enter/double-click on a remote FILE opens it exactly like F3.
        // Wired as a closure: PanelViewModel must not know the
        // coordinator.
        left.onOpenRemoteFile = { [weak self] item in
            self?.openRemoteFile(item, editable: false)
        }
        right.onOpenRemoteFile = { [weak self] item in
            self?.openRemoteFile(item, editable: false)
        }
        refreshInstalledDevTools()
        left.reload()
        right.reload()
        // Push the grouping state into the panels explicitly: `didSet` does not
        // run for the assignments in `init`.
        syncGrouping()
        // `updateChecker` is a separate ObservableObject, and SwiftUI does not
        // observe nested objects. ContentView observes only `appModel`, so
        // forward the change; otherwise the update banner would not re-render.
        updateChecker.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // Asynchronous update check, once per launch (no throttle);
        // network, HTTP and decode errors fail silently.
        Task { [updateChecker] in
            await updateChecker.checkAtStartup()
        }
    }

    #if DEBUG
    /// Creates a coordinator for headless tests with the given panels.
    ///
    /// Tests pass panels with private stores, so the user's restored tabs stay
    /// untouched. It skips the Places refresh (SSH-host discovery included),
    /// the update check, the dev-tool scan, the column-layout migration and the
    /// reload on app activation.
    init(testingLeft left: PanelViewModel, right: PanelViewModel, comparator: DirectoryComparator = DirectoryComparator(),
         showHiddenDefaults: UserDefaults? = nil, viewMode: FileViewMode = .standard, gridUseGroups: Bool = false) {
        self.comparator = comparator
        self.showHiddenDefaults = showHiddenDefaults
        // Test models must not contact a server to decide whether a text copy is editable.
        remoteEditorInspector = { _ in throw RemoteEditorBinding.changed }
        self.showHidden = false
        self.viewMode = viewMode
        self.gridUseGroups = gridUseGroups
        self.left = left
        self.right = right
        self.systemPlaces = SystemPlacesStore(refreshOnInit: false)
        self.updateChecker = UpdateChecker()
        if gridUseGroups { syncGrouping() }
        setupActivePathBinding()
        setupComparisonPairing()
    }
    #endif

    /// Re-reads both panels whenever the app returns to the foreground.
    ///
    /// Other apps may have changed either visible folder meanwhile. A panel
    /// with a recursive search keeps it (see `reloadAfterAppActivation`). The
    /// list of installed dev tools is refreshed too.
    private func setupAppActivationReload() {
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.left.reloadAfterAppActivation()
                self?.right.reloadAfterAppActivation()
                // Detect freshly installed dev tools without a restart.
                self?.refreshInstalledDevTools()
            }
            .store(in: &cancellables)
    }

    var activePanel: PanelViewModel {
        activeSide == .left ? left : right
    }

    var inactivePanel: PanelViewModel {
        activeSide == .left ? right : left
    }

    func activate(_ side: PanelSide) {
        activeSide = side
    }

    func toggleActivePanel() {
        activeSide = activeSide.opposite
    }

    /// Makes `side` active and opens its "Places" pull-down (⌥F1, ⌥F2).
    ///
    /// Increments the token that `PlacesMenu` turns into `performClick`.
    func openPlaces(_ side: PanelSide) {
        activate(side)
        switch side {
        case .left: leftPlacesToken += 1
        case .right: rightPlacesToken += 1
        }
    }

    /// Returns keyboard focus to the commander key handler, e.g. after leaving the search field or when the tour starts.
    func focusCommander() {
        commanderFocusToken = UUID()
    }

    /// Keeps `activePanelURL` on the active panel's displayed folder and drops a transient status note when it changes.
    private func setupActivePathBinding() {
        $activeSide
            .combineLatest(left.$displayedFolderURL, right.$displayedFolderURL)
            .map { side, leftURL, rightURL in
                side == .left ? leftURL : rightURL
            }
            .removeDuplicates()
            .sink { [weak self] url in
                guard let self else { return }
                let previous = self.activePanelURL
                self.activePanelURL = url
                self.dropStaleStatus(after: previous, to: url)
            }
            .store(in: &cancellables)
    }

    /// Reloads the active panel on an explicit request (⌘R, toolbar button,
    /// menu) and drops a status note that belonged to the moment before.
    func reloadActivePanel() {
        guard !viewCommandsDisabled else { return }
        activePanel.reload()
        dropTransientStatus()
    }

    /// `CFBundleVersion`: the build number (`CURRENT_PROJECT_VERSION`, raised as METHODOLOGY.md §9 describes).
    private static var buildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
    }

    /// The window-title label; the build number appears only while a release stage is set.
    nonisolated static func versionLabel(displayVersion: String, build: String, stage: String) -> String {
        stage.isEmpty || build.isEmpty ? "v\(displayVersion)" : "v\(displayVersion) (\(build))"
    }

    /// The marketing version (`CFBundleShortVersionString`), or "0.0.0" if it is missing or empty.
    private static var versionString: String {
        let info = Bundle.main.infoDictionary
        let shortVersion = info?["CFBundleShortVersionString"] as? String
        return shortVersion?.isEmpty == false ? shortVersion! : "0.0.0"
    }

    /// Release stage shown after the version number in the window title and the About panel; empty for a final release.
    ///
    /// `MARKETING_VERSION` and the release tags stay numeric, because the
    /// update check compares them (METHODOLOGY.md §9).
    static let releaseStage = "beta"

    /// The marketing version with the release stage, e.g. "0.8.0 beta".
    static var displayVersion: String { displayVersion(versionString, stage: releaseStage) }

    /// Joins version and release stage; without a stage the plain version.
    nonisolated static func displayVersion(_ version: String, stage: String) -> String {
        stage.isEmpty ? version : "\(version) \(stage)"
    }

    /// Options for the standard About panel: the version line carries the release stage.
    static var aboutPanelOptions: [NSApplication.AboutPanelOptionKey: Any] {
        [.applicationVersion: displayVersion]
    }

    /// Shows the standard About panel with the release stage next to the version.
    func showAboutPanel() {
        NSApp.orderFrontStandardAboutPanel(options: Self.aboutPanelOptions)
    }

    func toggleHiddenFiles() {
        guard !viewCommandsDisabled else { return }
        showHidden.toggle()
        showHiddenDefaults?.set(showHidden, forKey: Self.showHiddenKey)
        left.updateHidden(showHidden)
        right.updateHidden(showHidden)
        statusMessage = showHidden ? String(localized: "Hidden files shown") : String(localized: "Hidden files hidden")
    }

    /// Copies the folder path the title-bar breadcrumb shows to the pasteboard.
    ///
    /// For a selected recursive search hit, this is the hit's folder. The copy
    /// button next to the breadcrumb calls it.
    func copyActivePathToPasteboard() {
        // Inside an archive: the archive file's path plus the internal path
        // (the bare URL path would be just "/photos").
        let path = ArchiveLocation.displayPath(for: activePanelURL) ?? activePanelURL.path
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(path, forType: .string)
        statusMessage = String(localized: "Path copied: \(path)")
    }

    /// Opens the folder of `side`'s panel in the opposite panel.
    ///
    /// Used by the keyboard shortcut (source: the active panel) and by the
    /// per-panel direction buttons.
    func mirrorPath(from side: PanelSide) {
        let source = side == .left ? left : right
        let target = side == .left ? right : left
        let sameLocation: Bool
        if RemoteLocation.isRemote(source.currentURL) || RemoteLocation.isRemote(target.currentURL) {
            sameLocation = RemoteLocation.sameDirectory(source.currentURL, target.currentURL)
        } else {
            sameLocation = target.currentURL.standardizedFileURL == source.currentURL.standardizedFileURL
        }
        guard !sameLocation else {
            statusMessage = String(localized: "Both panels already show the same folder")
            return
        }
        target.navigate(to: source.currentURL)
        let sourcePath = source.currentURL.path
        statusMessage = side == .left
            ? String(localized: "Path transferred to right panel: \(sourcePath)")
            : String(localized: "Path transferred to left panel: \(sourcePath)")
    }

    /// Runs `action` inside a read-only archive, where only copy-out (F5) and "Reveal in Finder" work.
    ///
    /// Every other action is refused with a status note.
    private func performInArchive(_ action: CommanderAction) {
        switch action {
        case .copy:
            copyOutOfArchive()
        case .revealInFinder:
            // Reveal the ARCHIVE itself in Finder.
            if let archive = ArchiveLocation.fileURL(for: activePanel.currentURL) {
                NSWorkspace.shared.activateFileViewerSelecting([archive])
            }
        case .view, .inspect:
            // F3 and ⇧F3 get their own note; the generic one is about editing.
            statusMessage = String(localized: "Files inside an archive can't be viewed — copy them out first (F5).")
        default:
            statusMessage = String(localized: "In archives, only navigating & copying out (F5) — to edit, copy out first.")
        }
    }

    /// Runs a `CommanderAction` on the active panel.
    ///
    /// Refused while a sheet or the guided tour covers the panels.
    /// Inside an archive only copy-out and "Reveal in Finder" work
    /// (`performInArchive`). Errors are shown with `showError(_:)`.
    ///
    /// - Parameter action: The command to run.
    func perform(_ action: CommanderAction) {
        guard onboardingStepIndex == nil, !commandsBlockedBySheet else { return }
        if activePanel.isInArchive {
            performInArchive(action)
            return
        }
        do {
            switch action {
            case .view:
                try quickLook()
            case .inspect:
                openInspector()
            case .packArchive:
                packSelected()
            case .extractArchive:
                extractCursorArchive()
            case .edit:
                try edit()
            case .copy:
                startCopy()
            case .moveOrRename:
                try startMoveOrRename()
            case .rename:
                try renameSelectedItem()
            case .copyName:
                copyName()
            case .copyNameAndPath:
                copyNameAndPath()
            case .revealInFolder:
                revealInFolder()
            case .duplicate:
                startDuplicate()
            case .revealInFinder:
                revealInFinder()
            case .getInfo:
                getInfo()
            case .newFolder:
                try newFolder()
            case .trash:
                try startTrash()
            case .terminalHere:
                try openTerminalHere()
            case .claudeCodeHere:
                openInDevTool(id: "claude")
            case .mirrorPathToOtherPanel:
                mirrorPath(from: activeSide)
            case .compareDirectories:
                compareDirectories()
            case .synchronizeDirectories:
                startDirectorySync()
            case .connectServer:
                requestConnectServer()
            }
        } catch {
            showError(error)
        }
    }

    /// Opens the sync dialog with the active panel as the source.
    ///
    /// Local folders only (no archive, no server). The two folders must not be
    /// identical or nested: a sync from A into A/sub would copy into itself.
    func startDirectorySync() {
        guard !refuseWhileFileOperationActive() else { return }
        guard !activePanel.isInArchive, !activePanel.isRemote,
              !inactivePanel.isInArchive, !inactivePanel.isRemote else {
            statusMessage = String(localized: "Synchronize is only available for local folders.")
            return
        }
        // `SyncGuard` checks identity and nesting (symlinks resolved,
        // case-insensitive, by file identity), independent of the direction.
        if let message = SyncGuard.validate(source: left.currentURL, destination: right.currentURL) {
            statusMessage = message
            // The warning belongs to this pair of folders. The inactive side can change
            // without changing the title-bar path that normally clears transient notes.
            transientStatusWatch = left.$currentURL.removeDuplicates()
                .combineLatest(right.$currentURL.removeDuplicates())
                .dropFirst()
                .sink { [weak self] _ in self?.statusMessage = String(localized: "Ready") }
            return
        }
        // Start direction: from the active panel to the other. The dialog's
        // direction toggles (→, ←, or both) can change it.
        let session = SyncSession(
            leftURL: left.currentURL,
            rightURL: right.currentURL,
            direction: activeSide == .left ? .leftToRight : .rightToLeft
        )
        session.onFinished = { [weak self, weak session] in
            guard let self else { return }
            self.left.reload()
            self.right.reload()
            self.endComparison()
            if case .finished(let result)? = session?.phase {
                self.statusMessage = result.wasCancelled ? result.completionHeading : String(localized: "Synchronized: \(result.doneCount) entries")
            }
        }
        syncRequest = session
        session.startScan()
    }

    /// Compares the listed items of both panels in quick mode and marks them.
    ///
    /// Quick mode compares name, kind and size. The modification date is
    /// ignored on purpose (see `CompareStatus`). It runs synchronously. Each
    /// item gets a `CompareStatus`, which the panels show as colored markers.
    func compareDirectories() {
        guard comparisonListingsReady(), !refuseWhileFileOperationActive() else { return }
        if let task = currentCompareTask {
            task.cancel()
            compareGeneration += 1
            endDeepComparison()
        }
        let result = comparator.compareQuick(left: left.directoryItems, right: right.directoryItems, folders: (left.currentURL, right.currentURL))
        comparisonActive = false
        left.setCompareStatus(result.leftStatus)
        right.setCompareStatus(result.rightStatus)
        comparisonActive = true
        statusMessage = result.summary.localizedSummary
    }

    /// Compares like `compareDirectories()`, but verifies same-size file pairs by SHA-256.
    ///
    /// Runs asynchronously with the progress banner; Esc cancels it. The
    /// result is discarded if a panel changed folders meanwhile.
    func compareDirectoriesDeep() {
        guard !left.isRemote, !right.isRemote, !left.isInArchive, !right.isInArchive else {
            statusMessage = String(localized: "Compare by content is only available for local folders.")
            return
        }
        guard comparisonListingsReady() else { return }
        // Own task slot, see `currentCompareTask`.
        currentCompareTask?.cancel()
        cancelComparisonFlush()
        compareGeneration += 1
        let myGen = compareGeneration
        let startedAt = Date()
        let leftItems = left.directoryItems
        let rightItems = right.directoryItems
        // Snapshot both panel URLs: a deep compare can run for minutes. Its
        // result is discarded if either panel moved to another folder
        // meanwhile; it would show stale markers and replace the selection.
        let leftContext = left.comparisonContext
        let rightContext = right.comparisonContext
        let comparator = self.comparator
        // Watcher reloads wait until the hashing is done — the result is
        // applied to the listing it was computed from (ADR 0018).
        left.compareInFlight = true
        right.compareInFlight = true
        updateComparisonBanner(done: 0, total: 0, startedAt: startedAt)

        currentCompareTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.compareGeneration == myGen { self.endDeepComparison() }
            }
            do {
                try Task.checkCancellation()
                let result = try await comparator.compareDeep(
                    left: leftItems,
                    right: rightItems,
                    folders: (leftContext.folder, rightContext.folder),
                    progress: { [weak self] done, total in
                        guard let self else { return }
                        guard self.compareGeneration == myGen else { return }
                        self.updateComparisonBanner(done: done, total: total, startedAt: startedAt)
                    }
                )
                guard self.compareGeneration == myGen else { return }
                try Task.checkCancellation()
                guard !self.isFileOperationActive, self.left.comparisonContext == leftContext, self.right.comparisonContext == rightContext,
                      !self.left.isRecursiveSearchActive, !self.right.isRecursiveSearchActive else {
                    self.statusMessage = String(localized: "Comparison discarded — the panel contents changed while comparing")
                    return
                }
                self.comparisonActive = false
                self.left.setCompareStatus(result.leftStatus)
                self.right.setCompareStatus(result.rightStatus)
                self.comparisonActive = true
                self.statusMessage = result.summary.localizedSummary
            } catch is CancellationError {
                guard self.compareGeneration == myGen else { return }
                self.statusMessage = String(localized: "Comparison cancelled")
            } catch {
                guard self.compareGeneration == myGen else { return }
                guard !self.isFileOperationActive, self.left.comparisonContext == leftContext, self.right.comparisonContext == rightContext else { return }
                self.showError(error)
            }
        }
    }

    private func comparisonListingsReady() -> Bool {
        if panelsSameDirectory() {
            statusMessage = String(localized: "Both panels show the same folder — comparison not meaningful")
        } else if left.isRecursiveSearchActive || right.isRecursiveSearchActive {
            statusMessage = String(localized: "Comparison is not available during recursive search")
        } else if !left.hasCurrentListing || !right.hasCurrentListing {
            statusMessage = String(localized: "Comparison needs two successfully loaded folders")
        } else {
            return true
        }
        return false
    }

    private func endDeepComparison() {
        cancelComparisonFlush()
        left.compareInFlight = false
        right.compareInFlight = false
        currentCompareTask = nil
        deepComparisonBanner = nil
        if case .running(.compare, _, _, _, _, _, _, _) = operationState { operationState = .idle }
    }

    private func cancelComparisonFlush() {
        comparisonFlushTask?.cancel()
        comparisonFlushTask = nil
    }

    private func updateComparisonBanner(done: Int, total: Int, startedAt: Date) {
        let state = OperationState.running(kind: .compare, current: done, total: total, currentItem: "",
                                          bytesDone: 0, bytesTotal: nil, destinationName: nil, startedAt: startedAt)
        deepComparisonBanner = state
        guard !isFileOperationActive else { return }
        // Show the start and the first known pair count immediately. Further pairs share
        // one pending update, which also fires when a large file is still being hashed.
        let interval = progressPublishInterval
        guard done > 1, interval > 0 else { operationState = state; return }
        guard comparisonFlushTask == nil else { return }
        let generation = compareGeneration
        comparisonFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(interval))
            guard let self, !Task.isCancelled, self.compareGeneration == generation else { return }
            self.comparisonFlushTask = nil
            guard !self.isFileOperationActive, let latest = self.deepComparisonBanner, latest != self.operationState else { return }
            self.operationState = latest
        }
    }

    /// Cancels the running file operation and a running deep compare.
    ///
    /// Cancelling a finished task does nothing. Items finished before the
    /// cancel stay in the destination; the copy engine removes its incomplete
    /// staged copy.
    func cancelCurrentOperation() {
        currentOperationTask?.cancel()
        currentCompareTask?.cancel()
        // A banner without a running file operation has nothing to cancel —
        // the ✕ must still take it down.
        if !isFileOperationActive, case .running(let kind, _, _, _, _, _, _, _) = operationState, kind != .compare {
            operationState = .idle
        }
    }

    /// Runs an asynchronous file operation with progress banner, display delay and cancellation.
    ///
    /// While another operation is active, the call is refused with a status
    /// hint. Then neither `operation` nor `completion` runs. The directory
    /// watchers of both panels stay suspended until the task ends.
    ///
    /// - Parameters:
    ///   - kind: The operation kind for the banner and the status messages.
    ///   - destinationName: The target folder for the banner header, or `nil`.
    ///   - operation: Does the work; receives the progress callback and
    ///     returns the number of processed items.
    ///   - successMessage: Builds the status line from that number on success.
    ///   - completion: Runs after the task ends (success, cancel or error),
    ///     e.g. to reload the panels.
    func runAsyncOperation(
        kind: OperationKind,
        destinationName: String?,
        operation: @escaping @Sendable (@escaping FileOperationService.ProgressCallback) async throws -> Int,
        successMessage: @escaping (Int) -> String,
        completion: @escaping () -> Void
    ) {
        // A second start is refused; the running operation continues.
        guard !refuseWhileFileOperationActive() else { return }
        operationGeneration += 1
        let myGen = operationGeneration
        lastProgress = (0, 0)
        isFileOperationActive = true
        activeOperationKind = kind
        // The panels' directory watchers stay quiet during the operation:
        // every staged file would otherwise trigger a reload that shows the
        // temporary names. The completion reloads the affected folders.
        left.autoReloadSuspended = true
        right.autoReloadSuspended = true

        let displayDelay = operationDisplayDelaySeconds
        fileBannerReady = displayDelay <= 0
        progressPublishedAt = .distantPast
        let startedAt = Date()
        currentOperationTask = Task { [weak self] in
            guard let self else { return }

            // Show the banner only after `displayDelay`; short operations
            // never show it.
            let delayTask = Task { [weak self] in
                guard let wait = self?.waitForOperationDisplay else { return }
                try? await wait(displayDelay)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self else { return }
                    // An operation that ends just as the delay fires has
                    // already set .idle. A banner shown now would never be
                    // taken down, so only a running operation gets one.
                    guard self.operationGeneration == myGen, self.isFileOperationActive,
                          !Task.isCancelled else { return }
                    self.fileBannerReady = true
                    if self.pendingProgress != nil {
                        self.flushPendingProgress(generation: myGen)
                    } else if case .running(let displayed, _, _, _, _, _, _, _) = self.operationState, displayed != .compare {
                        return // a zero-delay callback already supplied a file progress snapshot
                    } else {
                        self.operationState = .running(
                            kind: kind,
                            current: 0,
                            total: 0,
                            currentItem: "",
                            bytesDone: 0,
                            bytesTotal: nil,
                            destinationName: destinationName,
                            startedAt: startedAt
                        )
                    }
                }
            }

            let progress: FileOperationService.ProgressCallback = { [weak self] snapshot in
                guard let self else { return }
                guard self.operationGeneration == myGen else { return }
                self.lastProgress = (snapshot.currentItem, snapshot.totalItems)
                self.pendingProgress = .running(
                    kind: kind,
                    current: snapshot.currentItem,
                    total: snapshot.totalItems,
                    currentItem: snapshot.itemName,
                    bytesDone: snapshot.bytesDone,
                    bytesTotal: snapshot.bytesTotal,
                    destinationName: destinationName,
                    startedAt: startedAt
                )
                self.publishProgressIfDue(generation: myGen)
            }

            // However the task ends (success, cancel, error), release the
            // slot: watchers back on, leftover banner removed.
            defer {
                delayTask.cancel()
                self.endFileOperation(generation: myGen)
            }

            do {
                let count = try await operation(progress)
                guard self.operationGeneration == myGen else { return }
                self.operationState = .idle
                self.statusMessage = successMessage(count)
            } catch let interrupted as RemoteUploadInterruption {
                self.showUploadInterruption(interrupted, isCurrent: self.operationGeneration == myGen)
            } catch let interrupted as InterruptedRemoteMove {
                guard self.operationGeneration == myGen else { return }
                self.statusMessage = interrupted.localizedDescription
            } catch is CancellationError {
                guard self.operationGeneration == myGen else { return }
                self.operationState = .idle
                let progress = self.lastProgress
                self.statusMessage = OperationProgress.cancellationMessage(
                    for: kind.localizedVerb, current: progress.current, total: progress.total)
            } catch {
                guard self.operationGeneration == myGen else {
                    self.showRemoteRecoveryDetails(for: error)
                    return
                }
                self.operationState = .idle
                self.showError(error)
            }
            guard self.operationGeneration == myGen else { return }
            completion()
        }
    }

    /// Releases the operation slot of `generation`, if it is still the current one.
    ///
    /// Re-enables both panels' directory watchers, drops pending progress and
    /// removes a leftover `.running` banner.
    private func endFileOperation(generation: Int) {
        guard operationGeneration == generation else { return }
        isFileOperationActive = false
        activeOperationKind = nil
        left.autoReloadSuspended = syncRequest != nil
        right.autoReloadSuspended = syncRequest != nil
        progressFlushTask?.cancel()
        progressFlushTask = nil
        pendingProgress = nil
        fileBannerReady = false
        operationState = deepComparisonBanner ?? .idle
    }

    // MARK: - Progress coalescing

    /// Minimum interval between two published banner updates, in seconds.
    ///
    /// The engine reports every item and every chunk, and every published
    /// change re-renders the window. A render costs far more than copying a
    /// small file. A trailing publish still delivers the latest snapshot, so
    /// the banner never shows a stale count for long.
    var progressPublishInterval: TimeInterval = 0.1

    private func publishProgressIfDue(generation: Int) {
        guard fileBannerReady else { return }  // the delay task will flush the latest buffered snapshot
        let elapsed = Date().timeIntervalSince(progressPublishedAt)
        if elapsed >= progressPublishInterval {
            flushPendingProgress(generation: generation)
        } else if progressFlushTask == nil {
            let wait = progressPublishInterval - elapsed
            progressFlushTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(wait, 0) * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                self.progressFlushTask = nil
                self.flushPendingProgress(generation: generation)
            }
        }
    }

    private func flushPendingProgress(generation: Int) {
        guard operationGeneration == generation, isFileOperationActive,
              let state = pendingProgress else { return }
        pendingProgress = nil
        progressPublishedAt = Date()
        operationState = state
    }

    /// Sets a status hint and returns `true` while a file operation is active.
    ///
    /// Entry points call it before their dialogs, so the user does not answer
    /// a prompt for an operation that cannot start.
    func refuseWhileFileOperationActive() -> Bool {
        guard isFileOperationActive else { return false }
        let verb = (activeOperationKind ?? .copy).localizedVerb
        statusMessage = String(localized: "\(verb) still running – wait until it finishes or press Esc to cancel")
        return true
    }

    /// Shows the recovery details of an interrupted upload.
    ///
    /// Resets the banner and the status line only if `isCurrent`.
    private func showUploadInterruption(_ interrupted: RemoteUploadInterruption, isCurrent: Bool) {
        if isCurrent { operationState = .idle }
        showWarning(String(localized: "Upload cancelled"), info: interrupted.details.joined(separator: "\n"), updateStatus: isCurrent)
    }

    /// Called by `SourceCodeView` when the "Modified" status changes.
    func setSourceViewerDirty(_ dirty: Bool) {
        sourceViewerDirty = dirty
    }

    /// Opens the find bar of the open viewer sheet (source viewer or editor, rich document, PDF or inspector).
    ///
    /// ⌘F belongs to the main menu's panel search. While a viewer is open, the
    /// menu action routes here, and the sheet observes `sourceViewerFindToken`.
    func requestSourceViewerFind() {
        sourceViewerFindToken &+= 1
    }

    /// Refreshes the cached list of installed dev tools for the "Open in …" menu.
    ///
    /// Runs at launch and on every app activation, so newly installed tools
    /// appear without a restart. The scan runs off the main actor.
    func refreshInstalledDevTools() {
        Task { [weak self] in
            let entries = await Task.detached(priority: .utility) {
                DevToolCatalog.installed().map { DevToolMenuEntry(id: $0.id, title: $0.title) }
            }.value
            guard let self else { return }
            if entries != installedDevTools { installedDevTools = entries }
        }
    }
}

// MARK: - Status line, comparison pairing, ⌘F routing

extension AppViewModel {
    /// A mark count belongs to one panel and tab, even when both show the same folder.
    /// Replacing the message cancels this watch so a later result survives navigation.
    func reportSelection(of panel: PanelViewModel) {
        guard panel === activePanel else { return }
        let count = panel.selection.count
        statusMessage = count == 0 ? String(localized: "Selection cleared") : String(localized: "\(count) items selected")
        transientStatusWatch = $activeSide.removeDuplicates()
            .combineLatest(panel.$activeTabID.removeDuplicates(), panel.$selection.map(\.count).removeDuplicates())
            .dropFirst()
            .sink { [weak self] _ in self?.statusMessage = String(localized: "Ready") }
    }

    /// Drops a transient status note when the title-bar folder changes.
    ///
    /// Otherwise "Jump to: x", "Search reset" or an old error line would
    /// outlive the navigation. Results ("Copied: …") and remote progress
    /// describe what the user still looks at, so they stay.
    private func dropStaleStatus(after previous: URL, to url: URL) {
        guard previous != url else { return }
        dropTransientStatus()
    }

    /// Ends a comparison in both panels as soon as one panel drops its markers or changes its folder.
    ///
    /// A panel drops its markers on navigation, reload, tab switch or its
    /// "Comparison" button. The other panel's markers and the "Compared · …"
    /// line would then describe nothing.
    private func setupComparisonPairing() {
        for panel in [left, right] {
            panel.$compareStatus
                .map(\.isEmpty)
                .removeDuplicates()
                .filter { $0 }
                .sink { [weak self, weak panel] _ in self?.endComparison(except: panel) }
                .store(in: &cancellables)
            panel.$currentURL
                .removeDuplicates()
                .dropFirst()
                .sink { [weak self] _ in self?.endComparison() }
                .store(in: &cancellables)
        }
    }

    /// Ends a directory comparison in both panels and drops its status line.
    ///
    /// - Parameter trigger: A panel that is clearing its markers itself right now.
    func endComparison(except trigger: PanelViewModel? = nil) {
        guard comparisonActive else { return }
        comparisonActive = false
        for panel in [left, right] where panel !== trigger {
            panel.clearCompareState()
        }
        if statusMessage.hasPrefix(Self.comparedStatusPrefix) {
            statusMessage = String(localized: "Ready")
        }
    }

    /// The start of every comparison summary ("Compared · 2 only on left · …").
    private static var comparedStatusPrefix: String { String(localized: "Compared · \("")") }

    /// Resets a transient status note to "Ready".
    ///
    /// Transient notes describe a moment: jumps, search and selection notes,
    /// errors, a new tab, an opened viewer, a Finder reveal or a comparison
    /// summary. The lists below name them. Called when the title-bar folder
    /// changes and on an explicit reload.
    func dropTransientStatus() {
        let prefixes = [String(localized: "Jump to: \("")"), String(localized: "Error: \("")"),
                        String(localized: "New tab: \("")"),
                        String(localized: "Source: \("")"), String(localized: "PDF: \("")"),
                        String(localized: "Document: \("")"), String(localized: "Inspector: \("")"),
                        String(localized: "Edit source: \("")"), String(localized: "Revealed in Finder: \("")"),
                        Self.comparedStatusPrefix]
        let exact = [String(localized: "Invalid server address"), String(localized: "Invalid path or server address"),
                     String(localized: "Search reset"), String(localized: "Selection cleared"),
                     String(localized: "Search stopped — Escape again clears it")]
        guard transientStatusWatch != nil || prefixes.contains(where: { statusMessage.hasPrefix($0) })
            || exact.contains(statusMessage) else { return }
        statusMessage = String(localized: "Ready")
    }

    /// Runs ⌘F ("Search"): an open viewer's find bar, otherwise the active panel's search field.
    ///
    /// Any other sheet keeps the panel search closed. The search field would
    /// open invisibly behind the sheet, take the keyboard focus and swallow
    /// the next keys.
    ///
    /// - Parameter sheetIsOpen: Whether a sheet is in front; `nil` asks the key window.
    func performSearchCommand(sheetIsOpen: Bool? = nil) {
        if sourceViewerRequest != nil || inspectorRequest != nil || richDocViewerRequest != nil
            || pdfViewerRequest != nil {
            requestSourceViewerFind()
        } else if !(sheetIsOpen ?? (NSApp.keyWindow?.sheetParent != nil)) {
            handleKey(.focusSearch)
        }
    }
}
