import AppKit
import SwiftUI
import XCTest
@testable import SudoCommander

private actor DocumentViewService {
    private(set) var requests = 0

    func response() throws -> Data {
        requests += 1
        let result = """
        {"trainings":[{"title":"Excel für Projektteams","summary":"Der Kurs behandelt Tabellen und Auswertungen.",
        "audience":"Projektteams","objectives":"Eine Tabelle anlegen und auswerten.","sourceIds":[1]}]}
        """
        let choice: [String: Any] = ["finish_reason": "stop", "message": ["content": result]]
        return try JSONSerialization.data(withJSONObject: ["choices": [choice]])
    }
}

@MainActor
final class CopilotDocumentViewTests: XCTestCase {
    func test_ExcerptEditor_AllowsRemovalButRejectsInsertionAndReplacement() {
        let editor = CopilotExcerptTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 100))
        editor.isEditable = true
        editor.display("Read private text")
        let range = NSRange(location: 5, length: 8)
        XCTAssertFalse(editor.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: "extra"))
        XCTAssertFalse(editor.shouldChangeText(in: range, replacementString: "new"))
        editor.setSelectedRange(range)
        editor.deleteBackward(nil)
        XCTAssertEqual(editor.string, "Read text")
        editor.display("Read private text")
        XCTAssertEqual(editor.string, "Read private text")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 0))
    }

    func test_Citation_UsesOnlyTheFrozenExcerptFromTheSelectedReport() {
        let original = CopilotDocumentSource(id: 1, fileID: 8, name: "Course.pdf", location: "Page 1", text: "Public and private")
        let omitted = CopilotDocumentSource(id: 2, fileID: 8, name: "Course.pdf", location: "Page 2", text: "Not cited")
        let finding = CopilotFinding(id: 1, title: "Test", summary: "Example", audience: "", objectives: "", sourceIDs: [1])
        let first = CopilotDocumentReport(question: "First", sources: [omitted, original.replacingText("Public")], findings: [finding])
        let second = CopilotDocumentReport(question: "Second", sources: [original.replacingText("private")], findings: [finding])
        XCTAssertEqual(CopilotDocumentEvidence.citation(nil, in: first)?.text, "Public")
        XCTAssertEqual(CopilotDocumentEvidence.citation(1, in: second)?.text, "private")
        XCTAssertNil(CopilotDocumentEvidence.citation(2, in: first))
        XCTAssertNil(CopilotDocumentEvidence.citation(9, in: second))
    }

    func test_Sheet_ReviewDeleteApproveAndRevisitTheSentTextAtMinimumSize() async throws {
        let suite = "DocumentView-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let source = root.appendingPathComponent("Schulungen", isDirectory: true)
        let archive = root.appendingPathComponent("Archiv", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let file = source.appendingPathComponent("Grundkurs.txt", isDirectory: false)
        let original = "Excel für Projektteams\nTabellen anlegen und auswerten.\nPRIVATE_NOTE"
        try Data(original.utf8).write(to: file)
        try Data("Thema,Termin".utf8).write(to: source.appendingPathComponent("Termine.csv", isDirectory: false))
        try Data().write(to: source.appendingPathComponent("Bild.png", isDirectory: false))
        try CopilotDocumentReaderTests.writeImageOnlyPDF(to: source.appendingPathComponent("Scan.pdf"))
        let tabs = PanelTabsPersistence(defaults: defaults)
        let left = PanelViewModel(side: .left, fallbackURL: source, showHidden: false, persistence: tabs)
        let right = PanelViewModel(side: .right, fallbackURL: archive, showHidden: false, persistence: tabs)
        let app = AppViewModel(testingLeft: left, right: right)
        await left.load()
        await right.load()
        app.activate(.left)
        let service = DocumentViewService()
        let client = CopilotClient { _ in try await service.response() }
        let session = CopilotSession(defaults: defaults, client: client, keys: CopilotKeys(inMemory: true))
        session.toggle(app)
        session.provider = .local
        try await waitFor { !session.busy }
        session.model = "demo-model"
        session.directMode = true
        session.openDocuments()
        let analysis = session.analysis
        let documents = analysis.documents
        XCTAssertTrue(analysis.isDocumentMode)
        XCTAssertEqual(analysis.stage, .scope)
        analysis.scope = .active
        try await checkSheet(analysis, name: "scope")
        analysis.scan()
        try await waitFor { !analysis.busy }
        XCTAssertEqual(analysis.stage, .files, analysis.notice)
        XCTAssertTrue(documents.sources.isEmpty)
        XCTAssertEqual(documents.files.count, 3)
        XCTAssertEqual(documents.unsupportedCount, 1)
        XCTAssertFalse(documents.ocr)
        try await checkSheet(analysis, name: "files")
        let scan = try XCTUnwrap(documents.files.first { $0.relativePath == "Scan.pdf" })
        documents.selectedFiles = [scan.id]
        documents.read()
        try await waitFor { !analysis.busy }
        XCTAssertEqual(analysis.stage, .files, analysis.notice)
        XCTAssertTrue(documents.canRetryWithOCR)
        try await checkSheet(analysis, name: "ocr")
        let chosen = try XCTUnwrap(documents.files.first { $0.relativePath == "Grundkurs.txt" })
        try checkPendingWarnings(analysis, selecting: chosen.id)
        documents.read()
        try await waitFor { !analysis.busy }
        XCTAssertEqual(analysis.stage, .excerpts, analysis.notice)
        let before = await service.requests
        XCTAssertEqual(before, 0)
        try await checkReview(analysis, service: service)
        XCTAssertEqual(try Data(contentsOf: file), Data(original.utf8))
        let currentID = try XCTUnwrap(documents.current?.id)
        let results = CopilotDocumentResults(documents: documents)
        let pending = results.reportChoices(selectedID: currentID)
        analysis.cancel()
        XCTAssertTrue(documents.reports.isEmpty)
        XCTAssertGreaterThan(layoutHeight(pending), layoutHeight(results.reportChoices(selectedID: currentID)))
    }

    private func checkPendingWarnings(_ analysis: CopilotAnalysis, selecting id: Int) throws {
        let documents = analysis.documents
        let inventory = try XCTUnwrap(analysis.inventory)
        XCTAssertEqual(documents.warnings.count, 1)
        XCTAssertFalse(analysis.needsDocumentRefresh)
        // SwiftUI can still lay out the previous rows after a selection change clears the warnings.
        let files = CopilotDocumentFiles(analysis: analysis, inventory: inventory, documents: documents)
        let pending = files.warningList
        documents.selectedFiles = [id]
        XCTAssertTrue(documents.warnings.isEmpty)
        XCTAssertGreaterThan(layoutHeight(pending), layoutHeight(files.warningList))
    }

    private func layoutHeight(_ rows: some View) -> CGFloat {
        let host = NSHostingView(rootView: rows)
        host.setFrameSize(NSSize(width: 900, height: 540))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    private func checkReview(_ analysis: CopilotAnalysis, service: DocumentViewService) async throws {
        let documents = analysis.documents
        let source = try XCTUnwrap(documents.sources.first)
        XCTAssertFalse(documents.approved)
        analysis.question = "Was lerne ich in diesem Kurs?"
        XCTAssertTrue(documents.canApprove)
        documents.approved = true
        try await checkSheet(analysis, name: "excerpts") { editor in
            let range = (editor.string as NSString).range(of: "\nPRIVATE_NOTE")
            XCTAssertNotEqual(range.location, NSNotFound)
            guard range.location != NSNotFound else { return }
            editor.setSelectedRange(range)
            editor.deleteBackward(nil)
        }
        let edited = documents.text(for: source.id)
        XCTAssertFalse(edited.contains("PRIVATE_NOTE"))
        XCTAssertFalse(documents.approved)
        XCTAssertFalse(documents.canSubmit)
        documents.approved = true
        XCTAssertTrue(documents.canSubmit)
        documents.submit()
        try await waitFor { !analysis.busy }
        XCTAssertEqual(analysis.stage, .results, analysis.notice)
        let report = try XCTUnwrap(documents.current)
        XCTAssertEqual(CopilotDocumentEvidence.citation(source.id, in: report)?.text, edited)
        try await checkSheet(analysis, name: "results")
        documents.followUp()
        XCTAssertEqual(analysis.stage, .excerpts)
        XCTAssertFalse(documents.approved)
        try await checkSheet(analysis, name: "followup")
        documents.showResults()
        XCTAssertEqual(documents.current?.id, report.id)
        let after = await service.requests
        XCTAssertEqual(after, 1)
    }

    private func waitFor(_ predicate: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<350 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out", line: line)
    }

    private func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        if let match = view as? T { return [match] }
        return view.subviews.flatMap { descendants(type, in: $0) }
    }

    private func checkSheet(_ analysis: CopilotAnalysis, name: String,
                            edit: ((CopilotExcerptTextView) -> Void)? = nil) async throws {
        let host = NSHostingView(rootView: CopilotInventoryView(analysis: analysis))
        let size = NSSize(width: 900, height: 540)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        window.setContentSize(size)
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(host.bounds.width, size.width, accuracy: 1, name)
        XCTAssertEqual(host.bounds.height, size.height, accuracy: 1, name)
        let scrolls = descendants(NSScrollView.self, in: host).filter { $0.frame.height > 70 }
        XCTAssertFalse(scrolls.isEmpty, name)
        for scroll in scrolls {
            let frame = host.convert(scroll.bounds, from: scroll)
            XCTAssertTrue(host.bounds.insetBy(dx: -1, dy: -1).contains(frame), "\(name) \(frame)")
        }
        if ["scope", "files", "ocr"].contains(name), let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let capture = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            capture.name = "Documents-\(name).png"
            capture.lifetime = .keepAlways
            add(capture)
        }
        if let edit {
            let editor = try XCTUnwrap(descendants(CopilotExcerptTextView.self, in: host).first)
            let scroll = try XCTUnwrap(editor.enclosingScrollView)
            XCTAssertGreaterThan(scroll.bounds.height, 60)
            XCTAssertGreaterThan(scroll.bounds.width, 360)
            edit(editor)
        }
    }
}
