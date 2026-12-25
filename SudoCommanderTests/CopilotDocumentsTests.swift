import SwiftUI
import XCTest
@testable import SudoCommander

private actor DocumentService {
    private(set) var bodies: [String] = []
    private var held: CheckedContinuation<Void, Never>?
    private var pause = false

    func hold() { pause = true }
    func release() { held?.resume(); held = nil }

    func respond(_ request: URLRequest) async throws -> Data {
        guard let data = request.httpBody, let body = String(data: data, encoding: .utf8) else { throw CopilotServiceError.input }
        bodies.append(body)
        if pause { await withCheckedContinuation { held = $0 } }
        let answer = """
        {"trainings":[{"title":"Earth","summary":"Previous answer","audience":"All","objectives":"Learn","sourceIds":[1]}]}
        """
        let choice: [String: Any] = ["finish_reason": "stop", "message": ["content": answer]]
        return try JSONSerialization.data(withJSONObject: ["choices": [choice]])
    }
}

@MainActor
final class CopilotDocumentsTests: XCTestCase {
    private var app: AppViewModel!
    private var session: CopilotSession!
    private var suite: String!
    private var defaults: UserDefaults!
    private var root: URL!
    private var source: URL!
    private var target: URL!
    private var file: URL!
    private let server = DocumentService()
    private var analysis: CopilotAnalysis { session.analysis }
    private var documents: CopilotDocuments { analysis.documents }

    override func setUp() async throws {
        suite = "DocumentTests-" + UUID().uuidString
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        source = root.appendingPathComponent("First")
        target = root.appendingPathComponent("Second")
        for folder in [source, target] {
            try FileManager.default.createDirectory(at: folder!, withIntermediateDirectories: true)
        }
        file = source.appendingPathComponent("Handout.txt")
        try Data("Public PRIVATE".utf8).write(to: file)
        try Data("ignored".utf8).write(to: source.appendingPathComponent("Unrelated.bin"))
        try Data("OTHER_PANEL".utf8).write(to: target.appendingPathComponent("Handout.txt"))
    }

    /// Create all fixtures before the watcher is armed. A delayed notification
    /// from setup would otherwise invalidate the snapshot during a long read.
    private func openPanels() async {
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
        if app?.copilotAnalysis != nil { analysis.cancel() }
        if session?.isOpen == true { session.toggle(app) }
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
        await openPanels()
        session.provider = .local
        try await waitFor { !self.session.busy }
        session.model = "demo-model"
        session.directMode = true
    }

    private func finish(_ stage: CopilotAnalysisStage, line: UInt = #line) async throws {
        try await waitFor { !self.analysis.busy }
        XCTAssertEqual(analysis.stage, stage, analysis.notice, line: line)
    }

    private func preview() async throws {
        try await connect()
        session.openDocuments()
        analysis.scan()
        try await finish(.files)
        documents.read()
        try await finish(.excerpts)
        XCTAssertFalse(documents.approved)
    }

    private func addScannedPDF() throws {
        try CopilotDocumentReaderTests.writeImageOnlyPDF(to: source.appendingPathComponent("Scan.pdf"))
    }

    func test_ZeroExcerpts_KeepOnlyFileDiagnosticsAndClearThemWhenSelectionChanges() async throws {
        try addScannedPDF()
        await openPanels()
        session.openDocuments()
        analysis.scan()
        try await finish(.files)
        let scan = try XCTUnwrap(documents.files.first { $0.url.lastPathComponent == "Scan.pdf" })
        documents.selectedFiles = [scan.id]
        documents.read()
        try await finish(.files)
        XCTAssertTrue(analysis.notice.isEmpty)
        XCTAssertEqual(documents.warnings.count, 1)
        XCTAssertTrue(documents.warnings.first?.contains("Scan.pdf") == true)
        XCTAssertTrue(documents.canRetryWithOCR)
        XCTAssertFalse(documents.ocr)
        documents.selectedFiles = []
        XCTAssertTrue(documents.warnings.isEmpty)
        XCTAssertTrue(analysis.notice.isEmpty)
        XCTAssertEqual(documents.readCount, 0)
        XCTAssertFalse(documents.canRetryWithOCR)
        documents.retryWithOCR()
        XCTAssertFalse(documents.ocr)
    }

    func test_OCRRetry_LocalRecognitionStopsAtExcerptReviewWithoutSending() async throws {
        try addScannedPDF()
        try await connect()
        session.openDocuments()
        analysis.scan()
        try await finish(.files)
        let scan = try XCTUnwrap(documents.files.first { $0.url.lastPathComponent == "Scan.pdf" })
        documents.selectedFiles = [scan.id]
        documents.read()
        try await finish(.files)
        XCTAssertTrue(documents.canRetryWithOCR)
        let question = analysis.question
        documents.retryWithOCR()
        try await finish(.excerpts)
        XCTAssertTrue(documents.ocr)
        XCTAssertFalse(documents.canRetryWithOCR)
        XCTAssertEqual(analysis.question, question)
        XCTAssertEqual(documents.sources.map(\.fileID), [scan.id])
        XCTAssertTrue(documents.sources.first?.text.contains("Dokument 2026") == true)
        XCTAssertFalse(documents.approved)
        XCTAssertFalse(documents.canSubmit)
        let bodies = await server.bodies
        XCTAssertTrue(bodies.isEmpty)
    }

    func test_PanelUpdateDuringRead_RechecksInventoryBeforeAcceptingExcerpts() async throws {
        try await connect()
        session.openDocuments()
        analysis.scan()
        try await finish(.files)
        let observer = documents.$readCount.sink { count in
            if count == 1 { self.app.right.sortAscending.toggle() }
        }
        defer { observer.cancel() }
        documents.read()
        try await finish(.excerpts)
        XCTAssertEqual(documents.sources.map(\.text), ["Public PRIVATE"])
        XCTAssertFalse(documents.approved)
        let bodies = await server.bodies
        XCTAssertTrue(bodies.isEmpty)
    }

    func test_PanelUpdateDuringRead_RejectsReplacedFileEvenWhenOnlyTheOtherPanelReloaded() async throws {
        try await connect()
        app.left.autoReloadSuspended = true
        defer { app.left.autoReloadSuspended = false }
        session.openDocuments()
        analysis.scan()
        try await finish(.files)
        let observer = documents.$readCount.sink { count in
            guard count == 1 else { return }
            self.app.right.sortAscending.toggle()
            do { try Data("Changed".utf8).write(to: self.file, options: .atomic) } catch { XCTFail("Test fixture failed") }
        }
        defer { observer.cancel() }
        documents.read()
        try await finish(.files)
        XCTAssertTrue(analysis.needsDocumentRefresh)
        XCTAssertTrue(documents.sources.isEmpty)
        XCTAssertFalse(documents.approved)
    }

    func test_OCRRetry_MixedSelectionOffersOCRBackAtFilesAndRevalidatesTheOriginalInventory() async throws {
        try addScannedPDF()
        try await preview()
        XCTAssertFalse(documents.canRetryWithOCR)
        XCTAssertTrue(documents.warnings.contains { $0.contains("Scan.pdf") })
        documents.backToFiles()
        XCTAssertTrue(documents.canRetryWithOCR)
        let scan = try XCTUnwrap(documents.files.first { $0.url.lastPathComponent == "Scan.pdf" })
        documents.selectedFiles = [scan.id]
        documents.read()
        try await finish(.files)
        XCTAssertTrue(documents.canRetryWithOCR)
        documents.ocr = true
        XCTAssertFalse(documents.canRetryWithOCR)
        XCTAssertTrue(documents.warnings.isEmpty)
        documents.ocr = false
        XCTAssertFalse(documents.canRetryWithOCR)
        documents.read()
        try await finish(.files)
        XCTAssertTrue(documents.canRetryWithOCR)
        try Data("changed".utf8).write(to: scan.url)
        documents.retryWithOCR()
        try await finish(.files)
        XCTAssertTrue(documents.ocr)
        XCTAssertFalse(documents.canRetryWithOCR)
        XCTAssertEqual(documents.readCount, 0)
        XCTAssertTrue(documents.sources.isEmpty)
        XCTAssertFalse(documents.approved)
        XCTAssertFalse(analysis.notice.isEmpty)
        XCTAssertFalse(documents.canRead)
        documents.ocr = false
        XCTAssertFalse(analysis.notice.isEmpty)
        let bodies = await server.bodies
        XCTAssertTrue(bodies.isEmpty)
    }

    func test_ZeroExcerpts_DamagedPDFHasAFileDiagnosticWithoutOCRRetry() async throws {
        let url = source.appendingPathComponent("Broken.pdf")
        try Data("broken".utf8).write(to: url)
        await openPanels()
        session.openDocuments()
        analysis.scan()
        try await finish(.files)
        let broken = try XCTUnwrap(documents.files.first { $0.url == url })
        documents.selectedFiles = [broken.id]
        documents.read()
        try await finish(.files)
        XCTAssertFalse(documents.canRetryWithOCR)
        XCTAssertEqual(documents.warnings, ["Broken.pdf · \(CopilotReaderError.pdf.localizedDescription)"])
        XCTAssertTrue(analysis.notice.isEmpty)
    }

    func test_Prompt_AndFolderGrantAlwaysStopAtScopeThenFilesThenExcerpts() async throws {
        try await connect()
        analysis.defaultScope = .both
        analysis.skipReview = true
        session.draft = "Fasse jede Schulung einzeln zusammen."
        try await waitFor { self.session.canSubmit }
        XCTAssertTrue(session.offersDocuments)
        XCTAssertFalse(session.offersAnalysis)
        session.submit()
        try await finish(.scope)
        XCTAssertTrue(app.commandsBlockedBySheet)
        XCTAssertTrue(documents.files.isEmpty)
        analysis.scan()
        try await finish(.files)
        XCTAssertTrue(documents.sources.isEmpty)
        documents.read()
        try await finish(.excerpts)
        XCTAssertEqual(documents.sources.map(\.text), ["Public PRIVATE"])
        XCTAssertFalse(documents.canSubmit)
        documents.submit()
        let bodies = await server.bodies
        XCTAssertEqual(bodies, [])
        XCTAssertFalse(CopilotDocuments.recognizes("Which documents should I highlight?", command: nil))
        XCTAssertTrue(CopilotDocuments.recognizes("Summarize these documents", command: nil))
    }

    func test_OfflineFolderReview_BothPanelsDuplicateNamesAndClearOnClose() async throws {
        await openPanels()
        session.openAnalysis()
        analysis.scope = .both
        analysis.scan()
        try await finish(.review)
        analysis.openDocuments()
        XCTAssertEqual(analysis.stage, .files)
        XCTAssertEqual(documents.files.count, 2)
        XCTAssertEqual(documents.unsupportedCount, 1)
        documents.read()
        try await finish(.excerpts)
        XCTAssertEqual(Set(documents.sources.map(\.name)), ["Handout.txt"])
        XCTAssertEqual(Set(documents.sources.map(\.location)).count, 2)
        XCTAssertFalse(documents.canApprove)
        analysis.cancel()
        XCTAssertTrue(documents.sources.isEmpty)
        XCTAssertTrue(documents.selectedFiles.isEmpty)
        XCTAssertNil(app.copilotAnalysis)
    }

    func test_ExcerptReviewAndLimitErrorUseTheSameRegionalNumberFormat() async throws {
        let limit = CopilotDocumentProtocol.characterLimit
        try Data(repeating: 65, count: limit).write(to: file)
        try await preview()
        // The size limit includes references. Shorten an ASCII excerpt to reach exactly that limit.
        let first = try XCTUnwrap(documents.sources.first)
        let overhead = documents.characterCount - limit
        guard overhead > 0, overhead < first.text.count else { return XCTFail("Unexpected excerpt metadata size") }
        documents.setText(String(first.text.dropLast(overhead)), for: first.id)
        XCTAssertEqual(documents.characterCount, limit)

        let view = CopilotExcerptView(analysis: analysis, documents: documents)
        let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 540),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        func labels(_ element: AnyObject, depth: Int = 0) -> [String] {
            guard depth < 14 else { return [] }
            if element.accessibilityRole?() == .staticText, let text: String = element.accessibilityValue?() {
                return [text]
            }
            return (element.accessibilityChildren?() ?? []).flatMap { labels($0 as AnyObject, depth: depth + 1) }
        }
        let prefix = german ? "Zeichen:" : "Characters:"
        var label: String?
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            label = labels(host).first { $0.hasPrefix(prefix) }
            return label != nil
        }
        let maximum = limit.formatted(.number)
        let count = CopilotDocumentProtocol.passageLimit.formatted(.number)
        let expected = german ? "Zeichen: \(maximum) von \(maximum) · Max. \(count) Auszüge"
                              : "Characters: \(maximum) of \(maximum) · Max. \(count) excerpts"
        XCTAssertEqual(try XCTUnwrap(label), expected, Locale.current.identifier)
        let error = try XCTUnwrap(CopilotDocumentError.limits.errorDescription)
        XCTAssertTrue(error.contains(maximum), "\(Locale.current.identifier) expected \(maximum) in \(error)")
    }

    func test_ReadLimits_InvalidIDsAndBalancedSelectionNeverRestoreUncheckedText() async throws {
        let data = Data(String(repeating: "1234567890", count: 8_000).utf8)
        try data.write(to: file)
        for index in 1...16 { try data.write(to: source.appendingPathComponent("Info\(index).md")) }
        await openPanels()
        session.openDocuments()
        analysis.scan()
        try await finish(.files)
        XCTAssertEqual(documents.files.count, 17)
        documents.selectedFiles = Set(documents.files.map(\.id))
        XCTAssertFalse(documents.canRead)
        documents.selectedFiles = [-1]
        XCTAssertFalse(documents.canRead)
        documents.selectedFiles = Set(documents.files.prefix(16).map(\.id))
        documents.read()
        try await finish(.excerpts)
        XCTAssertEqual(documents.readCount, 16)
        XCTAssertFalse(documents.withinLimits)
        documents.selectedSources.remove(1)
        documents.limitSelection()
        XCTAssertTrue(documents.withinLimits)
        XCTAssertFalse(documents.selectedSources.contains(1))
        let files = documents.sources.filter { documents.selectedSources.contains($0.id) }.map(\.fileID)
        XCTAssertEqual(Set(files).count, 16)
        XCTAssertLessThanOrEqual(documents.characterCount, 60_000)
        XCTAssertLessThanOrEqual(documents.selectedSources.count, 120)
    }

    func test_Approval_IsRevokedByEveryEditEvenWhenRestored() async throws {
        try await preview()
        let prompt = analysis.question
        for change in [
            { self.analysis.question = "Another"; self.analysis.question = prompt },
            { self.documents.selectedSources = []; self.documents.selectedSources = [1] },
            { self.documents.setText("Public", for: 1); self.documents.restore(1) },
            { self.session.model = "other-model"; self.session.model = "demo-model" }
        ] {
            documents.approved = true
            XCTAssertTrue(documents.canSubmit)
            change()
            XCTAssertFalse(documents.approved)
            XCTAssertFalse(documents.canSubmit)
        }
        documents.setText("Injected text", for: 1)
        XCTAssertEqual(documents.text(for: 1), "Public PRIVATE")
        documents.setText("", for: 1)
        XCTAssertTrue(documents.selectedSources.isEmpty)
        documents.selectedSources = [1]
        XCTAssertFalse(documents.canApprove)
    }

    func test_OneTimeDisclosure_RedactedFollowUpAndNoPriorConversationInTransport() async throws {
        try await preview()
        analysis.question = "First question"
        documents.setText("Public", for: 1)
        documents.approved = true
        documents.submit()
        documents.submit()
        try await finish(.results)
        XCTAssertEqual(documents.current?.sources.first?.text, "Public")
        let firstID = try XCTUnwrap(documents.current?.id)
        XCTAssertTrue(session.messages.last?.text.contains("Handout.txt") == true)
        documents.followUp()
        XCTAssertEqual(analysis.question, "")
        XCTAssertFalse(documents.approved)
        documents.restore(1)
        XCTAssertEqual(documents.text(for: 1), "Public")
        analysis.question = "Second question"
        documents.setText("Pub", for: 1)
        documents.approved = true
        documents.submit()
        try await finish(.results)
        let bodies = await server.bodies
        XCTAssertEqual(bodies.count, 2)
        for body in bodies {
            for forbidden in ["OTHER_PANEL", "PRIVATE", "Unrelated.bin", suite!, "Previous answer"] {
                XCTAssertFalse(body.contains(forbidden))
            }
        }
        let last = try XCTUnwrap(bodies.last)
        XCTAssertTrue(last.contains("Second question"))
        XCTAssertFalse(last.contains("First question"))
        XCTAssertFalse(last.contains("Public"))
        XCTAssertEqual(documents.current?.sources.first?.text, "Pub")
        documents.selectReport(id: firstID)
        XCTAssertEqual(documents.current?.sources.first?.text, "Public")
        analysis.cancel()
        XCTAssertTrue(documents.reports.isEmpty)
        XCTAssertFalse(session.messages.contains { $0.text.contains("PRIVATE") })
    }

    func test_ReportChoice_IgnoresMissingReportsAndLateClicksWhileBusyOrInFollowUp() async throws {
        try await preview()
        documents.approved = true
        documents.submit()
        try await finish(.results)
        let firstID = try XCTUnwrap(documents.current?.id)
        documents.followUp()
        analysis.question = "Second question"
        documents.approved = true
        documents.submit()
        try await finish(.results)
        let secondID = try XCTUnwrap(documents.current?.id)
        XCTAssertNotEqual(firstID, secondID)
        documents.selectReport(id: UUID())
        XCTAssertEqual(documents.current?.id, secondID)
        analysis.start { _ in }
        XCTAssertTrue(analysis.busy)
        documents.selectReport(id: firstID)
        XCTAssertEqual(documents.current?.id, secondID)
        try await finish(.results)
        documents.followUp()
        analysis.question = "Third question"
        documents.approved = true
        XCTAssertTrue(documents.canSubmit)
        documents.selectReport(id: firstID)
        XCTAssertEqual(documents.current?.id, secondID)
        XCTAssertTrue(documents.canSubmit)
    }

    func test_StaleFileOrSelectionChangeBeforeDispatch_ConsumesApprovalWithoutSending() async throws {
        try await preview()
        documents.approved = true
        documents.submit()
        documents.selectedSources = []
        documents.selectedSources = [1]
        try await finish(.excerpts)
        XCTAssertFalse(documents.approved)
        documents.approved = true
        try Data("Different".utf8).write(to: file, options: .atomic)
        documents.submit()
        try await finish(.excerpts)
        XCTAssertFalse(documents.approved)
        XCTAssertFalse(analysis.notice.isEmpty)
        XCTAssertFalse(documents.canApprove)
        let bodies = await server.bodies
        XCTAssertTrue(bodies.isEmpty)
    }

    func test_CancelledReply_NeverCreatesReportOrReusesConsent() async throws {
        try await preview()
        await server.hold()
        documents.approved = true
        documents.submit()
        try await waitFor { await self.server.bodies.count == 1 }
        analysis.cancel()
        await server.release()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(analysis.stage, .excerpts)
        XCTAssertTrue(documents.reports.isEmpty)
        XCTAssertFalse(documents.canSubmit)
        XCTAssertTrue(session.messages.isEmpty)
    }

    func test_ExportIndependentFormatsFromOneReportNeverRebindsChangedFiles() async throws {
        try await preview()
        documents.approved = true
        documents.submit()
        try await finish(.results)
        let report = try XCTUnwrap(documents.current)
        for ext in ["md", "docx", "xlsx"] {
            let url = source.appendingPathComponent("Report." + ext)
            analysis.exportReport(report, to: url)
            try await finish(.results)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), analysis.notice)
            await app.left.load()
        }
        documents.planRename()
        try await finish(.results)
        XCTAssertNil(analysis.plan)
        XCTAssertFalse(analysis.notice.isEmpty)
        let bodies = await server.bodies
        XCTAssertEqual(bodies.count, 1)
    }

    func test_DirectMode_DocumentChangesAlwaysRequireSeparateReviewedPlan() async throws {
        try await preview()
        documents.approved = true
        documents.submit()
        try await finish(.results)
        documents.planSort()
        try await finish(.plan)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.appendingPathComponent("Earth").path))
        analysis.backToReview()
        XCTAssertEqual(analysis.stage, .results)
        documents.planRename()
        try await finish(.plan)
        let destination = source.appendingPathComponent("Earth.txt")
        XCTAssertEqual(analysis.plan?.changes.first?.target.lastPathComponent, destination.lastPathComponent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        analysis.execute()
        try await finish(.report)
        XCTAssertEqual(analysis.report?.completed.count, 1)
        XCTAssertEqual(try Data(contentsOf: destination), Data("Public PRIVATE".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
