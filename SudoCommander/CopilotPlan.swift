import Foundation

enum CopilotFailure: LocalizedError {
    case singleFile, copySource
    case incompleteSearch, staleSearch, identicalSearchDestination
    case local, localSelection, stale, busy, unsafe, ambiguous, missing, empty, identical, filtered, direction
    case invalidName, invalidArgument, invalidSearch, invalidZIP, noHistory, invalidNavigation, unavailableFolder, chooseFolder

    var errorDescription: String? {
        switch self {
        case .identicalSearchDestination:
            return String(localized: "Both panels show the same folder. Open a different folder on the other side for the ZIP.")
        case .staleSearch:
            return String(localized: "The last search changed. Run it again or explicitly ask to zip the marked files.")
        case .incompleteSearch:
            return String(localized: "Search incomplete. Run it again or narrow the search before creating a ZIP.")
        case .local: return String(localized: "Open two local folders and finish any recursive search first.")
        case .localSelection:
            return String(localized: "To select items, open a local folder in the active panel and clear any subfolder search.")
        case .stale: return String(localized: "The files or panels changed. Request a new preview.")
        case .busy: return String(localized: "Finish the current operation or dialog first.")
        case .unsafe: return String(localized: "Choose regular files or folders in the current list. Links and packages are excluded.")
        case .ambiguous: return String(localized: "Show one matching subfolder and open its destination in the other panel.")
        case .missing: return String(localized: "Mark the files or folders first.")
        case .singleFile: return String(localized: "Place the cursor on one file or mark exactly one file to copy.")
        case .copySource: return String(localized: "Move the cursor to a file or press Space to mark several items.")
        case .empty: return String(localized: "No matching files in the current list.")
        case .identical: return String(localized: "Source and destination folders are identical")
        case .filtered: return String(localized: "Clear both filters before comparing or synchronizing folders.")
        case .direction: return String(localized: "The active panel is the destination. Activate the source panel first.")
        case .invalidSearch:
            return String(localized: "Enter a file name or extension, for example “Find README.md” or “Find *.docx”.")
        case .invalidZIP:
            return String(localized: "Zip marked items or visible matches? Try “Zip the files” or “Find Kanban and zip them”.")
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

struct CopilotPlan {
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
    var searchResults = false
    var previous: CopilotFileResult?
    var singleName: String?
    var fileIntent = false

    /// Marks are an optional result of a started operation, never its input.
    @MainActor func applyRequestedMarks(to panel: PanelViewModel) {
        guard markMatches else { return }
        panel.setSelection(panel.selection.union(items.map(\.id)))
    }

    static func resolve(_ request: CopilotRequest, in context: CopilotContext, direct: Bool) throws -> Self {
        var plan = try makePlan(request, in: context, direct: direct)
        let source = plan.fromLeft ? context.left.folder : context.right.folder
        let destination = plan.fromLeft ? context.right.folder : context.left.folder
        if plan.action == .packZip && direct {
            plan.output = try CopilotDirect.zipTarget(sources: plan.items.map(\.url), sourceDirectory: source, destination: destination)
        }
        if !plan.fileIntent && [.copy, .move, .packZip, .sync].contains(plan.action) {
            plan.detail += "\n\(source.path)\n→ \((plan.output ?? destination).path)"
        }
        return plan
    }

    private static func makePlan(_ request: CopilotRequest, in context: CopilotContext, direct: Bool) throws -> Self {
        switch request {
        case .file(let intent, let previous): return try intent.plan(in: context, previous: previous)
        case .invalid, .invalidSelection, .invalidSearch, .selectName: throw CopilotFailure.unsafe
        case .invalidZIP: throw CopilotFailure.invalidZIP
        case .invalidNavigation: throw CopilotFailure.invalidNavigation
        case .navigate(let path):
            return try navigate(path, in: context)
        case .copyFolder, .copyActiveFolder, .copyFromPanel, .copyChosenFolder: return try folderCopy(request, in: context)
        case .copyCurrent(_, let destination), .copyMask(_, let destination, _):
            return try localCopy(request, to: destination, in: context)
        case .packMask(let mask, let markMatches):
            return try matching(mask, action: .packZip, mark: markMatches, in: context)
        case .packSearch(let search):
            let items = context.active.items.filter(search.matches)
            guard !items.isEmpty else { throw CopilotFailure.empty }
            return Self(action: .packZip, fromLeft: context.fromLeft, items: items,
                        detail: search.detail(count: items.count), argument: search.term)
        case .selectionTransfer(let action, let destination):
            guard action == .copy || action == .move else { throw CopilotFailure.unsafe }
            guard (destination == .left) != context.fromLeft else { throw CopilotFailure.direction }
            return try standard(action, in: context)
        case .action(let action, let argument):
            return try single(action, argument: argument, context: context, direct: direct)
        case .searchSuggestion(let action, let argument, let mode):
            return try searchPlan(action, argument: argument, mode: mode, context: context)
        }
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
            return try searchPlan(action, argument: argument, mode: nil, context: context)
        default:
            guard argument.isEmpty else { throw CopilotFailure.invalidArgument }
            return try standard(action, in: context)
        }
    }

    private static func searchPlan(_ action: CopilotAction, argument: String, mode: CopilotSearchMode?,
                                   context: CopilotContext) throws -> Self {
        guard action.isFilenameSearch, let search = CopilotFilenameSearch(argument, suggestion: mode) else {
            throw CopilotFailure.invalidSearch
        }
        let folder = context.active.folder.lastPathComponent
        let detail = action == .search
            ? String(localized: "Find “\(argument)” in “\(folder)” and its subfolders.")
            : String(localized: "Find “\(argument)” in “\(folder)” only.")
        return Self(action: action, fromLeft: context.fromLeft, items: [], detail: detail, argument: argument, search: search)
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

    private static func localCopy(_ request: CopilotRequest, to destination: PanelSide?, in context: CopilotContext) throws -> Self {
        if let destination, (destination == .left) == context.fromLeft { throw CopilotFailure.direction }
        if case .copyMask(let mask, _, let markMatches) = request {
            return try matching(mask, action: .copy, mark: markMatches, in: context)
        }
        guard case .copyCurrent(let singleFile, _) = request else { throw CopilotFailure.unsafe }
        if let file = context.cursorFileForCopy {
            return Self(action: .copy, fromLeft: context.fromLeft, items: [file], detail: file.name)
        }
        if singleFile && (context.active.selection.count != 1 || context.active.marked.first?.kind != .regularFile) {
            throw CopilotFailure.singleFile
        }
        guard !context.active.selection.isEmpty else { throw CopilotFailure.copySource }
        return try standard(.copy, in: context)
    }

    private static func folderCopy(_ request: CopilotRequest, in context: CopilotContext) throws -> Self {
        switch request {
        case .copyFromPanel(let name, let source):
            return try folder(name, fromLeft: source == .left, in: context)
        case .copyChosenFolder(let id):
            guard let item = context.active.items.first(where: { $0.id == id }), !item.isParentEntry, item.kind == .directory
            else { throw CopilotFailure.stale }
            return folderPlan(item, fromLeft: context.fromLeft, in: context)
        case .copyFolder(let name, let target):
            let left = context.left.folder.lastPathComponent.caseInsensitiveCompare(target) == .orderedSame
            let right = context.right.folder.lastPathComponent.caseInsensitiveCompare(target) == .orderedSame
            guard left != right else { throw CopilotFailure.ambiguous }
            return try folder(name, fromLeft: right, in: context)
        case .copyActiveFolder(let name, let destination, let sentenceEnd):
            if let destination, (destination == .left) == context.fromLeft { throw CopilotFailure.direction }
            if let name { return try folder(name, fromLeft: context.fromLeft, in: context, sentenceEnd: sentenceEnd) }
            let marked = context.active.marked
            guard marked.count == 1, marked[0].kind == .directory else { throw CopilotFailure.chooseFolder }
            return try standard(.copy, in: context)
        default: throw CopilotFailure.unsafe
        }
    }

    private static func folder(_ name: String, fromLeft: Bool, in context: CopilotContext, sentenceEnd: Bool = false) throws -> Self {
        let source = fromLeft ? context.left : context.right
        var matches = source.items.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        if matches.isEmpty, sentenceEnd {
            let stem = String(name.dropLast())
            matches = source.items.filter { $0.name.caseInsensitiveCompare(stem) == .orderedSame }
        }
        guard matches.count == 1, let item = matches.first, item.kind == .directory, !item.isParentEntry else {
            throw CopilotFailure.ambiguous
        }
        return folderPlan(item, fromLeft: fromLeft, in: context)
    }

    private static func folderPlan(_ item: FileItem, fromLeft: Bool, in context: CopilotContext) -> Self {
        let destination = fromLeft ? context.right : context.left
        let detail = String(localized: "Folder “\(item.name)” with contents → \(destination.folder.lastPathComponent)")
        return Self(action: .copy, fromLeft: fromLeft, items: [item], detail: detail)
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
        case .viewFile, .editFile, .renameFile, .switchPanel:
            return try CopilotFileIntent(menu: action).plan(in: context, previous: nil)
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
