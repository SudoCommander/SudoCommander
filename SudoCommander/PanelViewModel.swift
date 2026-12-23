import Foundation
import SwiftUI
import AppKit
import Combine

/// View model of one file panel: current folder, listed items, cursor, selection, tabs and search.
///
/// Owned by ``AppViewModel`` (one per side). Handles local, remote (SSH/SFTP) and archive locations,
/// per-tab back/forward history, recursive search and compare markers.
@MainActor
final class PanelViewModel: ObservableObject {
    @Published var currentURL: URL
    /// The rows on screen: the listing or the recursive hits, filtered and sorted.
    ///
    /// `applyCurrentItems(preserveCursor:)` rebuilds them.
    @Published private(set) var items: [FileItem] = [] {
        didSet { gridSections = groupingActive ? GridSection.sections(in: items) : [] }
    }
    private(set) var gridSections: [GridSection] = []
    @Published var cursorID: FileItem.ID?
    /// Folder the title-bar path shows.
    ///
    /// For a single targeted recursive search hit it is the hit's folder, which
    /// "Show in Enclosing Folder" would open; otherwise `currentURL`. Kept in sync by
    /// `bindDisplayedFolder()`.
    @Published private(set) var displayedFolderURL = URL(fileURLWithPath: "/")
    /// Sharing the title bar's targets avoids filesystem access and repeated scans when menus redraw.
    @Published private(set) var usesDeleteLabel = false
    private var targetObservation: AnyCancellable?
    /// Number of columns the tile grid of this panel currently displays.
    ///
    /// `FileGridView` reports it on layout changes. Folder and tab switches keep
    /// the panel's last measured width. `AppViewModel.handleCursorKey` reads
    /// it, so ↑/↓ in tile mode jump a whole grid row. Not `@Published`: it serves
    /// keyboard navigation only and drives no re-render.
    var gridColumnCount: Int = 1
    @Published var selection: Set<FileItem.ID> = [] {
        didSet {
            let added = selection.subtracting(oldValue)
            guard !added.isEmpty else { return }
            // One pass over the listing, not a lookup per marked id: that would be
            // quadratic for ⌘A in a large folder (45 s for 30 000 entries).
            for item in items where added.contains(item.id) {
                requestFolderSize(for: item)
            }
        }
    }
    /// Total sizes computed for folders the user has marked (keyed by item id).
    @Published private(set) var folderSizes: [FileItem.ID: FolderSizeState] = [:]
    @Published var tabs: [FilePanelTab]
    @Published var activeTabID: FilePanelTab.ID
    let tabDragScope = UUID() // Ephemeral identity; never accepts a drop from another panel or session.
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    var backURL: URL? { backHistories[activeTabID]?.last }
    var forwardURL: URL? { forwardHistories[activeTabID]?.last }
    @Published var isLoading = false
    @Published var isSearchingRecursively = false
    @Published var errorMessage: String?
    /// Opens a remote file the way F3 does: download to a temporary copy, then the matching viewer.
    ///
    /// Set by `AppViewModel`; Enter and double-click on a remote file use it. Without it
    /// `enter()` only shows a hint.
    var onOpenRemoteFile: ((FileItem) -> Void)?
    /// Entries the recursive filesystem search could not read, such as folders without permission.
    ///
    /// A value above 0 means the list is partial; the panel status line says so. Set only
    /// after a complete walk (see `DirectoryLister.searchRecursively`). Reset by every new
    /// search.
    @Published private(set) var searchSkippedErrors = 0
    /// The recursive search stopped at `DirectoryLister.maxSearchResults`: the
    /// list is incomplete and the status line says so.
    @Published private(set) var searchResultsCapped = false
    @Published var searchFocusRequest = UUID()
    @Published var sortKey: PanelSortKey = .name
    @Published var sortAscending = true
    /// Whether tile grouping ("Use groups") is active.
    ///
    /// `AppViewModel` sets it only in tile mode with grouping turned on. A change re-sorts
    /// the items, so their order and the cursor navigation match the grouped display.
    @Published var groupingActive = false {
        didSet {
            guard groupingActive != oldValue else { return }
            applyCurrentItems(preserveCursor: true)
        }
    }
    /// Whether the search includes subfolders; `true` by default.
    ///
    /// Toggled per panel and persisted in `UserDefaults`.
    @Published var searchIncludesSubfolders: Bool = true {
        didSet {
            guard searchIncludesSubfolders != oldValue else { return }
            persistSearchIncludesSubfolders()
            handleSearchChanged()
        }
    }
    /// Search mode "Content": the typed words are searched inside the files (see `effectiveSearchQuery`).
    ///
    /// Persisted per panel like the subfolder toggle.
    @Published var searchInContent = false {
        didSet {
            guard searchInContent != oldValue else { return }
            persistence.defaults.set(searchInContent, forKey: contentModePersistenceKey)
            handleSearchChanged()
        }
    }
    /// The search text as typed.
    ///
    /// Only a real change restarts the search. The SwiftUI search field writes its
    /// unchanged text back when it gains or loses focus. Without the guard, a click into
    /// the result list would restart a running recursive search and empty the list.
    @Published var searchQuery = "" {
        didSet {
            guard searchQuery != oldValue else { return }
            handleSearchChanged()
        }
    }
    /// `true` once Escape stopped a recursive search early.
    ///
    /// The list then holds the matches found up to that point. Reset by every new search.
    @Published private(set) var recursiveSearchStopped = false
    /// Set when an app-activation or external-change reload was skipped to keep a recursive search.
    ///
    /// The flat listing is re-read once the search is cleared or leaves recursive mode.
    var listingStaleAfterSearch = false
    /// The flat listing of `currentURL`, unfiltered; `items` is built from it.
    private(set) var directoryItems: [FileItem] = []
    /// Only listing failures expose the way back instead of search hits; editor and other
    /// transient status errors must not replace an otherwise valid listing.
    private(set) var listingFailed = false
    /// Only a completed, successful read can participate in a panel comparison.
    private var listedGeneration: UInt64?
    var hasCurrentListing: Bool { listedGeneration == loadGeneration }
    /// Status per item from the last directory comparison (Norton Commander style).
    ///
    /// Cleared on navigation, reload and tab switch, so stale marks never appear on new
    /// content. Empty means no compare mode.
    @Published private(set) var compareStatus: [FileItem.ID: CompareStatus] = [:]
    /// Generation token, incremented whenever `setCompareStatus` or `clearCompareState` changes the marks.
    ///
    /// The table compares this number instead of the whole dictionary: with 10 000+ items,
    /// dictionary equality in every `updateNSView` call would cost O(n).
    @Published private(set) var compareStateGeneration: UInt64 = 0
    /// `true` when `compareStatus` holds marks.
    ///
    /// The panel then shows the "Comparison" button next to the search field, which ends
    /// the comparison.
    var isComparing: Bool { !compareStatus.isEmpty }
    private let folderSizeQueue = DispatchQueue(label: "SudoCommander.folderSize", qos: .utility)
    /// Injectable for tests; production sums the tree on `folderSizeQueue`.
    var folderSizeCalculator: @Sendable (URL) -> (logical: Int64, allocated: Int64) = { computeDirectorySize(of: $0) }
    /// Latest request per folder — a reload re-requests sizes while an older,
    /// possibly outdated computation is still queued.
    private var folderSizeRequests: [FileItem.ID: UInt64] = [:]
    private var folderSizeRequestCounter: UInt64 = 0
    /// Hits of the recursive search so far, before the client-side filters.
    var recursiveSearchItems: [FileItem] = []   // also reconciled after a local rename
    private var recursiveSearchTask: Task<Void, Never>?
    private var liveProgress: SearchProgress?
    @Published private(set) var searchProgress: SearchProgressSnapshot?
    // Content search (`text:` token) — see PanelViewModel+ContentSearch.swift.
    /// Files still waiting for the content check; shown in the panel status.
    @Published var contentScanRemaining = 0
    /// `true` while a `text:` search is active in a remote or archive panel; the content search is local only.
    @Published var contentSearchUnsupported = false
    /// Per checked file: whether its content contains `contentCacheText`.
    var contentMatchCache: [FileItem.ID: Bool] = [:]
    /// Symlink-resolved paths of content hits, worked out by the background scan.
    ///
    /// The filter compares them without file-system access.
    var contentCanonicalPaths: [FileItem.ID: String] = [:]
    /// The text that the cached results and the running scan belong to; another text resets both.
    var contentCacheText = ""
    /// Files waiting for the background content check.
    var contentScanQueue: [FileItem] = []
    /// IDs queued since the last reset, so no file is queued twice.
    var contentScanQueued: Set<FileItem.ID> = []
    /// The background content scan; `nil` when none runs.
    var contentScanTask: Task<Void, Never>?
    /// Monotonic token invalidated by every `resetContentSearch()` so a superseded scan never clears a newer task.
    var contentScanGeneration: UInt64 = 0
    private(set) var recursiveSearchGeneration: UInt64 = 0
    /// Changes to the user's search, not a refresh of the same query.
    private(set) var searchIntentGeneration: UInt64 = 0

    private var loadTask: Task<Void, Never>?
    /// Reloads the listing when another program changes the current folder
    /// (ADR 0018); managed in PanelViewModel+ExternalChanges.
    var directoryWatcher: DirectoryWatcher?
    /// Set by the coordinator while its own file operation runs: staged
    /// files would otherwise trigger reloads that show temporary names.
    var autoReloadSuspended = false
    /// Deferred external-change reload state; managed in PanelViewModel+ExternalChanges.
    var externalChange = ExternalChangeState()
    /// Set by the coordinator while a deep comparison hashes this panel's
    /// listing: a reload in between would receive stale marks.
    var compareInFlight = false
    /// Rows the table currently shows; Page ↑/↓ move one row less.
    ///
    /// The table view reports it on every resize.
    var visibleRowCount = 16
    /// Incremented by every load; a result of an older load is discarded.
    private(set) var loadGeneration: UInt64 = 0
    /// Identifies the latest deferred navigation request of this panel.
    ///
    /// URL equality cannot tell an A → B → A round trip or a repeated URL apart.
    private(set) var navigationIntentGeneration: UInt64 = 0
    private var navigationTask: Task<Void, Never>?
    private var navigationInvalidationAction: (@MainActor () -> Void)?
    private struct PendingNavigationLoad {
        let url: URL
        let tabID: FilePanelTab.ID
        let completion: @MainActor (Result<Void, Error>) -> Void
        let onInvalidated: @MainActor () -> Void
    }
    private var pendingNavigationLoad: PendingNavigationLoad?
    private var pendingCursorURL: URL? { didSet { pendingFocusIsFallback = false } }
    private var pendingFocusIsFallback = false
    /// When true, the next directory load parks the cursor on the ".." row.
    private var pendingCursorOnParentEntry = false
    private var backHistories: [FilePanelTab.ID: [URL]] = [:]
    private var forwardHistories: [FilePanelTab.ID: [URL]] = [:]
    private let lister: DirectoryLister
    let remote: RemoteFileService
    /// `true` if the panel currently points to a remote location (SSH/SFTP).
    var isRemote: Bool { RemoteLocation.isRemote(currentURL) }
    /// `true` if the panel is currently browsing INSIDE an opened archive.
    var isInArchive: Bool { ArchiveLocation.isArchive(currentURL) }
    private let persistenceKey: String
    private let sortPersistenceKey: String
    private let subfolderPersistenceKey: String
    private let contentModePersistenceKey: String
    var showHidden: Bool
    private let persistence: PanelTabsPersistence

    /// Creates the panel for one side and restores its persisted tabs and settings.
    ///
    /// Does not load the directory; call `reload()` afterwards.
    /// - Parameters:
    ///   - side: Which panel this is; selects the panel's `UserDefaults` keys (tabs, legacy sort, search toggles).
    ///   - fallbackURL: Folder used when no persisted tab can be restored.
    ///   - showHidden: Whether hidden files are listed.
    ///   - lister: Lister for local folders; injectable for tests.
    ///   - remote: Transport for remote listings and renames; injectable without making a network connection.
    ///   - persistence: Tab persistence; injectable for tests.
    init(side: PanelSide, fallbackURL: URL, showHidden: Bool,
         lister: DirectoryLister = DirectoryLister(), remote: RemoteFileService = .shared,
         persistence: PanelTabsPersistence = PanelTabsPersistence()) {
        self.showHidden = showHidden
        self.lister = lister
        self.remote = remote
        self.persistence = persistence
        self.persistenceKey = "SudoCommander.PanelTabs.\(side.rawValue)"
        self.sortPersistenceKey = "SudoCommander.PanelSort.\(side.rawValue)"
        self.subfolderPersistenceKey = "SudoCommander.SearchIncludesSubfolders.\(side.rawValue)"
        self.contentModePersistenceKey = "SudoCommander.SearchInContent.\(side.rawValue)"

        var restoredTabs = persistence.restoreTabs(for: persistenceKey, fallbackURL: fallbackURL)
        let restoredActiveID = persistence.restoreActiveTabID(for: persistenceKey, tabs: restoredTabs)
        // One-time migration: copy the legacy panel-wide sort into every tab, then
        // remove the old key, so it cannot overwrite the per-tab sort at every launch.
        var migratedSort = false
        if let old = persistence.restoreSort(for: sortPersistenceKey) {
            for i in restoredTabs.indices {
                restoredTabs[i].sortKey = old.sortKey
                restoredTabs[i].sortAscending = old.sortAscending
            }
            persistence.defaults.removeObject(forKey: sortPersistenceKey)
            migratedSort = true
        }
        self.tabs = restoredTabs
        self.activeTabID = restoredActiveID
        self.currentURL = restoredTabs.first(where: { $0.id == restoredActiveID })?.url ?? fallbackURL
        let activeTab = restoredTabs.first(where: { $0.id == restoredActiveID })
        self.sortKey = activeTab?.sortKey ?? .name
        self.sortAscending = activeTab?.sortAscending ?? true
        // Subfolder toggle: without a stored key (new install, older version) the
        // default `true` stays.
        if persistence.defaults.object(forKey: subfolderPersistenceKey) != nil {
            self.searchIncludesSubfolders = persistence.defaults.bool(forKey: subfolderPersistenceKey)
        }
        self.searchInContent = persistence.defaults.bool(forKey: contentModePersistenceKey)
        refreshNavigationState()
        // Save migrated sorting per tab immediately.
        if migratedSort { persistTabs() }
        bindDisplayedFolder()
    }

    private func persistSearchIncludesSubfolders() {
        persistence.defaults.set(searchIncludesSubfolders, forKey: subfolderPersistenceKey)
    }

    var cursorItem: FileItem? {
        Self.cursorItem(in: items, cursorID: cursorID)
    }

    /// Logical and on-disk bytes of the explicit selection; `nil` when nothing is selected.
    ///
    /// Files count directly, folders via their computed size.
    var selectionSizeSummary: SelectionSizeSummary? {
        SelectionSizeSummary.make(items: items, selection: selection, folderSizes: folderSizes)
    }

    var selectedOrCursorItems: [FileItem] {
        Self.selectedOrCursorItems(in: items, selection: selection, cursorID: cursorID)
    }

    var isSearching: Bool {
        !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Archive and remote panels can only filter their current listing.
    var supportsContentAndSubfolderSearch: Bool { !isRemote && !isInArchive }

    var usesContentSearchMode: Bool { supportsContentAndSubfolderSearch && searchInContent }

    var isRecursiveSearchActive: Bool {
        supportsContentAndSubfolderSearch && searchIncludesSubfolders && isSearching
    }
    var totalObjectCount: Int {
        if isRecursiveSearchActive { return recursiveSearchItems.count }
        return directoryItems.filter { !$0.isParentEntry }.count
    }

    var visibleObjectCount: Int {
        items.filter { !$0.isParentEntry }.count
    }

    /// Sorts by `key`, or reverses the direction if the list is already sorted by it.
    ///
    /// The sorting is stored in the active tab and persisted.
    func setSort(_ key: PanelSortKey) {
        if sortKey == key {
            sortAscending.toggle()
        } else {
            sortKey = key
            sortAscending = true
        }
        // Remember the sorting in the ACTIVE tab — each tab keeps its own.
        if let i = tabs.firstIndex(where: { $0.id == activeTabID }) {
            tabs[i].sortKey = sortKey
            tabs[i].sortAscending = sortAscending
        }
        persistTabs()
        applyCurrentItems(preserveCursor: true)
    }

    /// Clears the compare markers and the selection they created.
    ///
    /// Called automatically on navigation / reload / tab switch, so stale markers are never shown on
    /// new directory contents. Does nothing when not comparing.
    func clearCompareState(reloadIfStale: Bool = true) {
        guard isComparing else { return }
        compareStatus = [:]
        compareStateGeneration &+= 1
        // Drop the selection the comparison made: ending the comparison returns
        // the panel to normal mode, without a hidden selection.
        selection = []
        // Re-apply so the markers disappear immediately.
        applyCurrentItems(preserveCursor: true)
        flushExternalReloadAfterCompare(if: reloadIfStale)
    }

    /// Applies the result of a directory comparison as markers and selects all differences.
    ///
    /// Called by `AppViewModel.compareDirectories()` and `compareDirectoriesDeep()`.
    ///
    /// Differences and unreadable pairs get markers; only differences are selected. If all items are
    /// identical, the panel is not in compare mode afterwards (`isComparing` is `false`),
    /// because there is nothing to end.
    ///
    /// As in Norton Commander, the differences become the selection, so F5/F6 can copy
    /// or move them to the other side right away. The selection is replaced, also when
    /// nothing differs.
    func setCompareStatus(_ status: [FileItem.ID: CompareStatus]) {
        let marked = status.filter { $0.value.needsMarker }
        // Stale-result hardening: markers only for entries the panel still
        // lists. A late-finishing compare from a directory the user has
        // left would otherwise flip the panel into compare mode and
        // replace the user's manual selection with phantom IDs.
        let currentIDs = Set(directoryItems.map(\.id))
        let applicable = marked.filter { currentIDs.contains($0.key) }
        if !marked.isEmpty && applicable.isEmpty { return }
        compareStatus = applicable
        compareStateGeneration &+= 1
        selection = Set(applicable.compactMap { $0.value.isDifference ? $0.key : nil })
        applyCurrentItems(preserveCursor: true)
    }

    /// Clears compare markers and reloads the current folder asynchronously, superseding any running load.
    func reload() {
        clearCompareState(reloadIfStale: false)
        resetExternalChangeState()
        resetContentSearch()   // file contents may have changed
        // Cancel the previous load, start a new one with its own generation —
        // prevents an older response from overwriting a newer one
        // (fast navigation, tab switch, didBecomeActive can overlap).
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            await self?.load()
        }
    }

    /// Reloads the folder and then places the cursor on `focusURL`, if that item still exists.
    ///
    /// For in-place operations such as a rename: the item lives on under its new name, and
    /// the cursor stays on it instead of jumping to the top of a long list.
    /// `applyCurrentItems` evaluates `pendingCursorURL` before the preserved cursor.
    func reload(focusURL: URL, asFallback: Bool = false) {
        reload()
        pendingCursorURL = focusURL.standardizedFileURL
        pendingFocusIsFallback = asFallback
    }

    /// Returns where the cursor should land after the given items are removed from this folder.
    ///
    /// Works on the CURRENT (not yet reloaded) item list, e.g. after a move out of this
    /// folder. Norton Commander behavior:
    /// - the first surviving item BELOW the last removed one, otherwise
    /// - the last surviving item ABOVE (when the removed one(s) were at the
    ///   end of the list), otherwise
    /// - nil (nothing navigable left → caller falls back to default).
    ///
    /// MUST be called BEFORE `reload()` runs (afterwards the old
    /// position is gone). The result can go directly to `reload(focusURL:)`.
    /// - Parameter removedIDs: IDs of the items that will disappear.
    /// - Returns: The URL of the item to focus, or `nil` if no surviving item remains.
    func focusTargetAfterRemoving(_ removedIDs: Set<FileItem.ID>) -> URL? {
        Self.focusTarget(in: items, afterRemoving: removedIDs)
    }

    /// Computes the cursor target after removing items from a list; pure core of `focusTargetAfterRemoving`.
    ///
    /// Testable without a full panel setup. `nonisolated`, because purely functional
    /// (no MainActor state). The ".." entry is never a target.
    /// - Parameters:
    ///   - items: The item list before the removal, in display order.
    ///   - removedIDs: IDs of the items that will disappear.
    /// - Returns: The first surviving item below the last removed one, otherwise the last surviving item
    ///   above it; `nil` if `removedIDs` is empty, matches no item, or no surviving item remains.
    nonisolated static func focusTarget(in items: [FileItem], afterRemoving removedIDs: Set<FileItem.ID>) -> URL? {
        guard !removedIDs.isEmpty else { return nil }
        guard let lastRemovedIndex = items.lastIndex(where: { removedIDs.contains($0.id) }) else {
            return nil
        }
        // First surviving (non-parent, non-removed) item BELOW it.
        if lastRemovedIndex + 1 < items.count {
            if let below = items[(lastRemovedIndex + 1)...].first(where: {
                !$0.isParentEntry && !removedIDs.contains($0.id)
            }) {
                return below.url
            }
        }
        // Otherwise: last surviving item ABOVE it.
        if lastRemovedIndex > 0 {
            if let above = items[..<lastRemovedIndex].last(where: {
                !$0.isParentEntry && !removedIDs.contains($0.id)
            }) {
                return above.url
            }
        }
        return nil
    }

    /// Shows or hides hidden files and reloads the folder.
    func updateHidden(_ showHidden: Bool) {
        self.showHidden = showHidden
        reload()
    }

    /// Asks the view to focus this panel's search field.
    func focusSearch() {
        searchFocusRequest = UUID()
    }

    /// Toggles whether the search includes subfolders.
    func toggleSubfolderSearch() {
        guard supportsContentAndSubfolderSearch else { return }
        setSearchIncludesSubfolders(!searchIncludesSubfolders)
    }

    /// Sets whether the search includes subfolders; the value is persisted and the search restarts on change.
    func setSearchIncludesSubfolders(_ enabled: Bool) {
        guard searchIncludesSubfolders != enabled else { return }
        searchIncludesSubfolders = enabled
    }

    /// Opens a new tab on the current folder with the current sorting and switches to it.
    func addTab() {
        // A new tab inherits the current sorting (less surprising).
        let tab = FilePanelTab(url: currentURL, sortKey: sortKey, sortAscending: sortAscending)
        tabs.append(tab)
        switchToTab(tab.id)
    }

    /// Closes a tab and discards its history; the last remaining tab cannot be closed.
    ///
    /// If the closed tab was active, the tab at the same position (or the new last tab) becomes active.
    func closeTab(_ id: FilePanelTab.ID) {
        guard tabs.count > 1 else { return }
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let wasActive = id == activeTabID
        tabs.remove(at: index)
        backHistories[id] = nil
        forwardHistories[id] = nil
        if wasActive {
            let nextIndex = min(index, tabs.count - 1)
            switchToTab(tabs[nextIndex].id)
        } else {
            persistTabs()
            refreshNavigationState()
        }
    }

    /// Moves tab `id` to the position of tab `targetID` (drag & drop reorder).
    ///
    /// The new order is persisted. The active
    /// tab and navigation histories are bound to the tab ID and therefore stay
    /// unchanged — only the display order changes.
    func moveTab(_ id: FilePanelTab.ID, before targetID: FilePanelTab.ID) {
        guard id != targetID,
              let from = tabs.firstIndex(where: { $0.id == id }) else { return }
        let moved = tabs.remove(at: from)
        guard let target = tabs.firstIndex(where: { $0.id == targetID }) else {
            // Target no longer present — put the tab back in its old place.
            tabs.insert(moved, at: min(from, tabs.count))
            return
        }
        tabs.insert(moved, at: target)
        persistTabs()
    }

    /// Moves the tab `id` to the end of the tab list.
    ///
    /// Necessary because the
    /// "insert before target" logic of `moveTab` can never reach the last position
    /// (there is no target behind the last tab). Used by the
    /// trailing drop zone of the tab bar.
    func moveTabToEnd(_ id: FilePanelTab.ID) {
        guard let from = tabs.firstIndex(where: { $0.id == id }),
              from != tabs.count - 1 else { return }
        let moved = tabs.remove(at: from)
        tabs.append(moved)
        persistTabs()
    }

    /// Activates a tab: adopts its folder and sorting, resets cursor, selection and search, and reloads.
    func switchToTab(_ id: FilePanelTab.ID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        invalidateDeferredNavigation()
        clearCompareState(reloadIfStale: false)
        stopRecursiveSearch()
        activeTabID = id
        currentURL = tab.url
        // Adopt the tab's sorting (before reload, so it loads sorted
        // correctly right away).
        sortKey = tab.sortKey
        sortAscending = tab.sortAscending
        selection.removeAll()
        cursorID = nil
        pendingCursorURL = nil
        // Stale-listing hardening — same rationale as setCurrentDirectory.
        directoryItems = []
        items = []
        searchQuery = ""
        refreshNavigationState()
        persistTabs()
        reload()
    }

    /// Lists the current folder (local, remote or archive) and applies the result.
    ///
    /// The result is discarded if a newer load started or the folder or hidden-file setting changed meanwhile.
    /// Errors are not thrown but shown via `errorMessage`; cancellation is silent. Starts the recursive search
    /// instead of the flat display when it is active.
    func load() async {
        // Cancel and bump the generation synchronously (see stopRecursiveSearch).
        // `clearItems: false` keeps the recursive hits: until the listing arrives,
        // an `applyCurrentItems` call in recursive mode (a sort change, say) still
        // shows them.
        stopRecursiveSearch(clearItems: false)
        loadGeneration &+= 1
        let generation = loadGeneration
        let snapshotURL = currentURL
        let snapshotShowHidden = showHidden
        isLoading = true
        errorMessage = nil
        // Before the listing: a file created while the folder is read raises
        // an event and a deferred reload.
        await armDirectoryWatcher(for: snapshotURL)
        do {
            let items: [FileItem]
            if ArchiveLocation.isArchive(snapshotURL) {
                // Virtual archive listing from the cached entry list; re-read
                // off-main only if the registry evicted it.
                items = try await Self.loadArchiveItems(for: snapshotURL, showHidden: snapshotShowHidden)
            } else if RemoteLocation.isRemote(snapshotURL) {
                guard let host = RemoteLocation.endpoint(for: snapshotURL) else {
                    throw RemoteOperationError(message: String(localized: "Invalid server address"))
                }
                // Remote listing via SSH (find). Runs off-main in the service.
                let path = RemoteLocation.remotePath(for: snapshotURL)
                items = try await remote.listDirectory(
                    host: host, path: path.isEmpty ? "/" : path, showHidden: snapshotShowHidden)
            } else {
                items = try await lister.list(url: snapshotURL, showHidden: snapshotShowHidden)
            }
            // Only apply if this load is still the most recent AND the
            // panel context (URL + hidden flag) has remained unchanged.
            // Otherwise the result belongs to a superseded call.
            guard generation == loadGeneration,
                  snapshotURL == currentURL,
                  snapshotShowHidden == showHidden else { return }
            listingFailed = false
            directoryItems = items
            listedGeneration = generation
            listingStaleAfterSearch = false
            folderSizes.removeAll()
            if isRecursiveSearchActive {
                startRecursiveSearch()
            } else {
                applyCurrentItems(preserveCursor: true)
                isLoading = false
            }
            pendingCursorURL = nil
            reportNavigationLoad(at: snapshotURL, result: .success(()))
        } catch is CancellationError {
            // Silent abort — the successor sets isLoading.
            return
        } catch {
            guard generation == loadGeneration,
                  snapshotURL == currentURL,
                  snapshotShowHidden == showHidden else { return }
            errorMessage = Self.listingErrorMessage(for: error, folder: snapshotURL)
            // Keep the way back: only the ".." entry, so Enter and Backspace
            // lead out of a folder that cannot be listed.
            listingFailed = true
            stopRecursiveSearch()
            directoryItems = Self.parentEntry(for: snapshotURL).map { [$0] } ?? []
            applyCurrentItems(preserveCursor: false)
            pendingCursorURL = nil
            isLoading = false
            reportNavigationLoad(at: snapshotURL, result: .failure(error))
        }
    }

    /// The message for a folder that could not be listed.
    ///
    /// Foundation's wording for a permission error speaks of a "file" that "couldn't be
    /// opened"; this message names the folder.
    static func listingErrorMessage(for error: Error, folder: URL) -> String {
        if let cocoa = error as? CocoaError, cocoa.code == .fileReadNoPermission {
            return String(localized: "No permission to read the folder “\(folder.lastPathComponent)”.")
        }
        return error.localizedDescription
    }

    /// One parent rule for the ".." row and Go Up, including failed virtual listings.
    static func parentURL(of folder: URL) -> URL? {
        if RemoteLocation.isRemote(folder) {
            let path = RemoteLocation.remotePath(for: folder)
            guard !path.isEmpty, path != "/", let host = RemoteLocation.endpoint(for: folder) else { return nil }
            return RemoteLocation.url(host: host, path: RemoteFileService.parentPath(path))
        }
        if ArchiveLocation.isArchive(folder), ArchiveLocation.internalPath(for: folder).isEmpty {
            return ArchiveLocation.fileURL(for: folder)?.deletingLastPathComponent()
        }
        guard !folder.path.isEmpty, folder.path != "/" else { return nil }
        return folder.deletingLastPathComponent()
    }

    static func parentEntry(for folder: URL) -> FileItem? {
        guard let upURL = parentURL(of: folder) else { return nil }
        return FileItem(id: "__parent__", url: upURL, name: "..", displayName: "..",
                        kind: .parent, size: nil, modificationDate: nil,
                        typeDescription: "", isHidden: false, isDirectoryLike: true)
    }

    func setCursor(_ id: FileItem.ID) {
        cursorID = id
    }

    /// Replaces the selection, keeping only visible items and never the ".." entry.
    func setSelection(_ ids: Set<FileItem.ID>) {
        let selectable = Set(items.lazy.filter { !$0.isParentEntry }.map(\.id))
        selection = ids.intersection(selectable)
    }

    /// Selects all visible items except the ".." entry.
    func selectAllVisible() {
        selection = Set(items.filter { !$0.isParentEntry }.map(\.id))
    }

    func clearSelection() {
        selection.removeAll()
    }

    /// Selects all visible items, or clears the selection if all of them are already selected.
    func toggleSelectAllVisible() {
        let selectableIDs = Set(items.filter { !$0.isParentEntry }.map(\.id))
        if !selectableIDs.isEmpty, selection == selectableIDs {
            clearSelection()
        } else {
            selectAllVisible()
        }
    }

    func clearSearch() {
        searchQuery = ""
    }

    /// Moves by an item count, adjusting vertical grid arrows for partial group rows.
    func moveCursor(delta: Int, byGridRow: Bool = false) {
        guard !items.isEmpty else { return }
        let currentIndex = cursorID.flatMap { id in items.firstIndex(where: { $0.id == id }) } ?? 0
        let target = byGridRow ? CursorMovePlanner.groupedRowTarget(from: currentIndex, step: delta, sections: gridSections) : nil
        let nextIndex = target ?? max(0, min(items.count - 1, currentIndex + delta))
        cursorID = items[nextIndex].id
    }

    /// Puts the cursor on the ".." entry when the search field gets focus.
    ///
    /// The first ↓ then selects the first hit instead of an old cursor row. At the root,
    /// without "..", the cursor stays where it is.
    ///
    /// The method also sets `pendingCursorOnParentEntry`. Focusing the search field
    /// activates the panel, and the resulting list rebuild would restore the cursor read
    /// before this call. The pending flag makes the rebuild keep "..".
    func moveCursorToParentEntry() {
        guard let parent = items.first(where: { $0.isParentEntry }) else { return }
        cursorID = parent.id
        pendingCursorOnParentEntry = true
    }

    /// Clears a not-yet-consumed pending ".." cursor request when the search field loses focus.
    ///
    /// Prevents the flag from leaking into a later, independent reload.
    func cancelPendingParentCursor() {
        pendingCursorOnParentEntry = false
    }

    /// Moves the cursor to the first real item if it is on ".." or on an item that is no longer listed.
    ///
    /// Used for arrow-down out of the search field: ".." marks the search start, and a filtered-out
    /// cursor entry would be invisible. A cursor visible elsewhere stays unchanged.
    func ensureCursorOnVisibleItem() {
        if let cursorID,
           let current = items.first(where: { $0.id == cursorID }),
           !current.isParentEntry {
            return
        }
        cursorID = items.first(where: { !$0.isParentEntry })?.id ?? items.first?.id
    }

    /// Toggles the mark of the item under the cursor (not "..") and moves the cursor down one row.
    func toggleSelectionAtCursor() {
        guard let cursorID, let item = items.first(where: { $0.id == cursorID }), !item.isParentEntry else { return }
        if selection.contains(cursorID) {
            selection.remove(cursorID)
        } else {
            selection.insert(cursorID)
        }
        // Marking advances the cursor (Commander convention), for folders too;
        // their size computation continues meanwhile.
        moveCursor(delta: 1)
    }

    /// Starts an asynchronous size computation for a marked local folder or package.
    private func requestFolderSize(for item: FileItem) {
        let id = item.id
        guard folderSizes[id] == nil,
              item.needsComputedSize, !item.isParentEntry, !item.isRemote,
              !item.isArchiveEntry else { return }
        folderSizes[id] = .computing
        folderSizeRequestCounter &+= 1
        let request = folderSizeRequestCounter
        folderSizeRequests[id] = request
        let url = item.url
        let calculate = folderSizeCalculator
        folderSizeQueue.async {
            let sizes = calculate(url)
            Task { @MainActor [weak self] in
                guard let self, self.folderSizeRequests[id] == request else { return }
                // Cleared even for a result a reload discarded: a stale entry
                // would keep the re-sort below from ever running.
                self.folderSizeRequests[id] = nil
                guard case .computing = self.folderSizes[id] else { return }
                self.folderSizes[id] = .computed(logical: sizes.logical, allocated: sizes.allocated)
                // Sorted by size: re-sort once the last pending size is in.
                if self.sortKey == .size, self.folderSizeRequests.isEmpty { self.items = self.sortItems(self.items) }
            }
        }
    }

    /// Opens the item under the cursor according to its kind.
    ///
    /// Folders, ".." and local links to folders are navigated into, local archives are browsed as
    /// virtual folders, remote files go through `onOpenRemoteFile`, executable `.sh` files run in
    /// Terminal, and other files open in their default app. Files inside archives only produce a hint
    /// in `errorMessage`.
    ///
    /// - Parameter openExternally: Opens an ordinary file or package with the system's
    ///   default app. Tests can record the requested URL without launching another process.
    func enter(openExternally: (URL) -> Void = { _ = NSWorkspace.shared.open($0) }) {
        guard let item = cursorItem else { return }
        // A symbolic link to a folder opens that folder, as in Finder. Handed to
        // macOS like a file, it would open in Finder and take the focus away. The
        // resolved path is listed, not the link's: `contentsOfDirectory` refuses a
        // URL whose last component is a link.
        if item.kind == .symbolicLink, item.url.isFileURL {
            let resolved = item.url.resolvingSymlinksInPath()
            let values = try? resolved.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            if values?.isDirectory == true, values?.isPackage != true {
                navigate(to: resolved)
                return
            }
        }
        if item.isParentEntry || item.isDirectoryLike {
            navigate(to: item.url)
        } else if item.isArchiveEntry {
            // A file inside an archive is not opened in place; the hint suggests F5
            // (no viewer inside archives).
            errorMessage = String(localized: "File inside archive: copy it to the other panel first to open it (F5).")
        } else if item.isRemote {
            if let onOpenRemoteFile {
                // Same route as F3: download to a temp copy, then open in
                // the matching viewer/editor.
                onOpenRemoteFile(item)
            } else {
                errorMessage = String(localized: "Opening remote files directly is coming later. Download with F5 to edit.")
            }
        } else if ArchiveService.isSupported(item.url) {
            // Local archive → enter it like a folder (virtual FS).
            enterArchive(item.url)
        } else if ShellScriptLauncher.isExecutableShellScript(item.url) {
            // Executable .sh file → start in Terminal.app in its own directory.
            do {
                try ShellScriptLauncher.runInTerminal(item.url) { [weak self] message in
                    self?.errorMessage = message
                }
            } catch {
                errorMessage = String(localized: "Script could not be launched in Terminal: \(error.localizedDescription)")
            }
        } else {
            prepareFindForExternalOpen()
            openExternally(item.url)
        }
    }

    /// Opens a local archive as a virtual directory and navigates into it.
    ///
    /// Reads the entry list off the main thread, "mounts" it under an archive:// URL and then
    /// navigates — to the archive root, or to `insidePath` (a folder inside the archive, as the
    /// path editor receives it; a file's path leads to its folder). Read errors and a folder that
    /// is not in the archive are shown via `errorMessage`; the panel then stays where it is.
    ///
    /// - Parameters:
    ///   - fileURL: The local archive file.
    ///   - insidePath: The folder inside the archive to show, "" for the root.
    func enterArchive(_ fileURL: URL, insidePath: String = "") {
        // Listing (blocking process) OFF-MAIN, so a large/broken
        // archive doesn't freeze the UI; mount + navigate then back on the MainActor.
        resolveNavigation {
            let listing = Task.detached(priority: .userInitiated) {
                try ArchiveService.listEntries(archive: fileURL)
            }
            return try await withTaskCancellationHandler {
                try await listing.value
            } onCancel: {
                listing.cancel()
            }
        } destination: { entries in
            let root = ArchiveLocation.mount(fileURL: fileURL, entries: entries)
            guard !insidePath.isEmpty else { return root }
            guard let folder = Self.archiveFolder(insidePath, in: entries) else {
                throw ArchiveError(message: String(localized: "“\(insidePath)” was not found in \(fileURL.lastPathComponent)."))
            }
            return folder.isEmpty ? root : root.appendingPathComponent(folder, isDirectory: true)
        } onError: { [weak self] error in
            self?.errorMessage = (error as? ArchiveError)?.message ?? error.localizedDescription
        }
    }

    /// Resolves a folder path typed for an archive against the archive's entries.
    ///
    /// - Parameters:
    ///   - insidePath: The path inside the archive, with or without surrounding slashes.
    ///   - entries: The archive's entry list (folders end with "/").
    /// - Returns: The folder's internal path ("" for the root). That is `insidePath` itself when it
    ///   names a folder, explicit or inferred from deeper entries, or its folder when it names a
    ///   file. `nil` when nothing in the archive matches.
    static func archiveFolder(_ insidePath: String, in entries: [ArchiveEntry]) -> String? {
        let folder = insidePath.split(separator: "/", omittingEmptySubsequences: true).joined(separator: "/")
        guard !folder.isEmpty else { return "" }
        let prefix = folder + "/"
        if entries.contains(where: { $0.path.hasPrefix(prefix) }) { return folder }
        if entries.contains(where: { $0.path == folder }) {
            return folder.split(separator: "/").dropLast().joined(separator: "/")
        }
        return nil
    }

    /// Returns the items of one archive level, re-reading the archive if its entry list was evicted.
    ///
    /// An evicted entry list is re-read from the
    /// archive file and re-registered under the same id, so open views and
    /// history entries keep working after 32+ other archives were opened.
    /// - Parameters:
    ///   - url: An archive:// URL.
    ///   - showHidden: Whether dot-prefixed entries are included at this level.
    /// - Returns: The level's items; empty if the URL cannot be resolved.
    /// - Throws: ``ArchiveError`` if the archive has to be re-read and is not local, has an unsupported format,
    ///   or cannot be listed; `CancellationError` if the task is cancelled during the re-read.
    static func loadArchiveItems(for url: URL, showHidden: Bool = true) async throws -> [FileItem] {
        if ArchiveLocation.entries(for: url) == nil, let fileURL = ArchiveLocation.fileURL(for: url) {
            let listing = Task.detached(priority: .userInitiated) {
                try ArchiveService.listEntries(archive: fileURL)
            }
            let entries = try await withTaskCancellationHandler {
                try await listing.value
            } onCancel: {
                listing.cancel()
            }
            try Task.checkCancellation()
            _ = ArchiveLocation.mount(fileURL: fileURL, entries: entries)
        }
        return archiveItems(for: url, showHidden: showHidden)
    }

    /// Builds the items of one archive level from the cached entry list.
    ///
    /// Produces the ".." entry, the immediate subfolders (also inferred from deeper
    /// paths) and the files of the current level. Size and date come from the
    /// `tar -tv` listing, the Finder kind from the name.
    /// - Parameters:
    ///   - url: An archive:// URL.
    ///   - showHidden: Whether dot-prefixed entries, including inferred directories, are included.
    /// - Returns: The level's items; empty if no entry list is cached for the archive.
    static func archiveItems(for url: URL, showHidden: Bool = true) -> [FileItem] {
        guard let entries = ArchiveLocation.entries(for: url) else { return [] }
        // `internalPath(for:)` reads `URL.path`, which drops the trailing slash.
        // Without a "/" boundary every remainder would start with "/" and land in
        // an empty folder name, so a non-empty prefix gets its slash back.
        var prefix = ArchiveLocation.internalPath(for: url)   // "" (root) or "sub/dir"
        if !prefix.isEmpty, !prefix.hasSuffix("/") { prefix += "/" }
        var dirNames = Set<String>()
        // Explicit "name/" entries of this level — they carry the folder's date;
        // folders that exist only as path prefixes of deeper entries have none.
        var dirEntries: [String: ArchiveEntry] = [:]
        // Keyed by entry name so archives with duplicate paths keep the last
        // entry (matching `tar` extraction) and never produce duplicate FileItem IDs.
        var fileEntries: [String: ArchiveEntry] = [:]
        for entry in entries {
            let p = entry.path
            guard p.hasPrefix(prefix), p != prefix else { continue }
            let remainder = String(p.dropFirst(prefix.count))
            guard !remainder.isEmpty, showHidden || !remainder.hasPrefix(".") else { continue }
            if let slash = remainder.firstIndex(of: "/") {
                let dir = String(remainder[..<slash])
                guard !dir.isEmpty else { continue }
                dirNames.insert(dir)
                if remainder.index(after: slash) == remainder.endIndex { dirEntries[dir] = entry }
            } else {
                fileEntries[remainder] = entry
            }
        }
        var items: [FileItem] = []
        // ".." entry: one level up, at the root the real parent folder.
        if let parent = parentEntry(for: url) { items.append(parent) }
        for dir in dirNames.sorted() {
            let childURL = url.appendingPathComponent(dir, isDirectory: true)
            let entry = dirEntries[dir]
            items.append(FileItem(id: childURL.absoluteString, url: childURL, name: dir,
                                  displayName: dir, kind: .directory, size: nil,
                                  modificationDate: entry?.modificationDate,
                                  typeDescription: FileItem.standardTypeDescription(forName: dir, isDirectoryLike: true),
                                  isHidden: dir.hasPrefix("."), isDirectoryLike: true,
                                  modificationDateIsDayOnly: entry?.modificationDateIsDayOnly ?? false))
        }
        // Extensionless files are classified by their full name (README, Makefile), one
        // LaunchServices probe per distinct name on this (main) thread. A level with
        // thousands of them — content-addressed stores, hash-named caches — would stall
        // the UI, so beyond this budget they get the generic kind for their execute bit.
        let extensionlessCount = fileEntries.filter {
            !$0.value.isSymbolicLink && ($0.key as NSString).pathExtension.isEmpty
        }.count
        let fullNameLookup = extensionlessCount <= Self.fullNameKindBudget
        for (name, entry) in fileEntries.sorted(by: { $0.key.localizedStandardCompare($1.key) == .orderedAscending }) {
            items.append(archiveFileItem(name: name, entry: entry, in: url, fullNameLookup: fullNameLookup))
        }
        return items
    }

    /// Upper bound of extensionless files per archive level that are classified by their full name.
    static let fullNameKindBudget = 256

    /// Builds the row of one file (or symbolic link) inside an archive level.
    ///
    /// Size, date and the execute bit come from the `tar -tv` listing; the kind is the
    /// Finder kind of a local file with that name ("CSV Document", "Alias" for links).
    private static func archiveFileItem(name: String, entry: ArchiveEntry, in url: URL, fullNameLookup: Bool) -> FileItem {
        let childURL = url.appendingPathComponent(name, isDirectory: false)
        let typeDescription = entry.isSymbolicLink
            ? String(localized: "Alias")
            : FileItem.standardTypeDescription(forName: name, isDirectoryLike: false, isExecutable: entry.isExecutable,
                                               fullNameLookup: fullNameLookup)
        return FileItem(id: childURL.absoluteString, url: childURL, name: name, displayName: name,
                        kind: entry.isSymbolicLink ? .symbolicLink : .regularFile,
                        size: entry.isSymbolicLink ? nil : entry.size,
                        modificationDate: entry.modificationDate,
                        typeDescription: typeDescription,
                        isHidden: name.hasPrefix("."), isDirectoryLike: false,
                        modificationDateIsDayOnly: entry.modificationDateIsDayOnly)
    }

    /// Navigates to the parent folder; at an archive's root this leaves the archive, at `/` it does nothing.
    func goUp() {
        invalidateDeferredNavigation()
        if let target = Self.parentURL(of: currentURL) { navigate(to: target) }
    }

    /// Navigates to the previous folder in the active tab's history.
    func goBack() {
        invalidateDeferredNavigation()
        guard var backStack = backHistories[activeTabID], let previousURL = backStack.popLast() else { return }
        backHistories[activeTabID] = backStack
        let preferredCursorURL = preferredCursorURLWhenNavigating(to: previousURL)
        forwardHistories[activeTabID, default: []].append(currentURL)
        setCurrentDirectory(previousURL, preferredCursorURL: preferredCursorURL)
    }

    /// Navigates to the next folder in the active tab's forward history.
    func goForward() {
        invalidateDeferredNavigation()
        guard var forwardStack = forwardHistories[activeTabID], let nextURL = forwardStack.popLast() else { return }
        forwardHistories[activeTabID] = forwardStack
        let preferredCursorURL = preferredCursorURLWhenNavigating(to: nextURL)
        backHistories[activeTabID, default: []].append(currentURL)
        setCurrentDirectory(nextURL, preferredCursorURL: preferredCursorURL)
    }

    /// Navigates the active tab to `url`, recording the current folder in the back history.
    ///
    /// Clears the forward history. Going up to an ancestor places the cursor on the folder you came from;
    /// going into a child or sideways places it on "..". Inside an archive the cursor always lands on "..";
    /// leaving an archive places it on the archive file. Does nothing if `url` is the current folder.
    func navigate(to url: URL) {
        invalidateDeferredNavigation()
        // Archive involved (destination or current location): no ancestor rule.
        // The cursor parks on "..", or on the archive file when leaving the
        // archive. This covers entering, navigating deeper and leaving.
        if ArchiveLocation.isArchive(url) || ArchiveLocation.isArchive(currentURL) {
            guard url.absoluteString != currentURL.absoluteString else { return }
            backHistories[activeTabID, default: []].append(currentURL)
            forwardHistories[activeTabID] = []
            if !ArchiveLocation.isArchive(url), let zip = ArchiveLocation.fileURL(for: currentURL) {
                // Leaving the archive: the cursor returns to the archive file.
                setCurrentDirectory(url, preferredCursorURL: zip)
            } else {
                setCurrentDirectory(url, cursorOnParentEntry: true)
            }
            return
        }
        // Remote involved (destination or current location): the same cursor rule
        // as for local folders (see `ascendingChildCursorURL`); the equality check
        // compares absolute URL strings.
        if RemoteLocation.isRemote(url) || RemoteLocation.isRemote(currentURL) {
            guard url.absoluteString != currentURL.absoluteString else { return }
            let originCursorURL = preferredCursorURLWhenNavigating(to: url)
            backHistories[activeTabID, default: []].append(currentURL)
            forwardHistories[activeTabID] = []
            if let originCursorURL {
                setCurrentDirectory(url, preferredCursorURL: originCursorURL)
            } else {
                setCurrentDirectory(url, cursorOnParentEntry: true)
            }
            return
        }
        guard url.standardizedFileURL.path != currentURL.standardizedFileURL.path else { return }
        // Going up to an ancestor highlights the sub-folder we came from;
        // going into a child (or sideways) parks the cursor on the ".." row.
        let originCursorURL = preferredCursorURLWhenNavigating(to: url)
        backHistories[activeTabID, default: []].append(currentURL)
        forwardHistories[activeTabID] = []
        if let originCursorURL {
            setCurrentDirectory(url, preferredCursorURL: originCursorURL)
        } else {
            setCurrentDirectory(url, cursorOnParentEntry: true)
        }
    }

    /// Navigates to the folder containing `item` and places the cursor on it (e.g. from a search hit).
    func revealInParent(_ item: FileItem) {
        invalidateDeferredNavigation()
        guard !item.isParentEntry else { return }
        let destinationURL = item.url.deletingLastPathComponent()
        if destinationURL.standardizedFileURL.path != currentURL.standardizedFileURL.path {
            backHistories[activeTabID, default: []].append(currentURL)
            forwardHistories[activeTabID] = []
        }
        setCurrentDirectory(destinationURL, preferredCursorURL: item.url)
    }

    /// Shows a local URL from the Finder service or the path editor.
    ///
    /// A **directory** is opened (navigated into), a **file** is shown in its parent folder with the cursor
    /// on the file. No-op if the URL no longer exists.
    func focus(on url: URL) {
        invalidateDeferredNavigation()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return }
        let std = url.standardizedFileURL
        if isDir.boolValue {
            navigate(to: std)
        } else {
            let parent = std.deletingLastPathComponent()
            if parent.path != currentURL.standardizedFileURL.path {
                backHistories[activeTabID, default: []].append(currentURL)
                forwardHistories[activeTabID] = []
            }
            setCurrentDirectory(parent, preferredCursorURL: std)
        }
    }

    private func preferredCursorURLWhenNavigating(to destinationURL: URL) -> URL? {
        Self.ascendingChildCursorURL(from: currentURL, to: destinationURL)
    }

    /// Returns the child folder of `destination` that leads toward `source` when navigating up.
    ///
    /// When navigating up (the target is an ancestor of the source), the cursor lands on this
    /// folder instead of on "..".
    ///
    /// The rule works for `file://` and `sftp://` URLs alike: the `standardizedFileURL` + `.path`
    /// round trip is idempotent for sftp:// too. Only the paths are compared, not scheme or host.
    /// After a switch between hosts a folder with the same path may be preselected, which is
    /// harmless. `nonisolated`: a pure function, callable directly from tests.
    /// - Parameters:
    ///   - source: The folder being left.
    ///   - destination: The folder being navigated to.
    /// - Returns: The immediate child of `destination` on the path to `source`; `nil` when navigating in or
    ///   sideways, or when both are the same folder (cursor on "..").
    nonisolated static func ascendingChildCursorURL(from source: URL, to destination: URL) -> URL? {
        let sourcePath = source.standardizedFileURL.path
        let destinationPath = destination.standardizedFileURL.path

        guard sourcePath != destinationPath else { return nil }

        let prefix = destinationPath == "/" ? "/" : destinationPath + "/"
        guard sourcePath.hasPrefix(prefix) else { return nil }

        let relativePath = destinationPath == "/"
            ? String(sourcePath.dropFirst())
            : String(sourcePath.dropFirst(prefix.count))
        guard let firstComponent = relativePath.split(separator: "/").first else { return nil }

        return destination.standardizedFileURL
            .appendingPathComponent(String(firstComponent), isDirectory: true)
            .standardizedFileURL
    }

    private func setCurrentDirectory(_ url: URL, preferredCursorURL: URL? = nil, cursorOnParentEntry: Bool = false) {
        invalidateDeferredNavigation()
        // A folder change invalidates the compare marks and the recursive search;
        // applied to the new content, they would be wrong.
        clearCompareState(reloadIfStale: false)
        stopRecursiveSearch()
        currentURL = url
        updateActiveTabURL(url)
        selection.removeAll()
        cursorID = nil
        // Stale-listing hardening: the old directory's rows must never stay
        // visible — or actionable via cursorItem's items.first fallback —
        // under the new path while the async load runs (F8 during a slow
        // remote load would otherwise target the previous folder's items).
        directoryItems = []
        items = []
        // Reset the search before arming the pending-cursor flags: its didSet runs
        // applyCurrentItems synchronously, which would clear
        // `pendingCursorOnParentEntry` on the emptied listing.
        searchQuery = ""
        pendingCursorURL = preferredCursorURL?.standardizedFileURL
        pendingCursorOnParentEntry = cursorOnParentEntry
        refreshNavigationState()
        reload()
    }
    private func refreshNavigationState() {
        canGoBack = !(backHistories[activeTabID] ?? []).isEmpty
        canGoForward = !(forwardHistories[activeTabID] ?? []).isEmpty
    }

    /// Resolves a slow navigation target asynchronously and navigates only if the request is still current.
    ///
    /// The destination closure runs only for the winning request: archive registration has
    /// side effects and must never run for an obsolete listing. A request is obsolete once another navigation
    /// starts, the active tab or folder changes, or the task is cancelled; errors are then dropped as well.
    /// - Parameters:
    ///   - resolve: Performs the slow work (e.g. listing an archive).
    ///   - destination: Turns the resolved value into the target URL; its errors go to `onError`.
    ///   - onNavigate: Called with the target URL after navigating.
    ///   - onError: Called when `resolve` or `destination` fails (not for cancellation or obsolete requests).
    ///   - onInvalidated: Called if the request is superseded via `invalidateDeferredNavigation()`.
    /// - Returns: The task performing the resolution.
    @discardableResult
    func resolveNavigation<Value>(
        using resolve: @escaping @MainActor () async throws -> Value,
        destination: @escaping @MainActor (Value) throws -> URL,
        onNavigate: @escaping @MainActor (URL) -> Void = { _ in },
        onError: @escaping @MainActor (Error) -> Void,
        onInvalidated: @escaping @MainActor () -> Void = {}
    ) -> Task<Void, Never> {
        invalidateDeferredNavigation()
        let generation = navigationIntentGeneration
        let tabID = activeTabID
        let originURL = currentURL
        navigationInvalidationAction = onInvalidated
        let task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let value = try await resolve()
                guard let self, self.navigationIntentGeneration == generation,
                      self.activeTabID == tabID, self.currentURL == originURL,
                      !Task.isCancelled else { return }
                let url = try destination(value)
                self.navigationTask = nil
                self.navigationInvalidationAction = nil
                let wasCurrentURL = self.currentURL == url
                self.navigate(to: url)
                if wasCurrentURL { self.reload() }
                onNavigate(url)
            } catch {
                guard let self, self.navigationIntentGeneration == generation,
                      self.activeTabID == tabID, self.currentURL == originURL,
                      !Task.isCancelled, !(error is CancellationError) else { return }
                self.navigationTask = nil
                self.navigationInvalidationAction = nil
                onError(error)
            }
        }
        navigationTask = task
        return task
    }

    /// Cancels any pending deferred navigation and pending navigation-load observer and notifies their invalidation callbacks.
    func invalidateDeferredNavigation() {
        navigationIntentGeneration &+= 1
        navigationTask?.cancel()
        navigationTask = nil
        let invalidated = navigationInvalidationAction
        navigationInvalidationAction = nil
        let abandonedLoad = pendingNavigationLoad?.onInvalidated
        pendingNavigationLoad = nil
        invalidated?()
        abandonedLoad?()
    }

    /// Registers a one-shot callback for the result of the next load of `url` in the active tab.
    ///
    /// Replaces any previous observer.
    /// - Parameters:
    ///   - url: The folder whose load is awaited.
    ///   - completion: Called with success or the load error once that folder has been listed.
    ///   - onInvalidated: Called instead if the observer is dropped by `invalidateDeferredNavigation()`.
    func observeNavigationLoad(
        at url: URL,
        completion: @escaping @MainActor (Result<Void, Error>) -> Void,
        onInvalidated: @escaping @MainActor () -> Void = {}
    ) {
        pendingNavigationLoad = PendingNavigationLoad(
            url: url, tabID: activeTabID, completion: completion, onInvalidated: onInvalidated)
    }

    private func reportNavigationLoad(at url: URL, result: Result<Void, Error>) {
        guard let pendingNavigationLoad,
              pendingNavigationLoad.tabID == activeTabID,
              pendingNavigationLoad.url == url else { return }
        self.pendingNavigationLoad = nil
        pendingNavigationLoad.completion(result)
    }
    /// Rebuilds `items` from the flat listing or the recursive hits.
    ///
    /// Applies the query, the content filter and the sort, prunes the selection to the
    /// visible rows and places the cursor. Cursor priority: a pending ".." request, then
    /// `pendingCursorURL`, then the previous cursor, else the first real item. Finally it
    /// requests the sizes of marked folders.
    ///
    /// - Parameter preserveCursor: Whether the previous cursor stays when it is still visible.
    func applyCurrentItems(preserveCursor: Bool) {
        let previousCursor = cursorID
        let query = effectiveSearchQuery

        let baseSource: [FileItem]
        if listingFailed {
            baseSource = directoryItems
        } else if isRecursiveSearchActive {
            // Recursive mode: the stream pre-filtered the hits by the first name
            // phrase and the extensions. The full query (`>5MB`, dates, `kind:`, …)
            // applies here, client-side.
            let parsedFilter = SearchQueryParser.parse(query)
            if parsedFilter.hasAnyCriterion {
                baseSource = NaturalLanguageSearch.apply(parsedFilter, to: recursiveSearchItems)
            } else {
                baseSource = recursiveSearchItems
            }
        } else if query.isEmpty {
            baseSource = directoryItems
        } else {
            // Flat mode: filter the listing with the parsed query (syntax: `SearchQueryParser`).
            let parsedFilter = SearchQueryParser.parse(query)
            if parsedFilter.hasAnyCriterion {
                baseSource = NaturalLanguageSearch.apply(parsedFilter, to: directoryItems)
            } else {
                baseSource = directoryItems
            }
        }

        // Compare marks need no filter: a difference carries a colored dot left of
        // the icon, and identical items stay listed without one.
        items = sortItems(contentSearchFilter(baseSource, query: query))

        let visibleIDs = Set(items.map(\.id))
        selection = selection.intersection(visibleIDs)

        let wantsParentEntry = pendingCursorOnParentEntry
        pendingCursorOnParentEntry = false

        if wantsParentEntry, let parentItem = items.first(where: { $0.isParentEntry }) {
            cursorID = parentItem.id
            pendingCursorURL = nil
        } else if let pendingCursorURL,
           !pendingFocusIsFallback || (hasCurrentListing && previousCursor.map(visibleIDs.contains) != true),
           let preferredItem = items.first(where: {
               RemoteLocation.isRemote(pendingCursorURL) ? RemoteLocation.sameDirectory($0.url, pendingCursorURL)
                   : $0.url.standardizedFileURL.path == pendingCursorURL.path
           }) {
            cursorID = preferredItem.id
            self.pendingCursorURL = nil
        } else if preserveCursor, let previousCursor, visibleIDs.contains(previousCursor) {
            cursorID = previousCursor
        } else {
            cursorID = items.first(where: { !$0.isParentEntry })?.id ?? items.first?.id
        }

        // Request sizes for folders still marked after a (re)load, in one pass over
        // the listing (see `selection`).
        guard !selection.isEmpty else { return }
        for item in items where selection.contains(item.id) {
            requestFolderSize(for: item)
        }
    }

    private func sortItems(_ source: [FileItem]) -> [FileItem] {
        // Full sort semantics live in the pure, tested CommanderSortComparator.
        CommanderSortComparator.sorted(
            source, key: sortKey, ascending: sortAscending,
            groupingActive: groupingActive,
            foldersFirst: !isRecursiveSearchActive, folderSizes: sortKey == .size ? folderSizes : [:])
    }

    private func updateActiveTabURL(_ url: URL) {
        // archive:// locations are stored like any other folder, so the tab
        // title and tab switching follow the panel into the archive. They are
        // session-only (registry-backed): PanelTabsPersistence writes the
        // archive file's folder instead, so a restart never restores a dead,
        // empty archive panel.
        guard let index = tabs.firstIndex(where: { $0.id == activeTabID }) else { return }
        tabs[index].url = url
        persistTabs()
    }

    // The persistence round trip lives in the injectable, tested
    // `PanelTabsPersistence`; this wrapper keeps the call sites short.
    private func persistTabs() {
        persistence.persistTabs(
            activeTabID: activeTabID, tabs: tabs, key: persistenceKey)
    }
}

// MARK: - Binding the title-bar folder

extension PanelViewModel {
    /// Keeps `displayedFolderURL` in sync with folder, listing, cursor and marks.
    ///
    /// `@Published` emits before the property changes, so the pipeline works on
    /// the emitted values instead of reading `self`.
    private func bindDisplayedFolder() {
        targetObservation = Publishers.CombineLatest4($currentURL, $items, $cursorID, $selection)
            .sink { [weak self] url, items, cursorID, selection in
                guard let self else { return }
                let targets = Self.selectedOrCursorItems(in: items, selection: selection, cursorID: cursorID)
                let folder = Self.displayedFolder(currentURL: url, targets: targets)
                let useDelete = RemoteLocation.isRemote(url) || targets.contains(where: \.volumeMayLackTrash)
                if self.usesDeleteLabel != useDelete { self.usesDeleteLabel = useDelete }
                if self.displayedFolderURL != folder { self.displayedFolderURL = folder }
            }
    }
}

// MARK: - Recursive search

extension PanelViewModel {
    /// Stops an in-flight recursive search and makes its task obsolete.
    ///
    /// Bumps `recursiveSearchGeneration` synchronously, so the stream loop bails out at
    /// its next guard. Otherwise it could still write into `recursiveSearchItems` or
    /// `isSearchingRecursively` after `cancel()`, before its next `for try await` step
    /// ends it. Resets the state to "not searching"; with `clearItems` it also empties
    /// `recursiveSearchItems`.
    private func stopRecursiveSearch(clearItems: Bool = true) {
        recursiveSearchGeneration &+= 1
        recursiveSearchTask?.cancel()
        recursiveSearchTask = nil
        liveProgress = nil
        searchProgress = nil
        if clearItems {
            recursiveSearchItems = []
        }
        isSearchingRecursively = false
        recursiveSearchStopped = false
    }

    /// Stops a running recursive search and keeps the matches listed so far (Escape).
    ///
    /// Matches the stream delivered since the last flush (up to 2 s, see `SearchResultBatch`)
    /// are dropped: the list keeps exactly what was visible.
    /// - Returns: `true` if a recursive search was running.
    @discardableResult
    func stopRunningSearch() -> Bool {
        guard isSearchingRecursively else { return false }
        searchIntentGeneration &+= 1
        let stopped = liveProgress?.snapshot()
        stopRecursiveSearch(clearItems: false)
        searchProgress = stopped
        recursiveSearchItems = recursiveSearchItems.sortedForCommander()
        applyCurrentItems(preserveCursor: true)
        isLoading = false
        recursiveSearchStopped = true
        return true
    }

    /// Restarts or ends the search after the query, the subfolder toggle or the content mode changed.
    private func handleSearchChanged() {
        searchIntentGeneration &+= 1
        selection.removeAll()
        if isRecursiveSearchActive {
            startRecursiveSearch()
        } else {
            stopRecursiveSearch()
            isLoading = false
            // While typing, the cursor goes to the first hit. When the search is
            // cleared, it stays on the hit the user picked, if that hit is in
            // this folder.
            applyCurrentItems(preserveCursor: effectiveSearchQuery.isEmpty)
            if listingStaleAfterSearch {
                listingStaleAfterSearch = false
                reloadAfterExternalChange()
            }
        }
    }

    private func finishRecursiveSearch(_ progress: SearchProgress) {
        searchProgress = progress.snapshot()
        liveProgress = nil
        isSearchingRecursively = false
        isLoading = false
    }

    func startRecursiveSearch(engine: SearchEngine? = nil) {
        guard !listingFailed else {
            applyCurrentItems(preserveCursor: false)
            isLoading = false
            return
        }
        // Recursive search is local (Spotlight/filesystem). Never start it
        // on remote — the flat filter in applyCurrentItems takes over.
        guard !isRemote else {
            applyCurrentItems(preserveCursor: false)
            return
        }
        stopRecursiveSearch()
        let generation = recursiveSearchGeneration
        let rawQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !rawQuery.isEmpty else {
            recursiveSearchItems = []
            applyCurrentItems(preserveCursor: false)
            isSearchingRecursively = false
            isLoading = false
            return
        }

        let rootURL = currentURL
        let rootPath = rootURL.path
        let showHidden = showHidden
        let capturedRawQuery = rawQuery
        isSearchingRecursively = true
        isLoading = true
        errorMessage = nil

        // Initial setup: reset existing matches, render an empty list.
        // This operation runs synchronously on @MainActor, BEFORE the task is started.
        recursiveSearchItems = []
        searchSkippedErrors = 0
        searchResultsCapped = false
        // A content search checks the files inside the stream (see
        // `ContentSearcher.matches`): the lister then runs uncapped, the
        // cap counts matches, and the hits arrive already confirmed.
        let parsed = SearchQueryParser.parse(effectiveSearchQuery)
        let contentText = parsed.contentText
        let checksContentInStream = !contentText.isEmpty && !isInArchive
        if checksContentInStream {
            resetContentSearch()
            contentCacheText = contentText
        }
        applyCurrentItems(preserveCursor: false)
        let progress = SearchProgress(content: checksContentInStream ? parsed : nil)
        liveProgress = progress
        let batch = SearchResultBatch()
        let current: @MainActor (PanelViewModel) -> Bool = { panel in
            panel.liveProgress === progress && panel.recursiveSearchGeneration == generation
                && panel.currentURL.path == rootPath && panel.showHidden == showHidden
                && panel.searchIncludesSubfolders
                && panel.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == capturedRawQuery
        }
        progress.sample { [weak self] snapshot in
            guard let self, current(self) else { return false }
            batch.flushIfDue(into: self)
            self.searchProgress = snapshot
            return true
        }
        let stream = lister.searchResults(in: rootURL, filter: parsed, showHidden: showHidden,
                                          engine: searchEngineAfterRename(engine), progress: progress,
                                          checkContents: checksContentInStream) { [weak self] count in
            Task { @MainActor [weak self] in
                guard let self, self.recursiveSearchGeneration == generation else { return }
                self.searchSkippedErrors = count
            }
        }

        recursiveSearchTask = Task { @MainActor [weak self] in
            // `self` is bound strongly per iteration only, not across the whole
            // task: a strong capture would keep the panel alive while the task runs.

            do {
                for try await item in stream {
                    guard let self, current(self) else { return }
                    if checksContentInStream { self.contentMatchCache[item.id] = true }
                    batch.pending.append(item)
                    batch.flushIfDue(into: self)
                }
                guard let self, current(self) else { return }
                self.recursiveSearchItems.append(contentsOf: batch.pending)
                self.recursiveSearchItems = self.recursiveSearchItems.sortedForCommander()
                self.searchResultsCapped = self.recursiveSearchItems.count >= DirectoryLister.maxSearchResults
                self.applyCurrentItems(preserveCursor: true)
                self.finishRecursiveSearch(progress)
            } catch is CancellationError {
                guard let self else { return }
                guard generation == self.recursiveSearchGeneration else { return }
                self.finishRecursiveSearch(progress)
            } catch {
                guard let self else { return }
                guard !Task.isCancelled,
                      generation == self.recursiveSearchGeneration,
                      self.currentURL.path == rootPath else { return }
                self.errorMessage = error.localizedDescription
                self.finishRecursiveSearch(progress)
            }
        }
    }
}

/// Recursively sums the logical and allocated sizes of all regular files under `url`.
///
/// Synchronous; runs on a background queue and skips unreadable items.
/// Symbolic links are neither followed nor counted: the URL enumerator never
/// descends into them. Calling `skipDescendants()` for a link would be wrong:
/// it acts on the next folder, which then went missing from the size (see
/// the matching-link note in `DirectoryLister`).
func computeDirectorySize(of url: URL) -> (logical: Int64, allocated: Int64) {
    let keys: Set<URLResourceKey> = [.fileSizeKey, .totalFileAllocatedSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
    guard let enumerator = FileManager.default.enumerator(
        at: url,
        includingPropertiesForKeys: Array(keys),
        // No .skipsPackageDescendants: bundles (.app, libraries) hold their
        // bytes inside, and skipping them under-reported folders that
        // contain apps by the whole package size.
        options: []
    ) else {
        return (0, 0)
    }
    var total: Int64 = 0
    var allocated: Int64 = 0
    while let fileURL = enumerator.nextObject() as? URL {
        guard let values = try? fileURL.resourceValues(forKeys: keys) else { continue }
        if values.isSymbolicLink == true { continue }
        if values.isRegularFile == true {
            let size = Int64(values.fileSize ?? 0)
            total += size
            allocated += Int64(values.totalFileAllocatedSize ?? Int(size))
        }
    }
    return (total, allocated)
}
