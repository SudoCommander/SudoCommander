import XCTest
import AppKit
import PDFKit
@testable import SudoCommander

/// Viewers and search: a file opened from a content search opens at the term,
/// ⌘F reaches the open viewer, the PDF viewer has a find bar, and ⇧F3 opens
/// regular files only.
@MainActor
final class ViewerFindTests: XCTestCase {

    private var savedFindString: String?
    private var root: URL!

    override func setUp() async throws {
        // The tests write the system find pasteboard; keep the user's value.
        savedFindString = NSPasteboard(name: .find).string(forType: .string)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ViewerFind-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        let pasteboard = NSPasteboard(name: .find)
        pasteboard.clearContents()
        if let savedFindString { pasteboard.setString(savedFindString, forType: .string) }
        try? FileManager.default.removeItem(at: root)
    }

    func test_FirstRange_CaseInsensitive() {
        XCTAssertEqual(ViewerFind.firstRange(of: "market", in: "The Marketing plan"), NSRange(location: 4, length: 6))
        XCTAssertNil(ViewerFind.firstRange(of: "missing", in: "The Marketing plan"))
        XCTAssertNil(ViewerFind.firstRange(of: "", in: "abc"))
    }

    func test_RevealInTextView_SelectsFirstMatch_AndSetsFindPasteboard() throws {
        let scrollView = NSTextView.scrollableTextView()
        let textView = try XCTUnwrap(scrollView.documentView as? NSTextView)
        textView.usesFindBar = true
        textView.string = String(repeating: "Line without a hit\n", count: 200) + "approved café Marketing plans and more"
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        let range = ViewerFind.reveal("MARKETING", in: textView)
        let expected = (textView.string as NSString).range(of: "Marketing")
        XCTAssertEqual(range, expected)
        XCTAssertEqual(textView.selectedRange(), expected)
        XCTAssertEqual(NSPasteboard(name: .find).string(forType: .string), "MARKETING")
        XCTAssertNil(ViewerFind.reveal("nowhere", in: textView))
    }

    /// A one-page PDF with `text` as its text layer.
    private func makePDFView(_ text: String) throws -> PDFView {
        let url = root.appendingPathComponent("doc-\(UUID().uuidString).pdf")
        var box = CGRect(x: 0, y: 0, width: 400, height: 200)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14)])
            .draw(at: CGPoint(x: 20, y: 100))
        NSGraphicsContext.restoreGraphicsState()
        context.endPDFPage()
        context.closePDF()
        let pdfView = PDFView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        pdfView.document = PDFDocument(url: url)
        return pdfView
    }

    func test_RevealInPDF_HighlightsAllMatches() throws {
        let pdfView = try makePDFView("Contract A and Contract B")
        XCTAssertEqual(ViewerFind.reveal("contract", in: pdfView), 2)
        XCTAssertEqual(pdfView.highlightedSelections?.count, 2)
        XCTAssertEqual(pdfView.currentSelection?.string?.lowercased(), "contract")
    }

    /// The PDF viewer's own find bar (PDFKit has none). Enter searches, then
    /// steps through the matches with wrap-around. Close removes the highlights.
    func test_PDFFindModel_SearchStepAndClose() throws {
        let pdfView = try makePDFView("Contract A, Contract B, contract C")
        let find = PDFFindModel()
        find.pdfView = pdfView
        find.open(prefill: nil)
        XCTAssertTrue(find.isVisible)
        find.text = "contract"
        find.submit()
        XCTAssertEqual(find.matches.count, 3)
        XCTAssertEqual(find.currentIndex, 0)
        XCTAssertEqual(find.statusText, String(localized: "\(1) of \(3)"))
        XCTAssertEqual(pdfView.highlightedSelections?.count, 3)
        find.submit()                                   // same text: next match
        XCTAssertEqual(find.currentIndex, 1)
        find.step(-1)
        find.step(-1)
        XCTAssertEqual(find.currentIndex, 2, "wraps around backwards")
        find.text = "missing"
        find.submit()
        XCTAssertTrue(find.matches.isEmpty)
        XCTAssertEqual(find.statusText, String(localized: "Not found"))
        XCTAssertTrue(pdfView.highlightedSelections?.isEmpty ?? true, "the previous search's highlights go")
        XCTAssertNil(pdfView.currentSelection)
        find.close()
        XCTAssertFalse(find.isVisible)
        XCTAssertNil(pdfView.highlightedSelections)
    }

    func test_PDFFindModel_OpenTakesTheFindTextOnlyIntoAnEmptyField() {
        let find = PDFFindModel()
        find.open(prefill: "invoice")
        XCTAssertEqual(find.text, "invoice")
        find.text = "typed"
        find.open(prefill: "other")
        XCTAssertEqual(find.text, "typed")
    }

    // MARK: - ⌘F routing

    /// With the PDF viewer open, ⌘F opens the viewer's find bar. It must not
    /// focus the panel search behind the sheet, where the next keys would start
    /// a search.
    func test_SearchCommand_RoutesToTheOpenViewer() async throws {
        let app = try await app(with: ["note.md": "Text"])
        let panelFocus = app.left.searchFocusRequest
        let token = app.sourceViewerFindToken
        app.pdfViewerRequest = PDFViewerRequest(url: root.appendingPathComponent("doc.pdf"))
        app.performSearchCommand(sheetIsOpen: true)
        XCTAssertEqual(app.sourceViewerFindToken, token &+ 1, "the viewer's find bar opens")
        XCTAssertEqual(app.left.searchFocusRequest, panelFocus, "the panel search stays closed")
    }

    func test_SearchCommand_OtherSheet_LeavesThePanelSearchAlone() async throws {
        let app = try await app(with: ["note.md": "Text"])
        let panelFocus = app.left.searchFocusRequest
        let token = app.sourceViewerFindToken
        app.performSearchCommand(sheetIsOpen: true)
        XCTAssertEqual(app.left.searchFocusRequest, panelFocus)
        XCTAssertEqual(app.sourceViewerFindToken, token)

        app.performSearchCommand(sheetIsOpen: false)
        XCTAssertNotEqual(app.left.searchFocusRequest, panelFocus, "without a sheet ⌘F focuses the panel search")
    }

    // MARK: - F3 passes the term only during a content search

    private func app(with files: [String: String]) async throws -> AppViewModel {
        for (name, content) in files {
            try content.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let suite = "ViewerFind-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let persistence = PanelTabsPersistence(defaults: defaults)
        let left = PanelViewModel(side: .left, fallbackURL: root, showHidden: false, persistence: persistence)
        let right = PanelViewModel(side: .right, fallbackURL: root, showHidden: false, persistence: persistence)
        left.setSearchIncludesSubfolders(false)
        left.reload()
        for _ in 0..<300 where !left.items.contains(where: { $0.name == "note.md" }) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return AppViewModel(testingLeft: left, right: right)
    }

    func test_QuickLook_PassesContentSearchTerm() async throws {
        let app = try await app(with: ["note.md": "Here is the Marketing plan."])
        let panel = app.left
        panel.searchInContent = true
        panel.searchQuery = "marketing"
        for _ in 0..<300 where !panel.items.contains(where: { $0.name == "note.md" }) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let note = try XCTUnwrap(panel.items.first { $0.name == "note.md" })
        panel.setCursor(note.id)
        try app.quickLook()
        XCTAssertEqual(app.sourceViewerRequest?.findText, "marketing")
    }

    func test_Inspector_PassesContentSearchTerm() async throws {
        let app = try await app(with: ["note.md": "Here is the Marketing plan."])
        let panel = app.left
        panel.searchInContent = true
        panel.searchQuery = "marketing"
        for _ in 0..<300 where !panel.items.contains(where: { $0.name == "note.md" }) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let note = try XCTUnwrap(panel.items.first { $0.name == "note.md" })
        panel.setCursor(note.id)
        app.openInspector()
        XCTAssertEqual(app.inspectorRequest?.findText, "marketing")
    }

    /// The panel's content search is a text search: in the hex view a handed-over
    /// "be" was taken as the byte 0xBE ("Not found" or a wrong hit).
    func test_Inspector_HandedOverTerm_IsSearchedAsText() async throws {
        let app = try await app(with: ["note.md": "Let it be."])
        let panel = app.left
        panel.searchInContent = true
        panel.searchQuery = "be"
        for _ in 0..<300 where !panel.items.contains(where: { $0.name == "note.md" }) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let note = try XCTUnwrap(panel.items.first { $0.name == "note.md" })
        panel.setCursor(note.id)
        app.openInspector()
        let request = try XCTUnwrap(app.inspectorRequest)
        let term = try XCTUnwrap(request.findText)
        // The inspector's own search operation (runSearch uses it), not a rebuild of it.
        let data = try Data(contentsOf: request.url)
        let textHits = await FileInspectorView.searchMatches(in: data, edits: [:], query: term, handedOver: request.findText)
        let hexHits = await FileInspectorView.searchMatches(in: Data([0x41, 0xBE]), edits: [:], query: "be", handedOver: nil)
        XCTAssertEqual(textHits, [.init(offset: 7, length: 2)])
        XCTAssertEqual(hexHits, [.init(offset: 1, length: 1)], "a typed query may still be hex")
    }

    // MARK: - ⇧F3 opens regular files only

    /// Lists `root` (plus "note.md") in a fresh app model and puts the left cursor on `name`.
    private func appWithCursor(on name: String) async throws -> AppViewModel {
        let app = try await app(with: ["note.md": "Text"])
        for _ in 0..<300 where !app.left.items.contains(where: { $0.name == name }) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let item = try XCTUnwrap(app.left.items.first { $0.name == name })
        app.left.setCursor(item.id)
        return app
    }

    /// ⇧F3 on a named pipe froze the app: the inspector reads the file when it
    /// appears, and the read blocks until a writer comes along.
    func test_Inspector_FIFO_IsRefused() async throws {
        XCTAssertEqual(mkfifo(root.appendingPathComponent("pipe").path, 0o600), 0)
        let app = try await appWithCursor(on: "pipe")
        app.openInspector()
        XCTAssertNil(app.inspectorRequest)
        XCTAssertEqual(app.statusMessage, String(localized: "“\("pipe")” is not a regular file."))
    }

    func test_Inspector_DanglingSymlink_IsRefused() async throws {
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("gone.bin").path,
                                                   withDestinationPath: "missing.bin")
        let app = try await appWithCursor(on: "gone.bin")
        app.openInspector()
        XCTAssertNil(app.inspectorRequest)
    }

    /// Links count by their target: a link to a regular file still opens.
    func test_Inspector_SymlinkToRegularFile_Opens() async throws {
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.md"),
                                                   withDestinationURL: root.appendingPathComponent("note.md"))
        let app = try await appWithCursor(on: "link.md")
        app.openInspector()
        XCTAssertEqual(app.inspectorRequest?.url.lastPathComponent, "link.md", "the inspector resolves the link itself")
    }

    // MARK: - F3 after a name search

    func test_QuickLook_NameSearch_PassesNoTerm() async throws {
        let app = try await app(with: ["note.md": "Text"])
        let panel = app.left
        panel.searchQuery = "note"
        let note = try XCTUnwrap(panel.items.first { $0.name == "note.md" })
        panel.setCursor(note.id)
        try app.quickLook()
        XCTAssertNotNil(app.sourceViewerRequest)
        XCTAssertNil(app.sourceViewerRequest?.findText)
    }

    // MARK: - ⌘F token of a new viewer

    /// The ⌘F token lives in the app model across viewers. A new viewer adopts
    /// its current value. Starting at 0 would show the find bar at once in
    /// every viewer opened after a first ⌘F.
    func test_NewViewer_AdoptsCurrentFindToken() {
        let view = CodeTextView(text: "abc", isEditable: false, zoom: .constant(1), findTrigger: 7)
        XCTAssertEqual(view.makeCoordinator().lastFindToken, 7)
    }
}

/// Exercise window key equivalents with a focused find field. Record the native
/// finder actions without reading or changing the system find pasteboard.
@MainActor
final class ViewerFindShortcutTests: XCTestCase {
    private final class Document: ViewerTextView {
        var actions: [Int] = []

        override func performTextFinderAction(_ sender: Any?) {
            if let item = sender as? NSMenuItem { actions.append(item.tag) }
        }
    }

    private func key(_ modifiers: NSEvent.ModifierFlags, in window: NSWindow) throws -> NSEvent {
        let letter = modifiers.contains(.shift) ? "G" : "g"
        return try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: letter,
            charactersIgnoringModifiers: letter, isARepeat: false, keyCode: 5))
    }

    func test_ViewerUsesFindShortcutsButPathEditorDoesNot() {
        XCTAssertTrue(CodeTextView.makeScrollView().documentView is ViewerTextView)
        XCTAssertFalse((PlainFieldEditor.make() as NSTextView) is ViewerTextView)
    }

    func test_FocusedFindField_StepsDocumentInBothDirectionsAndKeepsFocus() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let scroll = Document.scrollableTextView()
        let document = try XCTUnwrap(scroll.documentView as? Document)
        document.isEditable = false
        document.usesFindBar = true
        window.contentView = scroll
        let field = NSSearchField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        scroll.findBarView = field
        scroll.isFindBarVisible = true
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor())
        _ = window.performKeyEquivalent(with: try key([.command, .option], in: window))
        _ = window.performKeyEquivalent(with: try key([], in: window))
        XCTAssertTrue(document.actions.isEmpty)
        XCTAssertTrue(window.performKeyEquivalent(with: try key(.command, in: window)))
        XCTAssertTrue(window.performKeyEquivalent(with: try key([.command, .shift], in: window)))
        XCTAssertEqual(document.actions, [NSTextFinder.Action.nextMatch.rawValue, NSTextFinder.Action.previousMatch.rawValue])
        XCTAssertTrue(window.firstResponder === editor)
        scroll.isFindBarVisible = false
        _ = window.performKeyEquivalent(with: try key([.command, .shift], in: window))
        XCTAssertEqual(document.actions.count, 2)
    }
}
