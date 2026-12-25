import Darwin
import Foundation

/// Selection and listing captured on the main actor. Only the side and count may be
/// used in a model request. The rows, tab IDs and URLs stay in the application.
struct CopilotContext: Equatable {
    struct Panel: Equatable {
        let listing: PanelViewModel.ComparisonContext
        let navigation: UInt64
        var selection: Set<FileItem.ID>
        var cursor: FileItem.ID?
        let items: [FileItem]
        let ready: Bool
        let recursive: Bool
        let filtered: Bool
        let watched: DirectoryWatcher.Identity?
        let parent: URL?
        let back: URL?
        let forward: URL?
        let sortKey: PanelSortKey
        let ascending: Bool

        @MainActor init(_ panel: PanelViewModel) {
            listing = panel.comparisonContext
            navigation = panel.navigationIntentGeneration
            selection = panel.selection
            cursor = panel.cursorID
            items = panel.items
            filtered = panel.isSearching
            watched = panel.directoryWatcher?.identity
            parent = PanelViewModel.parentURL(of: listing.folder)
            back = panel.backURL
            forward = panel.forwardURL
            sortKey = panel.sortKey
            ascending = panel.sortAscending
            recursive = panel.isRecursiveSearchActive
            ready = panel.currentURL.isFileURL && panel.hasCurrentListing && !panel.listingFailed
                && !panel.isLoading && !panel.isSearchingRecursively && panel.contentScanRemaining == 0
        }

        var folder: URL { listing.folder }
        var marked: [FileItem] { items.filter { !$0.isParentEntry && selection.contains($0.id) } }
    }

    let left: Panel
    let right: Panel
    let fromLeft: Bool
    let selectionOnly: Bool

    /// Keep Equatable strict. Only a local selection can ignore a reload,
    /// navigation or selection change on the unused side.
    func matches(_ current: Self) -> Bool {
        selectionOnly ? sameActivePanel(as: current) : self == current
    }

    func sameActivePanel(as current: Self) -> Bool {
        fromLeft == current.fromLeft && active == current.active
    }

    /// A pending question may follow marks, never a new listing or destination.
    func changedOnlyMarks(in current: Self) -> Bool {
        guard fromLeft == current.fromLeft, opposite == current.opposite else { return false }
        var updated = active
        updated.selection = current.active.selection
        updated.cursor = current.active.cursor
        return updated != active && updated == current.active
    }

    var active: Panel { fromLeft ? left : right }
    var opposite: Panel { fromLeft ? right : left }
    var selectionCount: Int { active.marked.count }
    var isAvailable: Bool { left.ready && right.ready && !left.recursive && !right.recursive }

    func enclosesDestination(_ item: FileItem) -> Bool {
        let target = systemPath(opposite.folder.path)
        let source = systemPath(item.url.path)
        return target == source || target.hasPrefix(source + "/")
    }

    /// The next search may replace a completed result list in the active panel.
    /// No other action may consume that listing, even after the scan stops.
    fileprivate func allows(_ action: CopilotAction?) -> Bool {
        if selectionOnly { return action?.isSelectionOnly == true && active.ready && !active.recursive }
        return isAvailable || (action?.isFilenameSearch == true && active.ready && opposite.ready && !opposite.recursive)
    }

    /// Do not use the first row as the cursor when no row is highlighted.
    /// A stale or incomplete mark set must not silently fall back to another file.
    var cursorFileForCopy: FileItem? {
        guard active.selection.isEmpty, let cursor = active.cursor else { return nil }
        return active.items.first { $0.id == cursor && $0.kind == .regularFile && !$0.isParentEntry && !$0.isRecursiveSearchResult }
    }

    var canQuickCopy: Bool { quickCopyFailure == nil }

    var quickCopyFailure: CopilotFailure? {
        guard isAvailable else { return .local }
        guard left.folder != right.folder else { return .identical }
        if active.selection.isEmpty { return cursorFileForCopy == nil ? .copySource : nil }
        let marked = active.marked
        guard marked.count == active.selection.count else { return .stale }
        return marked.allSatisfy { $0.kind == .regularFile || $0.kind == .directory } ? nil : .unsafe
    }
}

enum CopilotResolution {
    case unknown
    case blocked(String)
    case chooseName([String])
    case ready(CopilotPreview)
}

struct CopilotFileChoice: Identifiable {
    let id = UUID()
    let name: String
}

struct CopilotNameChoices: Error {
    let names: [String]
}

/// Only local resolution can create an executable preview. There is deliberately
/// no initializer from model JSON, and no path or command text to interpret later.
struct CopilotPreview {
    let id = UUID()
    let context: CopilotContext
    let direct: Bool
    var action: CopilotAction { plan.action }
    var argument: String { plan.argument }
    var searchMode: CopilotSearchMode? { plan.search?.suggestion }
    var searchQuery: String? { plan.search?.query }
    var archiveItems: [FileItem] { action == .packZip ? plan.items : [] }
    var archiveTarget: URL? { action == .packZip ? plan.output : nil }
    var archiveRoot: URL { context.active.folder }
    var detail: String { plan.detail }
    var fromLeft: Bool { plan.fromLeft }
    var title: String {
        if plan.namedFile { return String(localized: "Select File") }
        if action == .packZip, !direct, !argument.isEmpty { return String(localized: "Create ZIP…") }
        guard direct else { return action.title }
        switch action {
        case .copy: return String(localized: "Copy")
        case .move: return String(localized: "Move")
        case .newFolder: return String(localized: "Create Folder")
        case .packZip: return String(localized: "Create ZIP")
        case .markMask: return String(localized: "Select Matching Files")
        default: return action.title
        }
    }
    fileprivate let plan: CopilotPlan
    fileprivate let snapshot: CopilotSnapshot

    var sourceDirectoryID: DirectoryWatcher.Identity { snapshot.sourceID }

    var literalRename: CopilotFilename.Offer? {
        guard action == .renameFile, let file = plan.items.first, let target = plan.singleName else { return nil }
        let source = fromLeft ? context.left : context.right
        let peer = fromLeft ? context.right : context.left
        let name = CopilotFilename(source: file, tab: source.listing.tab, target: target)
        let request = CopilotRenameRequest(preview: self, items: [file], folder: source.folder, otherFolder: peer.folder)
        return CopilotFilename.Offer(name: name, request: request)
    }

    func itemIdentity(_ url: URL) -> DirectoryWatcher.Identity? { snapshot.itemIdentity(url) }
    func matchesSource(_ url: URL, info: stat) -> Bool { snapshot.matchesSource(url, info: info) }

    func validateRename() async throws {
        _ = try await CopilotSnapshot.capture(context: context, plan: plan, matching: snapshot)
    }
}

@MainActor
enum CopilotActions {
    static func context(_ app: AppViewModel, for localAction: CopilotAction? = nil) -> CopilotContext {
        CopilotContext(left: .init(app.left), right: .init(app.right), fromLeft: app.activeSide == .left,
                       selectionOnly: localAction?.isSelectionOnly == true)
    }

    /// Validate the two panel roots without reading their contents or any selection.
    static func validateLocal(_ expected: CopilotContext, in app: AppViewModel) async throws {
        guard !expected.selectionOnly, expected.isAvailable else { throw CopilotFailure.local }
        try check(expected, in: app)
        _ = try await CopilotSnapshot.capture(context: expected, plan: nil)
        try check(expected, in: app)
    }

    static func parse(_ text: String, in app: AppViewModel, direct: Bool = false) async -> CopilotResolution {
        await resolve(CopilotParser.parse(text), in: app, direct: direct)
    }

    static func prepare(_ action: CopilotAction, argument: String, in app: AppViewModel,
                        direct: Bool = false, fromModel: Bool = false) async -> CopilotResolution {
        await resolve(.action(action, argument), in: app, direct: direct, fromModel: fromModel)
    }

    static func resolve(_ request: CopilotRequest?, in app: AppViewModel,
                        direct: Bool, fromModel: Bool = false) async -> CopilotResolution {
        guard let request else { return .unknown }
        guard request != .invalidSearch else { return .blocked(CopilotFailure.invalidSearch.localizedDescription) }
        guard request != .invalidSelection else { return .blocked(CopilotFailure.invalidArgument.localizedDescription) }
        if fromModel && !request.acceptsModelProposal { return .blocked(CopilotFailure.unsafe.localizedDescription) }
        let initial = context(app, for: fromModel ? nil : request.localSelection)
        let action: CopilotAction?
        switch request {
        case .searchSuggestion(let requested, _, _):
            guard requested.isFilenameSearch else { return .blocked(CopilotFailure.unsafe.localizedDescription) }
            action = requested
        case .action(let requested, _): action = requested
        default: action = request.localSelection
        }
        guard initial.allows(action) else {
            return .blocked((initial.selectionOnly ? CopilotFailure.localSelection : .local).localizedDescription)
        }
        do {
            try check(initial, in: app, for: action)
            let plan: CopilotPlan
            if case .selectName = request {
                plan = try await CopilotPlan.resolveName(request, in: initial)
            } else {
                plan = try CopilotPlan.resolve(request, in: initial, direct: direct)
            }
            // The named copy preview is itself the explicit approval. Moves
            // keep their additional confirmation outside Direct mode.
            let immediate = (direct && plan.action.supportsDirect) || (plan.action == .copy && plan.singleName != nil)
            let output = (immediate || plan.fileIntent) ? plan.output : nil
            let snapshot = try await CopilotSnapshot.capture(context: initial, plan: plan, output: output)
            try check(initial, in: app, for: plan.action)
            let preview = CopilotPreview(context: initial, direct: immediate, plan: plan, snapshot: snapshot)
            if let offer = preview.literalRename {
                try await offer.request.validateSingle(offer.name.target)
                try check(initial, in: app, for: plan.action)
            }
            return .ready(preview)
        } catch let choices as CopilotNameChoices {
            guard !Task.isCancelled, initial.matches(context(app)) else { return .blocked(CopilotFailure.stale.localizedDescription) }
            return .chooseName(choices.names)
        } catch CopilotFailure.local where initial.selectionOnly {
            return .blocked(CopilotFailure.localSelection.localizedDescription)
        } catch {
            return .blocked(error.localizedDescription)
        }
    }

    /// Reuse the batch rename's file and volume checks. No change to the
    /// panel's marks is needed to approve a single cursor row.
    static func singleRename(_ item: FileItem, in app: AppViewModel) async throws -> CopilotRenameRequest {
        let initial = context(app)
        try check(initial, in: app, for: .multiRename)
        guard CopilotFilename.selected(in: app.activePanel) == item else { throw CopilotFailure.stale }
        let plan = CopilotPlan(action: .multiRename, fromLeft: initial.fromLeft, items: [item], detail: item.name)
        let snapshot = try await CopilotSnapshot.capture(context: initial, plan: plan)
        try check(initial, in: app, for: .multiRename)
        let preview = CopilotPreview(context: initial, direct: false, plan: plan, snapshot: snapshot)
        return CopilotRenameRequest(preview: preview, items: [item], folder: initial.active.folder,
                                    otherFolder: initial.opposite.folder)
    }

    /// Only a completed search from this conversation may supply recursive hits.
    static func prepareResults(_ search: CopilotSearchMemory, in app: AppViewModel, preferMarks: Bool = false) async -> CopilotResolution {
        let initial = context(app)
        do {
            let items = try search.files(in: app, preferMarks: preferMarks)
            guard !items.isEmpty else { throw CopilotFailure.empty }
            try check(initial, in: app, for: .packZip, searchResults: true)
            let folder = initial.active.folder
            let output = try await search.availableTarget(for: items)
            let summary = preferMarks && initial.selectionCount > 0
                ? String(localized: "Marked results: \(items.count)")
                : search.summary ?? String(localized: "Matching files: \(items.count)")
            let plan = CopilotPlan(action: .packZip, fromLeft: initial.fromLeft, items: items,
                                   detail: "\(summary)\n\(folder.path)\n→ \(output.path)", argument: search.term,
                                   output: output, searchResults: true)
            let snapshot = try await CopilotSnapshot.capture(context: initial, plan: plan, output: output)
            try check(initial, in: app, for: .packZip, searchResults: true)
            return .ready(CopilotPreview(context: initial, direct: true, plan: plan, snapshot: snapshot))
        } catch { return .blocked(error.localizedDescription) }
    }

    private static func check(_ expected: CopilotContext, in app: AppViewModel, for action: CopilotAction? = nil,
                              searchResults: Bool = false) throws {
        try Task.checkCancellation()
        guard !app.commandsBlockedBySheet, app.onboardingStepIndex == nil,
              !app.isFileOperationActive, !app.isDeepCompareActive else { throw CopilotFailure.busy }
        let results = searchResults && action == .packZip && expected.active.ready && expected.opposite.ready
            && !expected.opposite.recursive && app.activePanel.isSearching
        guard results || expected.allows(action), expected.matches(context(app)) else { throw CopilotFailure.stale }
    }

    /// Panel state may change during I/O or a confirmation sheet. Re-check the exact
    /// rows and both directories before handing any work to the regular commands.
    static func execute(_ preview: CopilotPreview, in app: AppViewModel,
                        finished: ((String, URL?) -> Void)? = nil) async throws -> String {
        try check(preview.context, in: app, for: preview.action, searchResults: preview.plan.searchResults)
        let transfer = preview.action == .copy || preview.action == .move
        if transfer && !preview.direct {
            let moving = preview.action == .move
            let title = moving ? String(localized: "Move these items?") : String(localized: "Copy these items?")
            let verb = moving ? String(localized: "Move") : String(localized: "Copy")
            guard await app.confirm(title: title, message: preview.detail, confirmTitle: verb) else {
                return String(localized: "Transfer cancelled.")
            }
        }
        var output = preview.plan.output
        if !preview.direct && (preview.action == .newFolder || preview.action == .packZip) {
            guard let entered = try await promptedTarget(preview, in: app) else { return String(localized: "Cancelled") }
            output = entered
        }
        try check(preview.context, in: app, for: preview.action, searchResults: preview.plan.searchResults)
        _ = try await CopilotSnapshot.capture(context: preview.context, plan: preview.plan, matching: preview.snapshot, output: output)
        try check(preview.context, in: app, for: preview.action, searchResults: preview.plan.searchResults)
        var result: String?
        app.panelCommand { result = perform(preview, output: output, in: app, finished: finished) }
        guard let result else { throw CopilotFailure.busy }
        return result
    }

    /// Use the regular F7 and ZIP prompts. Keep the final consistency check after
    /// the sheet, including when a name was edited in the dialog.
    private static func promptedTarget(_ preview: CopilotPreview, in app: AppViewModel) async throws -> URL? {
        let source = preview.context.active.folder
        if preview.action == .newFolder {
            let preset = preview.argument.isEmpty ? String(localized: "New Folder") : preview.argument
            guard let name = await app.prompt(title: String(localized: "New Folder"), message: String(localized: "Folder name:"),
                                              defaultValue: preset)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
            guard CopilotParser.validFolderName(name) else { throw CopilotFailure.invalidName }
            return source.appendingPathComponent(name, isDirectory: true)
        }
        let destination = preview.context.opposite.folder
        let preset = preview.plan.items.count == 1
            ? preview.plan.items[0].url.deletingPathExtension().lastPathComponent
            : source.lastPathComponent
        guard let name = await app.prompt(title: String(localized: "Compress (ZIP)"),
                                          message: String(localized: "Archive name (created in the other panel):"),
                                          defaultValue: preset + ".zip") else { return nil }
        guard let final = AppViewModel.validatedArchiveFileName(name), CopilotParser.validFolderName(final) else {
            throw CopilotFailure.invalidName
        }
        try check(preview.context, in: app, for: preview.action)
        return try await Task.detached { try AppViewModel.freeLocalURL(dir: destination, name: final) }.value
    }

    private static func perform(_ preview: CopilotPreview, output: URL?, in app: AppViewModel,
                                finished: ((String, URL?) -> Void)?) -> String {
        let panel = app.activePanel
        if preview.plan.fileIntent && ![.copy, .move].contains(preview.action) {
            return performFile(preview, in: app, finished: finished)
        }
        switch preview.action {
        case .copy, .move:
            return transfer(preview, in: app, finished: finished)
        case .compare:
            app.perform(.compareDirectories)
            return app.statusMessage
        case .sync:
            app.startDirectorySync()
            return app.syncRequest != nil ? String(localized: "Synchronization dialog opened.") : app.statusMessage
        case .multiRename:
            return app.openCopilotRename(items: preview.plan.items, preview: preview)
        case .newFolder, .packZip:
            guard let output else { return CopilotFailure.invalidName.localizedDescription }
            let sourceID = preview.sourceDirectoryID
            if preview.action == .newFolder {
                app.copilotCreateFolder(name: output.lastPathComponent, directory: panel.currentURL, directoryID: sourceID)
                return app.isFileOperationActive ? String(localized: "Creating folder…") : app.statusMessage
            }
            guard let destinationID = preview.snapshot.destinationID else { return CopilotFailure.stale.localizedDescription }
            app.copilotCreateZIP(sources: preview.plan.items.map(\.url), sourceDirectory: panel.currentURL, target: output,
                                 sourceID: sourceID, destinationID: destinationID,
                                 customName: !preview.direct, searchArchive: preview.snapshot.searchArchive,
                                 finished: finished,
                                 checkSources: { try preview.snapshot.validateZIP(preview.context) })
            guard app.isFileOperationActive else { return app.statusMessage }
            preview.plan.applyRequestedMarks(to: panel)
            return String(localized: "Creating ZIP archive…")
        case .selectAll:
            panel.setSelection(Set(preview.plan.items.map(\.id)))
        case .unmark:
            panel.clearSelection()
        case .invert:
            panel.setSelection(panel.selection.symmetricDifference(preview.plan.items.map(\.id)))
        case .markMask:
            panel.setSelection(panel.selection.union(preview.plan.items.map(\.id)))
        default:
            return performPanelAction(preview, in: app)
        }
        app.reportSelection(of: panel)
        return app.statusMessage
    }

    private static func transfer(_ preview: CopilotPreview, in app: AppViewModel, finished: ((String, URL?) -> Void)?) -> String {
        let source = preview.fromLeft ? app.left : app.right
        let target = preview.fromLeft ? app.right : app.left
        let destination = AppViewModel.CopyMoveTarget(directory: target.currentURL, singleName: preview.plan.singleName,
                                                      createdFolderNote: nil)
        app.runLocalCopyMove(isMove: preview.action == .move, items: preview.plan.items, target: destination,
                             source: source, dest: target, clearMarks: false,
                             approval: { [snapshot = preview.snapshot] url, info in snapshot.matchesSource(url, info: info) },
                             finished: finished)
        guard app.isFileOperationActive else { return app.statusMessage }
        preview.plan.applyRequestedMarks(to: source)
        return preview.action == .move ? String(localized: "Move started.") : String(localized: "Copy started.")
    }

    private static func performFile(_ preview: CopilotPreview, in app: AppViewModel, finished: ((String, URL?) -> Void)?) -> String {
        if preview.action == .switchPanel {
            app.activate(preview.fromLeft ? .right : .left)
            app.focusCommander()
            return preview.detail
        }
        guard let item = preview.plan.items.first else { return CopilotFailure.stale.localizedDescription }
        do {
            switch preview.action {
            case .viewFile: try app.quickLook(approvedFile: item)
            case .editFile: try app.edit(approvedFile: item)
            case .renameFile:
                if let offer = preview.literalRename {
                    offer.run(in: app) { finished?($0, $1) }
                    return String(localized: "Renaming…")
                }
                guard CopilotFilename.selected(in: app.activePanel) == item else { throw CopilotFailure.stale }
                app.perform(.rename)
                return String(localized: "Rename")
            default: throw CopilotFailure.unsafe
            }
            return app.statusMessage
        } catch { return error.localizedDescription }
    }

    private static func performPanelAction(_ preview: CopilotPreview, in app: AppViewModel) -> String {
        let panel = app.activePanel
        if let key = preview.action.panelSortKey {
            panel.setSort(key)
            return preview.detail
        }
        switch preview.action {
        case .search, .quickFilter:
            // Clear the old query before switching modes to avoid scanning
            // the tree or reading contents for the previous request.
            panel.clearSearch()
            panel.searchInContent = preview.searchMode == .content
            panel.setSearchIncludesSubfolders(preview.action == .search)
            if let search = preview.plan.search { panel.searchQuery = search.query }
            app.performSearchCommand()
            return searchStatus(preview)
        case .refresh:
            panel.reload()
            return String(localized: "Reloading the active panel.")
        case .showFolderRight, .showFolderLeft:
            app.mirrorPath(from: preview.fromLeft ? .left : .right)
            return app.statusMessage
        case .showHidden, .hideHidden:
            let show = preview.action == .showHidden
            if show != app.showHidden { app.toggleHiddenFiles() }
            return show ? String(localized: "Hidden files shown") : String(localized: "Hidden files hidden")
        case .newTab:
            panel.addTab()
            return String(localized: "New tab opened.")
        case .swapTabs:
            // Only the two displayed folders change. Both navigation histories,
            // inactive tabs and panel-specific preferences stay on their side.
            app.left.navigate(to: preview.context.right.folder)
            app.right.navigate(to: preview.context.left.folder)
            return String(localized: "Swapped the two displayed folders.")
        case .openFolder:
            guard let target = preview.plan.navigationTarget else { return CopilotFailure.invalidNavigation.localizedDescription }
            panel.navigate(to: target)
        case .up: panel.goUp()
        case .back: panel.goBack()
        case .forward: panel.goForward()
        default: return CopilotFailure.unsafe.localizedDescription
        }
        return String(localized: "Opening \(panel.currentURL.path)")
    }

    private static func searchStatus(_ preview: CopilotPreview) -> String {
        guard preview.plan.search != nil else { return String(localized: "Search field requested.") }
        switch preview.searchMode {
        case .partialName: return String(localized: "Searching file names for “\(preview.argument)”.")
        case .content: return String(localized: "Searching file contents for “\(preview.argument)”.")
        case .exactName: return String(localized: "Searching for the exact file name “\(preview.argument)”.")
        case nil: return String(localized: "Search started for “\(preview.argument)”.")
        }
    }
}

extension CopilotAction {
    var panelSortKey: PanelSortKey? {
        switch self {
        case .sortName: return .name
        case .sortSize: return .size
        case .sortDate: return .modificationDate
        case .sortExtension: return .fileType
        default: return nil
        }
    }
}

/// Expand only the macOS aliases whose real parents we know. Resolving all
/// symlinks would bypass the no-follow check on a path supplied by the user.
func systemPath(_ path: String) -> String {
    if ["/tmp", "/var", "/etc"].contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return "/private" + path }
    return path
}

/// FileItem.id is a path. A replacement at that path must not inherit a preview.
/// Disk access, including the volume check on a potentially slow mount, stays off-main.
private struct CopilotSnapshot: Equatable {
    private struct Stamp: Equatable {
        let identity: DirectoryWatcher.Identity
        let directory: Bool
        let size: off_t
        let modified: TimeInterval
        let changed: time_t
        let nanos: Int

        init(_ url: URL) throws {
            var info = stat()
            guard url.isFileURL, lstat(url.path, &info) == 0 else { throw CopilotFailure.stale }
            try self.init(info)
        }

        init(_ info: stat) throws {
            let mode = info.st_mode & S_IFMT
            guard mode == S_IFREG || mode == S_IFDIR else { throw CopilotFailure.unsafe }
            identity = DirectoryWatcher.Identity(device: info.st_dev, inode: info.st_ino)
            directory = mode == S_IFDIR
            size = info.st_size
            modified = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
            changed = info.st_ctimespec.tv_sec
            nanos = info.st_ctimespec.tv_nsec
        }
    }

    private let source: Stamp
    private let destination: Stamp?
    private var entries: [URL: Stamp] = [:]
    private(set) var searchArchive: CopilotSearchArchive?

    var sourceID: DirectoryWatcher.Identity { source.identity }
    var destinationID: DirectoryWatcher.Identity? { destination?.identity }
    func itemIdentity(_ url: URL) -> DirectoryWatcher.Identity? { entries[url]?.identity }
    func matchesSource(_ url: URL, info: stat) -> Bool {
        guard let expected = entries[url] else { return false }
        return (try? Stamp(info)) == expected
    }

    /// The temporary archive itself can change a root's modification time.
    /// Check both root identities and all selected entries, including directories.
    func validateZIP(_ context: CopilotContext) throws {
        guard let destination, try Self.root(context.active).identity == source.identity,
              try Self.root(context.opposite).identity == destination.identity else { throw CopilotFailure.stale }
        for (url, stamp) in entries {
            try Task.checkCancellation()
            guard try Stamp(url) == stamp else { throw CopilotFailure.stale }
        }
    }

    static func capture(context: CopilotContext, plan: CopilotPlan?, matching expected: Self? = nil,
                        output: URL? = nil) async throws -> Self {
        let task = Task.detached(priority: .userInitiated) {
            let snapshot = try Self(context: context, plan: plan)
            if let expected, snapshot != expected { throw CopilotFailure.stale }
            if let output { try CopilotDirect.requireAvailable(output) }
            if expected != nil && plan?.action == .sync {
                // Only an explicit submit may walk both complete trees. The sync
                // dialog owns the subsequent comparison and write confirmation.
                guard let destination = snapshot.destination else { throw CopilotFailure.stale }
                try Self.validateSyncTree(context.active.folder, device: snapshot.source.identity.device)
                try Self.validateSyncTree(context.opposite.folder, device: destination.identity.device)
                guard try root(context.active) == snapshot.source, try root(context.opposite) == destination else {
                    throw CopilotFailure.stale
                }
            }
            return snapshot
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func root(_ panel: CopilotContext.Panel) throws -> Stamp {
        let stamp = try localDirectory(panel.folder)
        if let watched = panel.watched, watched != stamp.identity { throw CopilotFailure.stale }
        return stamp
    }

    private static func localDirectory(_ url: URL) throws -> Stamp {
        guard url.isFileURL, url.host?.isEmpty != false, !url.path.utf8.contains(0) else { throw CopilotFailure.local }
        let stamp = try Stamp(url)
        guard stamp.directory, (try? URL(fileURLWithPath: url.path, isDirectory: true)
            .resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true else { throw CopilotFailure.local }
        return stamp
    }

    /// Validate on the filesystem worker for the preview and again at submission.
    /// macOS provides /tmp and /var as system aliases. Reject arbitrary links,
    /// including a linked parent whose final component is a real directory.
    private static func navigationDirectory(_ url: URL) throws -> Stamp {
        let path = systemPath(url.path)
        guard url.isFileURL, url.host?.isEmpty != false, path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw CopilotFailure.invalidNavigation
        }
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { throw CopilotFailure.unavailableFolder }
        defer { close(descriptor) }
        var info = stat()
        var volume = statfs()
        guard fstat(descriptor, &info) == 0, fstatfs(descriptor, &volume) == 0,
              volume.f_flags & UInt32(MNT_LOCAL) != 0, info.st_flags & UInt32(SF_DATALESS) == 0,
              (try? URL(fileURLWithPath: path, isDirectory: true).resourceValues(forKeys: [.isPackageKey]).isPackage) == false,
              let stamp = try? Stamp(info), (try? Stamp(url)) == stamp else { throw CopilotFailure.unavailableFolder }
        return stamp
    }

    private static func validateSyncTree(_ root: URL, device: dev_t) throws {
        var pending = [root]
        while let source = pending.popLast() {
            try Task.checkCancellation()
            let stamp = try Stamp(source)
            guard stamp.identity.device == device else { throw CopilotFailure.unsafe }
            if stamp.directory {
                pending.append(contentsOf: try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil))
            }
        }
    }

    private init(context: CopilotContext, plan: CopilotPlan?) throws {
        try Task.checkCancellation()
        let fromLeft = plan?.fromLeft ?? context.fromLeft
        if context.selectionOnly {
            guard plan?.action.isSelectionOnly == true, fromLeft == context.fromLeft else { throw CopilotFailure.unsafe }
        }
        source = try Self.root(fromLeft ? context.left : context.right)
        destination = context.selectionOnly ? nil : try Self.root(fromLeft ? context.right : context.left)
        guard let plan else { return }
        let transfer = plan.action == .copy || plan.action == .move
        if transfer || [.packZip, .compare, .sync, .swapTabs].contains(plan.action) {
            guard let destination, source.identity != destination.identity else { throw CopilotFailure.identical }
        }
        if plan.action == .sync, let message = SyncGuard.validate(source: context.left.folder, destination: context.right.folder) {
            throw FileOperationError(message: message)
        }
        if let url = plan.navigationTarget {
            if plan.action == .openFolder {
                let stamp = try Self.navigationDirectory(url)
                if let row = plan.items.first, row.listedInode != stamp.identity.inode { throw CopilotFailure.stale }
                entries[url] = stamp
                return
            }
            entries[url] = try Self.localDirectory(url)
        }
        if plan.searchResults {
            guard plan.action == .packZip, fromLeft == context.fromLeft else { throw CopilotFailure.unsafe }
            searchArchive = try CopilotSearchArchive(items: plan.items, source: context.active.folder, sourceID: source.identity)
        } else {
            try inspectItems(context, plan: plan, transfer: transfer)
        }
    }

    private mutating func inspectItems(_ context: CopilotContext, plan: CopilotPlan, transfer: Bool) throws {
        let target = plan.fromLeft ? context.right.folder : context.left.folder
        let sourceIdentity = source.identity
        var checkedParent: URL?
        for item in plan.items {
            try Task.checkCancellation()
            guard !item.isParentEntry, !item.isRecursiveSearchResult, item.url.isFileURL, item.url.host?.isEmpty != false,
                  item.url.lastPathComponent.utf8.elementsEqual(item.name.utf8), !item.url.path.utf8.contains(0),
                  !item.name.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }),
                  item.name.rangeOfCharacter(from: .controlCharacters) == nil,
                  item.name != ".", item.name != "..", !item.name.contains("/") else { throw CopilotFailure.unsafe }
            // Directory enumeration can return a canonicalized spelling of the
            // panel path. Match the actual parent, never a path suffix or prefix.
            let parent = item.url.deletingLastPathComponent()
            if checkedParent != parent {
                guard try Stamp(parent).identity == sourceIdentity else { throw CopilotFailure.unsafe }
                checkedParent = parent
            }
            let stamp = try Stamp(item.url)
            guard stamp.identity.device == sourceIdentity.device, stamp.directory == (item.kind == .directory) else {
                throw CopilotFailure.unsafe
            }
            entries[item.url] = stamp
            if plan.namedFile && item.listedInode != stamp.identity.inode { throw CopilotFailure.stale }
            if let previous = plan.previous, try CopilotFileStamp(item.url) != previous.stamp { throw CopilotFailure.stale }
            guard transfer || plan.fileIntent || plan.action == .packZip || plan.action == .multiRename else { continue }
            guard let targetDevice = destination?.identity.device else { throw CopilotFailure.unsafe }
            // A watcher refresh can still be queued when Copy Now is clicked.
            guard item.listedInode == stamp.identity.inode else { throw CopilotFailure.stale }
            if !stamp.directory {
                guard let size = item.size, let modified = item.modificationDate,
                      stamp.size == size, abs(stamp.modified - modified.timeIntervalSince1970) < 0.000_001 else {
                    throw CopilotFailure.stale
                }
            }
            if stamp.directory, FileOperationService().isDirectory(target, withinOrEqualTo: item.url) {
                throw CopilotFailure.unsafe
            }
            guard plan.action != .multiRename, !plan.fileIntent || transfer else { continue }
            let child = transfer ? target.appendingPathComponent(plan.singleName ?? item.name, isDirectory: false) : nil
            try inspectTree(item.url, target: child,
                            sourceDevice: sourceIdentity.device, targetDevice: targetDevice)
        }
    }

    /// Check only the destination entries corresponding to the chosen source tree.
    /// Reject links and nested mounts before descending into a directory.
    private mutating func inspectTree(_ root: URL, target: URL?, sourceDevice: dev_t, targetDevice: dev_t) throws {
        var pending: [(URL, URL?)] = [(root, target)]
        while let (source, destination) = pending.popLast() {
            try Task.checkCancellation()
            let stamp = try Stamp(source)
            guard stamp.identity.device == sourceDevice else { throw CopilotFailure.unsafe }
            entries[source] = stamp
            if let destination, !POSIXFileSystem.isConfirmedAbsent(destination) {
                let existing = try Stamp(destination)
                guard existing.identity.device == targetDevice, existing.identity != stamp.identity,
                      existing.directory == stamp.directory else { throw CopilotFailure.unsafe }
                entries[destination] = existing
            }
            if stamp.directory {
                let children = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
                for child in children {
                    pending.append((child, destination?.appendingPathComponent(child.lastPathComponent, isDirectory: false)))
                }
            }
        }
    }
}
