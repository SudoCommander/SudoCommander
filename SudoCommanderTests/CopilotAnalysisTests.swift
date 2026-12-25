import XCTest
@testable import SudoCommander

private actor FolderService {
    private(set) var bodies: [String] = []
    private var reply = #"{"message":"One sample.","review":false,"steps":[]}"#
    private var held: CheckedContinuation<Void, Never>?
    private var pause = false

    func set(_ value: String, hold: Bool = false) { reply = value; pause = hold }
    func release() { held?.resume(); held = nil }

    func respond(_ request: URLRequest) async throws -> Data {
        guard let data = request.httpBody, let body = String(data: data, encoding: .utf8) else { throw CopilotServiceError.input }
        bodies.append(body)
        let answer = reply
        if pause { await withCheckedContinuation { held = $0 } }
        if request.url?.lastPathComponent == "responses" {
            let item: [String: Any] = ["type": "message", "content": [["type": "output_text", "text": answer]]]
            let completed: [String: Any] = ["status": "completed", "output": [item]]
            let line = try JSONSerialization.data(withJSONObject: ["type": "response.completed", "response": completed])
            return Data("data: ".utf8) + line
        }
        let choice: [String: Any] = ["finish_reason": "stop", "message": ["content": answer]]
        return try JSONSerialization.data(withJSONObject: ["choices": [choice]])
    }
}

@MainActor
final class CopilotAnalysisTests: XCTestCase {
    private var app: AppViewModel!
    private var session: CopilotSession!
    private var suite: String!
    private var defaults: UserDefaults!
    private var root: URL!
    private var source: URL!
    private var target: URL!
    private var file: URL!
    private let server = FolderService()
    private var analysis: CopilotAnalysis { session.analysis }

    override func setUp() async throws {
        suite = "FolderTests-" + UUID().uuidString
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        source = root.appendingPathComponent("First")
        target = root.appendingPathComponent("Second")
        for folder in [source, target] { try FileManager.default.createDirectory(at: folder!, withIntermediateDirectories: true) }
        file = source.appendingPathComponent("Handout.pdf")
        try Data("private file contents".utf8).write(to: file)
        try Data().write(to: source.appendingPathComponent("login.key"))
        try Data().write(to: target.appendingPathComponent("NotIncluded.txt"))
        let persistence = PanelTabsPersistence(defaults: defaults)
        let left = PanelViewModel(side: .left, fallbackURL: source, showHidden: false, persistence: persistence)
        let right = PanelViewModel(side: .right, fallbackURL: target, showHidden: false, persistence: persistence)
        app = AppViewModel(testingLeft: left, right: right)
        await left.load()
        await right.load()
        app.activate(.left)
        session = CopilotSession(defaults: defaults, client: CopilotClient { [server] in try await server.respond($0) },
                                 keys: CopilotKeys(inMemory: true))
        session.toggle(app)
    }

    override func tearDown() async throws {
        await server.release()
        if app.copilotAnalysis != nil { analysis.cancel() }
        if session.isOpen { session.toggle(app) }
        session = nil
        app = nil
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: root)
    }

    private func waitFor(_ predicate: () async -> Bool, line: UInt = #line) async throws {
        for _ in 0..<350 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timeout. \(analysis.notice) \(session.notice)", line: line)
        throw CopilotServiceError.unavailable
    }

    private func connect() async throws {
        session.provider = .local
        try await waitFor { !self.session.busy }
        session.model = "demo-model"
        XCTAssertTrue(analysis.canSend)
    }

    private func review() async throws {
        session.openAnalysis()
        XCTAssertTrue(app.commandsBlockedBySheet)
        analysis.scan()
        try await waitFor { !self.analysis.busy }
        XCTAssertEqual(analysis.stage, .review, analysis.notice)
    }

    func test_FolderPrompts_AndPlansUseTheDedicatedReviewPath() {
        for text in ["Analysiere den Ordner", "Um was geht es im Ordner Schulungen?", "What is in this folder?",
                     "Erstelle rechts den Ordner Kursunterlagen und kopiere alle PDFs dorthin.",
                     "Benenne Agenda.pdf in Tagesplan.pdf und Liste.xlsx in Teilnehmer.xlsx um.",
                     "Create the folder Photos and move all JPGs there.", "Analyze both directories"] {
            XCTAssertTrue(CopilotAnalysis.recognizes(text, command: CopilotParser.parse(text)), text)
        }
        for text in ["Vergleiche beide Ordner", "Dateien suchen", "Kopiere den Ordner temp nach Test", "New folder"] {
            XCTAssertFalse(CopilotAnalysis.recognizes(text, command: CopilotParser.parse(text)), text)
        }
    }

    func test_Offline_SummaryPlanAndOneTimeExecutionAreSeparate() async throws {
        XCTAssertEqual(analysis.defaultScope, .ask)
        session.directMode = true
        session.draft = "Analysiere den Ordner"
        try await waitFor { self.session.canSubmit }
        session.submit()
        XCTAssertTrue(app.copilotAnalysis === analysis)
        XCTAssertFalse(analysis.recursive)
        XCTAssertNil(analysis.inventory)
        var reached = false
        app.panelCommand { reached = true }
        XCTAssertFalse(reached)
        analysis.scan()
        try await waitFor { !self.analysis.busy }
        analysis.summarize()
        XCTAssertTrue(analysis.summary.contains("Handout.pdf"), analysis.summary)
        XCTAssertFalse(analysis.summary.contains("login.key"))
        XCTAssertFalse(analysis.canSubmit)
        analysis.organize()
        try await waitFor { !self.analysis.busy }
        XCTAssertEqual(analysis.plan?.changes.count, 2, analysis.notice)
        let output = source.appendingPathComponent("PDF/Handout.pdf")
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        analysis.execute()
        analysis.execute()
        try await waitFor { !self.analysis.busy && !self.app.isFileOperationActive }
        XCTAssertEqual(analysis.stage, .report, analysis.notice)
        XCTAssertEqual(analysis.report?.completed.count, 2, analysis.report?.message ?? "")
        XCTAssertNil(analysis.plan)
        XCTAssertFalse(analysis.canExecute)
        XCTAssertEqual(try Data(contentsOf: output), Data("private file contents".utf8))
        let requests = await server.bodies
        XCTAssertTrue(requests.isEmpty)
        analysis.cancel()
        XCTAssertFalse(app.commandsBlockedBySheet)
        XCTAssertNil(analysis.report)
    }

    func test_MarkedAndSingleFolderScope_ExcludeUnselectedSiblings() async throws {
        let sub = source.appendingPathComponent("Cases", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
        try Data().write(to: sub.appendingPathComponent("Inside.pdf"))
        await app.left.load()
        let row = try XCTUnwrap(app.left.items.first { $0.name == "Cases" })
        app.left.selection = [row.id]
        session.openAnalysis()
        analysis.scope = .selection
        analysis.scan()
        try await waitFor { !self.analysis.busy }
        XCTAssertEqual(analysis.inventory?.entries.map(\.relativePath), ["Cases"], analysis.notice)
        analysis.changeScope()
        analysis.scope = .folder
        analysis.scan()
        try await waitFor { !self.analysis.busy }
        XCTAssertEqual(analysis.inventory?.entries.map(\.relativePath), ["Inside.pdf"], analysis.notice)
        analysis.cancel()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func test_ExplicitReview_SendsOnlyApprovedRowsAndQuestion() async throws {
        try await connect()
        session.draft = "Analyze this folder"
        try await waitFor { self.session.offersAnalysis }
        session.submit()
        XCTAssertEqual(analysis.stage, .scope)
        analysis.scan()
        try await waitFor { !self.analysis.busy }
        let before = await server.bodies
        XCTAssertTrue(before.isEmpty)
        analysis.question = "What types?"
        analysis.submit()
        analysis.submit()
        try await waitFor { self.app.copilotAnalysis == nil }
        let bodies = await server.bodies
        XCTAssertEqual(bodies.count, 1)
        let body = try XCTUnwrap(bodies.first)
        XCTAssertTrue(body.contains("Handout.pdf"))
        XCTAssertTrue(body.contains("What types?"))
        for forbidden in ["Analyze this folder", "private file contents", suite!, "NotIncluded.txt", "login.key", "file://"] {
            XCTAssertFalse(body.contains(forbidden))
        }
        XCTAssertEqual(session.messages.map(\.text), ["What types?", "One sample."])
        XCTAssertTrue(session.draft.isEmpty)
    }

    func test_LongFolderQuestion_NoTransportWithOrWithoutStoredPermission() async throws {
        try await connect()
        analysis.defaultScope = .active
        for skip in [false, true] {
            analysis.skipReview = skip
            session.draft = "Welche Dateien " + String(repeating: "a", count: 4_001)
            try await waitFor { self.session.offersAnalysis }
            session.submit()
            try await waitFor { !self.analysis.busy }
            XCTAssertEqual(analysis.stage, .review)
            XCTAssertFalse(analysis.canSubmit)
            analysis.submit()
            try await waitFor { !self.analysis.busy }
            let sent = await server.bodies
            XCTAssertTrue(sent.isEmpty)
            analysis.cancel()
            session.clear()
        }
    }

    func test_Grant_OnlyTypedRequestsCanSkipAndSettingsChangesRevokePermission() async throws {
        try await connect()
        analysis.skipReview = true
        XCTAssertFalse(analysis.skipReview)
        analysis.defaultScope = .both
        XCTAssertFalse(analysis.skipReview)
        analysis.skipReview = true
        session.openAnalysis()
        try await waitFor { !self.analysis.busy }
        XCTAssertEqual(analysis.stage, .review)
        XCTAssertEqual(analysis.inventory?.entries.count, 2)
        let before = await server.bodies
        XCTAssertTrue(before.isEmpty)
        analysis.cancel()
        session.draft = "Analysiere den Ordner"
        try await waitFor { self.session.offersAnalysis }
        let unsent = await server.bodies
        XCTAssertTrue(unsent.isEmpty)
        session.submit()
        try await waitFor { self.app.copilotAnalysis == nil }
        let sent = await server.bodies
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent.first?.contains("NotIncluded.txt") == true)
        analysis.defaultScope = .active
        XCTAssertFalse(analysis.skipReview)
        analysis.skipReview = true
        session.model = "other-model"
        XCTAssertFalse(analysis.skipReview)
        analysis.skipReview = true
        session.endpoint = "http://127.0.0.1:8000/v1"
        XCTAssertFalse(analysis.skipReview)
        session.endpoint = "http://127.0.0.1:1234/v1"
        XCTAssertFalse(analysis.skipReview)
    }

    func test_ModelRequestingNames_AlwaysAsksEvenWithPriorGrant() async throws {
        try await connect()
        analysis.defaultScope = .active
        analysis.skipReview = true
        await server.set(#"{"action":"requestInventory","argument":"","message":"I need names."}"#)
        session.draft = "What can I group?"
        try await waitFor { self.session.canSubmit }
        session.submit()
        try await waitFor { self.app.copilotAnalysis != nil }
        XCTAssertNil(analysis.inventory)
        XCTAssertEqual(analysis.stage, .scope)
        XCTAssertEqual(analysis.notice, "I need names.")
        analysis.scan()
        try await waitFor { !self.analysis.busy }
        let bodies = await server.bodies
        XCTAssertEqual(bodies.count, 1)
        XCTAssertFalse(try XCTUnwrap(bodies.first).contains("Handout.pdf"))
        await server.set(#"{"message":"Check subfolders.","review":true,"steps":[]}"#)
        analysis.submit()
        try await waitFor { !self.analysis.busy }
        XCTAssertEqual(analysis.stage, .scope)
        XCTAssertNil(analysis.inventory)
        XCTAssertEqual(analysis.notice, "Check subfolders.")
        let count = await server.bodies.count
        XCTAssertEqual(count, 2)
    }

    func test_StaleInventory_BlocksDisclosureAndDiscardsApprovalBeforeAnyWrite() async throws {
        try await connect()
        try await review()
        analysis.question = "List these"
        app.left.autoReloadSuspended = true
        defer { app.left.autoReloadSuspended = false }
        try Data("external".utf8).write(to: file, options: .atomic)
        analysis.submit()
        try await waitFor { !self.analysis.busy }
        let bodies = await server.bodies
        XCTAssertTrue(bodies.isEmpty)
        XCTAssertFalse(analysis.notice.isEmpty)
        analysis.cancel()
        await app.left.load()
        try await review()
        analysis.organize()
        try await waitFor { !self.analysis.busy }
        XCTAssertTrue(analysis.canExecute, analysis.notice)
        try Data("replacement".utf8).write(to: file, options: .atomic)
        analysis.execute()
        try await waitFor { !self.analysis.busy }
        XCTAssertNil(analysis.plan)
        XCTAssertFalse(analysis.canExecute)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.appendingPathComponent("PDF").path))
    }

    func test_ModelPlan_DirectModeStillShowsEveryChangeAndCancelDiscardsIt() async throws {
        try await connect()
        session.directMode = true
        session.openAnalysis()
        analysis.scope = .both
        analysis.scan()
        try await waitFor { !self.analysis.busy }
        await server.set(#"""
        {"message":"","review":false,"steps":[
         {"kind":"createFolder","ids":[],"isTarget":true,"folder":"","name":"Copies"},
         {"kind":"copy","ids":[1],"isTarget":true,"folder":"Copies","name":""}]}
        """#)
        analysis.question = "Copy these PDFs into Copies on the right."
        analysis.submit()
        try await waitFor { !self.analysis.busy }
        let changes = try XCTUnwrap(analysis.plan?.changes, analysis.notice)
        XCTAssertEqual(changes.count, 2)
        XCTAssertEqual(changes.last?.source?.path, file.path)
        XCTAssertEqual(changes.last?.target.path, target.appendingPathComponent("Copies/Handout.pdf").path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: changes[0].target.path))
        analysis.cancel()
        analysis.execute()
        XCTAssertNil(analysis.plan)
        XCTAssertFalse(FileManager.default.fileExists(atPath: changes[0].target.path))
    }

    func test_ReplyAfterCancelCannotReopenTheSheet() async throws {
        try await connect()
        try await review()
        await server.set(#"{"message":"late","review":true,"steps":[]}"#, hold: true)
        analysis.question = "Analyze"
        analysis.submit()
        try await waitFor { await self.server.bodies.count == 1 }
        analysis.cancel()
        analysis.cancel()
        await server.release()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertNil(app.copilotAnalysis)
        XCTAssertTrue(session.messages.isEmpty)
        XCTAssertNil(analysis.inventory)
    }
}

extension CopilotAnalysisTests {
    func test_DocumentList_UnchangedScopeAfterReloadCanBeScannedAgain() async throws {
        try await connect()
        session.draft = "Summarize these documents"
        session.openDocuments()
        analysis.recursive = true
        let recipient = analysis.boundRecipient
        await app.left.load()
        analysis.scan()
        try await waitFor { !self.analysis.busy }
        XCTAssertEqual(analysis.stage, .files, analysis.notice)
        XCTAssertEqual(analysis.inventory?.entries.map(\.relativePath), ["Handout.pdf"])
        XCTAssertEqual(analysis.boundRecipient, recipient)
        XCTAssertEqual(analysis.question, "Summarize these documents")
        XCTAssertTrue(analysis.recursive)
        XCTAssertTrue(analysis.documents.sources.isEmpty)
        let bodies = await server.bodies
        XCTAssertTrue(bodies.isEmpty)
    }

    func test_DocumentScope_InitiallyLoadingNeedsExplicitRefreshAndSeparateScan() async throws {
        app.left.isLoading = true
        session.openDocuments()
        XCTAssertTrue(analysis.needsDocumentRefresh)
        XCTAssertFalse(analysis.canScan)
        analysis.refreshDocumentScope()
        XCTAssertTrue(analysis.needsDocumentRefresh)
        app.left.isLoading = false
        analysis.refreshDocumentScope()
        XCTAssertFalse(analysis.needsDocumentRefresh)
        XCTAssertTrue(analysis.canScan)
        XCTAssertNil(analysis.inventory)
        XCTAssertFalse(analysis.busy)
        analysis.scan()
        try await waitFor { !self.analysis.busy }
        XCTAssertEqual(analysis.stage, .files, analysis.notice)
    }

    func test_DocumentScope_ChangedMarksNeverWidenToTheWholeFolder() async throws {
        let row = try XCTUnwrap(app.left.items.first { $0.name == "Handout.pdf" })
        app.left.setSelection([row.id])
        session.openDocuments()
        XCTAssertEqual(analysis.scope, .selection)
        app.left.clearSelection()
        analysis.scan()
        try await waitFor { !self.analysis.busy }
        XCTAssertTrue(analysis.needsDocumentRefresh)
        XCTAssertNil(analysis.inventory)
        analysis.refreshDocumentScope()
        XCTAssertEqual(analysis.selectionCount, 0)
        XCTAssertEqual(analysis.scope, .selection)
        XCTAssertFalse(analysis.canScan)
        analysis.scan()
        XCTAssertNil(analysis.inventory)
        XCTAssertFalse(analysis.busy)
    }

    func test_DocumentFiles_ReloadWithIdenticalInventoryReadsOnlyTheManualSelection() async throws {
        app.left.autoReloadSuspended = true
        defer { app.left.autoReloadSuspended = false }
        let note = source.appendingPathComponent("Note.txt")
        try Data("Only this".utf8).write(to: note)
        await app.left.load()
        session.openDocuments()
        analysis.scan()
        try await waitFor { !self.analysis.busy }
        let documents = analysis.documents
        let chosen = try XCTUnwrap(documents.files.first { $0.url == note })
        documents.selectedFiles = [chosen.id]
        await app.left.load()
        documents.read()
        try await waitFor { !self.analysis.busy }
        XCTAssertEqual(analysis.stage, .excerpts, analysis.notice)
        XCTAssertEqual(documents.sources.map(\.text), ["Only this"])
        XCTAssertEqual(documents.selectedFiles, [chosen.id])
        XCTAssertEqual(documents.readCount, 1)
        XCTAssertFalse(documents.approved)
        let bodies = await server.bodies
        XCTAssertTrue(bodies.isEmpty)
    }

    func test_ManualDocumentSelection_SurvivesVerifiedReloadInOtherScopes() async throws {
        app.left.autoReloadSuspended = true
        defer { app.left.autoReloadSuspended = false }
        let sub = source.appendingPathComponent("Cases", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
        for folder in [try XCTUnwrap(source), sub] {
            try Data("Chosen".utf8).write(to: folder.appendingPathComponent("Chosen.txt"))
            try Data("Excluded".utf8).write(to: folder.appendingPathComponent("Excluded.txt"))
        }
        await app.left.load()
        for scope in [CopilotInventoryScope.selection, .folder, .both] {
            let names = scope == .folder ? ["Cases"] : ["Chosen.txt", "Excluded.txt"]
            app.left.selection = Set(app.left.items.filter { names.contains($0.name) }.map(\.id))
            session.openDocuments()
            analysis.scope = scope
            analysis.scan()
            try await waitFor { !self.analysis.busy }
            let documents = analysis.documents
            let chosen = try XCTUnwrap(documents.files.first { $0.url.lastPathComponent == "Chosen.txt" })
            documents.selectedFiles = [chosen.id]
            await app.left.load()
            await app.right.load()
            documents.read()
            try await waitFor { !self.analysis.busy }
            XCTAssertEqual(analysis.stage, .excerpts, analysis.notice)
            XCTAssertEqual(documents.sources.map(\.text), ["Chosen"])
            XCTAssertFalse(documents.approved)
            analysis.cancel()
        }
    }

    func test_DocumentChangeScope_DoesNotPreselectAReplacementList() async throws {
        app.left.autoReloadSuspended = true
        defer { app.left.autoReloadSuspended = false }
        try Data("Two".utf8).write(to: source.appendingPathComponent("Two.txt"))
        await app.left.load()
        session.openDocuments()
        analysis.scan()
        try await waitFor { !self.analysis.busy }
        let documents = analysis.documents
        XCTAssertEqual(documents.selectedFiles.count, 2)
        documents.selectedFiles = [try XCTUnwrap(documents.files.first?.id)]
        try Data("Three".utf8).write(to: source.appendingPathComponent("Three.txt"))
        analysis.changeScope()
        analysis.scan()
        try await waitFor { !self.analysis.busy }
        XCTAssertEqual(documents.files.count, 3)
        XCTAssertTrue(documents.selectedFiles.isEmpty)
        XCTAssertFalse(documents.approved)
        XCTAssertFalse(documents.canRead)
    }

    func test_DocumentRefresh_ChangedInventoryNeverRechecksAllDocuments() async throws {
        app.left.autoReloadSuspended = true
        defer { app.left.autoReloadSuspended = false }
        session.openDocuments()
        analysis.question = "Summarize my selection"
        analysis.scan()
        try await waitFor { !self.analysis.busy }
        let documents = analysis.documents
        XCTAssertEqual(documents.selectedFiles.count, 1)
        try Data("New".utf8).write(to: source.appendingPathComponent("New.txt"))
        await app.left.load()
        documents.read()
        try await waitFor { !self.analysis.busy }
        XCTAssertTrue(analysis.needsDocumentRefresh)
        XCTAssertTrue(documents.sources.isEmpty)
        analysis.refreshDocumentScope()
        analysis.scan()
        try await waitFor { !self.analysis.busy }
        XCTAssertEqual(documents.files.count, 2)
        XCTAssertTrue(documents.selectedFiles.isEmpty)
        XCTAssertFalse(documents.canRead)
        XCTAssertFalse(documents.approved)
        XCTAssertEqual(analysis.question, "Summarize my selection")
        let bodies = await server.bodies
        XCTAssertTrue(bodies.isEmpty)
    }

    func test_DocumentFiles_ChangedPanelRequiresReviewBeforeListingTheNewFolder() async throws {
        session.openDocuments()
        analysis.scan()
        try await waitFor { !self.analysis.busy }
        XCTAssertEqual(analysis.stage, .files, analysis.notice)
        app.activate(.right)
        analysis.documents.read()
        try await waitFor { !self.analysis.busy }
        XCTAssertTrue(analysis.needsDocumentRefresh)
        XCTAssertTrue(analysis.documents.sources.isEmpty)
        analysis.refreshDocumentScope()
        XCTAssertEqual(analysis.stage, .scope)
        XCTAssertEqual(analysis.source.path, target.path)
        XCTAssertTrue(analysis.documents.files.isEmpty)
        XCTAssertTrue(analysis.documents.selectedFiles.isEmpty)
        XCTAssertNil(analysis.inventory)
        analysis.scan()
        try await waitFor { !self.analysis.busy }
        XCTAssertEqual(analysis.documents.files.map(\.relativePath), ["NotIncluded.txt"], analysis.notice)
    }

    func test_DocumentExcerpts_ReplacementClearsApprovalAndRefreshDoesNotReadOrSend() async throws {
        try await connect()
        app.right.autoReloadSuspended = true
        defer { app.right.autoReloadSuspended = false }
        app.activate(.right)
        let document = target.appendingPathComponent("NotIncluded.txt")
        try Data("Original".utf8).write(to: document)
        await app.right.load()
        session.openDocuments()
        analysis.question = "What does this document say?"
        analysis.recursive = true
        analysis.scan()
        try await waitFor { !self.analysis.busy }
        let documents = analysis.documents
        documents.read()
        try await waitFor { !self.analysis.busy }
        XCTAssertEqual(analysis.stage, .excerpts, analysis.notice)
        documents.approved = true
        XCTAssertTrue(documents.canSubmit)
        try Data("Replacement".utf8).write(to: document, options: .atomic)
        documents.submit()
        try await waitFor { !self.analysis.busy }
        XCTAssertTrue(analysis.needsDocumentRefresh, analysis.notice)
        XCTAssertFalse(documents.approved)
        let recipient = analysis.boundRecipient
        analysis.refreshDocumentScope()
        XCTAssertEqual(analysis.boundRecipient, recipient)
        XCTAssertEqual(analysis.question, "What does this document say?")
        XCTAssertEqual(analysis.scope, .active)
        XCTAssertTrue(analysis.recursive)
        XCTAssertTrue(analysis.canScan)
        XCTAssertEqual(analysis.stage, .scope)
        XCTAssertFalse(analysis.needsDocumentRefresh)
        XCTAssertTrue(documents.sources.isEmpty && documents.files.isEmpty)
        XCTAssertTrue(documents.selectedSources.isEmpty && documents.selectedFiles.isEmpty)
        XCTAssertFalse(documents.canSubmit)
        XCTAssertNil(analysis.inventory)
        let bodies = await server.bodies
        XCTAssertTrue(bodies.isEmpty)
    }

    func test_DocumentRefresh_CannotRebindToAnotherModel() async throws {
        try await connect()
        app.left.isLoading = true
        session.openDocuments()
        let recipient = analysis.boundRecipient
        app.left.isLoading = false
        session.model = "different-model"
        analysis.refreshDocumentScope()
        XCTAssertTrue(analysis.needsDocumentRefresh)
        XCTAssertEqual(analysis.boundRecipient, recipient)
        XCTAssertFalse(analysis.canScan)
        XCTAssertEqual(analysis.notice, CopilotAnalysisError.changedRecipient.localizedDescription)
    }

    func test_VisibleAnalysisOffers_RebuildAfterPanelReloadWithoutReadingOrSending() async throws {
        try await connect()
        analysis.defaultScope = .both
        analysis.skipReview = true
        XCTAssertTrue(analysis.skipReview)
        for phrase in ["Analyze the folder", "Fasse die PDFs zusammen"] {
            session.draft = phrase
            try await waitFor { self.session.offersAnalysis || self.session.offersDocuments }
            await app.left.load()
            app.toggleActivePanel()
            try await Task.sleep(for: .milliseconds(260))
            XCTAssertEqual(session.offersAnalysis, phrase == "Analyze the folder", phrase)
            XCTAssertEqual(session.offersDocuments, phrase == "Fasse die PDFs zusammen", phrase)
            XCTAssertTrue(session.canSubmit, phrase)
            XCTAssertNil(app.copilotAnalysis)
            XCTAssertNil(analysis.inventory)
            XCTAssertTrue(analysis.documents.files.isEmpty)
        }
        let bodies = await server.bodies
        XCTAssertTrue(bodies.isEmpty)
    }

    func test_CancellingFolderReviewKeepsUnsentDraftReadyWithoutContactingModel() async throws {
        try await connect()
        session.draft = "Analyze the folder"
        try await waitFor { self.session.offersAnalysis }
        session.submit()
        await app.left.load()
        analysis.cancel()
        XCTAssertEqual(session.draft, "Analyze the folder")
        try await Task.sleep(for: .milliseconds(260))
        XCTAssertTrue(session.offersAnalysis)
        XCTAssertTrue(session.canSubmit)
        let bodies = await server.bodies
        XCTAssertTrue(bodies.isEmpty)
    }

    func test_CancellingDocumentReviewAfterReload_OffersANewReviewWithoutReusingFiles() async throws {
        session.draft = "Fasse die PDFs zusammen"
        try await waitFor { self.session.offersDocuments }
        session.submit()
        analysis.scan()
        try await waitFor { !self.analysis.busy }
        XCTAssertFalse(analysis.documents.files.isEmpty)
        await app.left.load()
        analysis.cancel()
        try await waitFor { self.session.offersDocuments || !self.session.hint.isEmpty }
        XCTAssertTrue(session.offersDocuments)
        XCTAssertTrue(session.canSubmit)
        XCTAssertTrue(analysis.documents.files.isEmpty)
        XCTAssertFalse(analysis.documents.approved)
        XCTAssertNil(app.copilotAnalysis)
        let bodies = await server.bodies
        XCTAssertTrue(bodies.isEmpty)
    }

    func test_NewScopeClearsQuickGrantIncludingManualReviewOfSubfolders() async throws {
        try await connect()
        analysis.defaultScope = .both
        analysis.skipReview = true
        session.openAnalysis()
        try await waitFor { !self.analysis.busy }
        analysis.changeScope()
        analysis.recursive = true
        XCTAssertFalse(analysis.skipReview)
        analysis.cancel()
        analysis.skipReview = true
        session.openAnalysis()
        try await waitFor { !self.analysis.busy }
        analysis.changeScope()
        analysis.scope = .active
        XCTAssertFalse(analysis.skipReview)
    }

    func test_OAuthIdentityChangeBeforeSendDiscardsGrantAndNeverTransmitsList() async throws {
        session.toggle(app)
        let fixture = CopilotOAuthFixture()
        let login = CopilotOAuthSession(access: "demo-token", refresh: nil, identity: "id", nonce: "nonce",
                                        scopes: ["resource.invoke", "chatgpt.tokens.use.direct"],
                                        expires: .distantFuture, earliestRefresh: nil)
        let account = CopilotOAuthState.Registration(client: "test", sessionID: UUID(), session: login)
        var state = CopilotOAuthState(registrations: [account], active: account.id)
        try fixture.store.save(state)
        defaults.set(["test-model": "Model"], forKey: "SudoCommander.Copilot.Model." + account.id + ".catalog")
        session = CopilotSession(defaults: defaults, client: CopilotClient { [server] in try await server.respond($0) },
                                 oauth: CopilotOAuth(store: fixture.store))
        session.toggle(app)
        session.provider = .chatGPT
        try await waitFor { !self.session.busy }
        session.dismissWelcome()
        analysis.defaultScope = .active
        analysis.skipReview = true
        session.openAnalysis()
        try await waitFor { !self.analysis.busy }
        analysis.question = "What is in this folder?"
        XCTAssertTrue(analysis.canSubmit, analysis.notice)
        state.registrations[0].sessionID = UUID()
        try fixture.store.save(state)
        analysis.submit()
        try await waitFor { !self.analysis.busy }
        let count = await server.bodies.count
        XCTAssertEqual(count, 0)
        XCTAssertFalse(analysis.skipReview)
        XCTAssertFalse(analysis.notice.isEmpty)
    }

    func test_ChangingSidesOrConnectionInvalidatesAnalyzedList() async throws {
        try await connect()
        try await review()
        analysis.question = "Summarize"
        app.activate(.right)
        analysis.submit()
        try await waitFor { !self.analysis.busy }
        XCTAssertFalse(analysis.notice.isEmpty)
        analysis.cancel()
        try await review()
        analysis.question = "Summarize"
        session.model = "different-model"
        XCTAssertFalse(analysis.canSubmit)
        analysis.submit()
        let count = await server.bodies.count
        XCTAssertEqual(count, 0)
    }
}

extension CopilotAnalysisTests {
    func test_OtherInstanceChangedKey_PreventsSendingReviewedListToAnotherAccount() async throws {
        session.toggle(app)
        let keys = CopilotKeys(inMemory: true)
        let endpoint = try CopilotEndpoint(.local, address: CopilotProvider.local.defaultEndpoint)
        try await keys.write("first-key", to: endpoint)
        session = CopilotSession(defaults: defaults, client: CopilotClient { [server] in try await server.respond($0) }, keys: keys)
        session.toggle(app)
        try await connect()
        analysis.defaultScope = .active
        analysis.skipReview = true
        session.openAnalysis()
        try await waitFor { !self.analysis.busy }
        analysis.question = "What is here?"
        XCTAssertTrue(analysis.canSubmit, analysis.notice)
        try await keys.write("new-account-key", to: endpoint)
        analysis.submit()
        try await waitFor { !self.analysis.busy }
        let count = await server.bodies.count
        XCTAssertEqual(count, 0)
        XCTAssertFalse(analysis.canSubmit)
        XCTAssertFalse(analysis.skipReview)
        XCTAssertFalse(analysis.notice.isEmpty)
    }

    func test_GrantRevokedBetweenPreviewAndSubmit_NeverSendsWithOldPermission() async throws {
        try await connect()
        analysis.defaultScope = .active
        analysis.skipReview = true
        session.draft = "Analyze the folder"
        try await waitFor { self.session.offersAnalysis }
        session.submit()
        analysis.revoke()
        try await waitFor { !self.analysis.busy }
        let count = await server.bodies.count
        XCTAssertEqual(count, 0)
        XCTAssertTrue(app.copilotAnalysis === analysis)
        XCTAssertEqual(analysis.stage, .review)
    }
}
