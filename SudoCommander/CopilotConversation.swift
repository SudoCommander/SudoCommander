import SwiftUI

/// Only plain questions already sent to this model and their checked replies.
/// Never reconstruct a prompt from the on-screen log (which includes local paths).
struct CopilotTurn {
    let question: String
    let answer: String

    var fits: Bool { question.utf8.count + answer.utf8.count <= 4096 }
}

@MainActor
struct CopilotDialogue {
    private struct Scope: Equatable {
        var side: PanelSide
        let left, right: PanelViewModel.ComparisonContext
        let leftNavigation, rightNavigation: UInt64

        @MainActor init(_ app: AppViewModel) {
            side = app.activeSide
            left = app.left.comparisonContext
            right = app.right.comparisonContext
            leftNavigation = app.left.navigationIntentGeneration
            rightNavigation = app.right.navigationIntentGeneration
        }
    }

    private var scope: Scope?
    private var history: [CopilotTurn] = []
    private(set) var filename: CopilotFilename?
    private var filenameContext: CopilotContext?
    private(set) var pendingCopy: CopilotRequest?

    mutating func cancelCopy() { pendingCopy = nil }

    mutating func beginAction(_ action: CopilotAction?) {
        if action?.isSelectionOnly == true, pendingCopy != nil { history = [] } else { self = Self() }
    }

    func updatedMarks(_ watched: CopilotContext?, in app: AppViewModel) -> CopilotContext? {
        guard let watched, pendingCopy != nil, scope == Scope(app) else { return nil }
        let current = CopilotActions.context(app)
        return watched.changedOnlyMarks(in: current) ? current : nil
    }

    mutating func changedFilenameSelection(in app: AppViewModel) -> CopilotContext? {
        guard let filename, let previous = filenameContext else { return nil }
        let current = CopilotActions.context(app)
        guard previous != current else { return nil }
        filenameContext = current
        guard filename.tab == app.activePanel.activeTabID, previous.changedOnlyMarks(in: current) || previous.fromLeft != current.fromLeft
        else { return nil }
        return current
    }

    mutating func observe(_ app: AppViewModel, side: PanelSide? = nil) {
        guard let scope else { return }
        let current = Scope(app)
        guard scope != current || side.map({ $0 != scope.side }) == true else { return }
        // A newly created ZIP may be visible in the other panel. Only a
        // previously identified file may survive one switch to that panel.
        var switched = scope
        switched.side = current.side
        if scope.side != current.side, switched == current, filename?.tab == app.activePanel.activeTabID {
            history = []
            pendingCopy = nil
            self.scope = current
        } else { self = Self() }
    }

    /// Remember only an explicit user request that needs marks. A named folder
    /// already has a unique source or is blocked and must never fall back to marks.
    mutating func rememberCopy(_ request: CopilotRequest?, context: CopilotContext, in app: AppViewModel) {
        observe(app)
        // A visible cursor file was already eligible. A failed disk check
        // cannot be fixed by turning this row into a mark.
        if case .copyCurrent = request, context.cursorFileForCopy != nil { pendingCopy = nil; return }
        // A rejected mark (e.g. the destination itself) can still be corrected
        // in the original panels. Keep the question, never the rejected preview.
        if pendingCopy != nil, request == pendingCopy, context.isAvailable { return }
        pendingCopy = nil
        guard context.isAvailable else { return }
        switch request {
        case .action(.copy, ""), .copyActiveFolder(nil, nil, _), .copyCurrent(false, nil): break
        case .selectionTransfer(.copy, let target), .copyActiveFolder(nil, let target?, _), .copyCurrent(false, let target?):
            guard target != app.activeSide else { return }
        default: return
        }
        if context.selectionCount > 0 {
            guard case .copyActiveFolder = request, Self.needsFolder(app.activePanel, in: context) else { return }
        }
        scope = Scope(app)
        pendingCopy = request
    }

    mutating func begin(_ text: String, adviceOnly: Bool, draft: CopilotDraftScope, in app: AppViewModel) {
        observe(app)
        filename = nil
        filenameContext = nil
        scope = Scope(app)
        pendingCopy = nil
        // Capture at send time. Marking an item during the reply is expected.
        if adviceOnly, case .bound(let context) = draft, context.matches(CopilotActions.context(app)) {
            rememberCopy(CopilotParser.parse(text), context: context, in: app)
        }
    }

    mutating func prepare(_ input: inout CopilotModelInput, in app: AppViewModel) {
        observe(app)
        if !input.adviceOnly { input.history = history }
    }

    mutating func record(_ input: CopilotModelInput, reply: CopilotReply, original: CopilotContext?, in app: AppViewModel,
                         previous: CopilotFileResult? = nil) {
        observe(app)
        guard scope != nil, case .answer(let answer, let offers) = reply, offers.isEmpty else {
            self = Self()
            return
        }
        if input.adviceOnly {
            // A text-only request never becomes part of a later model prompt.
            history = []
        } else {
            let turn = CopilotTurn(question: input.prompt, answer: answer)
            history = turn.fits ? Array((input.history + [turn]).suffix(3)) : []
            if let original, original.matches(CopilotActions.context(app)) {
                filename = CopilotFilename(question: input.prompt, answer: answer, panel: app.activePanel,
                                            peer: app.inactivePanel, previous: previous)
                if filename != nil { filenameContext = original }
            }
        }
    }

    /// Highlighting is not a mark. Offer to mark this particular cursor row
    /// only when it is eligible and no existing selection would be changed.
    struct MissingMark: Equatable, Identifiable {
        let id: UUID
        let context: CopilotContext
        let item: FileItem?
        let folderOnly: Bool
        let folders: [FileItem]
        let markCount: Int
        let markedFolders: Int
        let markedDestination: Bool

        @MainActor init(_ app: AppViewModel, folderOnly: Bool, revision: UUID) {
            id = revision
            let snapshot = CopilotActions.context(app)
            context = snapshot
            let panel = app.activePanel
            let marks = panel.items.filter { !$0.isParentEntry && panel.selection.contains($0.id) }
            markCount = marks.count
            // Only filter obvious self-copies here. Preview still validates
            // actual filesystem identities and checks the entire source tree.
            func candidate(_ item: FileItem) -> Bool {
                item.kind == .directory && !item.isParentEntry && !item.isRecursiveSearchResult
                    && !snapshot.enclosesDestination(item)
            }
            let marked = marks.filter(candidate)
            markedFolders = marked.count
            markedDestination = marks.count == 1 && marks.first?.kind == .directory && marked.isEmpty
            self.folderOnly = folderOnly
            let cursor = panel.cursorItem
            if panel.selection.isEmpty, let cursor, panel.cursorID == cursor.id,
               !cursor.isParentEntry, candidate(cursor) || (!folderOnly && cursor.kind == .regularFile) {
                item = cursor
                folders = []
            } else {
                item = nil
                folders = folderOnly && marked.isEmpty ? panel.items.filter(candidate) : marked
            }
        }

        var title: String {
            if item != nil { return String(localized: "Mark and Review Copy") }
            return folders.isEmpty ? String(localized: "Go to File Panel") : String(localized: "Choose Folder…")
        }

        var hint: String {
            if let item {
                return String(localized: "“\(item.name)” is highlighted in blue. A mark turns it orange. Review before copying.")
            }
            guard folderOnly else { return String(localized: "In the file panel, press Space to mark items in orange.") }
            if folders.isEmpty {
                return String(localized: "No folder here can be copied to the other panel. Check the source and destination.")
            }
            if markedDestination {
                return String(localized: "The marked folder is the destination or contains it. Choose another folder.")
            }
            if markCount == 1 {
                return String(localized: "You marked a file. Which folder do you want to copy instead?")
            }
            if markCount > 1 {
                if markCount == markedFolders {
                    return String(localized: "\(markCount) folders are marked. Which one do you want to copy?")
                }
                return String(localized: "\(markCount) items are marked. Choose one folder to copy.")
            }
            return String(localized: "Choose a folder here or press Space in the file panel to mark one in orange.")
        }
    }

    private static func needsFolder(_ panel: PanelViewModel, in context: CopilotContext) -> Bool {
        let marks = panel.items.filter { !$0.isParentEntry && panel.selection.contains($0.id) }
        guard marks.count == 1, let folder = marks.first, folder.kind == .directory else { return true }
        return context.enclosesDestination(folder)
    }

    func suggestion(in app: AppViewModel, revision: UUID) -> MissingMark? {
        guard let pendingCopy, scope == Scope(app) else { return nil }
        if case .copyActiveFolder = pendingCopy {
            guard Self.needsFolder(app.activePanel, in: CopilotActions.context(app)) else { return nil }
            return MissingMark(app, folderOnly: true, revision: revision)
        }
        if case .copyCurrent = pendingCopy {
            guard let cursor = app.activePanel.cursorItem, app.activePanel.cursorID == cursor.id,
                  cursor.kind == .directory else { return nil }
        }
        return app.activePanel.selection.isEmpty ? MissingMark(app, folderOnly: false, revision: revision) : nil
    }

    func review(_ offer: MissingMark, folder: FileItem?, in app: AppViewModel) -> CopilotRequest? {
        guard let pendingCopy, offer.context.isAvailable, offer == suggestion(in: app, revision: offer.id) else { return nil }
        if let folder {
            guard case .copyActiveFolder(nil, _, _) = pendingCopy, offer.folders.contains(folder) else { return nil }
            return .copyChosenFolder(folder.id)
        }
        guard let item = offer.item else { return nil }
        app.panelCommand { app.activePanel.toggleSelectionAtCursor() }
        return app.activePanel.selection == [item.id] ? pendingCopy : nil
    }

    mutating func followUp(_ text: String, in app: AppViewModel, revision: UUID) -> (request: CopilotRequest?, missing: MissingMark?) {
        observe(app)
        guard let pendingCopy else { return (nil, nil) }
        let reply = text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".! "))
        guard ["ist markiert", "jetzt markiert", "hab ich markiert", "habe ich markiert", "ist ausgewählt",
               "marked", "it's marked", "it’s marked", "it is marked", "i marked it", "selected"].contains(reply)
        else { return (nil, nil) }
        if let missing = suggestion(in: app, revision: revision) { return (nil, missing) }
        return (pendingCopy, nil)
    }
}

/// A search can survive cursor or sort changes. A different folder needs review.
struct CopilotSearchScope: Equatable {
    let side: PanelSide
    let tab: FilePanelTab.ID
    let folder: URL
    let navigation: UInt64

    @MainActor init(_ app: AppViewModel) {
        side = app.activeSide
        let panel = app.activePanel
        tab = panel.comparisonContext.tab
        folder = panel.currentURL
        navigation = panel.navigationIntentGeneration
    }
}

/// A local reference to one search, not chat history for a model. The same
/// query run a second time has a different generation and cannot inherit it.
struct CopilotSearchMemory {
    var messageID: UUID
    let term: String
    let root: URL
    let sameDestination: Bool
    private let side: PanelSide
    private let source: PanelViewModel.ComparisonContext
    private let destination: PanelViewModel.ComparisonContext
    private let sourceNavigation: UInt64
    private let destinationNavigation: UInt64
    private let generation: UInt64
    private let query: String
    private(set) var matches: [FileItem]?
    private(set) var stale = false
    private(set) var incomplete = false
    var proposedTarget: URL?

    var destinationSide: String { side == .left ? String(localized: "Right") : String(localized: "Left") }

    var summary: String? {
        guard let matches else { return nil }
        let ext = term.dropFirst(2).uppercased()
        if term.hasPrefix("*."), !ext.isEmpty, ext.allSatisfy({ $0.isLetter || $0.isNumber }) {
            return matches.count == 1 ? String(localized: "1 \(ext) file found.")
                : String(localized: "\(matches.count) \(ext) files found.")
        }
        return matches.count == 1 ? String(localized: "1 file found for “\(term)”.")
            : String(localized: "Search results for “\(term)” · \(matches.count) files")
    }

    func availableTarget(for files: [FileItem]) async throws -> URL {
        let base = try Self.archiveTarget(files, term: term, root: root, destination: destination.folder)
        return try await Self.availableTarget(base)
    }

    /// Pick one free name before showing the button. Execution must use
    /// exactly that name or fail if another process claimed it meanwhile.
    static func availableTarget(_ suggested: URL) async throws -> URL {
        let directory = suggested.deletingLastPathComponent()
        let task = Task.detached(priority: .userInitiated) {
            let folder = try CopilotDirectory(directory)
            let stem = suggested.deletingPathExtension().lastPathComponent
            for number in 1...999 {
                try Task.checkCancellation()
                let name = number == 1 ? suggested.lastPathComponent : "\(stem) \(number).zip"
                guard CopilotParser.validFolderName(name) else { throw CopilotFailure.invalidName }
                var info = stat()
                if fstatat(folder.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                    guard errno == ENOENT else { throw POSIXFileSystemError(code: errno, message: name) }
                    try folder.check()
                    return directory.appendingPathComponent(name, isDirectory: false)
                }
            }
            throw POSIXFileSystemError(code: EEXIST, message: suggested.lastPathComponent)
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    static func archiveTarget(_ items: [FileItem], term: String, root: URL, destination: URL) throws -> URL {
        if term.hasPrefix("*."), items.count > 1 {
            let ext = term.dropFirst(2).uppercased()
            let name = String(localized: "\(ext) Files.zip")
            if !ext.isEmpty, ext.allSatisfy({ $0.isLetter || $0.isNumber }), CopilotParser.validFolderName(name) {
                return destination.appendingPathComponent(name, isDirectory: false)
            }
        }
        if items.count == 1, items.first?.name.unicodeScalars.contains("\u{200D}") == true {
            return destination.appendingPathComponent(String(localized: "Search Results.zip"), isDirectory: false)
        }
        return try CopilotDirect.zipTarget(sources: items.map(\.url), sourceDirectory: root, destination: destination)
    }

    @MainActor init?(_ preview: CopilotPreview, messageID: UUID, app: AppViewModel) {
        let active = app.activePanel
        guard let query = preview.searchQuery, active.searchQuery == query, active.isSearching,
              (app.activeSide == .left) == preview.fromLeft else { return nil }
        self.messageID = messageID
        self.query = query
        term = preview.argument
        root = active.currentURL
        sameDestination = Self.identicalFolders(in: app)
        side = app.activeSide
        source = active.comparisonContext
        destination = app.inactivePanel.comparisonContext
        sourceNavigation = active.navigationIntentGeneration
        destinationNavigation = app.inactivePanel.navigationIntentGeneration
        generation = active.recursiveSearchGeneration
        _ = update(in: app)
    }

    @MainActor static func identicalFolders(in app: AppViewModel) -> Bool {
        if app.left.currentURL.standardizedFileURL.path == app.right.currentURL.standardizedFileURL.path { return true }
        guard let left = app.left.directoryWatcher?.identity, let right = app.right.directoryWatcher?.identity else { return false }
        return left == right
    }

    @MainActor private func valid(in app: AppViewModel) -> Bool {
        let active = app.activePanel
        return !stale && app.activeSide == side && active.comparisonContext == source
            && app.inactivePanel.comparisonContext == destination
            && active.navigationIntentGeneration == sourceNavigation
            && app.inactivePanel.navigationIntentGeneration == destinationNavigation
            && active.recursiveSearchGeneration == generation && active.searchQuery == query
            && !active.listingFailed
    }

    @MainActor private func complete(_ panel: PanelViewModel) -> Bool {
        !panel.isLoading && !panel.isSearchingRecursively && panel.contentScanRemaining == 0 && panel.hasCurrentListing
    }

    @MainActor mutating func update(in app: AppViewModel, switchedTo: PanelSide? = nil) -> Bool {
        guard !stale else { return false }
        if switchedTo.map({ $0 != side }) == true || !valid(in: app) {
            matches = nil
            stale = true
            return true
        }
        guard complete(app.activePanel) else { return false }
        let panel = app.activePanel
        let files = panel.items.filter { $0.kind == .regularFile && !$0.isParentEntry }
        if let matches {
            guard matches != files else { return false }
            if matches.count == files.count && Set(matches) == Set(files) {
                self.matches = files
            } else {
                self.matches = nil
                stale = true
            }
            return true
        }
        incomplete = panel.recursiveSearchStopped || panel.searchResultsCapped || panel.searchSkippedErrors > 0
            || panel.errorMessage != nil
        matches = files
        return true
    }

    @MainActor func files(in app: AppViewModel, preferMarks: Bool) throws -> [FileItem] {
        guard valid(in: app) else { throw CopilotFailure.staleSearch }
        guard complete(app.activePanel), let matches else { throw CopilotFailure.busy }
        guard !incomplete else { throw CopilotFailure.incompleteSearch }
        let visible = app.activePanel.items.filter { $0.kind == .regularFile && !$0.isParentEntry }
        guard matches.count == visible.count, matches == visible || Set(matches) == Set(visible) else {
            throw CopilotFailure.staleSearch
        }
        let selection = app.activePanel.selection
        if preferMarks && !selection.isEmpty {
            let marked = matches.filter { selection.contains($0.id) }
            guard marked.count == selection.count else { throw CopilotFailure.stale }
            return marked
        }
        return matches
    }
}

extension CopilotParser {
    enum ArchiveReference { case previous, results, marked }

    static func archiveReference(_ text: String) -> ArchiveReference? {
        guard text.utf8.count <= 1024 else { return nil }
        if explicitlyMarkedZIP(text) { return .marked }
        let normalized = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = #"^(?:bitte +|please +)?(?:(?:kannst du|könntest du|could you|can you) +(?:(?:bitte|please) +)?)?"#
        let zip = #"(?:verpacke?|packe?|komprimiere?|zippe?|zip|compress) +"#
        let suffix = #"(?: +(?:in|als|zu|into|as) +(?:(?:ein|eine|a|one) +)?zip(?:[ -]?(?:datei|archiv|file|archive))?)?[.!?]?$"#
        let hits = #"(?:(?:die |diese |alle )?(?:suchergebnisse|treffer|gefundenen dateien)|(?:the |these |all )?(?:search )?results)"#
        if normalized.range(of: prefix + zip + hits + suffix, options: .regularExpression) != nil { return .results }
        let previous = #"(?:sie|diese|(?:die|diese) +dateien|them|(?:the|these|those) +files)"#
        if normalized.range(of: prefix + zip + previous + suffix, options: .regularExpression) != nil { return .previous }
        let verbLast = #" +(?:zippen|komprimieren|als +zip +(?:packen|speichern)|verpacken)[.!?]?$"#
        if normalized.range(of: prefix + hits + verbLast, options: .regularExpression) != nil { return .results }
        if normalized.range(of: prefix + previous + verbLast, options: .regularExpression) != nil { return .previous }
        let create = #"(?:erstelle?|erzeuge?|mache?) +daraus +(?:ein +|eine +)?zip(?:[ -]?(?:datei|archiv))?"#
        let english = #"(?:create|make) +(?:a +)?zip(?: (?:file|archive))? +(?:from|of) +(?:them|these files|those files)"#
        if normalized.range(of: prefix + "(?:" + create + "|" + english + ")[.!?]?$", options: .regularExpression) != nil {
            return .previous
        }
        return nil
    }

    static func asksAboutResults(_ text: String) -> Bool {
        let question = text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".?! "))
        return ["wie viele", "wie viele sind das", "wie viele hast du gefunden", "wie viele treffer", "zeige mir die treffer",
                "zeig mir die treffer", "zeige die treffer", "zeig sie mir", "zeige sie mir", "welche dateien sind das",
                "how many", "how many files", "how many results", "how many did you find", "show results", "show the results",
                "show me the results", "show me the files", "show them"].contains(question)
    }
}

struct CopilotSearchResponse: View {
    let search: CopilotSearchMemory
    let matches: [FileItem]
    let summary: String
    let canArchive: Bool
    let archive: (URL) -> Void

    var body: some View {
        Text(verbatim: summary).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
        if search.incomplete {
            Text(verbatim: CopilotFailure.incompleteSearch.localizedDescription)
                .foregroundStyle(Color.themeWarningText)
        }
        if !matches.isEmpty {
            if search.sameDestination {
                Text(verbatim: CopilotFailure.identicalSearchDestination.localizedDescription)
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if canArchive, let target = search.proposedTarget {
                let folder = target.deletingLastPathComponent().lastPathComponent
                Text(verbatim: "→ \(search.destinationSide) · \(folder) / \(target.lastPathComponent)")
                    .font(.callout).lineLimit(2).truncationMode(.middle).help(target.path)
                    .accessibilityLabel(Text(verbatim: target.path))
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { actions(target) }.fixedSize()
                    VStack(alignment: .leading, spacing: 5) { actions(target) }
                }
                .padding(.top, 4)
            } else {
                CopilotMatchesButton(items: matches, root: search.root)
            }
        }
    }

    @ViewBuilder private func actions(_ target: URL) -> some View {
        Button("Create ZIP", systemImage: "archivebox") { archive(target) }
            .buttonStyle(.borderedProminent)
        CopilotMatchesButton(items: matches, root: search.root)
    }
}

struct CopilotMatchesButton: View {
    let items: [FileItem]
    let root: URL
    @State private var showing = false

    var body: some View {
        Button("Show Matches") { showing.toggle() }
            .buttonStyle(.link)
            .popover(isPresented: $showing) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Matching files: \(items.count)").font(.headline)
                    Text(verbatim: root.path).font(.caption).textSelection(.enabled)
                    Divider()
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(items) { file in
                                let relative = file.url.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
                                Label(relative, systemImage: file.kind == .directory ? "folder" : "doc")
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(14)
                .frame(width: 410, height: 280)
            }
    }
}
