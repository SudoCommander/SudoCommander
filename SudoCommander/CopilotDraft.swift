import Combine
import Foundation

struct CopilotMessage: Identifiable {
    let id: UUID
    let isUser: Bool
    var text: String
    let suggestions: [CopilotSuggestion]
    let revision: UUID
}

/// Retry rights belong to a user-submitted question, never to a local command.
enum CopilotQuestionState {
    case idle, ready, switchingToAdvice, offerAdvice, sending, advising, retry, paused

    var awaitingReply: Bool { self == .sending || self == .advising }
}

/// Bind a button and its shortcut to the same draft and destination. A pending
/// local action must never become permission to send that text to a model.
enum CopilotSubmission: Equatable {
    case local(UUID, preview: UUID?)
    case loadAccount(UUID)
    case send(UUID, CopilotProvider, model: String, textOnly: Bool)
}

/// A transfer belongs to the panels on which it was typed. Keep that binding
/// even while account loading or a catalog refresh has cleared the preview.
enum CopilotDraftScope {
    case unbound, bound(CopilotContext), stale

    @MainActor
    mutating func observeChange(in app: AppViewModel, side: PanelSide?) {
        guard case .bound(let original) = self else { return }
        let switched = side.map { ($0 == .left) != original.fromLeft } ?? false
        if switched || !original.matches(CopilotActions.context(app)) { self = .stale }
    }

    mutating func bind(_ context: CopilotContext, command: CopilotRequest?) -> Bool {
        if command?.canRefreshSearch == true { return true }
        switch self {
        case .unbound: self = .bound(context)
        case .bound(let original):
            guard original.matches(context) else { self = .stale; return false }
        case .stale: return false
        }
        return true
    }
}

/// A typed draft can request help without authorizing any action on the panels.
@MainActor
struct CopilotDraft {
    static var panelChangeHint: String {
        String(localized: "The panels changed. Edit your request or choose the action again.")
    }

    static func observe(_ app: AppViewModel, change: @escaping (PanelSide?) -> Void) -> Set<AnyCancellable> {
        var observers = Set<AnyCancellable>()
        for panel in [app.left, app.right] {
            panel.objectWillChange.receive(on: DispatchQueue.main)
                .sink { _ in change(nil) }.store(in: &observers)
        }
        app.$activeSide.removeDuplicates().dropFirst().receive(on: DispatchQueue.main)
            .sink { change($0) }.store(in: &observers)
        return observers
    }

    let command: CopilotRequest?
    let documents: Bool
    let analysis: Bool
    let usesFilename: Bool
    var isQuestion: Bool { command == nil && !documents && !analysis && !usesFilename }
    var isLocalCommand: Bool { !documents && !analysis && command != .action(.markMask) }

    /// Incomplete syntax is already known while typing. Waiting for the
    /// debounced file check would discard an immediate Command-Return.
    var syntaxFailure: CopilotFailure? {
        guard !documents, !analysis else { return nil }
        switch command {
        case .invalidSearch: return .invalidSearch
        case .invalidZIP: return .invalidZIP
        case .invalidSelection: return .invalidArgument
        case .invalidNavigation: return .invalidNavigation
        default: return nil
        }
    }

    init(_ text: String, mode: CopilotSearchMode?) {
        let parsed = CopilotParser.parse(text)
        if let mode, case .searchSuggestion(let action, let term, _) = parsed {
            command = .searchSuggestion(action, term, mode)
        } else {
            command = parsed
        }
        usesFilename = CopilotParser.usesSuggestedFilename(text)
        documents = !usesFilename && CopilotDocuments.recognizes(text, command: parsed)
        analysis = !usesFilename && !documents && CopilotAnalysis.recognizes(text, command: parsed)
    }

    static func verifiedContext(_ context: CopilotContext?, in app: AppViewModel) async -> CopilotContext? {
        guard let context, context.isAvailable else { return nil }
        do {
            try await CopilotActions.validateLocal(context, in: app)
            return context
        } catch {
            return nil
        }
    }

    static func modelInput(_ text: String, context: CopilotContext?, in app: AppViewModel) -> CopilotModelInput {
        let panel = context.flatMap { $0.matches(CopilotActions.context(app)) ? $0 : nil }
        return CopilotModelInput(prompt: text, fromLeft: panel?.fromLeft, count: panel?.selectionCount,
                                 german: LanguageManager.shared.current == .german)
    }

    static func suggestion(_ offers: [CopilotSuggestion], direct: Bool, in app: AppViewModel) async -> CopilotPreview? {
        guard let offer = offers.first, offers.count == 1, offer.requiresPanels, case .action = offer.request else { return nil }
        let result = await CopilotActions.resolve(offer.request, in: app, direct: direct, fromModel: true)
        guard case .ready(let plan) = result else { return nil }
        return plan
    }

    static func updatedSearch(_ search: inout CopilotSearchMemory?, in app: AppViewModel) -> CopilotSearchMemory? {
        if var latest = search, latest.update(in: app) { search = latest }
        return search
    }

    static func archive(_ reference: CopilotParser.ArchiveReference, search: CopilotSearchMemory?,
                        in app: AppViewModel) async -> CopilotResolution {
        guard let search else { return .blocked(String(localized: "Start a Copilot search first.")) }
        if reference == .marked && app.activePanel.selection.isEmpty { return .blocked(CopilotFailure.missing.localizedDescription) }
        return await CopilotActions.prepareResults(search, in: app, preferMarks: reference != .results)
    }

    static func argumentHint(_ value: String, for action: CopilotAction) -> String? {
        if action == .newFolder, !CopilotParser.validFolderName(value) {
            return String(localized: "Enter one visible folder name without a path.")
        }
        if action == .markMask, !CopilotParser.validMask(value) {
            return String(localized: "Enter one filename pattern such as *.pdf.")
        }
        return nil
    }

    static func checkArgument(_ value: String, for action: CopilotAction, in app: AppViewModel,
                              direct: Bool, fromModel: Bool, completion: @escaping (CopilotResolution) -> Void) -> Task<Void, Never> {
        Task {
            do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            let result = await CopilotActions.prepare(action, argument: value, in: app, direct: direct, fromModel: fromModel)
            if !Task.isCancelled { completion(result) }
        }
    }
}

extension CopilotSession {
    var acceptsInput: Bool {
        isOpen && !busy && !showWelcome && app?.commandsBlockedBySheet == false && app?.onboardingStepIndex == nil
    }

    var hasTransferMarks: Bool {
        guard let panel = app?.activePanel, !panel.selection.isEmpty else { return false }
        return panel.items.contains { !$0.isParentEntry && panel.selection.contains($0.id) }
    }

    func canArchiveSearch(_ id: UUID) -> Bool {
        guard let app, acceptsInput, !app.isFileOperationActive, !app.isDeepCompareActive,
              draft.isEmpty, editingAction == nil, !fromModel, preview == nil,
              let search = lastSearch, search.messageID == id, search.matches?.isEmpty == false,
              !search.stale, !search.incomplete, search.proposedTarget != nil,
              messages.contains(where: { $0.id == id }) else { return false }
        return !search.sameDestination && !app.inactivePanel.isRecursiveSearchActive
    }

    func canAdopt(_ message: CopilotMessage, at index: Int) -> Bool {
        guard acceptsInput, draft.isEmpty, editingAction == nil, !fromModel, preview == nil,
              messages.contains(where: { $0.id == message.id }), message.suggestions.indices.contains(index) else { return false }
        return !message.suggestions[index].requiresPanels || (message.revision == revision && expected != nil)
    }

    func canRunSuggestion(_ message: CopilotMessage, at index: Int) -> Bool {
        guard canAdopt(message, at: index), message.revision == revision, let app else { return false }
        if !message.suggestions[index].requiresPanels {
            return suggestedSearchScope == CopilotSearchScope(app) && app.activePanel.currentURL.isFileURL
        }
        return suggestedPreview != nil && expected?.matches(CopilotActions.context(app)) == true
    }

    /// Toolbar buttons always review. Only an explicit submission can use
    /// a matching persistent list permission.
    func openAnalysis() { beginReview(documents: false) }
    func openDocuments() { beginReview(documents: true) }

    func resumeAfterAnalysis() {
        guard isOpen, !busy, !draft.isEmpty, let app, !app.commandsBlockedBySheet else { return }
        resumeDraft()
    }

    var canMoveSelectionOrCursor: Bool {
        guard let app else { return false }
        return CopilotActions.context(app).canQuickCopy
    }

    var transferHint: String? {
        if !draft.isEmpty { return String(localized: "Finish your draft or clear the input to use the quick actions.") }
        return canMoveSelectionOrCursor ? nil : CopilotFailure.copySource.localizedDescription
    }

    /// Analysis offers are safe to rebuild before a dialog exists. No inventory
    /// or consent is carried over and the user still has to submit the draft.
    var canRefreshPreview: Bool {
        guard !fromModel, editingAction == nil, !draft.isEmpty else { return false }
        let input = CopilotDraft(draft, mode: nil)
        return preparesArchive || input.documents || input.analysis || input.command?.canRefreshSearch == true
    }

    var readyToAsk: Bool { questionState == .ready || questionState == .retry }

    var canRepeatQuestion: Bool { acceptsInput && canAsk && questionState == .paused }

    /// A failed or cancelled account load can only be retried explicitly.
    var canLoadForAdvice: Bool {
        acceptsInput && missingMark == nil && accountPending && !readyToAsk && !canSubmit && !hint.isEmpty
            && editingAction == nil && !fromModel && fileChoices.isEmpty
            && !CopilotParser.usesSuggestedFilename(draft)
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canAsk: Bool {
        guard CopilotClient.validModel(model), savedEndpoint?.provider == provider else { return false }
        switch provider {
        case .chatGPT: return activeAccount?.canUsePlan == true && models.contains(model)
        case .api: return hasAPIKey
        case .local: return true
        case .offline: return false
        }
    }

    func message(for result: CopilotResolution) -> String {
        switch result {
        case .unknown:
            if accountPending {
                return String(localized: "Load your account to ask ChatGPT. Your text stays here until you send it.")
            }
            return canAsk ? "" : String(localized: "Try “Copy all PNG files” or configure a model for other questions.")
        case .blocked(let reason): return reason
        case .chooseName: return String(localized: "Several files match. Which one should I select?")
        case .ready(let value):
            if value.searchMode != nil { return String(localized: "Suggested search") }
            return fromModel ? String(localized: "Model suggestion. Confirm to continue.") : String(localized: "Local command")
        }
    }

    var primaryCopyOffer: CopilotDialogue.MissingMark? {
        missingMark ?? initialCopyOffer
    }

    /// Only the original request can be sent separately. Never send a bare
    /// “marked” reply, the offered folder names or a copy of the selection.
    var copyAdviceSubmission: CopilotSubmission? {
        guard initialCopyOffer != nil, questionState == .offerAdvice, canAskForAdvice else { return nil }
        return .send(revision, provider, model: model, textOnly: true)
    }

    var primaryTitle: String {
        if renameOffer != nil && !draft.isEmpty { return String(localized: "Rename") }
        if let primaryCopyOffer { return primaryCopyOffer.title }
        if sendsDraftOnly || questionState == .switchingToAdvice { return sendTitle }
        if offersSearchSummary { return String(localized: "Show Matches") }
        if preparesArchive { return String(localized: "Find Files for ZIP") }
        if canLoadForAdvice { return String(localized: "Load ChatGPT Account") }
        if questionState == .retry || questionState == .paused { return String(localized: "Retry Question") }
        if preview?.searchMode != nil { return String(localized: "Start Search") }
        if pendingAction == .copy || (preview?.direct == true && preview?.action == .copy && !fromModel) {
            return String(localized: "Copy Now")
        }
        if pendingAction == .packZip {
            return directMode ? String(localized: "Create ZIP") : String(localized: "Create ZIP…")
        }
        if let pendingAction { return pendingAction.title }
        if isLocalDraft && preview == nil { return String(localized: "Local command") }
        if offersDocuments { return String(localized: "Analyze Documents…") }
        if offersAnalysis { return analysis.skipReview ? String(localized: "Send List") : String(localized: "Analyze Folder…") }
        if offersPattern { return String(localized: "Enter Pattern…") }
        if directMode, preview?.action == .newFolder, preview?.argument.isEmpty == true {
            return String(localized: "Enter Name…")
        }
        if let preview { return preview.title }
        if let editingAction {
            return editingAction == .newFolder ? String(localized: "Create Folder") : String(localized: "Select by Pattern")
        }
        if accountPending && readyToAsk { return String(localized: "Load ChatGPT Account") }
        if provider == .offline || accountPending { return String(localized: "Local command") }
        return sendTitle
    }

    var sendTitle: String {
        if provider == .api { return String(localized: "Send to API") }
        return String(localized: "Send to \(provider.title)")
    }

    var canSubmit: Bool {
        guard acceptsInput else { return false }
        if let renameOffer, !draft.isEmpty, let app { return renameOffer.isCurrent(in: app) }
        if primaryCopyOffer != nil { return true }
        return pendingAction != nil || offersDocuments || offersAnalysis || offersPattern || offersSearchSummary || preview != nil
            || (readyToAsk && (canAsk || accountPending))
    }

    /// Only a completed local check can offer a text-only request.
    var sendsDraftOnly: Bool {
        questionState == .offerAdvice && canAskForAdvice && !canSubmit && fileChoices.isEmpty
    }

    var composerHint: String {
        if let initialCopyOffer { return initialCopyOffer.hint }
        guard sendsDraftOnly || questionState == .switchingToAdvice else { return hint }
        let disclosure = String(localized: "Only your text will be sent.")
        return hint.isEmpty ? disclosure : "\(hint)\n\(disclosure)"
    }

    var primarySubmission: CopilotSubmission? {
        if sendsDraftOnly { return .send(revision, provider, model: model, textOnly: true) }
        guard canSubmit else { return nil }
        if !readyToAsk { return .local(revision, preview: preview?.id ?? renameOffer?.id) }
        if accountPending { return .loadAccount(revision) }
        return .send(revision, provider, model: model, textOnly: false)
    }

    func submit(_ displayed: CopilotSubmission?) {
        guard let displayed, displayed == primarySubmission || displayed == copyAdviceSubmission else { return }
        if case .send(_, _, _, true) = displayed { askForAdvice() } else { submit() }
    }

    var canAskForAdvice: Bool {
        acceptsInput && missingMark == nil && canAsk && !readyToAsk && editingAction == nil && !fromModel
            && !CopilotParser.usesSuggestedFilename(draft)
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Route explicit menu, message and keyboard choices through the same revision checks.
extension CopilotSession {
    /// A menu selection confirms only the row offered for this exact draft.
    func selectFile(_ choice: CopilotFileChoice) {
        guard isOpen, !busy, !showWelcome, let app, let context = expected,
              fileChoices.contains(where: { $0.id == choice.id }) else { return }
        prepareLocalChoice(.selectName(choice.name, exact: true), in: app, context: context, direct: directMode)
    }

    func selectSearchMode(_ mode: CopilotSearchMode, for displayed: CopilotPreview) {
        guard acceptsInput, !fromModel, let app, let context = expected, let preview,
              preview.searchMode != nil, preview.searchMode != mode, displayed.searchMode == preview.searchMode,
              displayed.action == preview.action, displayed.argument == preview.argument, displayed.context == context else { return }
        prepareLocalChoice(.searchSuggestion(preview.action, preview.argument, mode), in: app, context: context, mode: mode)
    }

    /// The action button is the explicit approval. Never run the model's prose.
    func adopt(_ id: UUID, at index: Int) {
        guard let app, let message = messages.first(where: { $0.id == id }), canRunSuggestion(message, at: index) else { return }
        let offer = message.suggestions[index]
        if !offer.requiresPanels {
            editSuggestion(id, at: index)
            guard let context = expected, draft == offer.command else { return }
            prepareLocalChoice(offer.request, in: app, context: context)
            return
        }
        acceptSuggestedPreview(message, in: app)
    }

    func editSuggestion(_ id: UUID, at index: Int) {
        guard let app, let message = messages.first(where: { $0.id == id }), canAdopt(message, at: index) else { return }
        let offer = message.suggestions[index]
        if !offer.requiresPanels {
            draft = offer.command
            return
        }
        reviewModelSuggestion(offer, message: message, in: app)
    }

    /// Resolve only the row shown in this revision. A separate submission
    /// always confirms the resulting preview, including in Direct mode.
    func reviewCopy(_ offer: CopilotDialogue.MissingMark, folder: FileItem? = nil) {
        guard acceptsInput, let app, offer.id == revision, offer == primaryCopyOffer,
              offer.context.matches(CopilotActions.context(app)), folder == nil || folderPicker == offer else { return }
        if folder == nil && offer.item == nil {
            if offer.folders.isEmpty { app.focusCommander() } else { folderPicker = offer }
            return
        }
        prepareCopyReview(offer, folder: folder, in: app)
    }

    func submit() {
        guard canSubmit, let app else { return }
        if let renameOffer { renameFile(renameOffer.id); return }
        if let primaryCopyOffer { reviewCopy(primaryCopyOffer); return }
        if offersSearchSummary { showSearchSummary(in: app); return }
        if readyToAsk {
            if accountPending { loadChatGPTAccount() } else { ask() }
            return
        }
        submitLocal(in: app)
    }

    func askForAdvice() { if canAskForAdvice { ask(adviceOnly: true) } }

    /// After cancellation or a discarded action the shortcut stays inactive.
    /// An explicit retry starts a new question with freshly validated panels.
    func repeatQuestion() { if canRepeatQuestion { ask() } }
}
