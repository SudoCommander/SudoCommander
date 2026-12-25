import SwiftUI
import XCTest
@testable import SudoCommander

private actor RetryService {
    private(set) var requests: [Data] = []

    func reply(_ request: URLRequest) throws -> Data {
        guard let body = request.httpBody else { throw CopilotServiceError.input }
        requests.append(body)
        if requests.count == 1 { throw URLError(.notConnectedToInternet) }
        let answer = #"{"action":"none","argument":"","message":"Test answer"}"#
        return try JSONSerialization.data(withJSONObject: [
            "choices": [["finish_reason": "stop", "message": ["content": answer]]]
        ])
    }
}

extension CopilotSessionTests {
    func test_FailedQuestion_RetryUsesNewPanelAndNeverRunsAutomatically() async throws {
        let service = RetryService()
        let session = CopilotSession(defaults: defaults, client: CopilotClient { try await service.reply($0) },
                                     keys: CopilotKeys(inMemory: true))
        session.toggle(app)
        defer { session.toggle(app) }
        session.provider = .local
        try await waitFor { !session.busy }
        session.model = "demo-model"
        let original = "Which documents should I highlight?"
        session.draft = original
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertFalse(session.notice.isEmpty)
        XCTAssertEqual(session.draft, original)
        XCTAssertTrue(session.canSubmit)
        app.activate(.right)
        let first = await service.requests
        XCTAssertEqual(first.count, 1)
        XCTAssertTrue(try XCTUnwrap(String(data: XCTUnwrap(first.first), encoding: .utf8)).contains("active side (left)"))
        session.submit()
        try await waitFor { !session.busy }
        let all = await service.requests
        XCTAssertEqual(all.count, 2)
        XCTAssertTrue(try XCTUnwrap(String(data: XCTUnwrap(all.last), encoding: .utf8)).contains("active side (right)"))
        XCTAssertEqual(session.messages.map(\.text), [original, "Test answer"])
    }

    func test_FailedAdvice_OnlyAnExplicitAdviceRetryMaySendTheLocalDraft() async throws {
        let service = RetryService()
        let session = CopilotSession(defaults: defaults, client: CopilotClient { try await service.reply($0) },
                                     keys: CopilotKeys(inMemory: true))
        session.toggle(app)
        defer { session.toggle(app) }
        session.provider = .local
        try await waitFor { !session.busy }
        session.model = "demo-model"
        session.draft = "Find ../secret"
        try await waitFor { !session.hint.isEmpty }
        session.askForAdvice()
        try await waitFor { !session.busy }
        XCTAssertFalse(session.canSubmit)
        XCTAssertTrue(session.canAskForAdvice)
        session.submit()
        let first = await service.requests
        XCTAssertEqual(first.count, 1)
        session.askForAdvice()
        try await waitFor { !session.busy }
        let all = await service.requests
        XCTAssertEqual(all.count, 2)
        for body in all {
            XCTAssertFalse(try XCTUnwrap(String(data: body, encoding: .utf8)).contains("active side"))
        }
    }

    func test_PoliteQuestions_KeepFolderAnalysisAndNormalModelRouting() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        session.draft = "Can you find out which folder is largest?"
        try await waitFor { session.offersAnalysis || !session.hint.isEmpty || session.readyToAsk }
        XCTAssertTrue(session.offersAnalysis)
        session.draft = "Kannst du herausfinden, welcher Ordner am größten ist?"
        try await waitFor { session.offersAnalysis || !session.hint.isEmpty || session.readyToAsk }
        XCTAssertTrue(session.offersAnalysis)
        session.draft = "Finde heraus, welcher Ordner am größten ist"
        try await waitFor { session.offersAnalysis || !session.hint.isEmpty || session.readyToAsk }
        XCTAssertTrue(session.offersAnalysis)
        session.draft = "Finde heraus wie Sync funktioniert"
        XCTAssertTrue(session.readyToAsk)
        session.draft = "Could you find out how to sync two folders?"
        XCTAssertTrue(session.readyToAsk)
        session.draft = "Could you find summary?"
        try await waitFor { session.preview != nil || !session.hint.isEmpty || session.readyToAsk }
        XCTAssertEqual(session.preview?.searchMode, .partialName)
        let calls = await server.requests
        XCTAssertTrue(calls.isEmpty)
    }

    func test_PanelChange_RebuildsTypedExtensionAndExactSearchWithoutExecution() async throws {
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        for draft in ["Find *.pdf", "Find file summary", "Find README.md in this folder only"] {
            app.activate(.left)
            session.draft = draft
            try await waitFor { session.preview != nil }
            let old = try XCTUnwrap(session.preview)
            app.activate(.right)
            try await waitFor { session.preview?.fromLeft == false || (session.preview == nil && !session.hint.isEmpty) }
            XCTAssertEqual(session.preview?.fromLeft, false, draft)
            XCTAssertEqual(session.preview?.action, old.action)
            XCTAssertEqual(session.preview?.argument, old.argument)
            XCTAssertTrue(session.canSubmit)
            XCTAssertTrue(app.left.searchQuery.isEmpty && app.right.searchQuery.isEmpty)
        }
    }

    func test_CancelledAutoLoad_SuggestManualRetryAtBlockedDraftWithoutSending() async throws {
        let fixture = try savedChatGPT()
        let server = CopilotStubServer()
        defaults.set(CopilotProvider.chatGPT.rawValue, forKey: "SudoCommander.Copilot.Provider")
        let session = CopilotSession(defaults: defaults, client: CopilotClient { try await server.respond($0) },
                                     oauth: CopilotOAuth(store: fixture.store))
        session.toggle(app)
        defer { session.toggle(app) }
        session.cancelFromInput()
        session.draft = "Find *.pdf and *.txt"
        try await waitFor { !session.hint.isEmpty }
        XCTAssertTrue(session.accountPending)
        XCTAssertFalse(session.canSubmit)
        XCTAssertTrue(session.canLoadForAdvice)
        XCTAssertEqual(session.primaryTitle, String(localized: "Load ChatGPT Account"))
        try await captureSidebar(session, name: "Copilot-Load")
        XCTAssertEqual(fixture.readCount, 0)
        session.submit()
        XCTAssertEqual(fixture.readCount, 0)
        session.loadChatGPTAccount()
        try await waitFor { !session.busy }
        session.dismissWelcome()
        XCTAssertFalse(session.canLoadForAdvice)
        XCTAssertEqual(session.draft, "Find *.pdf and *.txt")
        XCTAssertTrue(session.canAskForAdvice)
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }
}

extension CopilotSessionTests {
    func savedChatGPT() throws -> CopilotOAuthFixture {
        let fixture = CopilotOAuthFixture()
        let login = CopilotOAuthSession(access: "synthetic", refresh: nil, identity: "id", nonce: "nonce",
                                        scopes: ["resource.invoke", "chatgpt.tokens.use.direct"],
                                        expires: .distantFuture, earliestRefresh: nil)
        let account = CopilotOAuthState.Registration(client: "test", sessionID: UUID(), session: login)
        try fixture.store.save(CopilotOAuthState(registrations: [account], active: account.id))
        defaults.set(["test-model": "Model"], forKey: "SudoCommander.Copilot.Model." + account.id + ".catalog")
        return fixture
    }

    func openingAccount(_ fixture: CopilotOAuthFixture, _ server: CopilotStubServer) -> CopilotSession {
        let session = CopilotSession(defaults: defaults, client: CopilotClient { try await server.respond($0) },
                                     oauth: CopilotOAuth(store: fixture.store))
        session.provider = .chatGPT
        session.toggle(app)
        return session
    }

    func test_AccountDenial_KeepsBlockedDraftAndOffersManualRetryWithoutReadingAgain() async throws {
        let fixture = try savedChatGPT()
        fixture.denyReads()
        let server = CopilotStubServer()
        let session = openingAccount(fixture, server)
        defer { session.toggle(app) }
        let draft = "Find *.pdf and *.txt"
        session.draft = draft
        try await waitFor { session.canLoadForAdvice }
        XCTAssertEqual(fixture.readCount, 1)
        session.loadChatGPTAccount()
        try await waitFor { !session.busy }
        try await waitFor { session.canLoadForAdvice }
        XCTAssertFalse(session.canSubmit)
        XCTAssertEqual(session.draft, draft)
        XCTAssertEqual(session.notice, CopilotOAuthError.storage.localizedDescription)
        XCTAssertFalse(session.hint.isEmpty)
        XCTAssertEqual(fixture.readCount, 2)
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_LoadingAccount_DoesNotRebindDiscardedCopyToAnotherPanel() async throws {
        // The fixture is added after setUp armed both directory watchers.
        // An unrelated delayed reload must not discard the initial preview.
        app.left.autoReloadSuspended = true
        app.right.autoReloadSuspended = true
        defer { app.left.autoReloadSuspended = false; app.right.autoReloadSuspended = false }
        try Data().write(to: root.appendingPathComponent("private-target/second.pdf"))
        await app.right.load()
        let server = CopilotStubServer()
        let session = openingAccount(try savedChatGPT(), server)
        defer { session.toggle(app) }
        session.cancelFromInput()
        session.draft = "Copy all PDF files"
        try await waitFor { session.preview?.action == .copy }
        app.activate(.right)
        try await waitFor { session.canLoadForAdvice }
        session.loadChatGPTAccount()
        try await waitFor { !session.busy }
        session.dismissWelcome()
        try await waitFor { !session.hint.isEmpty }
        XCTAssertNil(session.preview)
        XCTAssertFalse(session.canSubmit)
        XCTAssertTrue(session.canAskForAdvice)
        XCTAssertFalse(app.isFileOperationActive)
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
        session.draft = "Please copy all PDF files"
        try await waitFor { session.preview?.fromLeft == false }
    }

    func test_SwitchDuringConnectionWork_NeverReversesTypedCopy() async throws {
        app.left.autoReloadSuspended = true
        app.right.autoReloadSuspended = true
        defer { app.left.autoReloadSuspended = false; app.right.autoReloadSuspended = false }
        try Data().write(to: root.appendingPathComponent("private-target/second.pdf"))
        await app.right.load()
        for operation in ["Load", "Denied", "Refresh"] {
            app.activate(.left)
            let server = CopilotStubServer()
            let fixture = try savedChatGPT()
            if operation == "Denied" { fixture.denyReads() }
            let session = openingAccount(fixture, server)
            defer { session.toggle(app) }
            if operation == "Refresh" {
                try await waitFor { !session.busy }
                session.dismissWelcome()
            } else {
                session.cancelFromInput()
            }
            session.draft = "Copy all PDF files"
            try await waitFor { session.preview != nil || !session.hint.isEmpty }
            XCTAssertEqual(session.preview?.action, .copy, "\(operation) \(session.hint)")
            XCTAssertEqual(session.preview?.fromLeft, true, operation)
            if operation == "Refresh" { session.refreshModels() } else { session.loadChatGPTAccount() }
            // Same main-actor turn: the async result cannot already have returned.
            XCTAssertTrue(session.busy)
            app.activate(.right)
            try await waitFor { !session.busy }
            session.dismissWelcome()
            try await waitFor { !session.hint.isEmpty }
            XCTAssertNil(session.preview?.action, operation)
            XCTAssertFalse(session.canSubmit, operation)
            XCTAssertFalse(app.isFileOperationActive)
        }
    }

    func test_CancelPendingLoad_RestoresManualAccountChoiceAndNeverRetriesByItself() async throws {
        let fixture = try savedChatGPT()
        let server = CopilotStubServer()
        let session = openingAccount(fixture, server)
        defer { session.toggle(app) }
        session.cancelFromInput()
        session.draft = "Find ../secret"
        try await waitFor { session.canLoadForAdvice }
        session.loadChatGPTAccount()
        XCTAssertTrue(session.busy)
        session.cancelFromInput()
        try await waitFor { session.canLoadForAdvice }
        XCTAssertTrue(session.accountPending)
        XCTAssertFalse(session.canSubmit)
        XCTAssertEqual(fixture.readCount, 0)
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_HeldAccountRead_CancellationAndRoundTripSwitchNeverReplayTheDraft() async throws {
        for cancel in [true, false] {
            let fixture = try savedChatGPT()
            let release = DispatchSemaphore(value: 0)
            var store = fixture.store
            store.read = {
                let result = try fixture.store.read()
                guard release.wait(timeout: .now() + 5) == .success else { throw CopilotOAuthError.storage }
                return result
            }
            let server = CopilotStubServer()
            let session = CopilotSession(defaults: defaults, client: CopilotClient { try await server.respond($0) },
                                         oauth: CopilotOAuth(store: store))
            session.provider = .chatGPT
            session.toggle(app)
            defer { release.signal(); session.toggle(app) }
            session.draft = cancel ? "Find ../file" : "Copy all PDF files"
            try await waitFor { fixture.readCount == 1 }
            if cancel {
                session.cancelFromInput()
            } else {
                app.activate(.right)
                await Task.yield()
                app.activate(.left)
            }
            release.signal()
            try await waitFor { !session.busy && !session.hint.isEmpty }
            session.dismissWelcome()
            XCTAssertEqual(session.canLoadForAdvice, cancel)
            XCTAssertEqual(session.accountPending, cancel)
            XCTAssertFalse(session.canSubmit)
            XCTAssertNil(session.preview?.action)
            XCTAssertEqual(fixture.readCount, 1)
            let requests = await server.requests
            XCTAssertTrue(requests.isEmpty)
        }
    }

    func test_HelpDuringSearchCheck_DoesNotPermanentlyInvalidateDraft() async throws {
        let session = try await session(CopilotStubServer(), provider: .local)
        defer { session.toggle(app) }
        session.draft = "Find summary"
        app.showHelp = true
        try await Task.sleep(for: .milliseconds(260))
        XCTAssertFalse(session.canSubmit)
        app.showHelp = false
        session.resumeDraftAfterSheet()
        try await waitFor { session.preview?.searchMode == .partialName }
        session.model = "another-model"
        try await waitFor { session.preview != nil || !session.hint.isEmpty }
        XCTAssertEqual(session.preview?.searchMode, .partialName)
        XCTAssertTrue(app.left.searchQuery.isEmpty)
    }

    func test_HelpDuringCopyCheck_OnlyRebuildsPreviewForUnchangedPanels() async throws {
        app.left.autoReloadSuspended = true
        app.right.autoReloadSuspended = true
        defer { app.left.autoReloadSuspended = false; app.right.autoReloadSuspended = false }
        try Data().write(to: root.appendingPathComponent("private-target/second.pdf"))
        await app.right.load()
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        session.draft = "Copy all PDF files"
        app.showHelp = true
        try await Task.sleep(for: .milliseconds(260))
        XCTAssertFalse(session.canSubmit)
        app.showHelp = false
        session.resumeDraftAfterSheet()
        try await waitFor { session.preview != nil || !session.hint.isEmpty }
        XCTAssertEqual(session.preview?.action, .copy)
        XCTAssertEqual(session.preview?.fromLeft, true)
        session.draft = "Please copy all PDF files"
        app.showHelp = true
        try await Task.sleep(for: .milliseconds(260))
        app.activate(.right)
        app.showHelp = false
        session.resumeDraftAfterSheet()
        try await waitFor { !session.hint.isEmpty }
        XCTAssertEqual(session.hint, CopilotDraft.panelChangeHint)
        XCTAssertNil(session.preview)
        XCTAssertFalse(session.canSubmit)
        XCTAssertFalse(app.isFileOperationActive)
        session.draft = "Copy all PDF files"
        try await waitFor { session.preview?.action == .copy }
        XCTAssertEqual(session.preview?.fromLeft, false)
    }

    func test_InterruptedAdvice_RestoresOnlyTheAnalysisOfferEvenWithFolderPermission() async throws {
        for cancel in [false, true] {
            let server = CopilotStubServer(holdResponse: true)
            let failure = RetryService()
            let session = CopilotSession(defaults: defaults, client: CopilotClient { request in
                if cancel { return try await server.respond(request) }
                return try await failure.reply(request)
            }, keys: CopilotKeys(inMemory: true))
            session.toggle(app)
            defer { session.toggle(app) }
            session.provider = .local
            try await waitFor { !session.busy }
            session.model = "demo-model"
            session.analysis.defaultScope = .both
            session.analysis.skipReview = true
            XCTAssertTrue(session.analysis.skipReview)
            let question = cancel ? "Fasse die PDFs zusammen" : "Analyze the folder"
            session.draft = question
            try await waitFor { session.offersDocuments || session.offersAnalysis }
            XCTAssertTrue(session.canAskForAdvice)
            session.askForAdvice()
            if cancel {
                try await waitFor { await server.waiting }
                session.cancelFromInput()
                await server.release()
            }
            try await waitFor { !session.busy }
            try await Task.sleep(for: .milliseconds(260))
            XCTAssertEqual(session.draft, question)
            XCTAssertEqual(session.offersAnalysis, !cancel)
            XCTAssertEqual(session.offersDocuments, cancel)
            XCTAssertEqual(session.primaryTitle, cancel ? String(localized: "Analyze Documents…") : String(localized: "Send List"))
            XCTAssertTrue(session.canAskForAdvice)
            XCTAssertNil(app.copilotAnalysis)
            XCTAssertNil(session.analysis.inventory)
            let calls = await server.requests.count
            let failed = await failure.requests.count
            XCTAssertEqual(calls + failed, 1)
        }
    }

    func test_FailedAdvice_ConnectivityErrorRestoresLocalSearchWithMode() async throws {
        let service = RetryService()
        let session = CopilotSession(defaults: defaults, client: CopilotClient { try await service.reply($0) },
                                     keys: CopilotKeys(inMemory: true))
        session.toggle(app)
        defer { session.toggle(app) }
        session.provider = .local
        try await waitFor { !session.busy }
        session.model = "demo-model"
        session.draft = "Find summary"
        try await waitFor { session.preview != nil }
        session.askForAdvice()
        try await waitFor { !session.busy && session.preview != nil }
        XCTAssertEqual(session.preview?.searchMode, .partialName)
        XCTAssertFalse(session.notice.isEmpty)
        XCTAssertTrue(session.canAskForAdvice)
        XCTAssertFalse(session.readyToAsk)
        XCTAssertTrue(app.left.searchQuery.isEmpty)
        let requests = await service.requests
        XCTAssertEqual(requests.count, 1)
    }

    func test_Advice_CancellationRestoresTheSearchModeWithoutRunningOrSendingItAgain() async throws {
        let server = CopilotStubServer(holdResponse: true)
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        session.draft = "Find summary"
        try await waitFor { session.preview != nil }
        session.selectSearchMode(.content, for: try XCTUnwrap(session.preview))
        try await waitFor { session.preview?.searchMode == .content }
        session.askForAdvice()
        try await waitFor { await server.waiting }
        app.activate(.right)
        session.cancelFromInput()
        await server.release()
        try await waitFor { session.preview?.searchMode == .content }
        XCTAssertEqual(session.preview?.fromLeft, false)
        XCTAssertFalse(session.readyToAsk)
        XCTAssertTrue(app.left.searchQuery.isEmpty && app.right.searchQuery.isEmpty)
        let sent = await server.requests
        XCTAssertEqual(sent.count, 1)
    }

    func test_SavedChatGPT_LoadThenAskAboutTheSameSearchAfterAPanelChange() async throws {
        let fixture = try savedChatGPT()
        let server = CopilotStubServer()
        await server.propose(#"{"action":"none","argument":"","message":"Name oder Inhalt?"}"#)
        let session = CopilotSession(defaults: defaults, client: CopilotClient { try await server.respond($0) },
                                     oauth: CopilotOAuth(store: fixture.store))
        session.provider = .chatGPT
        session.toggle(app)
        defer { session.toggle(app) }
        let question = "suche unscharf nach allen Files die summary enthalten"
        session.draft = question
        try await waitFor { !session.busy }
        session.dismissWelcome()
        try await waitFor { session.preview?.searchMode == .partialName }
        XCTAssertFalse(session.accountPending)
        XCTAssertTrue(session.canAskForAdvice)
        XCTAssertEqual(fixture.readCount, 1)
        app.activate(.right)
        try await waitFor { session.preview?.fromLeft == false }
        XCTAssertEqual(session.draft, question)
        XCTAssertTrue(session.canAskForAdvice)
        let before = await server.requests
        XCTAssertTrue(before.isEmpty)
        session.askForAdvice()
        try await waitFor { !session.busy }
        XCTAssertEqual(session.messages.map(\.text), [question, "Name oder Inhalt?"], session.notice)
        let sent = await server.requests
        XCTAssertEqual(sent.map { $0.url?.lastPathComponent }, ["responses"])
        XCTAssertTrue(app.left.searchQuery.isEmpty && app.right.searchQuery.isEmpty)
    }

    func test_SearchZIP_ExactNameAndMarkedFilesStayLocalWithLoadedChatGPT() async throws {
        app.left.autoReloadSuspended = true
        app.right.autoReloadSuspended = true
        defer { app.left.autoReloadSuspended = false; app.right.autoReloadSuspended = false }
        for name in ["Kanban.html", "MeinKanban.html", "Kanban.html.bak", "Other.die"] {
            try Data().write(to: root.appendingPathComponent(name))
        }
        await app.left.load()
        await app.right.load()
        let fixture = try savedChatGPT()
        let server = CopilotStubServer()
        let session = openingAccount(fixture, server)
        defer { session.toggle(app) }
        try await waitFor { !session.busy }
        session.dismissWelcome()
        XCTAssertTrue(session.canAsk)
        session.directMode = true
        session.draft = "Find Kanban.html and create a ZIP"
        try await waitFor { session.preview != nil || !session.hint.isEmpty }
        let exact = try XCTUnwrap(session.preview, session.hint)
        XCTAssertTrue(exact.detail.hasSuffix("/Kanban.html.zip"))
        session.draft = "markiere kanban"
        session.submit()
        try await waitFor { !session.busy }
        session.draft = "zip die Dateien"
        try await waitFor { session.preview != nil || !session.hint.isEmpty }
        let marked = try XCTUnwrap(session.preview, session.hint)
        XCTAssertTrue(marked.detail.hasSuffix("/Kanban.html.zip"))
        try await captureSidebar(session, name: "Copilot-Marked-ZIP")
        session.submit()
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        let archive = root.appendingPathComponent("private-target/Kanban.html.zip")
        XCTAssertEqual(try ArchiveService.listEntries(archive: archive).map(\.path), ["Kanban.html"])
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_Sidebar_SearchZIPIsLocalAndCannotFollowAPanelSwitch() async throws {
        app.left.autoReloadSuspended = true
        app.right.autoReloadSuspended = true
        defer { app.left.autoReloadSuspended = false; app.right.autoReloadSuspended = false }
        let source = root.appendingPathComponent("Temp01", isDirectory: true)
        let target = source.appendingPathComponent("Test01/test", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        for name in ["Kanban.html", "Kanban Kopie.html", "Kanban03.html", "Kanban_bereinigt.html"] {
            try Data().write(to: source.appendingPathComponent(name))
        }
        app.left.navigate(to: source)
        app.right.navigate(to: target)
        try await waitFor { self.app.left.hasCurrentListing && self.app.right.hasCurrentListing
            && self.app.left.items.contains { $0.name == "Kanban.html" } && self.app.right.currentURL.path == target.path }
        let fixture = try savedChatGPT()
        let server = CopilotStubServer()
        let session = openingAccount(fixture, server)
        defer { session.toggle(app) }
        try await waitFor { !session.busy }
        session.dismissWelcome()
        XCTAssertFalse(session.accountPending)
        session.directMode = true
        session.draft = "suche nach Kanban und erstelle eine ZIP Datei"
        try await waitFor { session.preview != nil || !session.hint.isEmpty }
        let preview = try XCTUnwrap(session.preview, session.hint)
        XCTAssertTrue(preview.detail.hasSuffix("/test/Temp01.zip"))
        XCTAssertTrue(session.canSubmit)
        try await captureSidebar(session, name: "Copilot-ZIP", checkZIP: true)
        app.activate(.right)
        try await waitFor { session.preview == nil }
        XCTAssertFalse(session.canSubmit)
        XCTAssertEqual(session.hint, CopilotDraft.panelChangeHint)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        XCTAssertEqual(fixture.readCount, 1)
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_Sidebar_SearchAndModelAdviceAtMinimumWidth() async throws {
        let session = try await session(CopilotStubServer(), provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        session.draft = "suche unscharf nach allen Files die summary enthalten"
        try await waitFor { session.preview != nil }
        XCTAssertTrue(session.canAskForAdvice && session.canSubmit)
        try await captureSidebar(session, name: "Copilot-Search", checkPicker: true)
    }

    func captureSidebar(_ session: CopilotSession, name: String, checkPicker: Bool = false, checkZIP: Bool = false) async throws {
        let model = try XCTUnwrap(app)
        let host = NSHostingView(rootView: CopilotWorkspace { Color.clear }.environmentObject(model).environmentObject(session))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 610),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
        }
        let region = NSRect(x: host.bounds.maxX - CopilotLayout.minimumWidth, y: 0,
                            width: CopilotLayout.minimumWidth, height: host.bounds.height)
        if checkZIP {
            // This fixture has an empty conversation. The entire four-line ZIP
            // preview must fit above the editor without an inner scroll area.
            func checkVisibility(_ view: NSView) {
                if let scroll = view as? NSScrollView, let document = scroll.documentView, !(document is NSTextView),
                   region.contains(host.convert(scroll.bounds, from: scroll)) {
                    XCTAssertLessThanOrEqual(document.frame.height, scroll.contentSize.height + 1, name)
                }
                view.subviews.forEach(checkVisibility)
            }
            checkVisibility(host)
        }
        func segments(_ view: NSView) -> NSSegmentedControl? {
            if let picker = view as? NSSegmentedControl, picker.segmentCount == 3 { return picker }
            return view.subviews.lazy.compactMap(segments).first
        }
        if checkPicker {
            let picker = try XCTUnwrap(segments(host))
            XCTAssertTrue(region.contains(host.convert(picker.bounds, from: picker)))
        }
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: region))
        host.cacheDisplay(in: region, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let capture = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        capture.name = name + ".png"
        capture.lifetime = .keepAlways
        add(capture)
    }

    func test_Question_CompletedSearchDoesNotBlockModelAnswer() async throws {
        let server = CopilotStubServer()
        await server.propose(#"{"action":"none","argument":"","message":"Try a partial name."}"#)
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        session.draft = "Find *.pdf"
        try await waitFor { session.preview != nil }
        session.submit()
        try await waitFor { !session.busy && !self.app.left.isLoading }
        let query = app.left.searchQuery
        session.draft = "How do I find names containing summary?"
        try await waitFor { session.canSubmit }
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertEqual(session.messages.last?.text, "Try a partial name.", session.notice)
        XCTAssertEqual(app.left.searchQuery, query)
        XCTAssertNil(session.preview)
    }

    func test_Question_PanelSwitchDoesNotRequireRetyping() async throws {
        let server = CopilotStubServer()
        await server.propose(#"{"action":"none","argument":"","message":"Try a partial name."}"#)
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        session.draft = "How do I find names containing summary?"
        try await waitFor { session.canSubmit }
        app.activate(.right)
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertEqual(session.messages.last?.text, "Try a partial name.", session.hint)
    }

    func test_Search_VagueGermanRequestOffersLocalFilenameFragmentBeforeSearching() async throws {
        try Data().write(to: root.appendingPathComponent("Meeting-Summary.md"))
        try Data().write(to: root.appendingPathComponent("private-target/summary_2026.txt"))
        try Data("summary".utf8).write(to: root.appendingPathComponent("Notes.txt"))
        await app.left.load()
        await app.right.load()
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        session.directMode = true
        session.draft = "Find file summary"
        try await waitFor { session.canSubmit || !session.hint.isEmpty }
        session.submit()
        try await waitFor { !session.busy && !self.app.left.isLoading }
        let original = app.left.searchQuery
        XCTAssertTrue(hits().isEmpty)

        session.draft = "suche unscharf nach allen Files die summary enthalten"
        try await waitFor { session.canSubmit || !session.hint.isEmpty }
        XCTAssertEqual(app.left.searchQuery, original)
        let suggestion = try XCTUnwrap(session.preview, session.hint)
        XCTAssertEqual(suggestion.argument, "summary")
        XCTAssertEqual(suggestion.searchMode, .partialName)
        XCTAssertTrue(suggestion.detail.contains("summary"))
        XCTAssertFalse(suggestion.direct)
        XCTAssertTrue(session.canSubmit)
        session.submit()
        try await waitFor { !session.busy && !self.app.left.isLoading }
        XCTAssertEqual(hits(), ["Meeting-Summary.md", "summary_2026.txt"])
        XCTAssertNil(app.left.activeContentSearchText)
        XCTAssertTrue(app.right.searchQuery.isEmpty)
        let calls = await server.requests
        XCTAssertTrue(calls.isEmpty)
    }

    func test_Search_MultiwordSuggestionMatchesOnlyTheContiguousPhraseInNames() async throws {
        for name in ["Meeting Summary.md", "My Meeting Summary 2026.txt", "Meeting Q1 Summary.txt", "Summary.txt"] {
            try Data("Meeting Summary".utf8).write(to: root.appendingPathComponent(name))
        }
        await app.left.load()
        await app.right.load()
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        session.draft = "suche nach Meeting Summary?"
        try await waitFor { session.preview != nil }
        XCTAssertEqual(session.preview?.searchMode, .partialName)
        XCTAssertTrue(app.left.searchQuery.isEmpty)
        session.submit()
        try await waitFor { !session.busy && !self.app.left.isLoading }
        XCTAssertEqual(hits(), ["Meeting Summary.md", "My Meeting Summary 2026.txt"])
        XCTAssertNil(app.left.activeContentSearchText)
    }

    func test_Search_PickerPreservesScopeAndDoesNotReadContentsUntilSubmit() async throws {
        try Data("Quarter One".utf8).write(to: root.appendingPathComponent("Notes.txt"))
        try Data("Quarter One".utf8).write(to: root.appendingPathComponent("private-target/Sub.txt"))
        try Data().write(to: root.appendingPathComponent("Quarter One.txt"))
        await app.left.load()
        await app.right.load()
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        session.draft = "Find files containing “Quarter One” in this folder only"
        try await waitFor { session.preview != nil }
        let first = try XCTUnwrap(session.preview)
        XCTAssertEqual(first.action, .quickFilter)
        session.selectSearchMode(.content, for: first)
        try await waitFor { session.preview?.searchMode == .content }
        XCTAssertFalse(app.left.searchInContent)
        XCTAssertTrue(app.left.searchQuery.isEmpty)
        session.submit()
        try await waitFor { !session.busy && self.app.left.contentScanRemaining == 0 }
        XCTAssertEqual(app.left.activeContentSearchText, "Quarter One")
        XCTAssertFalse(app.left.searchIncludesSubfolders)
        XCTAssertEqual(hits(), ["Notes.txt"])

        session.draft = "suche nach Notes"
        try await waitFor { session.preview != nil }
        let next = try XCTUnwrap(session.preview)
        session.selectSearchMode(.exactName, for: next)
        try await waitFor { session.preview?.searchMode == .exactName }
        session.selectSearchMode(.content, for: first)
        XCTAssertEqual(session.preview?.searchMode, .exactName)
        session.submit()
        try await waitFor { !session.busy && !self.app.left.isLoading }
        XCTAssertFalse(app.left.searchInContent)
        XCTAssertTrue(hits().isEmpty)
    }

    func test_Search_PanelChangeRebuildsTheChosenModeAndNeverRunsIt() async throws {
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        session.draft = "Suche im Dateiinhalt nach summary"
        try await waitFor { session.preview?.searchMode == .content }
        session.selectSearchMode(.partialName, for: try XCTUnwrap(session.preview))
        try await waitFor { session.preview?.searchMode == .partialName }
        app.activate(.right)
        try await waitFor { session.preview?.fromLeft == false }
        XCTAssertEqual(session.preview?.searchMode, .partialName)
        XCTAssertFalse(app.left.searchInContent || app.right.searchInContent)
        XCTAssertTrue(app.left.searchQuery.isEmpty && app.right.searchQuery.isEmpty)
        XCTAssertTrue(session.messages.isEmpty)
    }

    func test_Advice_RequiresSeparateClickAndSendsOnlyDraftEvenIfLocalActionBlocked() async throws {
        let server = CopilotStubServer(holdResponse: true)
        await server.propose(#"{"action":"none","argument":"","message":"Which part of the name?"}"#)
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        session.directMode = true
        session.draft = "suche nach den schönen Dateien von letzter Woche"
        try await waitFor { !session.hint.isEmpty }
        app.left.isLoading = true
        session.submit()
        let before = await server.requests
        XCTAssertTrue(before.isEmpty)
        XCTAssertTrue(session.canAskForAdvice)
        let prompt = session.draft
        session.askForAdvice()
        session.askForAdvice()
        try await waitFor { await server.waiting }
        app.activate(.right)
        app.left.isLoading = false
        await server.release()
        try await waitFor { !session.busy }
        XCTAssertEqual(session.messages.map(\.text), [prompt, "Which part of the name?"])
        let sent = await server.requests
        XCTAssertEqual(sent.count, 1)
        let body = try XCTUnwrap(sent.first?.httpBody)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try XCTUnwrap(payload["messages"] as? [[String: String]])
        XCTAssertEqual(messages.filter { $0["role"] == "user" }, [["role": "user", "content": prompt]])
        let raw = try XCTUnwrap(String(data: body, encoding: .utf8))
        for marker in ["active side", "mark count", "private-name", "private-target", "never transmit", root.lastPathComponent] {
            XCTAssertFalse(raw.contains(marker))
        }
        XCTAssertNil(session.preview)
    }

    func test_Advice_LocalPreviewCannotBeConvertedIntoAModelActionOrInventory() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        session.directMode = true
        for reply in [#"{"action":"copy","argument":"","message":""}"#,
                      #"{"action":"requestInventory","argument":"","message":"Need names"}"#] {
            await server.propose(reply)
            session.clear()
            session.draft = "suche unscharf nach allen Files die summary enthalten"
            try await waitFor { session.preview != nil }
            app.showHelp = true
            XCTAssertFalse(session.canAskForAdvice)
            session.askForAdvice()
            app.showHelp = false
            XCTAssertTrue(session.canAskForAdvice)
            session.askForAdvice()
            try await waitFor { !session.busy }
            try await waitFor { session.preview?.searchMode == .partialName }
            XCTAssertFalse(session.fromModel)
            XCTAssertEqual(session.preview?.argument, "summary")
            XCTAssertNil(app.copilotAnalysis)
            XCTAssertFalse(app.isFileOperationActive)
            XCTAssertTrue(app.left.searchQuery.isEmpty)
            XCTAssertFalse(session.notice.isEmpty)
            XCTAssertTrue(session.canAskForAdvice)
        }
        let sent = await server.requests
        XCTAssertEqual(sent.count, 2)
    }

    func test_Question_RoundTripPanelChangeDiscardsDelayedActionButAllowsAdvice() async throws {
        let server = CopilotStubServer(holdResponse: true)
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        session.draft = "Which documents should I highlight?"
        session.submit()
        try await waitFor { await server.waiting }
        app.activate(.right)
        try await Task.sleep(for: .milliseconds(50))
        app.activate(.left)
        await server.release()
        try await waitFor { !session.busy }
        XCTAssertNil(session.preview)
        XCTAssertTrue(session.messages.isEmpty)
        XCTAssertTrue(session.canAskForAdvice)
        XCTAssertFalse(session.canSubmit)
        XCTAssertTrue(session.canRepeatQuestion)
        try await captureSidebar(session, name: "Copilot-Retry")
        await server.propose(#"{"action":"none","argument":"","message":"New answer"}"#)
        session.repeatQuestion()
        try await waitFor { await server.waiting }
        await server.release()
        try await waitFor { !session.busy }
        XCTAssertEqual(session.messages.last?.text, "New answer")
        XCTAssertFalse(session.canRepeatQuestion)
        XCTAssertTrue(app.left.selection.isEmpty)
    }
}
