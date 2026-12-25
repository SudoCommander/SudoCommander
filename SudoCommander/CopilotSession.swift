import Combine
import Foundation

/// A draft, a single preview and a bounded conversation live only while Copilot is open.
/// Delayed work is associated with a revision. It cannot change a different draft or account.
@MainActor
final class CopilotSession: ObservableObject {
    let analysis: CopilotAnalysis
    @Published private(set) var offersAnalysis = false
    @Published private(set) var offersDocuments = false
    private var analysisObserver: AnyCancellable?
    @Published private(set) var isOpen = false
    @Published var directMode: Bool {
        didSet {
            guard oldValue != directMode else { return }
            dialogue = CopilotDialogue()
            defaults.set(directMode, forKey: Self.directKey)
            // Switching modes must never confer the new policy on a pending proposal.
            if !loadingConnection { cancel() }
        }
    }
    @Published private(set) var editingAction: CopilotAction?
    @Published private(set) var fromModel = false
    @Published var argument = "" {
        didSet {
            if !internalChange, !argument.utf8.elementsEqual(oldValue.utf8) { updateArgument() }
        }
    }
    @Published var draft = "" {
        didSet {
            guard !draft.utf8.elementsEqual(oldValue.utf8) else { return }
            chosenSearchMode = nil
            draftScope = .unbound
            guard !internalChange else { return }
            if loadingConnection, let app {
                // A late editor update must neither cancel the login nor
                // transfer a command to panels selected while it was loading.
                let command = CopilotParser.parse(draft)
                _ = draftScope.bind(CopilotActions.context(app, for: command?.localSelection), command: command)
            } else {
                resumeDraft()
            }
        }
    }
    @Published var provider: CopilotProvider {
        didSet {
            if oldValue != provider {
                analysis.revoke()
                changeConnection()
            }
        }
    }
    @Published var endpoint = "" {
        didSet { if oldValue != endpoint && !internalChange { editAddress() } }
    }
    @Published var model = "" {
        didSet {
            if !model.utf8.elementsEqual(oldValue.utf8) { dialogue = CopilotDialogue(); lastFile = nil }
            if !model.utf8.elementsEqual(oldValue.utf8) && !internalChange {
                analysis.revoke()
                if let profile, CopilotClient.validModel(model) {
                    if models.contains(model) {
                        defaults.set(model, forKey: profile)
                    }
                    // A free-form field can contain a pasted key. Keep edits in memory
                    // until this service has accepted the model in an actual request.
                    if provider != .chatGPT { manualModels[profile] = model }
                }
                resumeDraft()
            }
        }
    }
    @Published private(set) var models: [String] = []
    @Published private(set) var accounts: [CopilotAccount] = []
    @Published private(set) var activeAccount: CopilotAccount?
    @Published private(set) var accountPending = false
    @Published private(set) var fileChoices: [CopilotFileChoice] = []
    @Published private(set) var hasAPIKey = false
    @Published private(set) var busy = false
    @Published private(set) var messages: [CopilotMessage] = [] {
        didSet {
            if messages.isEmpty { dialogue = CopilotDialogue(); lastFile = nil }
            if let id = lastSearch?.messageID, !messages.contains(where: { $0.id == id }) { lastSearch = nil }
        }
    }
    @Published private(set) var lastSearch: CopilotSearchMemory? {
        didSet {
            if oldValue?.messageID != lastSearch?.messageID || oldValue?.matches == nil || lastSearch?.stale == true {
                prepareSearchButton()
                if let search = lastSearch, let summary = search.summary,
                   let row = messages.firstIndex(where: { $0.id == search.messageID }) {
                    messages[row].text = search.term.hasPrefix("*.") ? "\(summary) (\(search.term))" : summary
                }
            }
        }
    }
    private var lastFile: CopilotFileResult?
    private var namingSearch: Task<Void, Never>?
    private(set) var suggestedSearchScope: CopilotSearchScope?
    @Published private(set) var offersSearchSummary = false
    @Published private(set) var preparesArchive = false
    private(set) var suggestedPreview: CopilotPreview?
    @Published private(set) var preview: CopilotPreview?
    @Published private(set) var renameOffer: CopilotFilename.Offer?
    @Published private(set) var hint = ""
    @Published private(set) var notice = ""
    @Published var showWelcome = false
    @Published private(set) var questionState = CopilotQuestionState.idle
    @Published private(set) var offersPattern = false
    @Published private(set) var pendingAction: CopilotAction?
    @Published private(set) var isLocalDraft = false
    private var chosenSearchMode: CopilotSearchMode?
    private var draftScope = CopilotDraftScope.unbound
    @Published private(set) var loadingConnection = false
    private var dialogue = CopilotDialogue()
    private var copyWatch: CopilotContext?
    @Published private(set) var missingMark: CopilotDialogue.MissingMark?
    @Published private(set) var initialCopyOffer: CopilotDialogue.MissingMark?
    @Published var folderPicker: CopilotDialogue.MissingMark?
    private var suspendedDraft = false
    private var submittedEarly = false
    private var labels: [String: String] = [:]
    private var manualModels: [String: String] = [:]
    private var profile: String?
    private(set) var savedEndpoint: CopilotEndpoint?
    private var signOutTask: Task<CopilotOAuth.Accounts, Error>?
    private var keyRevision = ""
    private var keyFingerprint = CopilotKeys.Credential.empty.fingerprint
    private var internalChange = false
    private(set) var revision = UUID()
    private var work: Task<Void, Never>?
    private var observing: Set<AnyCancellable> = []
    private(set) var expected: CopilotContext?
    private(set) weak var app: AppViewModel?
    private let client: CopilotClient
    private let oauth: CopilotOAuth
    private let keys: CopilotKeys
    private let defaults: UserDefaults
    private static let providerKey = "SudoCommander.Copilot.Provider"
    private static let directKey = "SudoCommander.Copilot.DirectMode"
    private static let welcomeKey = "SudoCommander.Copilot.WelcomeSeen"

    init(defaults: UserDefaults = .standard, client: CopilotClient = CopilotClient(),
         oauth: CopilotOAuth = CopilotOAuth(), keys: CopilotKeys = CopilotKeys()) {
        self.defaults = defaults
        analysis = CopilotAnalysis(defaults: defaults)
        self.client = client
        self.oauth = oauth
        self.keys = keys
        directMode = defaults.bool(forKey: Self.directKey)
        provider = CopilotProvider(rawValue: defaults.string(forKey: Self.providerKey) ?? "") ?? .offline
        analysis.session = self
        analysisObserver = analysis.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    var accountLabel: String? { activeAccount?.label }
    func modelLabel(_ id: String) -> String { labels[id] ?? id }

    func toggle(_ app: AppViewModel) {
        guard !app.commandsBlockedBySheet, app.onboardingStepIndex == nil else { return }
        if isOpen {
            clear()
            manualModels = [:]
            observing.removeAll()
            isOpen = false
            resetConnection()
            self.app = nil
            app.focusCommander()
            return
        }
        self.app = app
        isOpen = true
        observing = CopilotDraft.observe(app) { [weak self] in self?.panelsChanged(side: $0) }
        changeConnection()
    }

    private func panelsChanged(side: PanelSide?) {
        guard let app else { return }
        if let scope = suggestedSearchScope, side.map({ $0 != scope.side }) == true || scope != CopilotSearchScope(app) {
            suggestedSearchScope = nil
        }
        if var search = lastSearch, search.update(in: app, switchedTo: side) { lastSearch = search }
        dialogue.observe(app, side: side)
        if let offer = renameOffer, dialogue.filename == nil || !offer.isCurrent(in: app) { renameOffer = nil }
        if !busy, draft.isEmpty || CopilotParser.usesSuggestedFilename(draft),
           let context = dialogue.changedFilenameSelection(in: app) {
            cancel()
            if !draft.isEmpty {
                expected = context
                draftScope = .bound(context)
                isLocalDraft = true
            }
            let stamp = revision
            work = Task { [weak self] in await self?.prepareFilename(in: app, stamp: stamp, context: context) }
            return
        }
        if !busy, let current = dialogue.updatedMarks(copyWatch, in: app) {
            draftScope = .bound(current)
            resumeDraft(recheckingMarks: true)
            return
        }
        if let missingMark, !busy, dialogue.suggestion(in: app, revision: revision) != missingMark { resumeDraft(); return }
        draftScope.observeChange(in: app, side: side)
        guard let expected else { return }
        let switched = side.map { ($0 == .left) != expected.fromLeft } ?? false
        guard switched || !expected.matches(CopilotActions.context(app)) else { return }
        // A text answer remains useful. Retire the action context permanently,
        // even if the user switches back before the model replies.
        if questionState.awaitingReply { self.expected = nil; return }
        cancelForPanelChange(expected)
    }

    private func cancelForPanelChange(_ context: CopilotContext) {
        // Only rebuild typed searches and offers to start a new analysis.
        // Never rebind a transfer, selection or model proposal.
        if canRefreshPreview {
            if app?.commandsBlockedBySheet == false { resumeDraft() } else { cancel(); suspendedDraft = true }
            return
        }
        cancel()
        isLocalDraft = context.selectionOnly && !draft.isEmpty
        offerAdviceAfterTransition()
        hint = CopilotDraft.panelChangeHint
    }

    /// Avoid interpreting a double click or a second Return meant for a
    /// previous operation as consent to send. Edits replace this work.
    private func offerAdviceAfterTransition() {
        guard editingAction == nil, !fromModel else { return }
        guard canAsk, !draft.isEmpty else { questionState = .offerAdvice; return }
        let stamp = revision
        questionState = .switchingToAdvice
        work = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, self?.revision == stamp, self?.questionState == .switchingToAdvice else { return }
            self?.questionState = .offerAdvice
        }
    }

    func clear() {
        cancel()
        replaceDraft("")
        messages = []
        notice = ""
    }

    private func invalidateWork() {
        revision = UUID()
        work?.cancel()
        work = nil
        preview = nil
        renameOffer = nil
        suggestedPreview = nil
        suggestedSearchScope = nil
        offersSearchSummary = false
        preparesArchive = false
        fileChoices = []
        pendingAction = nil
        isLocalDraft = false
        submittedEarly = false
        offersPattern = false
        offersAnalysis = false
        offersDocuments = false
        questionState = .idle
        loadingConnection = false
        suspendedDraft = false
        busy = false
        hint = ""
    }

    func cancelFromInput() {
        dialogue.cancelCopy()
        let interrupted = questionState
        if loadingConnection || (interrupted == .advising && canRefreshPreview) { resumeDraft(); return }
        cancel()
        if interrupted == .sending { questionState = .paused }
        if interrupted == .advising { offerAdviceAfterTransition() }
        if interrupted.awaitingReply {
            hint = String(localized: "Request cancelled. Your draft is still here.")
        }
    }

    func cancel() {
        copyWatch = nil
        missingMark = nil
        initialCopyOffer = nil
        folderPicker = nil
        // Once revocation starts, OAuth must finish clearing the local session.
        // Leave the observer alive to reload the outcome and any warning.
        if let signOutTask {
            signOutTask.cancel()
            return
        }
        invalidateWork()
        expected = nil
        fromModel = false
        editingAction = nil
        if !argument.isEmpty { argument = "" }
    }

    private func replaceDraft(_ value: String) {
        internalChange = true
        draft = value
        internalChange = false
    }

    private func log(_ text: String, user: Bool = false, suggestions: [CopilotSuggestion] = [], id: UUID = UUID()) {
        let entry = CopilotMessage(id: id, isUser: user, text: text, suggestions: suggestions, revision: revision)
        messages = Array((messages + [entry]).suffix(20))
    }

    /// Classify locally. A question does not depend on either panel until
    /// the user submits it. File and analysis requests keep their original context.
    func resumeDraft(recheckingMarks: Bool = false) {
        cancel()
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isOpen, let app, !text.isEmpty else { return }
        let input = CopilotDraft(text, mode: chosenSearchMode)
        if lastSearch != nil && CopilotParser.asksAboutResults(text) {
            offersSearchSummary = true
            isLocalDraft = true
            return
        }
        let archiveSearch = CopilotParser.archiveSearch(text, command: input.command)
        let continuation = dialogue.followUp(text, in: app, revision: revision)
        if recheckingMarks || continuation.request != nil || continuation.missing != nil { copyWatch = CopilotActions.context(app) }
        if let missing = continuation.missing {
            missingMark = missing
            isLocalDraft = true
            hint = missing.hint
            return
        }
        let command = continuation.request ?? archiveSearch ?? input.command?.binding(lastFile)
        if copyWatch == nil, let command = input.command, command.localSelection == nil { dialogue.cancelCopy() }
        let reference = CopilotParser.archiveReference(text)
        let useResults = reference == .results || (reference == .previous && lastSearch != nil)
            || (reference == .marked && lastSearch?.stale == false)
        if notice == CopilotServiceError.invalid.localizedDescription || notice == CopilotServiceError.searchOnly.localizedDescription {
            notice = ""
        }
        if command == nil && input.isQuestion && !useResults { present(.unknown); return }
        if !useResults, archiveSearch == nil, let failure = input.syntaxFailure {
            isLocalDraft = true
            hint = failure.localizedDescription
            questionState = .offerAdvice
            return
        }
        let context = CopilotActions.context(app, for: command?.localSelection)
        // A new analysis opens its own scope review. No prior inventory or
        // approval follows the question when an old review was dismissed.
        guard input.documents || input.analysis || draftScope.bind(context, command: command) else {
            offerAdviceAfterTransition()
            hint = CopilotDraft.panelChangeHint
            return
        }
        expected = context
        // Preserve one explicit submit while this exact draft is being checked.
        if let archiveSearch {
            guard beginArchiveSearch(archiveSearch, in: app) else { return }
        } else if !useResults && continuation.request == nil && !recheckingMarks {
            pendingAction = directMode && command?.canQueueCopy == true ? .copy : command?.pendingLocalAction
        }
        isLocalDraft = input.isLocalCommand || useResults || archiveSearch != nil
        checkLocalDraft(input, command: command, reference: useResults ? reference : nil, context: context, in: app)
    }

    private func checkLocalDraft(_ input: CopilotDraft, command: CopilotRequest?, reference: CopilotParser.ArchiveReference?,
                                 context: CopilotContext, in app: AppViewModel) {
        let stamp = revision
        let direct = directMode
        work = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(150))
                guard self?.current(stamp, context, app) == true else { return }
                if input.usesFilename {
                    await self?.prepareFilename(in: app, stamp: stamp, context: context)
                    return
                }
                if let reference, let self {
                    let search = CopilotDraft.updatedSearch(&self.lastSearch, in: app)
                    let result = await CopilotDraft.archive(reference, search: search, in: app)
                    if self.current(stamp, context, app) { self.present(result) }
                    return
                }
                if self?.offerLocalDialog(for: input) == true { return }
                let result = await CopilotActions.resolve(command, in: app, direct: direct && command != .action(.newFolder))
                guard let self, self.current(stamp, context, app) else { return }
                if case .file = command, case .blocked(let reason) = result {
                    self.pendingAction = nil
                    self.submittedEarly = false
                    self.busy = false
                    self.hint = reason
                    return
                }
                if case .blocked = result, command?.isCopy == true {
                    self.dialogue.rememberCopy(command, context: context, in: app)
                    if self.dialogue.pendingCopy != nil { self.revision = UUID(); self.copyWatch = context }
                    self.initialCopyOffer = self.dialogue.suggestion(in: app, revision: self.revision)
                }
                self.finishLocalCheck(result)
            } catch { return }
        }
    }

    private func finishLocalCheck(_ result: CopilotResolution) {
        let offered = pendingAction
        let requested = submittedEarly
        pendingAction = nil
        submittedEarly = false
        present(result)
        if requested, let offered, preview?.action == offered { submit() }
    }

    private func offerLocalDialog(for input: CopilotDraft) -> Bool {
        if input.documents { offersDocuments = true; return true }
        if input.analysis { offersAnalysis = true; return true }
        guard input.command == .action(.markMask) else { return false }
        offersPattern = true
        hint = String(localized: "Local command")
        return true
    }

    private func current(_ stamp: UUID, _ context: CopilotContext, _ app: AppViewModel) -> Bool {
        guard !Task.isCancelled, stamp == revision, isOpen else { return false }
        guard context.matches(CopilotActions.context(app)) else {
            cancelForPanelChange(context)
            return false
        }
        if app.commandsBlockedBySheet {
            let typed = !fromModel && editingAction == nil && !draft.isEmpty
            cancel()
            suspendedDraft = typed
            return false
        }
        return true
    }

    func resumeDraftAfterSheet() {
        // cancel() discarded any early submit. Rebuild only the preview and
        // recheck the original panels before accepting another explicit click.
        if suspendedDraft && acceptsInput { resumeDraft() }
    }

    func choose(_ action: CopilotAction) {
        guard acceptsInput, let app, draft.isEmpty, editingAction == nil, !fromModel, preview == nil,
              fileChoices.isEmpty, !app.isFileOperationActive, !app.isDeepCompareActive else { return }
        let context = CopilotActions.context(app, for: action)
        if (action == .copy || action == .move) && !context.canQuickCopy { return }
        let direct = directMode && action.supportsDirect
        let immediateCopy = direct && action == .copy
        dialogue.beginAction(action)
        cancel()
        expected = context
        if action == .markMask || (direct && action == .newFolder) {
            edit(action, value: action == .markMask ? "*.pdf" : "")
            return
        }
        let request = CopilotRequest.quickAction(action, marked: hasTransferMarks)
        prepareChoice(request, in: app, context: context, direct: direct, submitImmediately: immediateCopy)
    }

    private func edit(_ action: CopilotAction, value: String) {
        editingAction = action
        internalChange = true
        argument = value
        internalChange = false
        updateArgument()
    }

    /// Validate the updated input against the original panels. A keystroke can
    /// invalidate a preview immediately, but never authorize a different selection.
    private func updateArgument() {
        guard let action = editingAction, let app, let context = expected else { return }
        // A model reply can hand its own task off to this editor. Check its
        // context first, before cancelling the task and starting a new revision.
        guard current(revision, context, app) else { return }
        invalidateWork()
        if let message = CopilotDraft.argumentHint(argument, for: action) { hint = message; return }
        let stamp = revision
        work = CopilotDraft.checkArgument(argument, for: action, in: app, direct: directMode, fromModel: fromModel) { [weak self] result in
            guard let self, self.current(stamp, context, app) else { return }
            self.present(result)
        }
    }

    func prepareLocalChoice(_ request: CopilotRequest, in app: AppViewModel, context: CopilotContext,
                            mode: CopilotSearchMode? = nil, direct: Bool = false) {
        guard current(revision, context, app) else { return }
        invalidateWork()
        isLocalDraft = true
        if let mode { chosenSearchMode = mode }
        prepareChoice(request, in: app, context: context, direct: direct, submitImmediately: mode == nil)
    }

    private func prepareChoice(_ request: CopilotRequest, in app: AppViewModel, context: CopilotContext,
                               direct: Bool, submitImmediately: Bool) {
        busy = true
        let stamp = revision
        work = Task { [weak self] in
            let result = await CopilotActions.resolve(request, in: app, direct: direct)
            guard let self, self.current(stamp, context, app) else { return }
            self.present(result)
            if submitImmediately, let preview = self.preview,
               preview.action == .markMask || preview.action.isFilenameSearch || preview.direct { self.submit() }
        }
    }

    private func present(_ result: CopilotResolution) {
        busy = false
        hint = message(for: result)
        switch result {
        case .unknown: questionState = .ready
        case .blocked: offerAdviceAfterTransition()
        case .chooseName(let names): fileChoices = names.map { CopilotFileChoice(name: $0) }
        case .ready(let value): preview = value
        }
    }

    func submitLocal(in app: AppViewModel) {
        guard let expected, current(revision, expected, app) else { return }
        dialogue.beginAction(offersPattern ? .markMask : pendingAction ?? preview?.action)
        if pendingAction != nil {
            submittedEarly = true
            busy = true
            return
        }
        if offersDocuments { openDocuments(); return }
        if offersAnalysis { beginReview(documents: false, sendList: analysis.skipReview); return }
        if offersPattern { edit(.markMask, value: "*.pdf"); return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if let preview {
            if directMode, preview.action == .newFolder, preview.argument.isEmpty {
                edit(.newFolder, value: "")
                return
            }
            let suggested = fromModel
            let input = editingAction != nil ? argument : text
            cancel()
            replaceDraft("")
            start { session in
                if suggested { try await session.checkAccount() }
                session.log(input.isEmpty ? preview.title : input, user: true)
                let id = preview.id
                if [.move, .copy, .renameFile, .multiRename, .packZip, .newFolder].contains(preview.action) { session.lastFile = nil }
                let result = try await CopilotActions.execute(preview, in: app) { [weak session] status, output in
                    guard let session, let row = session.messages.firstIndex(where: { $0.id == id }) else { return }
                    if let output { session.lastFile = CopilotFileResult(output, preview: preview) }
                    session.messages[row].text = status
                }
                try Task.checkCancellation()
                session.log(result, id: id)
                if preview.action.isFilenameSearch, let id = session.messages.last?.id {
                    session.lastSearch = CopilotSearchMemory(preview, messageID: id, app: app)
                }
            }
        }
    }
}

extension CopilotSession {
    func ask(adviceOnly: Bool = false) {
        guard acceptsInput, canAsk, let app, let connection = savedEndpoint,
              adviceOnly ? canAskForAdvice : (readyToAsk || canRepeatQuestion) else { return }
        let context = adviceOnly ? nil : CopilotActions.context(app)
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelID = model
        cancel()
        dialogue.begin(text, adviceOnly: adviceOnly, draft: draftScope, in: app)
        suggestedSearchScope = CopilotSearchScope(app)
        expected = context
        questionState = context == nil ? .advising : .sending
        hint = String(localized: "Waiting for a reply…")
        let stamp = revision
        start { session in
            // A plain answer is still useful during a search or on a remote
            // panel. Only a verified local pair can supply context for actions.
            let verified = await CopilotDraft.verifiedContext(context, in: app)
            try Task.checkCancellation()
            let token = try await session.token(connection)
            try Task.checkCancellation()
            guard session.revision == stamp, session.isOpen else { return }
            var input = CopilotDraft.modelInput(text, context: session.expected == nil ? nil : verified, in: app)
            session.dialogue.prepare(&input, in: app)
            let reply = try await session.client.ask(input, endpoint: connection, model: modelID, token: token)
            try await session.checkAccount()
            guard session.revision == stamp, session.isOpen else { return }
            if reply.requiresPanels, try !session.acceptsProposal(verified, in: app) { return }
            session.questionState = .idle
            session.rememberAcceptedModel(modelID)
            session.log(text, user: true)
            session.hint = ""
            session.dialogue.record(input, reply: reply, original: session.expected, in: app, previous: session.lastFile)
            // Keep a blocked request editable unless the user can answer the pending copy directly.
            if adviceOnly, session.dialogue.pendingCopy == nil, case .answer(let answer, let offers) = reply,
               offers.isEmpty, answer.contains("?") {
                session.log(answer)
                session.offerAdviceAfterTransition()
                return
            }
            session.replaceDraft("")
            switch reply {
            case .requestInventory(let reason):
                session.log(reason)
                session.cancel()
                session.analysis.open(in: app, question: text, request: reason)
            case .answer(let answer, let offers):
                session.log(answer, suggestions: offers)
                if !reply.requiresPanels { session.expected = nil }
                if let verified, session.dialogue.filename != nil {
                    await session.prepareFilename(in: app, stamp: stamp, context: verified)
                }
                if let verified, session.expected != nil, !adviceOnly,
                   let plan = await CopilotDraft.suggestion(offers, direct: session.directMode, in: app),
                   session.current(stamp, verified, app) { session.suggestedPreview = plan }
            case .file(let intent):
                guard let verified else { return }
                await session.previewProposal(CopilotRequest.file(intent).binding(session.lastFile), verified, app)
            case .proposal(let action, let argument):
                guard let context = verified else { return }
                await session.previewProposal(.action(action, argument), context, app)
            }
        }
    }

    private func acceptsProposal(_ verified: CopilotContext?, in app: AppViewModel) throws -> Bool {
        guard let verified else { throw CopilotServiceError.invalid }
        if expected != nil, !app.commandsBlockedBySheet, verified.matches(CopilotActions.context(app)) { return true }
        cancel()
        questionState = .paused
        hint = String(localized: "The panels changed. Ask again to get a new suggestion for the current folders.")
        return false
    }

    private func start(loadingConnection: Bool = false, _ operation: @escaping @MainActor (CopilotSession) async throws -> Void) {
        let stamp = revision
        self.loadingConnection = loadingConnection
        busy = true
        notice = ""
        work = Task { [weak self] in
            guard let self, self.revision == stamp, !Task.isCancelled else { return }
            do {
                try await operation(self)
            } catch {
                guard self.revision == stamp, !Task.isCancelled else { return }
                self.hint = ""
                if loadingConnection || (self.questionState == .advising && self.canRefreshPreview) {
                    self.resumeDraft()
                } else if self.questionState.awaitingReply {
                    if self.questionState == .advising {
                        self.offerAdviceAfterTransition()
                    } else {
                        self.questionState = self.draft.isEmpty ? .idle : .retry
                    }
                    self.expected = nil
                }
                self.notice = (error as? LocalizedError)?.errorDescription ?? CopilotServiceError.connection.localizedDescription
            }
            if self.revision == stamp { self.busy = false; self.loadingConnection = false }
        }
    }
}

extension CopilotSession {
    private func prepareFilename(in app: AppViewModel, stamp: UUID, context: CopilotContext) async {
        guard current(stamp, context, app) else { return }
        guard let filename = dialogue.filename else { hint = CopilotFilename.missingName; return }
        guard filename.matchesReference(in: draft) else {
            hint = CopilotFilename.missingFile
            return
        }
        do {
            let offer = try await filename.prepare(in: app)
            guard current(stamp, context, app), dialogue.filename != nil else { return }
            renameOffer = offer
        } catch {
            guard current(stamp, context, app) else { return }
            hint = error.localizedDescription
        }
    }

    func renameFile(_ id: UUID) {
        guard acceptsInput, let app, let offer = renameOffer, offer.id == id, offer.isCurrent(in: app),
              dialogue.filename != nil, draft.isEmpty || CopilotParser.usesSuggestedFilename(draft) else { return }
        app.panelCommand {
            let text = draft.isEmpty ? offer.name.detail : draft
            dialogue = CopilotDialogue()
            cancel()
            replaceDraft("")
            log(text, user: true)
            log(String(localized: "Renaming…"), id: id)
            lastFile = nil
            offer.run(in: app) { [weak self] result, output in
                guard let self, let row = self.messages.firstIndex(where: { $0.id == id }) else { return }
                if let output { self.lastFile = CopilotFileResult(output, preview: offer.request.preview) }
                self.messages[row].text = result
            }
        }
    }

    func prepareCopyReview(_ offer: CopilotDialogue.MissingMark, folder: FileItem?, in app: AppViewModel) {
        guard let request = dialogue.review(offer, folder: folder, in: app) else { return }
        cancel()
        let context = CopilotActions.context(app)
        expected = context
        draftScope = .bound(context)
        if folder == nil { copyWatch = context }
        prepareChoice(request, in: app, context: context, direct: directMode, submitImmediately: false)
    }

    private func beginArchiveSearch(_ request: CopilotRequest, in app: AppViewModel) -> Bool {
        preparesArchive = true
        guard !CopilotSearchMemory.identicalFolders(in: app) else {
            present(.blocked(CopilotFailure.identicalSearchDestination.localizedDescription))
            return false
        }
        switch request {
        case .action(let scope, _), .searchSuggestion(let scope, _, _): pendingAction = scope
        default: return false
        }
        return true
    }

    func showSearchSummary(in app: AppViewModel) {
        guard var search = lastSearch else { return }
        do {
            _ = try search.files(in: app, preferMarks: false)
            guard let summary = search.summary else { return }
            let question = draft
            cancel()
            replaceDraft("")
            log(question, user: true)
            log(summary)
            guard let id = messages.last?.id else { return }
            search.messageID = id
            lastSearch = search
        } catch { notice = error.localizedDescription }
    }

    private func prepareSearchButton() {
        namingSearch?.cancel()
        guard let search = lastSearch, !search.stale, !search.incomplete, !search.sameDestination,
              let matches = search.matches, !matches.isEmpty else { return }
        namingSearch = Task { [weak self] in
            do {
                let target = try await search.availableTarget(for: matches)
                guard !Task.isCancelled, self?.lastSearch?.messageID == search.messageID,
                      self?.lastSearch?.stale == false else { return }
                self?.lastSearch?.proposedTarget = target
            } catch {
                guard !Task.isCancelled, self?.lastSearch?.messageID == search.messageID else { return }
                self?.notice = error.localizedDescription
            }
        }
    }

    /// The button belongs to the displayed search, including its exact ZIP destination.
    func archiveSearch(_ id: UUID, target: URL) {
        guard canArchiveSearch(id), let search = lastSearch, search.proposedTarget == target, let app else { return }
        cancel()
        let context = CopilotActions.context(app)
        expected = context
        let stamp = revision
        start { session in
            let result = await CopilotActions.prepareResults(search, in: app)
            guard session.current(stamp, context, app), session.lastSearch?.messageID == id else { return }
            guard case .ready(let preview) = result else { session.present(result); return }
            session.present(result)
            guard preview.archiveTarget == target else {
                session.lastSearch?.proposedTarget = preview.archiveTarget
                session.hint = String(localized: "The ZIP name changed. Review the new name.")
                return
            }
            session.submit()
        }
    }

    func acceptSuggestedPreview(_ message: CopilotMessage, in app: AppViewModel) {
        guard let suggestedPreview, let context = expected, current(message.revision, context, app) else { return }
        fromModel = true
        present(.ready(suggestedPreview))
        submit()
    }

    func reviewModelSuggestion(_ offer: CopilotSuggestion, message: CopilotMessage, in app: AppViewModel) {
        guard case .action(let action, let argument) = offer.request,
              let context = expected, current(message.revision, context, app) else { return }
        start { session in
            try await session.checkAccount()
            guard session.current(message.revision, context, app) else { return }
            await session.previewProposal(.action(action, argument), context, app)
        }
    }

    private func previewProposal(_ request: CopilotRequest, _ context: CopilotContext, _ app: AppViewModel) async {
        fromModel = true
        if directMode, case .action(let action, let argument) = request, action == .newFolder || action == .markMask {
            edit(action, value: argument)
            return
        }
        let stamp = revision
        let result = await CopilotActions.resolve(request, in: app, direct: directMode, fromModel: true)
        guard current(stamp, context, app) else { return }
        present(result)
    }
}

extension CopilotSession {
    private var addressKey: String { "SudoCommander.Copilot.Address." + provider.rawValue }

    private func rememberAcceptedModel(_ id: String) {
        guard let profile, manualModels[profile] == id else { return }
        defaults.set(id, forKey: profile)
        manualModels[profile] = nil
    }

    func loadChatGPTAccount() {
        guard isOpen, !busy, provider == .chatGPT, accountPending else { return }
        changeConnection()
    }

    private func resetConnection() {
        activeAccount = nil
        accounts = []
        hasAPIKey = false
        showWelcome = false
        savedEndpoint = nil
        accountPending = isOpen && provider == .chatGPT
        setProfile(nil)
    }

    private func changeConnection() {
        cancel()
        messages = []
        notice = ""
        resetConnection()
        internalChange = true
        endpoint = defaults.string(forKey: addressKey) ?? provider.defaultEndpoint
        internalChange = false
        guard isOpen else { return }
        defaults.set(provider.rawValue, forKey: Self.providerKey)
        // Restore the saved account and cached model list once on open.
        // Sign-in, refreshing models and sending a message remain explicit.
        if provider == .offline { resumeDraft(); return }
        start(loadingConnection: true) { session in
            if session.provider == .chatGPT {
                try await session.loadAccounts()
            } else {
                let address = try CopilotEndpoint(session.provider, address: session.endpoint)
                let key = try await session.keys.credential(address)
                try Task.checkCancellation()
                session.activate(address, credential: key)
            }
            session.resumeDraft()
        }
    }

    private func editAddress() {
        analysis.revoke()
        cancel()
        savedEndpoint = nil
        hasAPIKey = false
        setProfile(nil)
        notice = String(localized: "Save this address before connecting. Keys are kept separately for each address.")
    }

    private func activate(_ address: CopilotEndpoint, credential: CopilotKeys.Credential) {
        savedEndpoint = address
        hasAPIKey = !credential.value.isEmpty
        keyRevision = credential.revision
        keyFingerprint = credential.fingerprint
        defaults.set(address.base.absoluteString, forKey: addressKey)
        setProfile(address.storageKey)
    }

    private func setProfile(_ id: String?) {
        dialogue = CopilotDialogue()
        profile = id.map { "SudoCommander.Copilot.Model." + $0 }
        models = []
        labels = [:]
        internalChange = true
        model = profile.flatMap { manualModels[$0] ?? defaults.string(forKey: $0) } ?? ""
        if provider == .chatGPT, let profile,
           let saved = defaults.dictionary(forKey: profile + ".catalog") as? [String: String] {
            labels = saved
            models = saved.keys.sorted()
            if !models.contains(model) { model = models.first ?? "" }
        }
        internalChange = false
    }

    func saveConnection(key: String) {
        guard isOpen, provider == .api || provider == .local else { return }
        if !key.isEmpty { analysis.revoke() }
        cancel()
        start { session in
            let address = try CopilotEndpoint(session.provider, address: session.endpoint)
            if !key.isEmpty {
                guard CopilotEndpoint.validKey(key) else { throw CopilotServiceError.key }
                try await session.keys.write(key, to: address)
            }
            let credential = try await session.keys.credential(address)
            let value = credential.value
            guard !value.isEmpty || address.provider == .local, key.isEmpty || key == value else { throw CopilotServiceError.key }
            try Task.checkCancellation()
            let entered = session.model
            session.activate(address, credential: credential)
            if let profile = session.profile {
                let choice = entered.isEmpty ? session.model : entered
                let valid = CopilotClient.validModel(choice) && (value.isEmpty || !choice.contains(value))
                session.internalChange = true
                session.model = valid ? choice : ""
                session.internalChange = false
                session.manualModels[profile] = valid ? choice : nil
                if !valid { session.defaults.removeObject(forKey: profile) }
            }
            session.notice = String(localized: "Connection saved. Refresh the model list or enter a model ID.")
        }
    }

    func forgetKey() {
        guard isOpen, let address = savedEndpoint, provider == .api || provider == .local else { return }
        dialogue = CopilotDialogue()
        analysis.revoke()
        cancel()
        start { session in
            try await session.keys.write(nil, to: address)
            try Task.checkCancellation()
            session.hasAPIKey = false
            session.keyRevision = ""
            session.keyFingerprint = CopilotKeys.Credential.empty.fingerprint
            session.notice = String(localized: "The key was removed from Keychain.")
        }
    }

    private func loadAccounts() async throws {
        let snapshot = try await oauth.accounts()
        try Task.checkCancellation()
        try applyAccounts(snapshot)
    }

    private func applyAccounts(_ snapshot: CopilotOAuth.Accounts) throws {
        accountPending = false
        accounts = snapshot.all
        activeAccount = snapshot.active
        savedEndpoint = try CopilotEndpoint(.chatGPT, address: "")
        setProfile(snapshot.active?.id)
        if let current = snapshot.active {
            if current.canUsePlan {
                showWelcome = !defaults.bool(forKey: Self.welcomeKey)
            } else {
                notice = String(localized: "Enable ChatGPT plan usage at sign-in or choose another provider.")
            }
        }
    }

    func signIn() { authorize(new: false) }
    func addAccount() { authorize(new: true) }
    func selectAccount(_ account: CopilotAccount) { authorize(new: false, account: account) }

    private func authorize(new: Bool, account: CopilotAccount? = nil) {
        guard isOpen, provider == .chatGPT, !busy else { return }
        analysis.revoke()
        cancel()
        start { session in
            let snapshot: CopilotOAuth.Accounts
            if let account, account.signedIn && account.canUsePlan {
                snapshot = try await session.oauth.select(account)
            } else if new || account != nil {
                snapshot = try await session.oauth.signInAccounts(for: account)
            } else {
                snapshot = try await session.oauth.signInAccounts()
            }
            try Task.checkCancellation()
            session.messages = []
            session.replaceDraft("")
            try session.applyAccounts(snapshot)
            if session.activeAccount?.canUsePlan == true && session.models.isEmpty { try await session.fetchModels() }
        }
    }

    func dismissWelcome() {
        defaults.set(true, forKey: Self.welcomeKey)
        showWelcome = false
    }

    func signOut() {
        guard isOpen, !busy, provider == .chatGPT, let account = activeAccount else { return }
        analysis.revoke()
        clear()
        let signOut = Task { [oauth] in try await oauth.signOut(account) }
        signOutTask = signOut
        start { session in
            defer { session.signOutTask = nil }
            let result = await signOut.result
            guard session.provider == .chatGPT, session.isOpen, !session.accountPending else { return }
            session.resetConnection()
            // A denied Keychain operation must not immediately prompt again.
            if case .failure(CopilotOAuthError.storage) = result {
                session.notice = String(localized: "Sign-out could not be confirmed. Check Keychain access and try again.")
                return
            }
            switch result {
            case .success(let snapshot): try session.applyAccounts(snapshot)
            case .failure: try await session.loadAccounts()
            }
            if !session.accounts.contains(where: { $0.id == account.id && $0.signedIn }) {
                session.defaults.removeObject(forKey: "SudoCommander.Copilot.Model." + account.id + ".catalog")
            }
            do { _ = try result.get() } catch is CancellationError {
                session.notice = String(localized: "Cancelled")
            }
        }
    }

    /// Another window or app instance can change the active login while the network
    /// is busy. A new session of the same account also invalidates the old reply.
    private func checkAccount() async throws {
        try Task.checkCancellation()
        guard provider == .chatGPT else {
            guard let address = savedEndpoint else { throw CopilotServiceError.endpoint }
            _ = try await checkedKey(address)
            return
        }
        let snapshot = try await oauth.accounts()
        try Task.checkCancellation()
        guard snapshot.active != activeAccount else { return }
        analysis.revoke()
        messages = []
        replaceDraft("")
        expected = nil
        preview = nil
        try applyAccounts(snapshot)
        throw CopilotOAuthError.accountChanged
    }

    /// A URL alone does not identify a service account. Compare the stored
    /// value and revision to the connection the user actually activated.
    private func checkedKey(_ address: CopilotEndpoint) async throws -> String {
        let key = try await keys.credential(address)
        try Task.checkCancellation()
        guard savedEndpoint == address, provider == address.provider else { throw CopilotServiceError.keyChanged }
        guard key.revision == keyRevision, key.fingerprint == keyFingerprint else {
            analysis.revoke()
            savedEndpoint = nil
            hasAPIKey = false
            messages = []
            setProfile(nil)
            throw CopilotServiceError.keyChanged
        }
        return key.value
    }

    private func token(_ address: CopilotEndpoint) async throws -> String {
        switch address.provider {
        case .chatGPT:
            guard let activeAccount, activeAccount.canUsePlan else { throw CopilotServiceError.permission }
            do { return try await oauth.accessToken(for: activeAccount) } catch let error as CopilotOAuthError {
                if [.accountChanged, .signInRequired, .identity, .permission].contains(error) {
                    try await checkAccount()
                }
                throw error
            }
        case .api, .local:
            return try await checkedKey(address)
        case .offline: throw CopilotServiceError.endpoint
        }
    }

    func refreshModels() {
        guard isOpen, !busy, provider != .offline else { return }
        cancel()
        start(loadingConnection: true) { session in
            try await session.fetchModels()
            session.resumeDraft()
        }
    }

    private func fetchModels() async throws {
        guard let address = savedEndpoint else { throw CopilotServiceError.endpoint }
        let secret = try await token(address)
        try Task.checkCancellation()
        let fetched = try await client.models(address, token: secret)
        try await checkAccount()
        labels = Dictionary(uniqueKeysWithValues: fetched.map { ($0.id, $0.name) })
        models = fetched.map(\.id)
        let preferred = profile.flatMap { manualModels[$0] ?? defaults.string(forKey: $0) } ?? model
        internalChange = true
        model = models.contains(preferred) ? preferred : models.first ?? ""
        internalChange = false
        if let profile, models.contains(preferred) || defaults.string(forKey: profile) == nil {
            manualModels[profile] = nil
            defaults.set(model, forKey: profile)
        }
        if let profile, provider == .chatGPT { defaults.set(labels, forKey: profile + ".catalog") }
    }
}

extension CopilotSession {
    var analysisRecipient: CopilotAnalysisRecipient? {
        guard isOpen, canAsk, let savedEndpoint, !showWelcome else { return nil }
        return CopilotAnalysisRecipient(endpoint: savedEndpoint, model: model, account: activeAccount,
                                        revision: activeAccount?.analysisSession ?? keyRevision)
    }

    func beginReview(documents: Bool, sendList: Bool = false) {
        guard acceptsInput, !fromModel, let app else { return }
        let approved = !documents && offersAnalysis && sendList && analysis.skipReview
        cancel()
        dialogue = CopilotDialogue()
        analysis.open(in: app, question: draft, sendList: approved, documentMode: documents)
    }

    @discardableResult
    func verifyRecipient(_ expected: CopilotAnalysisRecipient) async throws -> String? {
        guard analysisRecipient == expected else { throw CopilotAnalysisError.changedRecipient }
        let secret: String?
        if expected.endpoint.provider == .chatGPT {
            try await checkAccount()
            secret = nil
        } else {
            secret = try await checkedKey(expected.endpoint)
        }
        guard analysisRecipient == expected else { throw CopilotAnalysisError.changedRecipient }
        return secret
    }

    func requestAnalysis(_ inventory: CopilotInventory, question: String,
                         recipient: CopilotAnalysisRecipient) async throws -> CopilotInventoryReply {
        guard analysisRecipient == recipient else { throw CopilotAnalysisError.changedRecipient }
        let oauthToken = recipient.endpoint.provider == .chatGPT ? try await token(recipient.endpoint) : ""
        try await analysis.validateForSending(inventory, question: question)
        let secret = try await verifyRecipient(recipient) ?? oauthToken
        try analysis.checkPermission(question: question)
        let reply = try await client.analyze(inventory, question: question, fromLeft: analysis.fromLeft,
                                             german: LanguageManager.shared.current == .german, endpoint: recipient.endpoint,
                                             model: recipient.model, token: secret)
        try await verifyRecipient(recipient)
        try analysis.checkContext()
        rememberAcceptedModel(model)
        return reply
    }

    func requestDocuments(_ request: CopilotDocumentRequest, inventory: CopilotInventory,
                          approval: UUID) async throws -> CopilotDocumentReport {
        let recipient = request.recipient
        guard analysisRecipient == recipient else { throw CopilotAnalysisError.changedRecipient }
        let oauthToken = recipient.endpoint.provider == .chatGPT ? try await token(recipient.endpoint) : ""
        try await analysis.revalidate(inventory)
        let secret = try await verifyRecipient(recipient) ?? oauthToken
        try analysis.documents.validate(request, approval: approval)
        let report = try await client.documentReport(request, token: secret)
        try await verifyRecipient(recipient)
        try analysis.documents.validate(request, approval: approval)
        rememberAcceptedModel(model)
        return report
    }

    func recordAnalysis(_ question: String, reply: String) {
        log(question, user: true)
        log(reply)
        replaceDraft("")
        hint = ""
        notice = ""
    }
}
