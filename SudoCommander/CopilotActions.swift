import Darwin
import Foundation

/// Selection and listing captured on the main actor. Only the side and count may be
/// used in a model request. The rows, tab IDs and URLs stay in the application.
struct CopilotContext: Equatable {
    fileprivate struct Panel: Equatable {
        let listing: PanelViewModel.ComparisonContext
        let navigation: UInt64
        let selection: Set<FileItem.ID>
        let cursor: FileItem.ID?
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

    fileprivate let left: Panel
    fileprivate let right: Panel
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

    fileprivate var active: Panel { fromLeft ? left : right }
    fileprivate var opposite: Panel { fromLeft ? right : left }
    var selectionCount: Int { active.marked.count }
    var isAvailable: Bool { left.ready && right.ready && !left.recursive && !right.recursive }

    /// The next search may replace a completed result list in the active panel.
    /// No other action may consume that listing, even after the scan stops.
    fileprivate func allows(_ action: CopilotAction?) -> Bool {
        if selectionOnly { return action?.isSelectionOnly == true && active.ready && !active.recursive }
        return isAvailable || (action?.isFilenameSearch == true && active.ready && opposite.ready && !opposite.recursive)
    }

    var canQuickCopy: Bool {
        guard isAvailable, left.folder != right.folder, !active.selection.isEmpty else { return false }
        let marked = active.marked
        return marked.count == active.selection.count && marked.allSatisfy { $0.kind == .regularFile || $0.kind == .directory }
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

private struct CopilotNameChoices: Error {
    let names: [String]
}

/// Only local resolution can create an executable preview. There is deliberately
/// no initializer from model JSON, and no path or command text to interpret later.
struct CopilotPreview {
    let context: CopilotContext
    let direct: Bool
    var action: CopilotAction { plan.action }
    var argument: String { plan.argument }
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
        let initial = context(app, for: fromModel ? nil : request.localSelection)
        let action: CopilotAction?
        if case .action(let requested, _) = request { action = requested } else { action = request.localSelection }
        guard initial.allows(action) else {
            return .blocked((initial.selectionOnly ? CopilotFailure.localSelection : .local).localizedDescription)
        }
        do {
            try check(initial, in: app, for: action)
            let plan: CopilotPlan
            if case .selectName = request {
                guard !fromModel else { return .blocked(CopilotFailure.unsafe.localizedDescription) }
                plan = try await CopilotPlan.resolveName(request, in: initial)
            } else {
                plan = try CopilotPlan.resolve(request, in: initial, direct: direct)
            }
            let immediate = direct && plan.action.supportsDirect
            let snapshot = try await CopilotSnapshot.capture(context: initial, plan: plan, output: immediate ? plan.output : nil)
            try check(initial, in: app, for: plan.action)
            return .ready(CopilotPreview(context: initial, direct: immediate, plan: plan, snapshot: snapshot))
        } catch let choices as CopilotNameChoices {
            guard !Task.isCancelled, initial.matches(context(app)) else { return .blocked(CopilotFailure.stale.localizedDescription) }
            return .chooseName(choices.names)
        } catch CopilotFailure.local where initial.selectionOnly {
            return .blocked(CopilotFailure.localSelection.localizedDescription)
        } catch {
            return .blocked(error.localizedDescription)
        }
    }

    private static func check(_ expected: CopilotContext, in app: AppViewModel, for action: CopilotAction? = nil) throws {
        try Task.checkCancellation()
        guard !app.commandsBlockedBySheet, app.onboardingStepIndex == nil,
              !app.isFileOperationActive, !app.isDeepCompareActive else { throw CopilotFailure.busy }
        guard expected.allows(action), expected.matches(context(app)) else { throw CopilotFailure.stale }
    }

    /// Panel state may change during I/O or a confirmation sheet. Re-check the exact
    /// rows and both directories before handing any work to the regular commands.
    static func execute(_ preview: CopilotPreview, in app: AppViewModel) async throws -> String {
        try check(preview.context, in: app, for: preview.action)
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
        try check(preview.context, in: app, for: preview.action)
        _ = try await CopilotSnapshot.capture(context: preview.context, plan: preview.plan, matching: preview.snapshot, output: output)
        try check(preview.context, in: app, for: preview.action)
        var result: String?
        app.panelCommand { result = perform(preview, output: output, in: app) }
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

    private static func perform(_ preview: CopilotPreview, output: URL?, in app: AppViewModel) -> String {
        let panel = app.activePanel
        switch preview.action {
        case .copy, .move:
            let source = preview.fromLeft ? app.left : app.right
            let target = preview.fromLeft ? app.right : app.left
            let destination = AppViewModel.CopyMoveTarget(directory: target.currentURL, singleName: nil, createdFolderNote: nil)
            app.runLocalCopyMove(isMove: preview.action == .move, items: preview.plan.items, target: destination,
                                 source: source, dest: target, clearMarks: false,
                                 approval: { [snapshot = preview.snapshot] url, info in snapshot.matchesSource(url, info: info) })
            guard app.isFileOperationActive else { return app.statusMessage }
            preview.plan.applyRequestedMarks(to: source)
            return preview.action == .move ? String(localized: "Move started.") : String(localized: "Copy started.")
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
                                 customName: !preview.direct, checkSources: { try preview.snapshot.validateZIP(preview.context) })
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

    private static func performPanelAction(_ preview: CopilotPreview, in app: AppViewModel) -> String {
        let panel = app.activePanel
        if let key = preview.action.panelSortKey {
            panel.setSort(key)
            return preview.detail
        }
        switch preview.action {
        case .search, .quickFilter:
            // A change to recursive mode with the old query would immediately
            // scan the tree. Open an empty name field before switching modes.
            panel.clearSearch()
            panel.searchInContent = false
            panel.setSearchIncludesSubfolders(preview.action == .search)
            if let search = preview.plan.search { panel.searchQuery = search.query }
            app.performSearchCommand()
            return preview.plan.search == nil ? String(localized: "Search field requested.")
                : String(localized: "Search started for “\(preview.argument)”.")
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
}

private extension CopilotAction {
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

private enum CopilotFailure: LocalizedError {
    case local, localSelection, stale, busy, unsafe, ambiguous, missing, empty, identical, filtered, direction
    case invalidName, invalidArgument, invalidSearch, invalidZIP, noHistory, invalidNavigation, unavailableFolder, chooseFolder

    var errorDescription: String? {
        switch self {
        case .local: return String(localized: "Open two local folders and finish any recursive search first.")
        case .localSelection:
            return String(localized: "To select items, open a local folder in the active panel and clear any subfolder search.")
        case .stale: return String(localized: "The files or panels changed. Request a new preview.")
        case .busy: return String(localized: "Finish the current operation or dialog first.")
        case .unsafe: return String(localized: "Choose regular files or folders in the current list. Links and packages are excluded.")
        case .ambiguous: return String(localized: "Show one matching subfolder and open its destination in the other panel.")
        case .missing: return String(localized: "Mark the files or folders first.")
        case .empty: return String(localized: "No matching files in the current list.")
        case .identical: return String(localized: "Source and destination folders are identical")
        case .filtered: return String(localized: "Clear both filters before comparing or synchronizing folders.")
        case .direction: return String(localized: "The active panel is the destination. Activate the source panel first.")
        case .invalidSearch:
            return String(localized: "Enter a file name or extension, for example “Find README.md” or “Find *.docx”.")
        case .invalidZIP:
            return String(localized: "Use one file pattern, for example “Zip all PNG files”. Open the destination in the other panel.")
        case .invalidNavigation: return String(localized: "Enter a local folder name or path, for example “Go to ~/Downloads”.")
        case .unavailableFolder:
            return String(localized: "Cannot open this folder. Check the local path and access rights. Links and packages are excluded.")
        case .chooseFolder: return String(localized: "Select one folder or type its name or path.")
        case .invalidName: return String(localized: "Enter a single valid name without a path.")
        case .invalidArgument: return String(localized: "Only a folder name or a filename pattern is allowed for the matching action.")
        case .noHistory: return String(localized: "There is no folder in that direction.")
        }
    }
}

/// Expand only the macOS aliases whose real parents we know. Resolving all
/// symlinks would bypass the no-follow check on a path supplied by the user.
private func systemPath(_ path: String) -> String {
    if ["/tmp", "/var", "/etc"].contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return "/private" + path }
    return path
}

private struct CopilotPlan {
    let action: CopilotAction
    let fromLeft: Bool
    let items: [FileItem]
    var detail: String
    var argument: String = ""
    var output: URL?
    var navigationTarget: URL?
    var search: CopilotFilenameSearch?
    var markMatches = false
    var namedFile = false

    /// Marks are an optional result of a started operation, never its input.
    @MainActor func applyRequestedMarks(to panel: PanelViewModel) {
        guard markMatches else { return }
        panel.setSelection(panel.selection.union(items.map(\.id)))
    }

    static func resolve(_ request: CopilotRequest, in context: CopilotContext, direct: Bool) throws -> Self {
        var plan: Self
        switch request {
        case .invalid, .invalidSelection, .selectName: throw CopilotFailure.unsafe
        case .invalidSearch: throw CopilotFailure.invalidSearch
        case .invalidZIP: throw CopilotFailure.invalidZIP
        case .invalidNavigation: throw CopilotFailure.invalidNavigation
        case .navigate(let path):
            plan = try navigate(path, in: context)
        case .copyFolder(let name, let target):
            plan = try folder(name, to: target, in: context)
        case .copyMask(let mask, let destination, let markMatches):
            if let destination, (destination == .left) == context.fromLeft { throw CopilotFailure.direction }
            plan = try matching(mask, action: .copy, mark: markMatches, in: context)
        case .packMask(let mask, let markMatches):
            plan = try matching(mask, action: .packZip, mark: markMatches, in: context)
        case .selectionTransfer(let action, let destination):
            guard action == .copy || action == .move else { throw CopilotFailure.unsafe }
            guard (destination == .left) != context.fromLeft else { throw CopilotFailure.direction }
            plan = try standard(action, in: context)
        case .action(let action, let argument):
            plan = try single(action, argument: argument, context: context, direct: direct)
        }
        let source = plan.fromLeft ? context.left.folder : context.right.folder
        let destination = plan.fromLeft ? context.right.folder : context.left.folder
        if plan.action == .packZip && direct {
            plan.output = try CopilotDirect.zipTarget(sources: plan.items.map(\.url), sourceDirectory: source, destination: destination)
        }
        if [.copy, .move, .packZip, .sync].contains(plan.action) {
            plan.detail += "\n\(source.path)\n→ \((plan.output ?? destination).path)"
        }
        return plan
    }

    private static func single(_ action: CopilotAction, argument: String, context: CopilotContext, direct: Bool) throws -> Self {
        switch action {
        case .markMask:
            return try matching(argument, action: .markMask, in: context)
        case .newFolder:
            guard (!direct && argument.isEmpty) || CopilotParser.validFolderName(argument) else { throw CopilotFailure.invalidName }
            let folder = context.active.folder
            let url = argument.isEmpty ? nil : folder.appendingPathComponent(argument, isDirectory: true)
            return Self(action: action, fromLeft: context.fromLeft, items: [], detail: (url ?? folder).path,
                        argument: argument, output: url)
        case .search, .quickFilter:
            guard !argument.isEmpty else { return try standard(action, in: context) }
            guard let search = CopilotFilenameSearch(argument) else { throw CopilotFailure.invalidSearch }
            let folder = context.active.folder.lastPathComponent
            let detail = action == .search
                ? String(localized: "Find “\(argument)” in “\(folder)” and its subfolders.")
                : String(localized: "Find “\(argument)” in “\(folder)” only.")
            return Self(action: action, fromLeft: context.fromLeft, items: [], detail: detail, argument: argument, search: search)
        default:
            guard argument.isEmpty else { throw CopilotFailure.invalidArgument }
            return try standard(action, in: context)
        }
    }

    /// Only typed requests supply a path. A bare menu command requires one actual
    /// directory row, never the first row as a fallback for a missing cursor.
    private static func navigate(_ path: String?, in context: CopilotContext) throws -> Self {
        let panel = context.active
        let target: URL
        var rows: [FileItem] = []
        if let path {
            target = try destination(path, relativeTo: panel.folder)
            let key = target.path
            if target.deletingLastPathComponent().path == panel.folder.path,
               let row = panel.items.first(where: { !$0.isParentEntry && $0.id == key }) {
                guard row.kind == .directory else { throw CopilotFailure.unavailableFolder }
                rows = [row]
            }
        } else {
            guard panel.selection.count <= 1, let id = panel.selection.first ?? panel.cursor,
                  let row = panel.items.first(where: { $0.id == id }),
                  row.kind == .directory else { throw CopilotFailure.chooseFolder }
            target = row.url
            rows = [row]
        }
        return Self(action: .openFolder, fromLeft: context.fromLeft, items: rows, detail: target.path, navigationTarget: target)
    }

    /// Keep relative paths anchored at the active tab. Do not involve the process
    /// working directory, shell, URL handlers or the remote connection parser.
    private static func destination(_ path: String, relativeTo folder: URL) throws -> URL {
        var url = path.hasPrefix("/") ? URL(fileURLWithPath: "/", isDirectory: true) : folder
        var parts = path.split(separator: "/")[...]
        if !path.hasPrefix("/"), parts.first == "~" {
            url = FileManager.default.homeDirectoryForCurrentUser
            parts.removeFirst()
        }
        // Only leading parents are unambiguous. Never collapse a potentially
        // missing or linked component in a path such as "Alias/../Notes".
        var descending = false
        for part in parts where part != "." {
            if part == ".." {
                guard !descending else { throw CopilotFailure.invalidNavigation }
                guard url.path != "/" else { throw CopilotFailure.noHistory }
                url.deleteLastPathComponent()
            } else {
                descending = true
                url.appendPathComponent(String(part), isDirectory: true)
            }
        }
        if path.hasPrefix("/") || ["/tmp", "/var", "/etc"].contains(url.path) {
            return URL(fileURLWithPath: systemPath(url.path), isDirectory: true)
        }
        return url
    }

    private static func folder(_ name: String, to target: String, in context: CopilotContext) throws -> Self {
        let leftMatches = context.left.folder.lastPathComponent.caseInsensitiveCompare(target) == .orderedSame
        let rightMatches = context.right.folder.lastPathComponent.caseInsensitiveCompare(target) == .orderedSame
        guard leftMatches != rightMatches else { throw CopilotFailure.ambiguous }
        let source = rightMatches ? context.left : context.right
        let destination = rightMatches ? context.right : context.left
        let matches = source.items.filter { $0.kind == .directory && $0.name.caseInsensitiveCompare(name) == .orderedSame }
        guard matches.count == 1, let item = matches.first else { throw CopilotFailure.ambiguous }
        let detail = String(localized: "Folder “\(item.name)” with contents → \(destination.folder.lastPathComponent)")
        return Self(action: .copy, fromLeft: rightMatches, items: [item], detail: detail)
    }

    /// Keep a potentially large visible listing off the main actor. Only a
    /// single result may become executable, even when direct mode is on.
    static func resolveName(_ request: CopilotRequest, in context: CopilotContext) async throws -> Self {
        guard case .selectName(let name, let fallbackMask, let exact) = request else { throw CopilotFailure.invalidArgument }
        // An article can be part of a real name, e.g. "The Report.pdf".
        // Try the complete input first, before interpreting sentence fragments.
        var matches = try namedFiles(name, exact: exact, in: context)
        if !exact && matches.isEmpty {
            let shorter = name.replacingOccurrences(of: #"^(?:(?:den|die|das|the)\s+)?(?:(?:datei|file)\s+)?"#,
                                                     with: "", options: [.regularExpression, .caseInsensitive])
            if !shorter.isEmpty && shorter != name { matches = try namedFiles(shorter, exact: false, in: context) }
        }
        guard let item = matches.first else {
            if let fallbackMask { return try matching(fallbackMask, action: .markMask, in: context) }
            throw CopilotFailure.empty
        }
        guard matches.count == 1 else { throw CopilotNameChoices(names: matches.map(\.name)) }
        return Self(action: .markMask, fromLeft: context.fromLeft, items: [item],
                    detail: String(localized: "Select “\(item.name)”"), namedFile: true)
    }

    private static func namedFiles(_ name: String, exact: Bool, in context: CopilotContext) throws -> [FileItem] {
        let query = CopilotFileName(name)
        var matches: [FileItem] = []
        for item in context.active.items where item.kind == .regularFile {
            try Task.checkCancellation()
            if item.name.utf8.elementsEqual(name.utf8) && (exact || name.contains(".")) { return [item] }
            if !exact && query.matches(item.name) { matches.append(item) }
        }
        return matches
    }

    private static func matching(_ mask: String, action: CopilotAction, mark: Bool = false, in context: CopilotContext) throws -> Self {
        guard CopilotParser.validMask(mask) else { throw CopilotFailure.invalidArgument }
        let items = context.active.items.filter { $0.kind == .regularFile && PatternSelection.matches($0, patterns: [mask]) }
        guard !items.isEmpty else { throw CopilotFailure.empty }
        let detail: String
        if mark && action == .packZip {
            detail = String(localized: "Mark and zip visible files matching “\(mask)” · \(items.count)")
        } else if mark && action == .copy {
            detail = String(localized: "Mark and copy visible files matching “\(mask)” · \(items.count)")
        } else {
            detail = String(localized: "Visible files matching “\(mask)” · \(items.count)")
        }
        return Self(action: action, fromLeft: context.fromLeft, items: items, detail: detail,
                    argument: action == .copy ? "" : mask, markMatches: mark)
    }

    private static func standard(_ action: CopilotAction, in context: CopilotContext) throws -> Self {
        let panel = context.active
        var items: [FileItem] = []
        let detail: String
        switch action {
        case .copy, .move, .packZip, .multiRename:
            items = panel.marked
            guard !items.isEmpty, items.count == panel.selection.count else { throw CopilotFailure.missing }
            guard items.allSatisfy({ $0.kind == .regularFile || $0.kind == .directory }) else { throw CopilotFailure.unsafe }
            detail = items.count == 1 ? items[0].name : String(localized: "\(items.count) items selected")
        case .markMask, .newFolder: throw CopilotFailure.unsafe
        case .compare, .sync:
            guard !context.left.filtered, !context.right.filtered else { throw CopilotFailure.filtered }
            detail = action == .compare
                ? String(localized: "Compare names, types and sizes. Differences replace the current selection.")
                : String(localized: "Review differences and direction in the synchronization dialog.")
        case .selectAll, .invert:
            items = panel.items.filter { $0.kind == .regularFile || (action == .selectAll && $0.kind == .directory) }
            guard !items.isEmpty else { throw CopilotFailure.empty }
            detail = action == .selectAll ? String(localized: "Visible files and folders · \(items.count)")
                : String(localized: "Visible files · \(items.count)")
        case .unmark:
            detail = String(localized: "\(context.selectionCount) items selected")
        default:
            return try panelAction(action, in: context)
        }
        return Self(action: action, fromLeft: context.fromLeft, items: items, detail: detail)
    }

    private static func panelAction(_ action: CopilotAction, in context: CopilotContext) throws -> Self {
        let panel = context.active
        var plan = Self(action: action, fromLeft: context.fromLeft, items: [], detail: panel.folder.path)
        if let key = action.panelSortKey {
            let ascending = panel.sortKey != key || !panel.ascending
            let direction = ascending ? String(localized: "Ascending") : String(localized: "Descending")
            plan.detail = "\(action.title) · \(direction)"
            return plan
        }
        switch action {
        case .showFolderRight, .showFolderLeft:
            let left = action == .showFolderRight
            return Self(action: action, fromLeft: left, items: [], detail: (left ? context.left : context.right).folder.path)
        case .openFolder:
            return try navigate(nil, in: context)
        case .swapTabs:
            plan.detail = "\(context.left.folder.path)\n↔ \(context.right.folder.path)"
        case .up, .back, .forward:
            let target = action == .up ? panel.parent : (action == .back ? panel.back : panel.forward)
            guard let target else { throw CopilotFailure.noHistory }
            guard target.isFileURL else { throw CopilotFailure.local }
            plan.navigationTarget = target
            plan.detail = target.path
        case .search:
            plan.detail = String(localized: "Start an empty filename search including subfolders.")
        case .quickFilter:
            plan.detail = String(localized: "Start an empty filename filter in this folder only.")
        case .showHidden, .hideHidden:
            plan.detail = String(localized: "Applies to both panels.")
        case .newTab, .refresh: break
        default: throw CopilotFailure.unsafe
        }
        return plan
    }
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
        try inspectItems(context, plan: plan, transfer: transfer)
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
            guard transfer || plan.action == .packZip || plan.action == .multiRename else { continue }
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
            guard plan.action != .multiRename else { continue }
            try inspectTree(item.url, target: transfer ? target.appendingPathComponent(item.name, isDirectory: false) : nil,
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
