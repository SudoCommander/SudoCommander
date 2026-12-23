// Automatic reload after changes made by other programs (ADR 0018),
// split out of PanelViewModel.swift (file split).
import Foundation

/// Deferred external-change reload state owned by ``PanelViewModel``.
struct ExternalChangeState {
    /// A deferred external-change retry timer is currently pending.
    var retryScheduled = false
    /// Bumped on every reload or navigation so a pending retry for an earlier folder/load is dropped.
    var retryGeneration: UInt64 = 0
    /// Set when an external change arrived while compare markers were on screen; flushed once comparison ends.
    var pendingReloadAfterCompare = false
    /// A normal reload already in flight must not overwrite a just-published rename with index data.
    var unindexedRename: PanelViewModel.RenameContext?
}

extension PanelViewModel {
    /// Identity of the listing a deferred panel comparison actually read.
    struct ComparisonContext: Equatable {
        let tab: FilePanelTab.ID
        let folder: URL
        let load: UInt64
        let search: UInt64
        let hidden: Bool
    }

    var comparisonContext: ComparisonContext {
        ComparisonContext(tab: activeTabID, folder: currentURL, load: loadGeneration, search: searchIntentGeneration, hidden: showHidden)
    }

    struct RenameContext: Equatable {
        let tab: FilePanelTab.ID
        let root: URL
        let search: UInt64
        let navigation: UInt64
        let showHidden: Bool
    }

    var renameContext: RenameContext {
        RenameContext(tab: activeTabID, root: currentURL, search: searchIntentGeneration,
                      navigation: navigationIntentGeneration, showHidden: showHidden)
    }

    /// A rename is authoritative on disk before a search index has necessarily caught up.
    func searchEngineAfterRename(_ explicit: SearchEngine?) -> SearchEngine? {
        guard explicit == nil else { return explicit }
        defer { externalChange.unindexedRename = nil }
        return externalChange.unindexedRename == renameContext ? .filesystem : nil
    }

    /// A peer may list the actual parent, or search for the item from further up (also via a directory link).
    func reflectPeerRename(of item: FileItem, to url: URL, in context: RenameContext) async {
        guard context == renameContext, context.root.isFileURL else { return }
        let parent = item.url.deletingLastPathComponent()
        let root = context.root
        let relative: String? = await Task.detached(priority: .userInitiated) {
            let ancestor = FileOperationService.canonicalPath(for: root)
            let directory = FileOperationService.canonicalPath(for: parent)
            if directory == ancestor { return "" }
            let prefix = ancestor == "/" ? "/" : ancestor + "/"
            return directory.hasPrefix(prefix) ? String(directory.dropFirst(prefix.count)) : nil
        }.value
        guard context == renameContext, let relative else { return }
        guard isRecursiveSearchActive else {
            if relative.isEmpty { reload() }
            return
        }
        let peerParent = relative.isEmpty ? root : root.appendingPathComponent(relative)
        let oldURL = peerParent.appendingPathComponent(item.name)
        // If this is a deeper folder, don't inject a new hit through a hidden/package ancestor.
        // A fresh traversal observes the ordinary search rules. An interrupted search stays stopped.
        if !relative.isEmpty, !recursiveSearchStopped, !recursiveSearchItems.contains(where: { $0.url.path == oldURL.path }) {
            externalChange.unindexedRename = context
            startRecursiveSearch(engine: .filesystem)
        } else {
            await reflectLocalRename(of: item, to: peerParent.appendingPathComponent(url.lastPathComponent),
                                     in: context, followSelection: false, oldURL: oldURL)
        }
    }

    /// Refreshes the originating view only if it still owns the action. For a finished file search,
    /// a rename has one known result; a fresh on-disk stat avoids waiting for Spotlight to catch up.
    func reflectLocalRename(of item: FileItem, to newURL: URL, in context: RenameContext,
                            followSelection: Bool = true, oldURL: URL? = nil) async {
        let targetContext = renameContext
        if context != targetContext {
            // A different completed query in the same tab may itself contain the deleted row.
            // Correct only that known file; never clear, restart or focus the newer view.
            guard followSelection, context.tab == targetContext.tab, context.root == targetContext.root,
                  context.navigation == targetContext.navigation, isRecursiveSearchActive, !isLoading,
                  !searchResultsCapped, item.kind == .regularFile,
                  recursiveSearchItems.contains(where: { $0.id == item.id }) else { return }
        }
        let focus = context == targetContext && followSelection && selectedOrCursorItems.map(\.id) == [item.id]
        if focus { selection.removeAll() }
        guard isRecursiveSearchActive else {
            if focus { reload(focusURL: newURL) } else { reload() }
            return
        }
        listingStaleAfterSearch = true
        if !recursiveSearchStopped { externalChange.unindexedRename = targetContext }
        if !recursiveSearchStopped && (isSearchingRecursively || searchResultsCapped || item.kind == .directory || item.kind == .package) {
            // A live stream may carry old paths; a renamed folder or a capped search can expose new hits.
            startRecursiveSearch(engine: .filesystem)
            return
        }
        let sourceURL = oldURL ?? item.url
        let old = sourceURL.standardizedFileURL.path
        let affected = recursiveSearchItems.filter { hit in
            let path = hit.url.standardizedFileURL.path
            return path == old || path.hasPrefix(old + "/")
        }
        let previousIDs = Set(affected.map(\.id))
        recursiveSearchItems.removeAll { previousIDs.contains($0.id) }
        applyCurrentItems(preserveCursor: true)
        let fallback = cursorID
        var candidates = affected.map(\.url)
        // A different search in the peer may match only the new name. A stopped search,
        // however, must never gain candidates outside the snapshot that the user stopped.
        if !recursiveSearchStopped, !affected.contains(where: { $0.url.standardizedFileURL.path == old }) { candidates.append(sourceURL) }
        let generation = recursiveSearchGeneration
        let refreshed = await DirectoryLister.renamedSearchHits(candidates, from: sourceURL, to: newURL, showHidden: showHidden)
        guard targetContext == renameContext else { return }
        // An ordinary reload may replace the listing while stat is suspended. Its stream
        // can still know the old indexed path; reconcile this same search on disk.
        guard generation == recursiveSearchGeneration else {
            if !recursiveSearchStopped { startRecursiveSearch(engine: .filesystem) }
            return
        }
        var ids = Set(recursiveSearchItems.map(\.id))
        let parsed = SearchQueryParser.parse(effectiveSearchQuery)
        let matching = NaturalLanguageSearch.apply(parsed, to: refreshed)
        recursiveSearchItems.append(contentsOf: matching.filter { ids.insert($0.id).inserted })
        let restoreFocus = focus && cursorID == fallback && selection.isEmpty
        applyCurrentItems(preserveCursor: true)
        if restoreFocus, let renamed = items.first(where: { $0.url.standardizedFileURL.path == newURL.standardizedFileURL.path }) {
            setCursor(renamed.id)
        }
    }

    /// Seconds the watcher coalesces events before the panel reloads.
    ///
    /// A deferred reload is retried at the same interval.
    static let externalChangeDebounce: TimeInterval = 0.5

    /// The folder currently watched for external changes; read by tests.
    var watchedFolderURL: URL? { directoryWatcher?.url }

    /// Invalidates any pending external-change retry or deferred reload flags on reload/navigation.
    func resetExternalChangeState() {
        externalChange.retryGeneration &+= 1
        externalChange.retryScheduled = false
        externalChange.pendingReloadAfterCompare = false
        listingStaleAfterSearch = false
    }

    /// Triggers a deferred external-change reload once compare mode ends, unless the caller is already reloading.
    func flushExternalReloadAfterCompare(if shouldFlush: Bool) {
        let pending = externalChange.pendingReloadAfterCompare
        externalChange.pendingReloadAfterCompare = false
        if shouldFlush, pending {
            reloadAfterExternalChange()
        }
    }

    /// Refreshes the listing after the app returns to the foreground.
    ///
    /// A recursive search is kept, whether running, finished or stopped: a reload would
    /// restart it and discard its matches. The flat listing is re-read once the search is
    /// cleared or leaves recursive mode.
    func reloadAfterAppActivation() {
        reloadAfterExternalChange()
    }

    /// Watches `folder` for changes made by other programs.
    ///
    /// A different folder gets a new watcher, and so does the same path after the
    /// folder was replaced. Archives and remote locations get no watcher. `load()`
    /// arms the watcher before the listing, so a change during the listing still
    /// raises an event.
    ///
    /// Opening and checking the folder run off the main thread
    /// (``DirectoryWatcher/prepare(_:keeping:)``), because both block on an
    /// unresponsive network volume.
    func armDirectoryWatcher(for folder: URL) async {
        let current = directoryWatcher?.url == folder ? directoryWatcher : nil
        if current == nil { directoryWatcher = nil }   // the previous folder no longer matters
        guard folder.isFileURL, !ArchiveLocation.isArchive(folder), !RemoteLocation.isRemote(folder) else { return }
        let generation = loadGeneration
        let preparation = await DirectoryWatcher.prepare(folder, keeping: current?.identity)
        // A newer load arms its own watcher; this result belongs to an old one.
        guard generation == loadGeneration, folder == currentURL else {
            if case .opened(let handle) = preparation { handle.close() }
            return
        }
        switch preparation {
        case .keep:
            return
        case .opened(let handle):
            directoryWatcher = DirectoryWatcher(url: folder, handle: handle, debounce: Self.externalChangeDebounce) { [weak self] in
                self?.reloadAfterExternalChange()
            }
        case .unavailable:
            directoryWatcher = nil
        }
    }

    /// Reloads the listing as ⌘R does, or defers while the panel is busy.
    ///
    /// Long-lived modes (active recursive search or compare markers on screen) record a
    /// pending reload flag and flush once that mode ends instead of polling on a timer.
    /// Transient busy states (coordinator file operation, running load, or deep comparison
    /// hashing) retry after `externalChangeDebounce` seconds, guarded by folder & generation
    /// so a stale retry never reloads a folder navigated to afterwards.
    func reloadAfterExternalChange() {
        if isRecursiveSearchActive && !listingFailed {
            listingStaleAfterSearch = true
            return
        }
        if isComparing {
            externalChange.pendingReloadAfterCompare = true
            return
        }
        guard !autoReloadSuspended, !isLoading, !compareInFlight else {
            scheduleExternalChangeRetry(for: currentURL, generation: externalChange.retryGeneration)
            return
        }
        reload()
    }

    private func scheduleExternalChangeRetry(for targetURL: URL, generation: UInt64) {
        guard !externalChange.retryScheduled else { return }
        externalChange.retryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.externalChangeDebounce) { [weak self] in
            guard let self else { return }
            guard self.externalChange.retryGeneration == generation,
                  self.currentURL == targetURL else { return }
            self.externalChange.retryScheduled = false
            self.reloadAfterExternalChange()
        }
    }
}
