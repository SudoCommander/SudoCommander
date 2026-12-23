import Combine
import Foundation

struct CopilotMessage: Identifiable {
    let id = UUID()
    let isUser: Bool
    let text: String
}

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
            defaults.set(directMode, forKey: Self.directKey)
            // Switching modes must never confer the new policy on a pending proposal.
            cancel()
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
        didSet { if !draft.utf8.elementsEqual(oldValue.utf8) && !internalChange { resumeDraft() } }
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
    @Published private(set) var messages: [CopilotMessage] = []
    @Published private(set) var preview: CopilotPreview?
    @Published private(set) var hint = ""
    @Published private(set) var notice = ""
    @Published var showWelcome = false
    @Published private var readyToAsk = false
    @Published private(set) var offersPattern = false
    @Published private var pendingAction: CopilotAction?
    @Published private(set) var isLocalDraft = false
    private var submittedEarly = false
    private var labels: [String: String] = [:]
    private var manualModels: [String: String] = [:]
    private var profile: String?
    private var savedEndpoint: CopilotEndpoint?
    private var signOutTask: Task<CopilotOAuth.Accounts, Error>?
    private var keyRevision = ""
    private var keyFingerprint = CopilotKeys.Credential.empty.fingerprint
    private var internalChange = false
    private var revision = UUID()
    private var work: Task<Void, Never>?
    private var observing: Set<AnyCancellable> = []
    private var expected: CopilotContext?
    private weak var app: AppViewModel?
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

    var primaryTitle: String {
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
        if provider == .api { return String(localized: "Send to API") }
        return String(localized: "Send to \(provider.title)")
    }

    var canSubmit: Bool {
        guard isOpen, !busy, !showWelcome, let app, !app.commandsBlockedBySheet, app.onboardingStepIndex == nil else { return false }
        return pendingAction != nil || offersDocuments || offersAnalysis || offersPattern || preview != nil
            || (readyToAsk && (canAsk || accountPending))
    }

    private var canAsk: Bool {
        guard CopilotClient.validModel(model), savedEndpoint?.provider == provider else { return false }
        switch provider {
        case .chatGPT: return activeAccount?.canUsePlan == true && models.contains(model)
        case .api: return hasAPIKey
        case .local: return true
        case .offline: return false
        }
    }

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
        observe(app)
        changeConnection(deferAccount: true)
    }

    private func observe(_ app: AppViewModel) {
        for panel in [app.left, app.right] {
            panel.objectWillChange.receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.panelsChanged() }.store(in: &observing)
        }
        app.$activeSide.removeDuplicates().dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.panelsChanged() }.store(in: &observing)
    }

    private func panelsChanged() {
        guard let app, let expected, !expected.matches(CopilotActions.context(app)) else { return }
        cancelForPanelChange(expected)
    }

    private func cancelForPanelChange(_ context: CopilotContext) {
        cancel()
        isLocalDraft = context.selectionOnly && !draft.isEmpty
        hint = String(localized: "The panels changed. Edit your request or choose the action again.")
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
        fileChoices = []
        pendingAction = nil
        isLocalDraft = false
        submittedEarly = false
        offersPattern = false
        offersAnalysis = false
        offersDocuments = false
        readyToAsk = false
        busy = false
        hint = ""
    }

    func cancelFromInput() {
        let interruptedQuestion = busy && expected != nil && pendingAction == nil && !draft.isEmpty
        cancel()
        if interruptedQuestion {
            hint = String(localized: "Request cancelled. Edit the text to send it again.")
        }
    }

    func cancel() {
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

    private func log(_ text: String, user: Bool = false) {
        messages = Array((messages + [CopilotMessage(isUser: user, text: text)]).suffix(20))
    }

    /// The parser runs locally. Only an explicit submit of a classified, unrecognized
    /// request may cross the network. A blocked local request stays local.
    func resumeDraft() {
        cancel()
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isOpen, let app, !text.isEmpty else { return }
        let command = CopilotParser.parse(text)
        if notice == CopilotServiceError.invalid.localizedDescription { notice = "" }
        let context = CopilotActions.context(app, for: command?.localSelection)
        expected = context
        let stamp = revision
        let direct = directMode
        // Preserve one explicit submit while this exact draft is being checked.
        pendingAction = direct && command?.isCopy == true ? .copy : command?.pendingLocalAction
        isLocalDraft = context.selectionOnly || pendingAction != nil || command == .invalidNavigation
            || command == .invalidZIP || command == .invalidSelection
        work = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(150))
                guard self?.current(stamp, context, app) == true else { return }
                if CopilotDocuments.recognizes(text, command: command) {
                    self?.offersDocuments = true
                    return
                }
                if CopilotAnalysis.recognizes(text, command: command) {
                    self?.offersAnalysis = true
                    return
                }
                if command == .action(.markMask) {
                    self?.offersPattern = true
                    self?.hint = String(localized: "Local command")
                    return
                }
                let result = await CopilotActions.resolve(command, in: app, direct: direct && command != .action(.newFolder))
                guard let self, self.current(stamp, context, app) else { return }
                let submitted = self.submittedEarly ? self.pendingAction : nil
                self.pendingAction = nil
                self.submittedEarly = false
                self.present(result)
                if let submitted, self.preview?.action == submitted { self.submit() }
            } catch { return }
        }
    }

    private func current(_ stamp: UUID, _ context: CopilotContext, _ app: AppViewModel) -> Bool {
        guard !Task.isCancelled, stamp == revision, isOpen else { return false }
        guard !app.commandsBlockedBySheet, context.matches(CopilotActions.context(app)) else {
            cancelForPanelChange(context)
            return false
        }
        return true
    }

    func choose(_ action: CopilotAction) {
        guard isOpen, !busy, !showWelcome, let app, !app.commandsBlockedBySheet, app.onboardingStepIndex == nil else { return }
        let direct = directMode && action.supportsDirect
        let immediateCopy = direct && action == .copy
        if immediateCopy {
            guard draft.isEmpty, editingAction == nil, preview == nil, !fromModel else { return }
        }
        cancel()
        replaceDraft("")
        let context = CopilotActions.context(app, for: action)
        expected = context
        if action == .markMask || (direct && action == .newFolder) {
            edit(action, value: action == .markMask ? "*.pdf" : "")
            return
        }
        prepareChoice(.action(action), in: app, context: context, direct: direct, submitImmediately: immediateCopy)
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
        let value = argument
        if action == .newFolder, !CopilotParser.validFolderName(value) {
            hint = String(localized: "Enter one visible folder name without a path.")
            return
        }
        if action == .markMask, !CopilotParser.validMask(value) {
            hint = String(localized: "Enter one filename pattern such as *.pdf.")
            return
        }
        let stamp = revision
        let direct = directMode
        let suggested = fromModel
        work = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            let result = await CopilotActions.prepare(action, argument: value, in: app, direct: direct, fromModel: suggested)
            guard let self, self.current(stamp, context, app) else { return }
            self.present(result)
        }
    }

    /// A menu selection confirms only the row offered for this exact draft.
    func selectFile(_ choice: CopilotFileChoice) {
        guard isOpen, !busy, !showWelcome, let app, let context = expected,
              fileChoices.contains(where: { $0.id == choice.id }), current(revision, context, app) else { return }
        invalidateWork()
        isLocalDraft = true
        prepareChoice(.selectName(choice.name, exact: true), in: app, context: context, direct: directMode, submitImmediately: true)
    }

    private func prepareChoice(_ request: CopilotRequest, in app: AppViewModel, context: CopilotContext,
                               direct: Bool, submitImmediately: Bool) {
        busy = true
        let stamp = revision
        work = Task { [weak self] in
            let result = await CopilotActions.resolve(request, in: app, direct: direct)
            guard let self, self.current(stamp, context, app) else { return }
            self.present(result)
            if submitImmediately, let preview = self.preview, preview.action == .markMask || preview.direct { self.submit() }
        }
    }

    private func present(_ result: CopilotResolution) {
        busy = false
        switch result {
        case .unknown:
            readyToAsk = true
            if accountPending {
                hint = String(localized: "Load your account to ask ChatGPT. Your text stays here until you send it.")
            } else if !canAsk {
                hint = String(localized: "Try “Copy all PNG files” or configure a model for other questions.")
            } else {
                hint = ""
            }
        case .blocked(let reason):
            hint = reason
        case .chooseName(let names):
            fileChoices = names.map { CopilotFileChoice(name: $0) }
            hint = String(localized: "Several files match. Which one should I select?")
        case .ready(let value):
            preview = value
            hint = fromModel ? String(localized: "Model suggestion. Confirm to continue.") : String(localized: "Local command")
        }
    }

    func submit() {
        guard canSubmit, let app, let expected, current(revision, expected, app) else { return }
        if pendingAction != nil {
            submittedEarly = true
            busy = true
            return
        }
        if offersDocuments {
            openDocuments()
            return
        }
        if offersAnalysis {
            openAnalysis(sendList: analysis.skipReview)
            return
        }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if offersPattern {
            edit(.markMask, value: "*.pdf")
            return
        }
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
                let result = try await CopilotActions.execute(preview, in: app)
                try Task.checkCancellation()
                session.log(result)
            }
        } else if readyToAsk && accountPending {
            loadChatGPTAccount()
        } else if readyToAsk, let connection = savedEndpoint, canAsk {
            ask(text, app: app, context: expected, connection: connection)
        }
    }

    private func ask(_ text: String, app: AppViewModel, context: CopilotContext, connection: CopilotEndpoint) {
        let input = CopilotModelInput(prompt: text, fromLeft: context.fromLeft, count: context.selectionCount,
                                      german: LanguageManager.shared.current == .german)
        let modelID = model
        readyToAsk = false
        hint = String(localized: "Waiting for a reply…")
        let stamp = revision
        start { session in
            try await CopilotActions.validateLocal(context, in: app)
            let token = try await session.token(connection)
            guard session.current(stamp, context, app) else { return }
            let reply = try await session.client.ask(input, endpoint: connection, model: modelID, token: token)
            try await session.checkAccount()
            guard session.current(stamp, context, app) else { return }
            if let profile = session.profile, session.manualModels[profile] == modelID {
                session.defaults.set(modelID, forKey: profile)
                session.manualModels[profile] = nil
            }
            session.log(text, user: true)
            session.replaceDraft("")
            session.hint = ""
            switch reply {
            case .requestInventory(let reason):
                session.log(reason)
                session.cancel()
                session.analysis.open(in: app, question: text, request: reason)
            case .answer(let answer):
                session.log(answer)
                session.expected = nil
            case .proposal(let action, let argument):
                session.fromModel = true
                if session.directMode, action == .newFolder || action == .markMask {
                    session.edit(action, value: argument)
                    return
                }
                let result = await CopilotActions.prepare(action, argument: argument, in: app, direct: session.directMode, fromModel: true)
                guard session.current(stamp, context, app) else { return }
                session.present(result)
            }
        }
    }

    private func start(_ operation: @escaping @MainActor (CopilotSession) async throws -> Void) {
        let stamp = revision
        busy = true
        notice = ""
        work = Task { [weak self] in
            guard let self, self.revision == stamp, !Task.isCancelled else { return }
            do {
                try await operation(self)
            } catch {
                guard self.revision == stamp, !Task.isCancelled else { return }
                self.notice = (error as? LocalizedError)?.errorDescription ?? CopilotServiceError.connection.localizedDescription
                self.hint = ""
                if self.expected != nil && !self.draft.isEmpty { self.readyToAsk = true }
            }
            if self.revision == stamp { self.busy = false }
        }
    }
}

extension CopilotSession {
    private var addressKey: String { "SudoCommander.Copilot.Address." + provider.rawValue }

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

    private func changeConnection(deferAccount: Bool = false) {
        cancel()
        messages = []
        notice = ""
        resetConnection()
        internalChange = true
        endpoint = defaults.string(forKey: addressKey) ?? provider.defaultEndpoint
        internalChange = false
        guard isOpen else { return }
        defaults.set(provider.rawValue, forKey: Self.providerKey)
        // Opening the sidebar is not an instruction to authenticate with ChatGPT.
        if provider == .offline || (deferAccount && accountPending) { resumeDraft(); return }
        start { session in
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
        start { session in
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

    /// The toolbar always uses review. Only an explicit submit of a recognized
    /// request can consume a matching persistent permission.
    func openAnalysis() { openAnalysis(sendList: false) }

    func openDocuments() {
        guard isOpen, !busy, let app, !app.commandsBlockedBySheet, !showWelcome,
              !fromModel, app.onboardingStepIndex == nil else { return }
        cancel()
        analysis.open(in: app, question: draft, documentMode: true)
    }

    func resumeAfterAnalysis() {
        guard isOpen, !busy, !draft.isEmpty, let app, !app.commandsBlockedBySheet else { return }
        resumeDraft()
    }

    private func openAnalysis(sendList: Bool) {
        guard isOpen, !busy, let app, !app.commandsBlockedBySheet, !showWelcome,
              !fromModel, app.onboardingStepIndex == nil else { return }
        let approved = offersAnalysis && sendList && analysis.skipReview
        cancel()
        analysis.open(in: app, question: draft, sendList: approved)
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
        if let profile, manualModels[profile] == model {
            defaults.set(model, forKey: profile)
            manualModels[profile] = nil
        }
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
        if let profile, manualModels[profile] == model {
            defaults.set(model, forKey: profile)
            manualModels[profile] = nil
        }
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
