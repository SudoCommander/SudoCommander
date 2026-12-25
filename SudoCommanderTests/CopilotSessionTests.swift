import XCTest
@testable import SudoCommander

actor CopilotStubServer {
    private(set) var requests: [URLRequest] = []
    private(set) var replies = 0
    private var held: CheckedContinuation<Void, Never>?
    private let holdResponse: Bool
    var waiting: Bool { held != nil }
    private var modelList = ["local-model"]
    private var proposal = #"{"action":"markMask","argument":"*.pdf","message":""}"#

    func offerModels(_ models: [String]) { modelList = models }
    func propose(_ value: String) { proposal = value }

    init(holdResponse: Bool = false) { self.holdResponse = holdResponse }

    func respond(_ request: URLRequest) async throws -> Data {
        requests.append(request)
        if request.url?.lastPathComponent == "models" {
            return try JSONSerialization.data(withJSONObject: [
                "data": modelList.map { ["id": $0] },
                "models": modelList.map { ["slug": $0, "visibility": "list"] }
            ])
        }
        if holdResponse { await withCheckedContinuation { held = $0 } }
        defer { replies += 1 }
        if request.url?.lastPathComponent == "responses" {
            let part = ["type": "output_text", "text": proposal]
            let reply: [String: Any] = ["type": "message", "content": [part]]
            let result: [String: Any] = ["status": "completed", "output": [reply]]
            let line = try JSONSerialization.data(withJSONObject: ["type": "response.completed", "response": result])
            return Data("data: ".utf8) + line
        }
        let choice: [String: Any] = ["finish_reason": "stop", "message": ["content": proposal]]
        return try JSONSerialization.data(withJSONObject: ["choices": [choice]])
    }

    func release() {
        held?.resume()
        held = nil
    }
}

private actor SignOutPause {
    private(set) var entered = false
    private(set) var finished = false

    func pause() async throws {
        entered = true
        defer { finished = true }
        try await Task.sleep(for: .seconds(15))
    }
}

@MainActor
final class CopilotSessionTests: XCTestCase {
    var app: AppViewModel!
    private var suite: String!
    var defaults: UserDefaults!
    var root: URL!

    override func setUp() async throws {
        suite = "CopilotSessionTests-" + UUID().uuidString
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let other = root.appendingPathComponent("private-target")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("never transmit".utf8).write(to: root.appendingPathComponent("private-name.pdf"))
        let persistence = PanelTabsPersistence(defaults: defaults)
        let left = PanelViewModel(side: .left, fallbackURL: root, showHidden: false, persistence: persistence)
        let right = PanelViewModel(side: .right, fallbackURL: other, showHidden: false, persistence: persistence)
        app = AppViewModel(testingLeft: left, right: right)
        app.confirmationOverride = { _ in XCTFail("Unrequested transfer"); return false }
        await left.load()
        await right.load()
        app.activate(.left)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        app = nil
        try FileManager.default.removeItem(at: root)
    }

    func waitFor(_ condition: () async -> Bool, line: UInt = #line) async throws {
        for _ in 0..<250 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out", line: line)
    }

    func session(_ service: CopilotStubServer, provider: CopilotProvider) async throws -> CopilotSession {
        let client = CopilotClient { try await service.respond($0) }
        let session = CopilotSession(defaults: defaults, client: client, keys: CopilotKeys(inMemory: true))
        session.toggle(app)
        session.provider = provider
        try await waitFor { !session.busy }
        return session
    }

    func test_LocalMatching_OfflinePreviewThenExplicitApprovalAndNoServiceTraffic() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        session.model = "local-model"
        session.draft = "Markiere alle PDF"
        // An early submit can be buffered while the file identities are checked.
        try await waitFor { session.canSubmit && session.preview != nil }
        XCTAssertEqual(session.preview?.action, .markMask)
        XCTAssertTrue(app.left.selection.isEmpty)
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertEqual(app.left.selection.count, 1)
        XCTAssertEqual(session.messages.count, 2)
        session.draft = "Kopiere den Ordner missing nach private-target"
        try await waitFor { !session.hint.isEmpty }
        XCTAssertFalse(session.canSubmit)
        session.submit()
        session.toggle(app)
        XCTAssertTrue(session.messages.isEmpty)
        XCTAssertTrue(session.draft.isEmpty)
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_Question_NoAutomaticContactOrLocalHistoryAndModelProposalRequiresAnotherSubmit() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        session.refreshModels()
        try await waitFor { !session.busy }
        XCTAssertEqual(session.model, "local-model")
        session.draft = "Could you highlight the documents?"
        try await waitFor { session.canSubmit }
        let before = await server.requests
        XCTAssertEqual(before.count, 1)
        XCTAssertNil(session.preview)
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertEqual(session.preview?.action, .markMask)
        XCTAssertEqual(session.preview?.argument, "*.pdf")
        XCTAssertTrue(app.left.selection.isEmpty)
        let sent = await server.requests
        XCTAssertEqual(sent.count, 2)
        let request = try XCTUnwrap(sent.last)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:1234/v1/chat/completions")
        let bytes = try XCTUnwrap(request.httpBody)
        let text = try XCTUnwrap(String(data: bytes, encoding: .utf8))
        XCTAssertFalse(text.contains("private-name"))
        XCTAssertFalse(text.contains("private-target"))
        XCTAssertFalse(text.contains(suite))
        XCTAssertFalse(text.contains("never transmit"))
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertEqual(app.left.selection.count, 1)
        session.draft = "Second question"
        try await waitFor { session.canSubmit }
        session.submit()
        try await waitFor { !session.busy }
        let history = await server.requests
        let last = try XCTUnwrap(history.last?.httpBody)
        XCTAssertFalse(try XCTUnwrap(String(data: last, encoding: .utf8)).contains("highlight the documents"))
        session.toggle(app)
    }

    func test_CancelQuestion_KeepsDraftAndExplainsHowToSendAgain() async throws {
        let server = CopilotStubServer(holdResponse: true)
        let session = try await session(server, provider: .local)
        session.model = "local-model"
        let question = "Which documents should I highlight?"
        session.draft = question
        try await waitFor { session.canSubmit }
        session.submit()
        try await waitFor { await server.waiting }

        session.cancelFromInput()
        XCTAssertFalse(session.busy)
        XCTAssertFalse(session.canSubmit)
        XCTAssertTrue(session.canRepeatQuestion)
        XCTAssertEqual(session.draft, question)
        let hint = session.hint
        XCTAssertEqual(hint, String(localized: "Request cancelled. Your draft is still here."))
        session.submit()
        await server.release()
        try await waitFor { await server.replies == 1 }
        XCTAssertEqual(session.hint, hint)
        XCTAssertFalse(session.canSubmit)
        XCTAssertEqual(session.draft, question)

        session.draft = "Which reports should I highlight?"
        try await waitFor { session.canSubmit }
        XCTAssertFalse(session.canRepeatQuestion)
        XCTAssertTrue(session.hint.isEmpty)
        XCTAssertTrue(session.messages.isEmpty)
        XCTAssertNil(session.preview)
        XCTAssertTrue(app.left.selection.isEmpty)
        XCTAssertTrue(app.right.selection.isEmpty)
        let requests = await server.requests
        XCTAssertEqual(requests.count, 1)
        session.toggle(app)
    }

    func test_DelayedModelReply_CannotProposeChangesAfterPanelSwitch() async throws {
        let server = CopilotStubServer(holdResponse: true)
        let session = try await session(server, provider: .local)
        session.model = "local-model"
        session.draft = "Which documents should I highlight?"
        try await waitFor { session.canSubmit }
        session.submit()
        try await waitFor { await server.waiting }
        app.activate(.right)
        await server.release()
        try await waitFor { !session.busy }
        XCTAssertFalse(session.canSubmit)
        XCTAssertNil(session.preview)
        XCTAssertTrue(session.messages.isEmpty)
        XCTAssertFalse(session.draft.isEmpty)
        XCTAssertTrue(app.left.selection.isEmpty)
        XCTAssertTrue(app.right.selection.isEmpty)
        session.toggle(app)
    }

    private func keyedSession(_ provider: CopilotProvider, server: CopilotStubServer,
                              keys: CopilotKeys) async throws -> (CopilotSession, CopilotEndpoint) {
        let address = try CopilotEndpoint(provider, address: provider.defaultEndpoint)
        try await keys.write("fixture-first", to: address)
        let session = CopilotSession(defaults: defaults, client: CopilotClient { try await server.respond($0) }, keys: keys)
        session.toggle(app)
        session.provider = provider
        try await waitFor { !session.busy }
        session.model = "test-a"
        session.draft = "Could you highlight the documents?"
        try await waitFor { session.canSubmit }
        return (session, address)
    }

    func test_OtherInstance_ReplacedKeyMustNotReceivePendingText() async throws {
        for provider in [CopilotProvider.api, .local] {
            let server = CopilotStubServer()
            let keys = CopilotKeys(inMemory: true)
            let (session, address) = try await keyedSession(provider, server: server, keys: keys)
            try await keys.write("fixture-second", to: address)
            session.submit()
            try await waitFor { !session.busy }
            let sent = await server.requests
            XCTAssertTrue(sent.isEmpty)
            XCTAssertFalse(session.notice.isEmpty)
            XCTAssertNil(session.preview)
            XCTAssertFalse(session.hasAPIKey)
            session.toggle(app)
        }
    }

    func test_OtherInstance_KeyRevisionChangeRejectsDelayedSuggestionEvenForSameValue() async throws {
        let server = CopilotStubServer(holdResponse: true)
        let keys = CopilotKeys(inMemory: true)
        let (session, address) = try await keyedSession(.api, server: server, keys: keys)
        session.submit()
        try await waitFor { await server.waiting }
        try await keys.write("fixture-first", to: address)
        await server.release()
        try await waitFor { !session.busy }
        XCTAssertFalse(session.notice.isEmpty)
        XCTAssertNil(session.preview)
        XCTAssertTrue(session.messages.isEmpty)
        session.toggle(app)
    }

    func test_OtherInstance_KeyRemovedBeforeApprovingSuggestionRejectsIt() async throws {
        let server = CopilotStubServer()
        let keys = CopilotKeys(inMemory: true)
        let (session, address) = try await keyedSession(.local, server: server, keys: keys)
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertEqual(session.preview?.action, .markMask)
        try await keys.write(nil, to: address)
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertTrue(app.left.selection.isEmpty)
        XCTAssertFalse(session.notice.isEmpty)
        session.toggle(app)
    }

    func test_KeyChangedBeforeCatalogRefresh_DoesNotLoadNewAccountsModels() async throws {
        let server = CopilotStubServer()
        let keys = CopilotKeys(inMemory: true)
        let (session, address) = try await keyedSession(.api, server: server, keys: keys)
        try await keys.write("fixture-other", to: address)
        session.refreshModels()
        try await waitFor { !session.busy }
        let sent = await server.requests
        XCTAssertTrue(sent.isEmpty)
        XCTAssertFalse(session.hasAPIKey)
        session.toggle(app)
    }

    func test_CancelSignOut_BeforeAndDuringRevocationMatchesStoredLogin() async throws {
        for duringRevocation in [false, true] {
            let fixture = CopilotOAuthFixture()
            let login = CopilotOAuthSession(access: "fixture", refresh: "fixture-refresh", identity: "id", nonce: "nonce",
                                            scopes: ["resource.invoke", "chatgpt.tokens.use.direct"],
                                            expires: .distantFuture, earliestRefresh: nil)
            let account = CopilotOAuthState.Registration(client: "test", sessionID: UUID(), session: login)
            try fixture.store.save(CopilotOAuthState(registrations: [account], active: account.id))
            let hold = SignOutPause()
            var store = fixture.store
            if !duringRevocation { store.acquire = { try await hold.pause(); return {} } }
            let transport = CopilotOAuthTransport { _ in
                try await hold.pause()
                throw CancellationError()
            }
            let session = CopilotSession(defaults: defaults, oauth: CopilotOAuth(store: store, transport: transport))
            session.toggle(app)
            session.provider = .chatGPT
            try await waitFor { !session.busy }
            session.dismissWelcome()
            XCTAssertTrue(session.activeAccount?.signedIn == true)
            session.signOut()
            try await waitFor { await hold.entered }
            session.cancel()
            try await waitFor { await hold.finished && !session.busy }
            if duringRevocation {
                try await waitFor { fixture.state?.activeAccount == nil }
                XCTAssertEqual(session.notice, CopilotOAuthError.unconfirmedRevocation.localizedDescription)
            } else {
                XCTAssertNotNil(fixture.state?.activeAccount)
            }
            XCTAssertEqual(session.activeAccount, fixture.state?.activeAccount)
            session.toggle(app)
        }
    }

    func test_APIKey_PerEndpointNoCredentialInPreferences() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .api)
        session.saveConnection(key: "synthetic-marker")
        try await waitFor { !session.busy }
        XCTAssertTrue(session.hasAPIKey)
        session.model = "test-a"
        session.endpoint = "https://example.invalid/v1"
        XCTAssertFalse(session.hasAPIKey)
        XCTAssertTrue(session.model.isEmpty)
        session.saveConnection(key: "")
        try await waitFor { !session.busy }
        XCTAssertFalse(session.hasAPIKey)
        session.endpoint = CopilotProvider.api.defaultEndpoint
        session.saveConnection(key: "")
        try await waitFor { !session.busy }
        XCTAssertTrue(session.hasAPIKey)
        XCTAssertEqual(session.model, "test-a")
        let prefs = try XCTUnwrap(defaults.persistentDomain(forName: suite))
        XCTAssertFalse(String(describing: prefs).contains("synthetic-marker"))
        session.forgetKey()
        try await waitFor { !session.busy }
        XCTAssertFalse(session.hasAPIKey)
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
        session.toggle(app)
    }

    func test_ModelList_TemporaryAbsenceDoesNotReplacePreferredID() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        await server.offerModels(["first", "preferred"])
        session.refreshModels()
        try await waitFor { !session.busy }
        session.model = "preferred"
        await server.offerModels(["replacement"])
        session.refreshModels()
        try await waitFor { !session.busy }
        XCTAssertEqual(session.model, "replacement")
        await server.offerModels(["replacement", "preferred"])
        session.refreshModels()
        try await waitFor { !session.busy }
        XCTAssertEqual(session.model, "preferred")
        session.toggle(app)
    }

    func test_Preview_CannotActBehindSheetOrAfterSelectionOrDraftChanged() async throws {
        let session = try await session(CopilotStubServer(), provider: .offline)
        session.choose(.selectAll)
        try await waitFor { session.canSubmit }
        app.showHelp = true
        session.submit()
        XCTAssertTrue(app.left.selection.isEmpty)
        app.showHelp = false
        session.draft = "Different question"
        session.submit()
        XCTAssertTrue(app.left.selection.isEmpty)
        session.choose(.selectAll)
        XCTAssertEqual(session.draft, "Different question")
        session.draft = ""
        session.choose(.selectAll)
        try await waitFor { session.canSubmit }
        app.left.selection = [try XCTUnwrap(app.left.items.first { $0.kind == .regularFile }).id]
        session.submit()
        XCTAssertNil(session.preview)
        XCTAssertEqual(app.left.selection.count, 1)
        session.toggle(app)
    }

    func test_Connection_SavePreservesModelButNeverPersistsKeyAsModelName() async throws {
        let session = try await session(CopilotStubServer(), provider: .api)
        session.endpoint = "https://example.invalid/v1"
        session.model = "wanted"
        session.saveConnection(key: "synthetic-marker")
        try await waitFor { !session.busy }
        XCTAssertEqual(session.model, "wanted")
        session.model = "synthetic-marker"
        let prefs = try XCTUnwrap(defaults.persistentDomain(forName: suite))
        XCTAssertFalse(String(describing: prefs).contains("synthetic-marker"))
        session.toggle(app)
    }

    func test_StoredChatGPT_AutoLoadsOnceAndLocalCommandsNeverRetryOrSendNames() async throws {
        let fixture = CopilotOAuthFixture()
        fixture.denyReads()
        let server = CopilotStubServer()
        defaults.set(CopilotProvider.chatGPT.rawValue, forKey: "SudoCommander.Copilot.Provider")
        let session = CopilotSession(defaults: defaults, client: CopilotClient { try await server.respond($0) },
                                     oauth: CopilotOAuth(store: fixture.store))
        session.toggle(app)
        try await waitFor { !session.busy }
        XCTAssertEqual(fixture.readCount, 1)
        XCTAssertEqual(session.notice, CopilotOAuthError.storage.localizedDescription)
        session.draft = "markiere private name"
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertEqual(app.left.selection.count, 1)
        XCTAssertEqual(fixture.readCount, 1)
        session.draft = "Question for the model"
        try await waitFor { session.canSubmit }
        XCTAssertEqual(session.primaryTitle, String(localized: "Load ChatGPT Account"))
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertEqual(fixture.readCount, 2)
        XCTAssertTrue(session.accountPending)
        XCTAssertEqual(session.draft, "Question for the model")
        session.draft = "select *.pdf"
        try await waitFor { session.preview != nil }
        XCTAssertEqual(fixture.readCount, 2)
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
        session.toggle(app)
    }

    func test_NamedChoice_AlwaysRequiresOneExplicitCurrentChoiceAndNeverSends() async throws {
        app.left.autoReloadSuspended = true
        defer { app.left.autoReloadSuspended = false }
        let matchingNames = [
            "Kapitel_06.md",
            "Kapitel-006.pdf"
        ]
        for name in matchingNames + ["Kapitel_60.md"] {
            try Data().write(to: root.appendingPathComponent(name))
        }
        await app.left.load()
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        session.model = "local-model"
        session.directMode = true
        session.draft = "markiere kapitel 6\n"
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertEqual(Set(session.fileChoices.map(\.name)), Set(matchingNames))
        XCTAssertTrue(app.left.selection.isEmpty)
        XCTAssertFalse(session.canSubmit)
        let stale = try XCTUnwrap(session.fileChoices.first)
        session.draft = "markiere kapitel 7"
        try await waitFor { !session.hint.isEmpty }
        XCTAssertTrue(session.isLocalDraft)
        XCTAssertFalse(session.canSubmit)
        session.draft = "select KAPITEL6"
        try await waitFor { session.fileChoices.count == 2 }
        session.selectFile(stale)
        XCTAssertFalse(session.busy)
        XCTAssertTrue(app.left.selection.isEmpty)
        let fresh = try XCTUnwrap(session.fileChoices.first { $0.name == "Kapitel_06.md" })
        session.selectFile(fresh)
        try await waitFor { !session.busy }
        XCTAssertEqual(app.left.selection.count, 1, session.hint + session.notice + " • " + String(session.messages.count))
        XCTAssertEqual(app.left.items.first { app.left.selection.contains($0.id) }?.name, "Kapitel_06.md")
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
        session.toggle(app)
    }

    func test_NamedSelection_LiteralNamesWinAndInvalidNamesNeverGoToTheModel() async throws {
        for name in ["The Report.pdf", "Report.pdf", "All Hands.pdf", "Hands.pdf", ".hidden", "other.hidden"] {
            try Data().write(to: root.appendingPathComponent(name))
        }
        app.left.showHidden = true
        await app.left.load()
        for (command, name) in [("select The Report.pdf", "The Report.pdf"), ("select All Hands.pdf", "All Hands.pdf"),
                                ("markiere\nReport.pdf", "Report.pdf"), ("select\t.hidden", ".hidden")] {
            app.left.clearSelection()
            guard case .ready(let preview) = await CopilotActions.parse(command, in: app) else {
                XCTFail(command)
                continue
            }
            _ = try await CopilotActions.execute(preview, in: app)
            XCTAssertEqual(app.left.items.filter { app.left.selection.contains($0.id) }.map(\.name), [name], command)
        }
        for text in ["select ../Report.pdf", "markiere " + String(repeating: "a", count: 1025)] {
            guard case .blocked = await CopilotActions.parse(text, in: app) else { return XCTFail("Forwarded invalid selection") }
        }
    }

    func test_NamedSelection_ReplacementBeforeWatcherReloadBlocksSelection() async throws {
        app.left.autoReloadSuspended = true
        defer { app.left.autoReloadSuspended = false }
        let url = root.appendingPathComponent("private-name.pdf")
        try FileManager.default.moveItem(at: url, to: root.appendingPathComponent("original"))
        try Data().write(to: url)
        guard case .blocked = await CopilotActions.parse("select private-name.pdf", in: app) else {
            return XCTFail("The listed file was replaced")
        }
    }

    func test_Keychain_OneReadPerOpenAndNoRetryAfterDenial() async throws {
        for signingOut in [false, true] {
            let fixture = CopilotOAuthFixture()
            let login = CopilotOAuthSession(access: "fixture", refresh: nil, identity: "id", nonce: "nonce",
                                            scopes: ["resource.invoke", "chatgpt.tokens.use.direct"],
                                            expires: .distantFuture, earliestRefresh: nil)
            let first = CopilotOAuthState.Registration(client: "first", sessionID: UUID(), session: login)
            let second = CopilotOAuthState.Registration(client: "second", sessionID: UUID(), session: login)
            var state = CopilotOAuthState(registrations: [first, second], active: first.id)
            try fixture.store.save(state)
            let server = CopilotStubServer()
            let session = CopilotSession(defaults: defaults, client: CopilotClient { try await server.respond($0) },
                                         oauth: CopilotOAuth(store: fixture.store))
            session.provider = .chatGPT
            XCTAssertEqual(fixture.readCount, 0)
            session.toggle(app)
            XCTAssertTrue(session.accountPending)
            XCTAssertEqual(fixture.readCount, 0)
            try await waitFor { !session.busy }
            XCTAssertEqual(fixture.readCount, 1)
            XCTAssertEqual(session.accounts.map(\.id), [first.id, second.id])
            XCTAssertEqual(session.activeAccount?.id, first.id)
            session.toggle(app)
            state.active = second.id
            try fixture.store.save(state)
            session.toggle(app)
            XCTAssertTrue(session.accounts.isEmpty)
            XCTAssertNil(session.activeAccount)
            XCTAssertEqual(fixture.readCount, 1)
            try await waitFor { !session.busy }
            XCTAssertEqual(fixture.readCount, 2)
            XCTAssertEqual(session.activeAccount?.id, second.id)
            session.dismissWelcome()
            let beforeSwitch = fixture.readCount
            session.selectAccount(try XCTUnwrap(session.accounts.first))
            try await waitFor { !session.busy }
            // Read for selection, token validation and the post-response check.
            XCTAssertEqual(fixture.readCount - beforeSwitch, 3)
            XCTAssertEqual(session.activeAccount?.id, first.id)
            XCTAssertEqual(session.accounts.count, 2)
            XCTAssertEqual(session.models, ["local-model"])
            let beforeRequests = await server.requests.count
            XCTAssertEqual(beforeRequests, 1)
            let beforeRepeat = fixture.readCount
            let writes = fixture.saveCount
            session.selectAccount(try XCTUnwrap(session.activeAccount))
            try await waitFor { !session.busy }
            XCTAssertEqual(fixture.readCount - beforeRepeat, 1)
            XCTAssertEqual(fixture.saveCount, writes)
            XCTAssertEqual(session.models, ["local-model"])
            fixture.denyReads()
            let before = fixture.readCount
            if signingOut { session.signOut() } else { session.refreshModels() }
            try await waitFor { !session.busy }
            XCTAssertEqual(fixture.readCount - before, 1)
            let message = String(localized: "Sign-out could not be confirmed. Check Keychain access and try again.")
            XCTAssertEqual(session.notice, signingOut ? message : CopilotOAuthError.storage.localizedDescription)
            let requests = await server.requests
            XCTAssertEqual(requests.count, beforeRequests)
            session.toggle(app)
        }
    }

    func test_OtherInstance_AccountChangeDiscardsPendingResponseAndDraft() async throws {
        let fixture = CopilotOAuthFixture()
        let login = CopilotOAuthSession(access: "synthetic", refresh: nil, identity: "id", nonce: "nonce",
                                        scopes: ["resource.invoke", "chatgpt.tokens.use.direct"],
                                        expires: .distantFuture, earliestRefresh: nil)
        let account = CopilotOAuthState.Registration(client: "test", sessionID: UUID(), session: login)
        var state = CopilotOAuthState(registrations: [account], active: account.id)
        try fixture.store.save(state)
        defaults.set(["test-model": "Model"], forKey: "SudoCommander.Copilot.Model." + account.id + ".catalog")
        let server = CopilotStubServer(holdResponse: true)
        let session = CopilotSession(defaults: defaults, client: CopilotClient { try await server.respond($0) },
                                     oauth: CopilotOAuth(store: fixture.store))
        session.provider = .chatGPT
        session.toggle(app)
        session.draft = "What would you select?"
        try await waitFor { !session.busy }
        XCTAssertTrue(session.showWelcome)
        XCTAssertEqual(fixture.readCount, 1)
        XCTAssertFalse(session.accountPending)
        XCTAssertEqual(session.draft, "What would you select?")
        let sentBeforeConfirmation = await server.requests.count
        XCTAssertEqual(sentBeforeConfirmation, 0)
        session.dismissWelcome()
        try await waitFor { session.canSubmit }
        session.submit()
        try await waitFor { await server.waiting }
        state.registrations[0].sessionID = UUID()
        try fixture.store.save(state)
        let readsBeforeReply = fixture.readCount
        await server.release()
        try await waitFor { !session.busy }
        XCTAssertEqual(fixture.readCount - readsBeforeReply, 1)
        XCTAssertEqual(session.activeAccount, state.activeAccount)
        XCTAssertNil(session.preview)
        XCTAssertTrue(session.messages.isEmpty)
        XCTAssertTrue(session.draft.isEmpty)
        XCTAssertFalse(session.readyToAsk)
        XCTAssertFalse(session.canSubmit)
        XCTAssertFalse(session.canRepeatQuestion)
        XCTAssertFalse(session.notice.isEmpty)
        session.toggle(app)
    }

    func test_DirectMode_StartsOffPersistsLocallyAndInvalidatesOldButtons() async throws {
        let session = try await session(CopilotStubServer(), provider: .offline)
        XCTAssertFalse(session.directMode)
        session.choose(.selectAll)
        try await waitFor { session.canSubmit }
        session.directMode = true
        session.submit()
        XCTAssertNil(session.preview)
        XCTAssertTrue(app.left.selection.isEmpty)
        XCTAssertTrue(CopilotSession(defaults: defaults).directMode)
        session.choose(.selectAll)
        try await waitFor { session.canSubmit }
        XCTAssertEqual(session.preview?.direct, false)
        session.toggle(app)
    }

    func test_DirectMode_SuggestionStillNeedsConfirmationAndRevalidatesEdits() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        session.directMode = true
        session.model = "local-model"
        session.draft = "Could you highlight the documents?"
        try await waitFor { session.canSubmit }
        session.submit()
        try await waitFor { !session.busy && session.canSubmit }
        XCTAssertTrue(session.fromModel)
        XCTAssertEqual(session.editingAction, .markMask)
        XCTAssertEqual(session.argument, "*.pdf")
        XCTAssertTrue(app.left.selection.isEmpty)
        session.argument = "../*"
        session.submit()
        XCTAssertNil(session.preview)
        XCTAssertFalse(session.canSubmit)
        session.argument = "*.pdf"
        try await waitFor { session.canSubmit }
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertEqual(app.left.selection.count, 1)
        let requests = await server.requests
        XCTAssertEqual(requests.count, 1)
        session.toggle(app)
    }

    func test_DirectMode_ModelCopyRequiresApprovalEvenWithMarkedFiles() async throws {
        let server = CopilotStubServer()
        await server.propose(#"{"action":"copy","argument":"","message":""}"#)
        let session = try await session(server, provider: .local)
        session.directMode = true
        session.model = "local-model"
        let file = try XCTUnwrap(app.left.items.first { $0.kind == .regularFile })
        app.left.selection = [file.id]
        let target = app.right.currentURL.appendingPathComponent(file.name)
        session.draft = "Could you transfer my highlighted file?"
        try await waitFor { session.canSubmit }
        session.submit()
        try await waitFor { session.preview?.action == .copy }
        XCTAssertTrue(session.fromModel)
        session.choose(.copy)
        XCTAssertTrue(session.fromModel)
        XCTAssertFalse(app.isFileOperationActive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        session.submit()
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        XCTAssertEqual(try Data(contentsOf: target), Data("never transmit".utf8))
        session.toggle(app)
    }

    func test_DirectCopy_MarksAndCopiesOnlyMatchingFilesOnOneSubmit() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        session.model = "local-model"
        session.directMode = true
        let pdf = try XCTUnwrap(app.left.items.first { $0.kind == .regularFile })
        let target = app.right.currentURL.appendingPathComponent(pdf.name)
        session.draft = "markiere alle pdf Dateien und kopiere sie"
        try await waitFor { session.canSubmit || !session.hint.isEmpty }
        XCTAssertFalse(session.offersAnalysis)
        XCTAssertFalse(session.fromModel)
        XCTAssertTrue(app.left.selection.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        guard !session.offersAnalysis else { return }
        session.submit()
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        XCTAssertEqual(app.left.selection, [pdf.id])
        XCTAssertEqual(try Data(contentsOf: target), Data("never transmit".utf8))
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(session.messages.count, 2)
    }

    func test_DirectCopy_ImmediateSubmitWorksOnceAndNeverRunsOnTyping() async throws {
        let session = try await session(CopilotStubServer(), provider: .offline)
        session.directMode = true
        let file = try XCTUnwrap(app.left.items.first { $0.kind == .regularFile })
        app.left.setSelection([file.id])
        let target = app.right.currentURL.appendingPathComponent(file.name)
        session.draft = "Kopiere die markierten Dateien nach rechts"
        session.submit()
        session.submit()
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        XCTAssertEqual(try Data(contentsOf: target), Data("never transmit".utf8))
        XCTAssertEqual(session.messages.count, 2)
        // The copy schedules both panel reloads before releasing its operation slot.
        // Keep the delayed watcher event from invalidating the next draft during this typing-only check.
        app.right.autoReloadSuspended = true
        defer { app.right.autoReloadSuspended = false }
        try await waitFor { CopilotActions.context(self.app).isAvailable }
        session.draft = "Copy the selected files"
        try await waitFor { session.preview != nil || !session.hint.isEmpty }
        XCTAssertEqual(session.preview?.action, .copy)
        XCTAssertFalse(app.isFileOperationActive)
        XCTAssertEqual(session.messages.count, 2)
        session.cancel()
    }

    func test_DirectCopy_DestinationReloadInvalidatesSubmittedDraft() async throws {
        let session = try await session(CopilotStubServer(), provider: .offline)
        session.directMode = true
        let file = try XCTUnwrap(app.left.items.first { $0.kind == .regularFile })
        app.left.setSelection([file.id])
        session.draft = "Copy the selected files"
        session.submit()
        app.right.reload()
        try await waitFor { !session.hint.isEmpty && CopilotActions.context(self.app).isAvailable }
        XCTAssertEqual(session.hint, String(localized: "The panels changed. Edit your request or choose the action again."))
        XCTAssertNil(session.preview)
        XCTAssertTrue(session.messages.isEmpty)
        XCTAssertFalse(app.isFileOperationActive)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path), [])
    }

    func test_DirectCopy_ChangingDraftOrModeCancelsEarlySubmit() async throws {
        let session = try await session(CopilotStubServer(), provider: .offline)
        session.directMode = true
        session.draft = "Select all PDF files and copy them"
        session.submit()
        session.draft = "Copy all PDFs"
        try await waitFor { session.preview != nil }
        session.draft = "Markiere alle PDFs und kopiere sie"
        session.submit()
        session.directMode = false
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(session.messages.isEmpty)
        XCTAssertTrue(app.left.selection.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path), [])
    }

    func test_DirectMode_MoveWaitsForApprovalForCursorOrMarks() async throws {
        let session = try await session(CopilotStubServer(), provider: .offline)
        session.directMode = true
        let file = try XCTUnwrap(app.left.items.first { $0.kind == .regularFile })
        let target = app.right.currentURL.appendingPathComponent(file.name)
        app.left.setCursor(file.id)
        session.choose(.move)
        try await waitFor { !session.busy }
        XCTAssertEqual(session.preview?.action, .move)
        XCTAssertFalse(app.isFileOperationActive)
        session.cancel()
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        app.left.selection = [file.id]
        session.choose(.move)
        try await waitFor { session.canSubmit }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        session.cancel()
        session.choose(.copy)
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.url.path))
        XCTAssertEqual(try Data(contentsOf: target), Data("never transmit".utf8))
        session.toggle(app)
    }

    func test_DirectMode_RefusesStaleMarksBeforeTheWatcherReloads() async throws {
        let session = try await session(CopilotStubServer(), provider: .offline)
        session.directMode = true
        let file = try XCTUnwrap(app.left.items.first { $0.kind == .regularFile })
        let target = app.right.currentURL.appendingPathComponent(file.name)
        app.left.selection = [file.id]
        app.left.autoReloadSuspended = true
        defer { app.left.autoReloadSuspended = false }
        try Data("external replacement with a different size".utf8).write(to: file.url, options: .atomic)
        session.choose(.copy)
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertFalse(session.hint.isEmpty)
        session.toggle(app)
    }

    func test_DirectMode_DetectsReplacementEvenWhenSizeAndDateMatchListing() async throws {
        let session = try await session(CopilotStubServer(), provider: .offline)
        session.directMode = true
        let file = try XCTUnwrap(app.left.items.first { $0.kind == .regularFile })
        let target = app.right.currentURL.appendingPathComponent(file.name)
        app.left.selection = [file.id]
        app.left.autoReloadSuspended = true
        defer { app.left.autoReloadSuspended = false }
        let date = try XCTUnwrap(file.modificationDate)
        let size = try XCTUnwrap(file.size)
        try Data(repeating: 88, count: Int(size)).write(to: file.url, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.url.path)
        session.choose(.copy)
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertFalse(session.hint.isEmpty)
        session.toggle(app)
    }

    func test_MaskCommandWithoutArgument_OffersEditablePatternBeforeActing() async throws {
        let session = try await session(CopilotStubServer(), provider: .offline)
        session.draft = "Nach Maske markieren"
        try await waitFor { session.canSubmit }
        session.submit()
        try await waitFor { session.editingAction == .markMask && session.canSubmit }
        XCTAssertEqual(session.argument, "*.pdf")
        XCTAssertTrue(app.left.selection.isEmpty)
        session.toggle(app)
    }

    func test_DirectMode_FolderInlineEditsNeverExecuteAfterPanelChange() async throws {
        let session = try await session(CopilotStubServer(), provider: .offline)
        session.directMode = true
        session.draft = "Neuer Ordner"
        try await waitFor { session.canSubmit }
        session.submit()
        XCTAssertEqual(session.editingAction, .newFolder)
        session.argument = "Design"
        try await waitFor { session.canSubmit }
        app.activate(.right)
        session.submit()
        XCTAssertFalse(session.canSubmit)
        XCTAssertFalse(app.isFileOperationActive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Design").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: app.right.currentURL.appendingPathComponent("Design").path))
        session.toggle(app)
    }
}

extension CopilotSessionTests {
    private func searchFixtures() async throws {
        for path in ["README.md", "old-README.md", "README.md.bak", "First.docx", "private-target/Second.DOCX",
                     "private-target/Third.docx.bak", "private-target/My File.md"] {
            try Data("fixture".utf8).write(to: root.appendingPathComponent(path))
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("folder.docx"), withIntermediateDirectories: false)
        await app.left.load()
        await app.right.load()
    }

    func hits() -> [String] {
        app.activePanel.items.filter { !$0.isParentEntry }.map(\.name).sorted()
    }

    func test_Search_DocumentsInThisFolderAndSubfoldersThenExactReadmeWithoutClearing() async throws {
        try await searchFixtures()
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        session.directMode = true
        app.left.searchInContent = true
        session.draft = "such nach allen .docx Dokumenten im aktuellen Ordner und den Unterordnern"
        try await waitFor { session.canSubmit }
        let first = try XCTUnwrap(session.preview)
        XCTAssertEqual(first.action, .search)
        XCTAssertFalse(first.direct)
        XCTAssertTrue(first.detail.contains("*.docx"))
        XCTAssertTrue(first.detail.contains(root.lastPathComponent))
        XCTAssertTrue(app.left.searchQuery.isEmpty)
        session.submit()
        try await waitFor { !session.busy && !self.app.left.isLoading }
        XCTAssertFalse(app.left.searchInContent)
        XCTAssertTrue(app.left.searchIncludesSubfolders)
        XCTAssertEqual(hits(), ["First.docx", "Second.DOCX"])
        XCTAssertTrue(session.messages.last?.text.contains("*.docx") == true)
        guard case .blocked = await CopilotActions.parse("Alles markieren", in: app) else {
            return XCTFail("Search results must not become a source for other actions")
        }

        session.draft = "suche die readme.md datei"
        try await waitFor { session.canSubmit || !session.hint.isEmpty }
        let second = try XCTUnwrap(session.preview)
        XCTAssertTrue(second.detail.contains("readme.md"))
        XCTAssertEqual(hits(), ["First.docx", "Second.DOCX"])
        session.submit()
        try await waitFor { !session.busy && !self.app.left.isLoading }
        XCTAssertEqual(hits(), ["README.md"])
        XCTAssertTrue(app.right.searchQuery.isEmpty)
        let calls = await server.requests
        XCTAssertTrue(calls.isEmpty)
    }

    func test_Search_StaleProposalAndModelRequestsCannotUseCompletedRecursiveResults() async throws {
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        session.draft = "Find *.pdf"
        try await waitFor { session.preview != nil }
        session.submit()
        try await waitFor { !session.busy && !self.app.left.isLoading }
        XCTAssertEqual(hits(), ["private-name.pdf"])
        let context = CopilotActions.context(app)
        do {
            try await CopilotActions.validateLocal(context, in: app)
            XCTFail("No ordinary model request from recursive results")
        } catch { }
        session.draft = "Find *.md"
        try await waitFor { session.preview != nil }
        let preview = try XCTUnwrap(session.preview)
        app.activate(.right)
        session.submit()
        XCTAssertFalse(session.canSubmit)
        do {
            _ = try await CopilotActions.execute(preview, in: app)
            XCTFail("Search must not change sides after preview")
        } catch { }
        XCTAssertEqual(app.left.searchQuery, "*.pdf kind:file")
        XCTAssertTrue(app.right.searchQuery.isEmpty)
    }

    func test_Search_OfflineReadmeAndCurrentFolderOnly() async throws {
        try await searchFixtures()
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        session.draft = "suche die readme.md datei"
        try await waitFor { session.canSubmit || !session.hint.isEmpty }
        let preview = try XCTUnwrap(session.preview)
        XCTAssertEqual(preview.argument, "readme.md")
        session.submit()
        try await waitFor { !session.busy && !self.app.left.isLoading }
        XCTAssertEqual(hits(), ["README.md"])
        session.draft = "Find all DOCX files in this folder only"
        try await waitFor { session.canSubmit || !session.hint.isEmpty }
        XCTAssertEqual(session.preview?.action, .quickFilter)
        session.submit()
        try await waitFor { !session.busy && !self.app.left.isLoading }
        XCTAssertFalse(app.left.searchIncludesSubfolders)
        XCTAssertEqual(hits(), ["First.docx"])
    }

    func test_Search_ModelSuggestionNeedsApprovalAndCannotReadContents() async throws {
        try await searchFixtures()
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        app.activate(.right)
        await server.propose(#"{"action":"quickFilter","argument":"My File.md","message":""}"#)
        session.draft = "Could you locate My File.md on this level?"
        try await waitFor { session.canSubmit }
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertTrue(session.fromModel)
        XCTAssertTrue(app.right.searchQuery.isEmpty)
        let preview = try XCTUnwrap(session.preview)
        XCTAssertTrue(preview.detail.contains("My File.md"))
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertEqual(hits(), ["My File.md"])
        XCTAssertNil(app.right.activeContentSearchText)
        XCTAssertTrue(app.left.searchQuery.isEmpty)
        XCTAssertFalse(app.right.searchIncludesSubfolders)
    }

    func test_Search_BlankModelSuggestionDoesNotOfferEmptySearchOrEraseQuery() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        app.left.setSearchIncludesSubfolders(false)
        app.left.searchQuery = "private-name"
        await server.propose(#"{"action":"search","argument":"","message":""}"#)
        session.draft = "Where is my project file?"
        try await waitFor { session.canSubmit }
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertNil(session.preview)
        XCTAssertFalse(session.canSubmit)
        XCTAssertFalse(session.hint.isEmpty && session.notice.isEmpty && session.messages.last?.isUser == true)
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertEqual(app.left.searchQuery, "private-name")
    }

    func test_Search_PathsAndUnsupportedQueriesNeverOfferedToConfiguredModel() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        for message in ["find ../other.md", "suche text:secret", "suche alle Word-Dokumente",
                        "find *.pdf and *.txt", "suche alle Dateien", "find all Excel files"] {
            session.draft = message
            try await waitFor { session.canSubmit || !session.hint.isEmpty }
            XCTAssertNil(session.preview, message)
            XCTAssertFalse(session.canSubmit, message)
            session.submit()
            try await waitFor { !session.busy }
        }
        let calls = await server.requests
        XCTAssertTrue(calls.isEmpty)
    }

    func test_Search_ArgumentsDoNotAcceptPathsContentDirectivesOrUnsupportedPatterns() async throws {
        for action in [CopilotAction.search, .quickFilter] {
            for value in ["../other", "a\\b", "text:hello", "x text:secret", "a\nb", "*", "x*.txt", "foo\u{202E}.md",
                          "kind:folder", "*.docx *.txt", "..", "?.txt", "foo\"bar", String(repeating: "a", count: 256)] {
                let body = ["action": action.rawValue, "argument": value, "message": ""]
                let data = try JSONSerialization.data(withJSONObject: body)
                let raw = try XCTUnwrap(String(data: data, encoding: .utf8))
                XCTAssertThrowsError(try CopilotClient.parse(raw), value)
                guard case .blocked = await CopilotActions.prepare(action, argument: value, in: app) else {
                    return XCTFail("Unexpected search for \(value)")
                }
            }
        }
    }

    func test_TypedNavigation_ImmediateSubmitAndInvalidPathsStayLocal() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        session.analysis.defaultScope = .active
        session.analysis.skipReview = true
        XCTAssertTrue(session.analysis.skipReview)
        session.draft = "Wechsle in den Ordner private-target"
        session.submit()
        try await waitFor { !session.busy && self.app.left.hasCurrentListing }
        XCTAssertEqual(app.left.currentURL.path, app.right.currentURL.path)
        session.directMode = true
        session.draft = "aus dem Ordner herauswechseln"
        session.submit()
        try await waitFor { !session.busy && self.app.left.hasCurrentListing }
        XCTAssertEqual(app.left.currentURL.path, root.path)
        for text in ["Go to path //invalid/share", "wechsle in den Ordner Unbekannt", "cd /tmp\nls",
                     "Wechsle in X und kopiere alle Dateien", "cd " + String(repeating: "x", count: 1100),
                     "Open folder ../private-name.pdf", "Gehe zu sftp://invalid/folder", "Wechsle in Pfad"] {
            session.draft = text
            try await waitFor { session.canSubmit || !session.hint.isEmpty }
            session.submit()
            try await waitFor { !session.busy }
            XCTAssertFalse(session.canSubmit, text)
            XCTAssertFalse(session.offersAnalysis || session.offersDocuments, text)
            XCTAssertNil(session.preview, text)
            XCTAssertNotNil(session.hint.first, text)
            XCTAssertNil(app.copilotAnalysis)
        }
        let calls = await server.requests
        XCTAssertTrue(calls.isEmpty)
        XCTAssertEqual(app.left.currentURL.path, root.path)
    }

    func test_TypedNavigation_EditingSwitchingOrCancellingAnEarlySubmissionKeepsBothPanels() async throws {
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        let other = app.right.currentURL
        session.draft = "cd private-target"
        session.submit()
        session.draft = "Wechsle in den Ordner private-target"
        try await waitFor { session.preview?.action == .openFolder }
        XCTAssertEqual(app.left.currentURL.path, root.path)
        for switchSides in [false, true] {
            session.draft = switchSides ? "Enter private-target" : "Go to private-target"
            session.submit()
            if switchSides { app.activate(.right) } else { session.cancel() }
            try await Task.sleep(for: .milliseconds(220))
            XCTAssertTrue(session.messages.isEmpty)
            XCTAssertNil(session.preview)
            XCTAssertEqual(app.left.currentURL.path, root.path)
            XCTAssertEqual(app.right.currentURL, other)
        }
    }
}
