import Combine
import CryptoKit
import Foundation

struct CopilotAnalysisRecipient: Equatable {
    let endpoint: CopilotEndpoint
    let model: String
    let account: CopilotAccount?
    let revision: String

    var description: String {
        [endpoint.provider.title, account?.label ?? endpoint.base.absoluteString, model].joined(separator: " · ")
    }

    func permission(for scope: CopilotAnalysisDefault) -> String {
        let values = [endpoint.storageKey, account?.id ?? "", revision, model, scope.rawValue]
        let bytes = Data(values.joined(separator: "\u{0}").utf8)
        return Data(SHA256.hash(data: bytes)).base64EncodedString()
    }
}

/// A sheet owns one local snapshot. Model disclosure and local write approval
/// are independent transitions. The direct-mode preference plays no part here.
@MainActor
final class CopilotAnalysis: ObservableObject, Identifiable {
    weak var session: CopilotSession?
    private weak var app: AppViewModel?
    private let defaults: UserDefaults
    private static let scopeKey = "SudoCommander.Copilot.AnalysisScope"
    private static let permissionKey = "SudoCommander.Copilot.AnalysisGrant"

    @Published var defaultScope: CopilotAnalysisDefault {
        didSet {
            guard defaultScope != oldValue else { return }
            defaults.set(defaultScope.rawValue, forKey: Self.scopeKey)
            revoke()
        }
    }

    @Published private var permission: String?
    let documents = CopilotDocuments()
    private var documentUpdates: AnyCancellable?
    @Published private(set) var isDocumentMode = false
    @Published private var staleDocuments = false
    private var requiresExplicitFileSelection = false
    @Published var stage = CopilotAnalysisStage.scope
    @Published private(set) var inventory: CopilotInventory?
    @Published private(set) var plan: CopilotChangePlan?
    @Published private(set) var report: CopilotChangeReport?
    @Published private(set) var busy = false
    @Published private(set) var running = false
    @Published private(set) var progress = 0
    @Published var notice = ""
    @Published private(set) var summary = ""
    @Published var scope = CopilotInventoryScope.active {
        didSet { if scope != oldValue { scopeChanged() } }
    }
    @Published var recursive = false {
        didSet { if recursive != oldValue { scopeChanged() } }
    }
    @Published var question = "" {
        didSet {
            guard !question.utf8.elementsEqual(oldValue.utf8), !running else { return }
            documents.invalidateApproval()
            if stage == .plan { backToReview() }
            if busy { stopWork() }
        }
    }

    private var panels: Panels?
    var fromLeft: Bool { panels?.context.fromLeft ?? true }
    var source: URL { panels?.source ?? URL(fileURLWithPath: "/") }
    var destination: URL { panels?.destination ?? source }
    private var selected: [FileItem] { panels?.selected ?? [] }
    private var chosen: FileItem? { panels?.chosen }
    private var context: CopilotContext? { panels?.context }
    private(set) var boundRecipient: CopilotAnalysisRecipient?
    private var work: Task<Void, Never>?
    private var revision = UUID()
    private var modelPlan = false
    private var quickGrant: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaultScope = CopilotAnalysisDefault(rawValue: defaults.string(forKey: Self.scopeKey) ?? "") ?? .ask
        permission = defaults.string(forKey: Self.permissionKey)
        documents.analysis = self
        documentUpdates = documents.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    var selectedFolder: URL? { chosen?.url }
    var selectionCount: Int { selected.count }
    var canSend: Bool { session?.analysisRecipient != nil }
    var recipient: String { session?.analysisRecipient?.description ?? String(localized: "Offline") }
    var canSkipReview: Bool { canSend && defaultScope != .ask }

    var skipReview: Bool {
        get {
            guard canSkipReview, let permission, let recipient = session?.analysisRecipient else { return false }
            return permission == recipient.permission(for: defaultScope) && defaults.string(forKey: Self.permissionKey) == permission
        }
        set {
            if newValue, canSkipReview, let recipient = session?.analysisRecipient {
                permission = recipient.permission(for: defaultScope)
                defaults.set(permission, forKey: Self.permissionKey)
            } else {
                revoke()
            }
        }
    }

    func revoke() {
        documents.invalidateApproval()
        permission = nil
        defaults.removeObject(forKey: Self.permissionKey)
    }

    /// Recognize folder questions before any normal text request. An explicit
    /// single action, such as comparing two folders, keeps its ordinary route.
    static func recognizes(_ input: String, command: CopilotRequest?) -> Bool {
        let text = input.lowercased()
        let multi = text.range(of: #"\b(und|dann|danach|then|and)\b"#, options: .regularExpression) != nil
        if let command, command != .invalid { return false }
        // An unfamiliar phrasing of copy-as still needs only the typed
        // request. Leave concrete folder and multi-file plans on this route.
        if multi, command == nil, CopilotFileIntent.isSingleFileTask(text) { return false }
        let planning = #"\b(kopiere|verschiebe|benenne|erstelle|lege|copy|move|rename|create|plan|plane)\b"#
        if multi, text.range(of: planning, options: .regularExpression) != nil { return true }
        let subject = #"\b(ordner[n]?|verzeichni(?:s|sse|ssen)|dateien|auswahl|folders?|director(?:y|ies)|files|selection)\b"#
        let intent = #"\b(analys\w*|analyz\w*|untersuche|was|worum|welche[rnms]?|übersicht|inhalt|beschreibe|fasse|zusammenfassung|"#
            + #"größte[rnms]?|ordne|sortiere|organisiere|zeige|what|which|inspect|describe|"#
            + #"summari\w*|contents|largest|organi[sz]e|sort|list)\b"#
        return text.range(of: subject, options: .regularExpression) != nil
            && text.range(of: intent, options: .regularExpression) != nil
    }

    func open(in app: AppViewModel, question: String, sendList: Bool = false, request: String? = nil,
              documentMode: Bool = false) {
        guard !app.commandsBlockedBySheet, !app.isFileOperationActive, !app.isDeepCompareActive,
              app.onboardingStepIndex == nil, !running else { return }
        reset()
        self.app = app
        isDocumentMode = documentMode
        self.question = question
        panels = Panels(app)
        boundRecipient = session?.analysisRecipient
        recursive = false
        if documentMode {
            scope = selected.isEmpty ? .active : (chosen == nil ? .selection : .folder)
        } else {
            scope = defaultScope == .both ? .both : .active
        }
        app.copilotAnalysis = self
        if documentMode && context?.isAvailable != true {
            requireDocumentRefresh(unavailable: true)
        } else if context?.isAvailable != true {
            notice = String(localized: "Open two local folders and finish any recursive search first.")
        } else if let request {
            notice = request
        } else if !documentMode, defaultScope != .ask {
            beginScan(sendList: sendList && skipReview)
        }
    }

    var canScan: Bool {
        guard stage == .scope, !busy, !needsDocumentRefresh, context?.isAvailable == true else { return false }
        switch scope {
        case .both: return source != destination
        case .selection: return !selected.isEmpty && selected.count == context?.selectionCount
        case .folder: return chosen != nil
        case .active: return true
        }
    }

    var canOrganize: Bool {
        !busy && stage == .review && inventory?.entries.contains {
            !$0.isTarget && !$0.isDirectory && !$0.relativePath.contains("/")
        } == true
    }

    var canSubmit: Bool {
        canSend && stage == .review && !busy && inventory?.entries.isEmpty == false
            && !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && question.count <= 4000 && question.utf8.count <= 16_000 && boundRecipient == session?.analysisRecipient
    }

    var canExecute: Bool {
        stage == .plan && !busy && plan != nil && context != nil && boundRecipient == session?.analysisRecipient
    }

    func checkContext() throws {
        try Task.checkCancellation()
        guard let app, app.copilotAnalysis === self, let context, context.isAvailable, !needsDocumentRefresh,
              !app.isFileOperationActive, !app.isDeepCompareActive, app.onboardingStepIndex == nil,
              CopilotActions.context(app) == context else { throw CopilotAnalysisError.stale }
        guard boundRecipient == session?.analysisRecipient else { throw CopilotAnalysisError.changedRecipient }
        if scope == .folder, selected.isEmpty, app.activePanel.cursorItem != chosen { throw CopilotAnalysisError.stale }
    }

    func scan() {
        if isDocumentMode {
            guard !busy, stage == .scope, renewDocumentPanels() else { return }
        }
        beginScan(sendList: false)
    }

    /// Renew the listing generation only before listing or while preparing the
    /// first preview. At the file step revalidate() checks the full inventory.
    /// Never rebind reviewed excerpts, model submissions or file operations.
    private func renewDocumentPanels() -> Bool {
        guard !needsDocumentRefresh, let app, app.copilotAnalysis === self else { return false }
        let current = Panels(app)
        guard current.context.isAvailable, panels?.matches(current, for: scope) == true else {
            requireDocumentRefresh(unavailable: !current.context.isAvailable)
            return false
        }
        panels = current
        return true
    }

    func startDocumentRead(_ snapshot: CopilotInventory, read: @escaping @MainActor (CopilotAnalysis) async throws -> Void) {
        guard !busy, isDocumentMode, stage == .files, inventory == snapshot, renewDocumentPanels() else { return }
        start { state in
            try await state.revalidate(snapshot)
            try await read(state)
        }
    }

    /// A listing can reload during a long OCR pass. Only accept its results
    /// after a new scan of the same scope, before showing any excerpts.
    func finishDocumentRead(_ snapshot: CopilotInventory) async throws {
        try Task.checkCancellation()
        guard isDocumentMode, stage == .files, inventory == snapshot, let app else { throw CopilotAnalysisError.stale }
        if context == CopilotActions.context(app) { return try checkContext() }
        guard renewDocumentPanels() else { throw CopilotAnalysisError.stale }
        try await revalidate(snapshot)
    }

    private func beginScan(sendList: Bool) {
        guard canScan else {
            notice = String(localized: "Choose an available scope or open two different folders.")
            return
        }
        let request = CopilotInventoryRequest(source: scope == .folder ? selectedFolder ?? source : source,
                                              destination: scope == .both ? destination : nil,
                                              scope: scope, recursive: recursive, selection: scope == .selection ? selected : [])
        quickGrant = sendList ? permission : nil
        start { state in
            let snapshot = try await CopilotInventoryScanner.scan(request)
            try state.checkContext()
            try state.checkRoots(snapshot)
            state.inventory = snapshot
            state.stage = .review
            if state.isDocumentMode {
                state.showFiles(snapshot)
            } else if sendList, state.skipReview, state.quickGrant != nil, !snapshot.entries.isEmpty {
                try await state.send(snapshot)
            }
        }
    }

    private func checkRoots(_ snapshot: CopilotInventory) throws {
        guard let app else { throw CopilotAnalysisError.stale }
        if scope == .folder {
            guard chosen?.listedInode == snapshot.sourceStamp.identity.inode else { throw CopilotAnalysisError.stale }
        } else if let watcher = app.activePanel.directoryWatcher, watcher.identity != snapshot.sourceStamp.identity {
            throw CopilotAnalysisError.stale
        }
        if scope == .both, let watcher = app.inactivePanel.directoryWatcher,
           watcher.identity != snapshot.destinationStamp?.identity { throw CopilotAnalysisError.stale }
    }

    func openDocuments() {
        guard !busy, stage == .review, let inventory else { return }
        showFiles(inventory)
    }

    private func showFiles(_ snapshot: CopilotInventory) {
        quickGrant = nil
        notice = ""
        isDocumentMode = true
        stage = .files
        documents.prepare(snapshot, preselect: !requiresExplicitFileSelection)
    }

    func propose(_ proposal: CopilotChangePlan) throws {
        try checkContext()
        guard stage == .results, proposal.inventory == inventory else { throw CopilotAnalysisError.stale }
        modelPlan = true
        plan = proposal
        stage = .plan
    }

    func revalidate(_ snapshot: CopilotInventory) async throws {
        try checkContext()
        let refreshed = try await CopilotInventoryScanner.scan(snapshot.request)
        try checkContext()
        guard snapshot == refreshed, snapshot == inventory else { throw CopilotAnalysisError.stale }
        try checkRoots(refreshed)
    }

    func validateForSending(_ snapshot: CopilotInventory, question: String) async throws {
        try await revalidate(snapshot)
        try checkPermission(question: question)
    }

    func checkPermission(question: String) throws {
        try checkContext()
        guard stage == .review, busy, question.utf8.elementsEqual(self.question.utf8) else { throw CopilotAnalysisError.stale }
        if let quickGrant {
            guard skipReview, quickGrant == permission, !recursive,
                  (scope == .active && defaultScope == .active) || (scope == .both && defaultScope == .both) else {
                throw CopilotAnalysisError.changedRecipient
            }
        }
    }

    func summarize() {
        guard stage == .review, !busy, let inventory else { return }
        summary = CopilotInventoryScanner.summary(inventory)
    }

    func organize() {
        guard canOrganize, let inventory else { return }
        start { state in
            try await state.revalidate(inventory)
            let local = try await CopilotPlanEngine.organize(inventory)
            try state.checkContext()
            state.modelPlan = false
            state.plan = local
            state.stage = .plan
        }
    }

    func submit() {
        guard canSubmit, let inventory else { return }
        quickGrant = nil
        start { state in try await state.send(inventory) }
    }

    private func send(_ snapshot: CopilotInventory) async throws {
        guard let session, let boundRecipient else { throw CopilotAnalysisError.changedRecipient }
        let original = question
        let response = try await session.requestAnalysis(snapshot, question: original, recipient: boundRecipient)
        try checkContext()
        switch response {
        case .answer(let answer):
            session.recordAnalysis(original, reply: answer)
            close()
        case .review(let explanation):
            session.recordAnalysis(original, reply: explanation)
            quickGrant = nil
            invalidateScope()
            notice = explanation
        case .plan(let steps):
            try await revalidate(snapshot)
            let prepared = try await CopilotPlanEngine.prepare(steps, in: snapshot)
            try checkContext()
            session.recordAnalysis(original, reply: String(localized: "Review the proposed changes before running the plan."))
            modelPlan = true
            plan = prepared
            stage = .plan
        }
    }
}

extension CopilotAnalysis {
    private struct Panels {
        let context: CopilotContext
        let source: URL
        let destination: URL
        let sourceID: DirectoryWatcher.Identity?
        let destinationID: DirectoryWatcher.Identity?
        let selected: [FileItem]
        let chosen: FileItem?

        @MainActor init(_ app: AppViewModel) {
            let active = app.activePanel
            context = CopilotActions.context(app)
            source = active.currentURL
            destination = app.inactivePanel.currentURL
            sourceID = active.directoryWatcher?.identity
            destinationID = app.inactivePanel.directoryWatcher?.identity
            selected = active.items.filter { !$0.isParentEntry && active.selection.contains($0.id) }
            let folder = selected.count == 1 ? selected.first : (selected.isEmpty ? active.cursorItem : nil)
            chosen = folder?.kind == .directory && folder?.isRecursiveSearchResult == false ? folder : nil
        }

        func matches(_ current: Self, for scope: CopilotInventoryScope) -> Bool {
            guard context.fromLeft == current.context.fromLeft, source == current.source, sourceID == current.sourceID else {
                return false
            }
            switch scope {
            case .active: return true
            case .both: return destination == current.destination && destinationID == current.destinationID
            case .selection: return selected == current.selected
            case .folder: return selected == current.selected && chosen == current.chosen
            }
        }
    }

    private var canRefreshDocuments: Bool {
        isDocumentMode && [.scope, .files, .excerpts].contains(stage)
    }

    var needsDocumentRefresh: Bool { canRefreshDocuments && staleDocuments }

    private func requireDocumentRefresh(unavailable: Bool = false) {
        if inventory != nil { requiresExplicitFileSelection = true }
        staleDocuments = true
        documents.invalidateApproval()
        notice = unavailable
            ? String(localized:
                "Wait for both local folders to finish loading, then refresh the document scope. Close any subfolder search first.")
            : String(localized: "The files or panels changed. Refresh the document scope and check the file list again.")
    }

    /// Capture the current panels for review. Keep the question, scope and
    /// original recipient, but never carry file IDs or consent to a new list.
    func refreshDocumentScope() {
        guard needsDocumentRefresh, !busy, !running, let app, app.copilotAnalysis === self else { return }
        guard boundRecipient == session?.analysisRecipient else {
            notice = CopilotAnalysisError.changedRecipient.localizedDescription
            return
        }
        let discarded = inventory != nil
        invalidateScope()
        panels = Panels(app)
        guard context?.isAvailable == true, !app.isFileOperationActive, !app.isDeepCompareActive,
              app.onboardingStepIndex == nil else {
            requireDocumentRefresh(unavailable: true)
            return
        }
        staleDocuments = false
        notice = discarded
            ? String(localized: "The previous file selection, excerpts and approvals were cleared. Check the document scope again.")
            : String(localized: "Document scope refreshed. Check the folders and marked items before showing the file list.")
    }
}

extension CopilotAnalysis {
    func changeScope() {
        guard !busy else { return }
        invalidateScope()
    }

    private func scopeChanged() {
        if app?.copilotAnalysis === self { revoke() }
        invalidateScope()
    }

    private func invalidateScope() {
        guard !running else { return }
        if isDocumentMode && inventory != nil { requiresExplicitFileSelection = true }
        stopWork()
        plan = nil
        inventory = nil
        report = nil
        modelPlan = false
        quickGrant = nil
        documents.reset()
        summary = ""
        notice = ""
        stage = .scope
    }

    func backToReview() {
        guard !running, stage == .plan else { return }
        stopWork()
        plan = nil
        modelPlan = false
        stage = isDocumentMode ? .results : .review
        notice = ""
    }

    private func reset() {
        invalidateScope()
        isDocumentMode = false
        staleDocuments = false
        requiresExplicitFileSelection = false
        panels = nil
        boundRecipient = nil
        progress = 0
        question = ""
    }

    private func close() {
        if app?.copilotAnalysis === self { app?.copilotAnalysis = nil }
        app = nil
        reset()
        session?.resumeAfterAnalysis()
    }

    private func stopWork() {
        revision = UUID()
        work?.cancel()
        work = nil
        busy = false
    }

    func cancel() {
        if running {
            app?.cancelCurrentOperation()
        } else if busy {
            if stage == .plan { backToReview() } else { stopWork() }
            notice = String(localized: "Cancelled")
        } else {
            close()
        }
    }

    func start(_ operation: @escaping @MainActor (CopilotAnalysis) async throws -> Void) {
        beginWork { state in
            try state.checkContext()
            try await operation(state)
        }
    }

    /// The report is already in memory. Saving another format does not
    /// reread the inventory, reassign IDs or renew a stale write proposal.
    func exportReport(_ result: CopilotDocumentReport, to url: URL) {
        guard stage == .results, documents.current?.id == result.id else { return }
        beginWork { state in
            guard state.app?.copilotAnalysis === state, state.stage == .results, state.documents.current?.id == result.id else {
                throw CopilotAnalysisError.stale
            }
            try await CopilotReportExport.write(result, to: url)
            try Task.checkCancellation()
            state.notice = String(localized: "Report saved to \(url.path)")
        }
    }

    private func beginWork(_ operation: @escaping @MainActor (CopilotAnalysis) async throws -> Void) {
        guard !busy else { return }
        stopWork()
        let stamp = revision
        busy = true
        notice = ""
        work = Task { [weak self] in
            guard let self, self.revision == stamp else { return }
            do {
                try await operation(self)
            } catch {
                guard self.revision == stamp else { return }
                if self.stage == .plan {
                    self.plan = nil
                    self.stage = self.isDocumentMode ? .results : .review
                }
                if self.canRefreshDocuments, case CopilotAnalysisError.stale = error {
                    self.requireDocumentRefresh()
                } else {
                    self.notice = (error as? LocalizedError)?.errorDescription ?? CopilotServiceError.connection.localizedDescription
                }
            }
            guard self.revision == stamp else { return }
            self.work = nil
            if !self.running { self.busy = false }
        }
    }

    /// The UI has consumed its one-time approval. A failed preflight also
    /// discards the plan, so a retry must be reviewed as a new proposal.
    func execute() {
        guard canExecute, let plan else { return }
        start { state in
            try await state.revalidate(plan.inventory)
            if state.modelPlan {
                guard let session = state.session, let recipient = state.boundRecipient else {
                    throw CopilotAnalysisError.changedRecipient
                }
                try await session.verifyRecipient(recipient)
            }
            try state.checkContext()
            guard let app = state.app, state.plan == plan else { throw CopilotAnalysisError.stale }
            state.run(plan, in: app)
        }
    }

    private func run(_ approved: CopilotChangePlan, in app: AppViewModel) {
        running = true
        progress = 0
        let total = approved.changes.count
        app.runAsyncOperation(kind: .copilotPlan, destinationName: nil, operation: { [self] update in
            let result = await CopilotPlanEngine.run(approved) { count in
                await self.setProgress(count)
                await update(OperationProgress(currentItem: count, totalItems: total, itemName: "", bytesDone: 0, bytesTotal: nil))
            }
            await self.finished(result)
            return result.completed.count
        }, successMessage: { [weak self] _ in
            self?.report?.message ?? String(localized: "Review the results of the plan.")
        }, completion: { [weak app] in
            app?.left.reload()
            app?.right.reload()
        })
    }

    private func setProgress(_ count: Int) { progress = count }

    private func finished(_ result: CopilotChangeReport) {
        report = result
        plan = nil
        inventory = nil
        stage = .report
        running = false
        busy = false
    }
}
