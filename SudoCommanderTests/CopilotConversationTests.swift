import SwiftUI
import XCTest
@testable import SudoCommander

/// Keep keyboard events inside an off-screen test window without taking focus
/// from an app that is running alongside the test host.
private final class CopilotShortcutWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

extension CopilotSessionTests {
    func pressCommandReturn(_ session: CopilotSession) async throws {
        let model = try XCTUnwrap(app)
        let host = NSHostingView(rootView: CopilotWorkspace { Color.clear }.environmentObject(model).environmentObject(session))
        let window = CopilotShortcutWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 610),
                                           styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil) }
        func editor(in view: NSView) -> CopilotTextView? {
            if let text = view as? CopilotTextView { return text }
            return view.subviews.lazy.compactMap(editor).first
        }
        host.layoutSubtreeIfNeeded()
        try await waitFor { editor(in: host)?.string == session.draft }
        let text = try XCTUnwrap(editor(in: host))
        XCTAssertTrue(window.makeFirstResponder(text))
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                    timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                    characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertTrue(text.performKeyEquivalent(with: event))
    }

    func test_Submit_UnclearCommandOffersNormalChatGPTButton() async throws {
        let server = CopilotStubServer()
        let session = openingAccount(try savedChatGPT(), server)
        defer { session.toggle(app) }
        try await waitFor { !session.busy }
        session.dismissWelcome()
        let question = "suche nach den schönen PDF Dateien von letzter Woche"
        session.draft = question
        try await waitFor { !session.hint.isEmpty }
        XCTAssertTrue(session.canAskForAdvice)
        XCTAssertEqual(session.primaryTitle, String(localized: "Send to \(session.provider.title)"))
        XCTAssertTrue(session.sendsDraftOnly)
        let before = await server.requests
        XCTAssertTrue(before.isEmpty)
        let button = try XCTUnwrap(session.primarySubmission)
        try await captureSidebar(session, name: "Copilot-Submit")
        await server.propose(#"{"action":"suggest","argument":"Find *.pdf","message":"Search all PDF files?"}"#)
        try await pressCommandReturn(session)
        session.submit(button)
        try await waitFor { !session.busy }
        let message = try XCTUnwrap(session.messages.last)
        XCTAssertTrue(app.left.searchQuery.isEmpty)
        XCTAssertTrue(session.canRunSuggestion(message, at: 0))
        try await captureSidebar(session, name: "Copilot-Submit-Reply")
        session.adopt(message.id, at: 0)
        try await waitFor { !session.busy && !self.app.left.isLoading }
        XCTAssertEqual(hits(), ["private-name.pdf"])
        let requests = await server.requests
        XCTAssertEqual(requests.map { $0.url?.lastPathComponent }, ["responses"])
        let body = try XCTUnwrap(requests.first?.httpBody)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(payload["input"] as? [[String: String]], [["role": "user", "content": question]])
        let raw = try XCTUnwrap(String(data: body, encoding: .utf8))
        for marker in ["active side", "mark count", "private-name", "private-target", root.lastPathComponent] {
            XCTAssertFalse(raw.contains(marker))
        }
    }

    func test_Submit_MarkAndCreateZIPMatchesOnlyVisibleHTMLFiles() async throws {
        let input = "Bitte markiere alle html Dateien und erstelle dann daraus eine zip Datei"
        XCTAssertEqual(CopilotParser.parse(input), .packMask("*.html", markMatches: true))
        XCTAssertEqual(CopilotParser.parse("Markiere *.html und erstelle eine ZIP-Datei."), .packMask("*.html", markMatches: true))
        XCTAssertEqual(CopilotParser.parse("Select all HTML files and then create a ZIP file from them"),
                       .packMask("*.HTML", markMatches: true))
        let server = CopilotStubServer()
        let session = try await conversation(server)
        defer { session.toggle(app) }
        session.directMode = true
        session.draft = input
        try await waitFor { session.preview != nil || !session.hint.isEmpty }
        let plan = try XCTUnwrap(session.preview, session.hint)
        XCTAssertEqual(plan.action, .packZip)
        let target = app.right.currentURL
        try await captureSidebar(session, name: "Copilot-Submit-ZIP", checkZIP: true)
        session.submit(try XCTUnwrap(session.primarySubmission))
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        let files = try FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1, session.notice)
        let zip = try XCTUnwrap(files.first)
        let entries = try ArchiveService.listEntries(archive: zip).map(\.path)
        XCTAssertEqual(entries.sorted(), ["index.html", "other.HTML"])
        XCTAssertEqual(app.left.selection.count, 2)
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_Submit_StaleButtonAndEarlyLocalShortcutCannotSendAnything() async throws {
        let server = CopilotStubServer()
        let session = try await conversation(server)
        defer { session.toggle(app) }
        session.draft = "markiere missing.xyz"
        let early = try XCTUnwrap(session.primarySubmission)
        session.submit(early)
        try await waitFor { !session.busy }
        XCTAssertNil(session.primarySubmission, "A second key press must not send a failed local command.")
        try await waitFor { session.sendsDraftOnly }
        session.submit(early)
        let blocked = try XCTUnwrap(session.primarySubmission)
        app.showHelp = true
        session.submit(blocked)
        app.showHelp = false
        session.draft = "What could I do here?"
        let question = try XCTUnwrap(session.primarySubmission)
        session.submit(blocked)
        session.draft = "markiere something-else.txt"
        try await waitFor { session.sendsDraftOnly }
        session.submit(blocked)
        session.submit(question)
        XCTAssertFalse(session.busy)
        XCTAssertTrue(session.messages.isEmpty)
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_Submit_IncompleteSyntaxNeedsNoFileCheckBeforeOfferingSend() async throws {
        let server = CopilotStubServer()
        let session = try await conversation(server)
        defer { session.toggle(app) }
        for text in ["suche nach den schönen PDF Dateien von letzter Woche",
                     "Markiere alle neuen Dateien und erstelle eine ZIP-Datei"] {
            session.draft = text
            XCTAssertTrue(session.sendsDraftOnly, text)
            XCTAssertNotNil(session.primarySubmission, text)
        }
        session.provider = .offline
        try await waitFor { !session.busy }
        session.draft = "suche nach den schönen Dateien von letzter Woche"
        XCTAssertNil(session.primarySubmission)
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_Submit_TextOnlyFailureKeepsDraftAndNeedsFreshApproval() async throws {
        let server = CopilotStubServer()
        let session = try await conversation(server)
        defer { session.toggle(app) }
        let text = "markiere missing.xyz"
        session.draft = text
        try await waitFor { session.sendsDraftOnly }
        let send = try XCTUnwrap(session.primarySubmission)
        await server.propose(#"{"action":"suggest","argument":"Move","message":"Move them?"}"#)
        session.submit(send)
        try await waitFor { !session.busy }
        XCTAssertEqual(session.draft, text)
        XCTAssertNil(session.preview)
        XCTAssertNil(session.suggestedPreview)
        XCTAssertTrue(session.notice.contains("?"), session.notice)
        XCTAssertNil(session.primarySubmission)
        session.submit(send)
        XCTAssertFalse(session.busy)
        await server.propose(#"{"action":"none","argument":"","message":"Which file? Include the extension."}"#)
        try await waitFor { session.sendsDraftOnly }
        session.submit(try XCTUnwrap(session.primarySubmission))
        try await waitFor { !session.busy }
        XCTAssertEqual(session.messages.map(\.text), [text, "Which file? Include the extension."])
        XCTAssertEqual(session.draft, text, "Keep the original request editable after a clarification question.")
        session.draft = "markiere private-name.pdf"
        try await waitFor { session.preview?.action == .markMask }
        XCTAssertFalse(session.sendsDraftOnly)
        session.submit(try XCTUnwrap(session.primarySubmission))
        try await waitFor { !session.busy }
        XCTAssertEqual(app.left.selection.count, 1)
        let requests = await server.requests
        XCTAssertEqual(requests.count, 2)
        let body = try XCTUnwrap(requests.last?.httpBody)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try XCTUnwrap(payload["messages"] as? [[String: String]])
        XCTAssertEqual(messages.map { $0["role"] }, ["system", "user"])
        XCTAssertEqual(messages.last?["content"], text)
    }

    func test_Submit_MissingSearchResultsCannotImmediatelySwitchToSend() async throws {
        let server = CopilotStubServer()
        let session = try await conversation(server)
        defer { session.toggle(app) }
        session.draft = "Zip die Treffer"
        XCTAssertNil(session.pendingAction)
        try await waitFor { !session.hint.isEmpty }
        XCTAssertNil(session.primarySubmission)
        session.submit(session.primarySubmission)
        try await waitFor { session.sendsDraftOnly }
        XCTAssertTrue(session.composerHint.contains(String(localized: "Only your text will be sent.")))
        XCTAssertNotNil(session.primarySubmission)
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_Submit_CancellingAdviceDoesNotImmediatelyRearmTheShortcut() async throws {
        let server = CopilotStubServer(holdResponse: true)
        let session = try await conversation(server)
        defer { session.toggle(app) }
        let text = "Find all photos from last week"
        session.draft = text
        let first = try XCTUnwrap(session.primarySubmission)
        session.submit(first)
        try await waitFor { await server.waiting }
        session.cancelFromInput()
        await server.release()
        XCTAssertNil(session.primarySubmission)
        session.submit(first)
        try await waitFor { session.sendsDraftOnly }
        XCTAssertTrue(session.messages.isEmpty)
        XCTAssertEqual(session.draft, text)
        XCTAssertNotEqual(session.primarySubmission, first)
        let requests = await server.requests
        XCTAssertEqual(requests.count, 1)
    }

    private func conversation(_ server: CopilotStubServer) async throws -> CopilotSession {
        app.left.autoReloadSuspended = true
        app.right.autoReloadSuspended = true
        let chapter = root.appendingPathComponent("Chapter")
        try FileManager.default.createDirectory(at: chapter, withIntermediateDirectories: false)
        for name in ["index.html", "other.HTML", "html-notes.txt", "Chapter/index.html"] {
            try Data(name.utf8).write(to: root.appendingPathComponent(name))
        }
        await app.left.load()
        await app.right.load()
        let session = try await session(server, provider: .local)
        session.model = "local-model"
        return session
    }

    private func startHTMLSearch(_ session: CopilotSession) async throws {
        session.draft = "Suche alle HTML-Dateien"
        try await waitFor { session.preview != nil || !session.hint.isEmpty }
        let search = try XCTUnwrap(session.preview, session.hint)
        XCTAssertEqual(search.action, .search)
        session.submit()
        try await waitFor { !session.busy && !self.app.left.isLoading }
        XCTAssertEqual(self.hits().sorted(), ["index.html", "index.html", "other.HTML"])
    }

    func test_Conversation_SuggestionStartsSearchWithOneClick() async throws {
        let server = CopilotStubServer()
        let session = try await conversation(server)
        defer { session.toggle(app) }
        await server.propose(#"{"action":"suggest","argument":"Find files containing index","message":"Find index?"}"#)
        session.draft = "Any idea where index is?"
        session.submit()
        try await waitFor { !session.busy }
        let message = try XCTUnwrap(session.messages.last)
        session.adopt(message.id, at: 0)
        session.adopt(message.id, at: 0)
        try await waitFor { !session.busy && (!self.app.left.searchQuery.isEmpty || session.preview != nil) }
        try await waitFor { !self.app.left.isLoading }
        XCTAssertEqual(hits().sorted(), ["index.html", "index.html"])
        XCTAssertTrue(session.draft.isEmpty)
        try await waitFor { session.lastSearch?.proposedTarget != nil }
        let search = try XCTUnwrap(session.lastSearch)
        let target = try XCTUnwrap(search.proposedTarget)
        session.archiveSearch(search.messageID, target: target)
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        let files = try ArchiveService.listEntries(archive: target).map(\.path).filter { !$0.hasSuffix("/") }
        XCTAssertEqual(files.sorted(), ["Chapter/index.html", "index.html"])
        let requests = await server.requests
        XCTAssertEqual(requests.count, 1)
    }

    func test_Conversation_GermanFollowUpZipsActualResultsIncludingNestedNames() async throws {
        let server = CopilotStubServer()
        let session = try await conversation(server)
        defer { session.toggle(app) }
        try await startHTMLSearch(session)
        session.draft = "zip diese Dateien"
        try await waitFor { session.preview != nil || !session.hint.isEmpty }
        let plan = try XCTUnwrap(session.preview, session.hint)
        XCTAssertEqual(plan.action, .packZip)
        XCTAssertTrue(plan.detail.contains("3"))
        try await captureSidebar(session, name: "Copilot-HTML-FollowUp")
        let target = app.right.currentURL
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        session.submit()
        session.submit()
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        let files = try FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1, session.notice)
        let zip = try XCTUnwrap(files.first)
        XCTAssertTrue(session.messages.last?.text.contains(zip.lastPathComponent) == true)
        let entries = try ArchiveService.listEntries(archive: zip).map(\.path).filter { !$0.hasSuffix("/") }
        XCTAssertEqual(entries.sorted(), ["Chapter/index.html", "index.html", "other.HTML"])
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_Conversation_SearchSuggestionForZIPOffersAnArchiveInsteadOfFinderAdvice() async throws {
        let server = CopilotStubServer()
        let session = try await conversation(server)
        defer { session.toggle(app) }
        await server.propose(#"{"action":"suggest","argument":"Find files containing html","message":"Use Finder to compress them."}"#)
        session.draft = "Könntest du aus allen HTML-Dateien ein ZIP machen?"
        session.submit()
        try await waitFor { session.lastSearch.map { session.canArchiveSearch($0.messageID) } == true }
        let search = try XCTUnwrap(session.lastSearch)
        let zip = try XCTUnwrap(search.proposedTarget)
        XCTAssertEqual(search.matches?.count, 3)
        XCTAssertFalse(session.messages.contains { $0.text.contains("Finder") })
        XCTAssertFalse(FileManager.default.fileExists(atPath: zip.path))
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
        session.archiveSearch(search.messageID, target: zip)
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        let files = try ArchiveService.listEntries(archive: zip).map(\.path).filter { !$0.hasSuffix("/") }
        XCTAssertEqual(files.sorted(), ["Chapter/index.html", "index.html", "other.HTML"])
    }

    func test_Conversation_CombinedHTMLIncludesNestedMatchesAndRunsWithOneClick() async throws {
        let server = CopilotStubServer()
        let session = try await conversation(server)
        defer { session.toggle(app) }
        session.directMode = false
        app.promptOverride = { _, _, _ in XCTFail("The preview already names the archive"); return nil }
        let previous = try CopilotSearchMemory.archiveTarget(app.left.items, term: "*.html", root: root,
                                                              destination: app.right.currentURL)
        try Data("keep".utf8).write(to: previous)
        await app.right.load()
        session.draft = "Suche alle HTML-Dateien und erstelle eine ZIP-Datei."
        session.submit()
        try await waitFor { !session.busy && !self.app.left.isLoading }
        let search = try XCTUnwrap(session.lastSearch)
        try await waitFor { session.canArchiveSearch(search.messageID) }
        let offer = try XCTUnwrap(session.lastSearch)
        XCTAssertEqual(offer.matches?.map(\.name).sorted(), ["index.html", "index.html", "other.HTML"])
        let target = try XCTUnwrap(offer.proposedTarget)
        XCTAssertTrue(target.lastPathComponent.hasPrefix("HTML"))
        XCTAssertNotEqual(target, previous)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        try await captureSidebar(session, name: "Copilot-Combined-HTML")
        session.archiveSearch(search.messageID, target: target)
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        XCTAssertEqual(try Data(contentsOf: previous), Data("keep".utf8))
        XCTAssertTrue(session.messages.last?.text.contains(target.lastPathComponent) == true)
        let files = try ArchiveService.listEntries(archive: target).map(\.path).filter { !$0.hasSuffix("/") }
        XCTAssertEqual(files.sorted(), ["Chapter/index.html", "index.html", "other.HTML"])
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_Conversation_ResultButtonBoundToSearchAcrossQuestionsWithoutSharingNames() async throws {
        let server = CopilotStubServer()
        let session = try await conversation(server)
        defer { session.toggle(app) }
        try await startHTMLSearch(session)
        try await waitFor { session.lastSearch.map { session.canArchiveSearch($0.messageID) } == true }
        let search = try XCTUnwrap(session.lastSearch)
        let target = try XCTUnwrap(search.proposedTarget)
        XCTAssertTrue(session.canArchiveSearch(search.messageID))
        try await captureSidebar(session, name: "Copilot-HTML-Results")
        await server.propose(#"{"action":"none","argument":"","message":"A compressed archive."}"#)
        session.draft = "What is a ZIP?"
        session.submit()
        try await waitFor { !session.busy }
        let requests = await server.requests
        XCTAssertEqual(requests.count, 1)
        let body = try XCTUnwrap(String(data: try XCTUnwrap(requests.first?.httpBody), encoding: .utf8))
        for forbidden in ["index.html", "private-target", root.path, "Chapter", "Suche alle"] {
            XCTAssertFalse(body.contains(forbidden))
        }
        session.archiveSearch(search.messageID, target: target)
        session.archiveSearch(search.messageID, target: target)
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        let entries = try ArchiveService.listEntries(archive: target).map(\.path)
        XCTAssertTrue(entries.contains("Chapter/index.html"))
        XCTAssertFalse(entries.contains("html-notes.txt"))
        let sent = await server.requests
        XCTAssertEqual(sent.count, 1)
    }

    func test_Conversation_RetiresResultsAcrossSwitchAndClearWithoutFallbackToMarks() async throws {
        let server = CopilotStubServer()
        let session = try await conversation(server)
        defer { session.toggle(app) }
        try await startHTMLSearch(session)
        try await waitFor { session.lastSearch?.proposedTarget != nil }
        let search = try XCTUnwrap(session.lastSearch)
        let target = try XCTUnwrap(search.proposedTarget)
        app.activate(.right)
        app.activate(.left)
        try await waitFor { session.lastSearch?.stale == true }
        app.left.clearSearch()
        let unrelated = try XCTUnwrap(app.left.items.first { $0.name == "html-notes.txt" })
        app.left.setSelection([unrelated.id])
        session.archiveSearch(search.messageID, target: target)
        session.draft = "zip these files"
        try await waitFor { session.preview != nil || !session.hint.isEmpty }
        XCTAssertNil(session.preview)
        XCTAssertFalse(session.canSubmit)
        session.clear()
        XCTAssertNil(session.lastSearch)
        session.archiveSearch(search.messageID, target: target)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path).isEmpty)
    }

    func test_Conversation_DoesNotArchiveReplacedFileOrFollowSwappedAncestor() async throws {
        let server = CopilotStubServer()
        let session = try await conversation(server)
        defer { session.toggle(app) }
        try await startHTMLSearch(session)
        session.draft = "Zip the results"
        try await waitFor { session.preview != nil || !session.hint.isEmpty }
        let preview = try XCTUnwrap(session.preview, session.hint)
        let folder = root.appendingPathComponent("Chapter")
        let moved = root.appendingPathComponent("different")
        try FileManager.default.moveItem(at: folder, to: moved)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: moved)
        do {
            _ = try await CopilotActions.execute(preview, in: app)
            XCTFail("Changed ancestor must invalidate the archive")
        } catch { XCTAssertFalse(app.isFileOperationActive) }
        session.submit()
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path).isEmpty)
        XCTAssertFalse(session.notice.isEmpty)
    }

    func test_Conversation_ModelSortActionIsSingleUseAndNeverRunsOnReceipt() async throws {
        let server = CopilotStubServer()
        let session = try await conversation(server)
        defer { session.toggle(app) }
        await server.propose(#"{"action":"suggest","argument":"Sort by size","message":"Show by size?"}"#)
        session.draft = "What order is useful?"
        session.submit()
        try await waitFor { !session.busy }
        let reply = try XCTUnwrap(session.messages.last)
        XCTAssertNotEqual(app.left.sortKey, .size)
        XCTAssertTrue(session.canAdopt(reply, at: 0))
        session.adopt(reply.id, at: 0)
        try await waitFor { !session.busy }
        XCTAssertEqual(app.left.sortKey, .size)
        XCTAssertFalse(session.canAdopt(reply, at: 0))
        let requests = await server.requests
        XCTAssertEqual(requests.count, 1)
    }

    func test_Conversation_NoInventedZIPWhenSearchWouldDropACondition() throws {
        for question in ["Könntest du aus allen neuen Dateien ein ZIP machen?", "Create a zip of all my files",
                         "Create a zip of all large files", "Kannst du aus allen großen Dateien ein ZIP machen?",
                         "Create a zip of all selected files", "Create a zip of all marked files",
                         "Kannst du aus allen markierten Dateien ein ZIP machen?",
                         "Alle HTML- und CSS-Dateien zippen", "Alle HTML-Dateien aus dem ZIP entpacken",
                         "Bitte alle HTML-Dateien von gestern zippen", "Zip all HTML files except index.html",
                         "Don't zip all HTML files", "Zip all HTML files then remove them", "Unzip all HTML files"] {
            XCTAssertNil(CopilotParser.archiveSearch(question, command: CopilotParser.parse(question)), question)
        }
    }

    func test_Conversation_GermanVerbLastAndReferenceAfterSearchUseOnlyMarkedHits() async throws {
        let server = CopilotStubServer()
        let session = try await conversation(server)
        defer { session.toggle(app) }
        try await startHTMLSearch(session)
        let chosen = try XCTUnwrap(app.left.items.first { $0.name == "other.HTML" })
        app.left.setSelection([chosen.id])
        for question in ["Kannst du diese Dateien zippen?", "Erstelle daraus eine ZIP-Datei", "Zip these files"] {
            session.draft = question
            try await waitFor { session.preview != nil || session.readyToAsk || !session.hint.isEmpty }
            XCTAssertEqual(session.preview?.archiveItems.map(\.name), ["other.HTML"], question)
        }
        session.draft = "zip alle Treffer"
        try await waitFor { session.preview != nil || !session.hint.isEmpty }
        XCTAssertEqual(session.preview?.archiveItems.count, 3)
        let sent = await server.requests
        XCTAssertTrue(sent.isEmpty)
    }

    func test_Conversation_AsksForCountAndZipsSameResultsLocally() async throws {
        let server = CopilotStubServer()
        let session = try await conversation(server)
        defer { session.toggle(app) }
        try await startHTMLSearch(session)
        try await waitFor { session.lastSearch?.proposedTarget != nil }
        let old = try XCTUnwrap(session.lastSearch)
        for question in ["Wie viele sind das?", "Show me the results"] {
            session.draft = question
            XCTAssertFalse(session.readyToAsk)
            session.submit()
            try await waitFor { !session.busy }
            XCTAssertEqual(session.messages.last?.id, session.lastSearch?.messageID)
            XCTAssertTrue(session.messages.last?.text.contains("3") == true)
        }
        XCTAssertFalse(session.canArchiveSearch(old.messageID))
        session.draft = "Zip them"
        try await waitFor { session.preview != nil || !session.hint.isEmpty }
        let zip = try XCTUnwrap(session.preview?.archiveTarget)
        session.submit()
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        XCTAssertTrue(FileManager.default.fileExists(atPath: zip.path))
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_Conversation_DirectCopySuggestionRunsOnceOnlyForOriginalSelection() async throws {
        let server = CopilotStubServer()
        let session = try await conversation(server)
        defer { session.toggle(app) }
        session.directMode = true
        let file = try XCTUnwrap(app.left.items.first { $0.name == "index.html" })
        let other = try XCTUnwrap(app.left.items.first { $0.name == "other.HTML" })
        app.left.setSelection([file.id])
        let target = app.right.currentURL.appendingPathComponent(file.name)
        await server.propose(#"{"action":"suggest","argument":"Copy selection","message":"Copy the selected items?"}"#)
        session.draft = "Any idea how to back these up?"
        session.submit()
        try await waitFor { !session.busy }
        let stale = try XCTUnwrap(session.messages.last)
        XCTAssertEqual(session.suggestedPreview?.action, .copy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        app.left.setSelection([other.id])
        session.adopt(stale.id, at: 0)
        try await waitFor { !session.busy }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path).isEmpty)
        app.left.setSelection([file.id])
        await server.propose(#"{"action":"suggest","argument":"Copy selection","message":"Copy the selected items?"}"#)
        session.draft = "Any suggestions for a backup?"
        session.submit()
        try await waitFor { !session.busy }
        let fresh = try XCTUnwrap(session.messages.last)
        XCTAssertEqual(session.suggestedPreview?.action, .copy)
        session.adopt(fresh.id, at: 0)
        session.adopt(fresh.id, at: 0)
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        XCTAssertEqual(try Data(contentsOf: target), Data(file.name.utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path), [file.name])
    }

    func test_Conversation_SortAndSelectionChangesKeepSearchOfferInSameFolder() async throws {
        let server = CopilotStubServer()
        let session = try await conversation(server)
        defer { session.toggle(app) }
        await server.propose(#"{"action":"suggest","argument":"Find *.html","message":"Find HTML?"}"#)
        session.draft = "Any idea where the HTML files are?"
        session.submit()
        try await waitFor { !session.busy }
        let message = try XCTUnwrap(session.messages.last)
        app.left.setSort(.size)
        let chosen = try XCTUnwrap(app.left.items.first { $0.name == "other.HTML" })
        app.left.setSelection([chosen.id])
        await Task.yield()
        session.adopt(message.id, at: 0)
        try await waitFor { !session.busy && !self.app.left.isLoading }
        let search = try XCTUnwrap(session.lastSearch)
        app.left.setSort(.name)
        app.left.setSort(.name)
        XCTAssertEqual(try search.files(in: app, preferMarks: false).count, 3)
        XCTAssertFalse(session.canRunSuggestion(message, at: 0))
    }

    func test_Conversation_OccupiedNameAfterDisplayNeedsApprovalOfReplacement() async throws {
        let session = try await conversation(CopilotStubServer())
        defer { session.toggle(app) }
        try await startHTMLSearch(session)
        try await waitFor { session.lastSearch?.proposedTarget != nil }
        let search = try XCTUnwrap(session.lastSearch)
        let existing = try XCTUnwrap(search.proposedTarget)
        try Data("keep".utf8).write(to: existing)
        session.archiveSearch(search.messageID, target: existing)
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        let replacement = try XCTUnwrap(session.preview?.archiveTarget, session.hint)
        XCTAssertNotEqual(existing, replacement)
        XCTAssertFalse(FileManager.default.fileExists(atPath: replacement.path))
        session.submit()
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: replacement.path))
    }

    func test_Conversation_ExplicitMarksNeverBroadenToAllResults() async throws {
        let session = try await conversation(CopilotStubServer())
        defer { session.toggle(app) }
        try await startHTMLSearch(session)
        session.draft = "zippe die markierten Dateien"
        try await waitFor { session.preview != nil || !session.hint.isEmpty }
        XCTAssertNil(session.preview)
        let file = try XCTUnwrap(app.left.items.first { $0.name == "other.HTML" })
        app.left.setSelection([file.id])
        for question in ["Zip the selected files", "zippe die markierten Dateien", "Zip marked files"] {
            session.draft = question
            try await waitFor { session.preview != nil || !session.hint.isEmpty }
            XCTAssertEqual(session.preview?.archiveItems.map(\.name), ["other.HTML"], question)
        }
    }

    func test_Conversation_ChangingDirectModeRevokesSuggestion() async throws {
        let server = CopilotStubServer()
        let session = try await conversation(server)
        defer { session.toggle(app) }
        session.directMode = true
        let file = try XCTUnwrap(app.left.items.first { $0.name == "index.html" })
        app.left.setSelection([file.id])
        await server.propose(#"{"action":"suggest","argument":"Copy selection","message":"Copy the selected items?"}"#)
        session.draft = "What could I do with these?"
        session.submit()
        try await waitFor { !session.busy }
        let reply = try XCTUnwrap(session.messages.last)
        XCTAssertTrue(session.canRunSuggestion(reply, at: 0))
        session.directMode = false
        session.directMode = true
        XCTAssertFalse(session.canRunSuggestion(reply, at: 0))
        session.adopt(reply.id, at: 0)
        XCTAssertFalse(app.isFileOperationActive)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path).isEmpty)
    }

    func test_Conversation_PreservesJoinedEmojiButRejectsDisguisedPaths() async throws {
        let session = try await conversation(CopilotStubServer())
        defer { session.toggle(app) }
        let name = "👩‍💻.html"
        let script = root.appendingPathComponent("Chapter").appendingPathComponent(name)
        try Data("special".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        await app.left.load()
        session.draft = "Find all HTML files and zip them"
        session.submit()
        try await waitFor { !session.busy && !self.app.left.isLoading }
        try await waitFor { session.lastSearch?.proposedTarget != nil }
        let search = try XCTUnwrap(session.lastSearch)
        let target = try XCTUnwrap(search.proposedTarget)
        session.archiveSearch(search.messageID, target: target)
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        // bsdtar escapes the zero-width joiner in a text listing. Check the actual names on disk.
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        let extracted = root.appendingPathComponent("unpacked")
        try await ArchiveService.extract(archive: target, to: extracted)
        let restored = extracted.appendingPathComponent("Chapter").appendingPathComponent(name)
        let chapter = try FileManager.default.contentsOfDirectory(atPath: restored.deletingLastPathComponent().path)
        XCTAssertEqual(chapter.sorted(), [name, "index.html"].sorted())
        XCTAssertEqual(try Data(contentsOf: restored), Data("special".utf8))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: restored.path))
        try await waitFor { !self.app.left.isLoading && !self.app.right.isLoading }
        app.left.clearSearch()
        let disguised = root.appendingPathComponent("Report\u{202E}cod.html")
        try Data("bad".utf8).write(to: disguised)
        await app.left.load()
        session.draft = "Find all HTML files"
        try await waitFor { session.preview != nil }
        session.submit()
        try await waitFor { !session.busy && !self.app.left.isLoading }
        session.draft = "Zip all results"
        try await waitFor { session.preview != nil || !session.hint.isEmpty }
        XCTAssertNil(session.preview)
    }

    func test_Conversation_NoMatchCannotReusePreviousHitsAndChangingSidesRetiresSearchOffer() async throws {
        let server = CopilotStubServer()
        let session = try await conversation(server)
        defer { session.toggle(app) }
        await server.propose(#"{"action":"suggest","argument":"Find *.html","message":"Find HTML?"}"#)
        session.draft = "Where are my HTML files?"
        session.submit()
        try await waitFor { !session.busy }
        let reply = try XCTUnwrap(session.messages.last)
        XCTAssertTrue(session.canRunSuggestion(reply, at: 0))
        app.activate(.right)
        session.adopt(reply.id, at: 0)
        XCTAssertFalse(session.busy)
        XCTAssertTrue(app.right.searchQuery.isEmpty)
        app.activate(.left)
        try await startHTMLSearch(session)
        let first = try XCTUnwrap(session.lastSearch)
        session.draft = "Find *.zzz"
        try await waitFor { session.preview != nil }
        session.submit()
        try await waitFor { !session.busy && !self.app.left.isLoading }
        XCTAssertFalse(session.canArchiveSearch(first.messageID))
        XCTAssertEqual(session.lastSearch?.matches, [])
        session.draft = "zip these files"
        try await waitFor { session.preview != nil || !session.hint.isEmpty }
        XCTAssertNil(session.preview)
        let requests = await server.requests
        XCTAssertEqual(requests.count, 1)
    }

    func test_Conversation_FileChangedBeforePublishLeavesNoArchive() async throws {
        let session = try await conversation(CopilotStubServer())
        defer { session.toggle(app) }
        try await startHTMLSearch(session)
        let search = try XCTUnwrap(session.lastSearch)
        let items = try search.files(in: app, preferMarks: false)
        let input = try CopilotDirectory(root)
        let output = try CopilotDirectory(app.right.currentURL)
        let plan = try CopilotSearchArchive(items: items, source: root, sourceID: input.identity)
        let target = output.url.appendingPathComponent("Test.zip")
        let path = root.appendingPathComponent("Chapter/index.html")
        do {
            try await plan.pack(to: target, destinationID: output.identity) {
                let names = try FileManager.default.contentsOfDirectory(atPath: output.url.path)
                if names.contains(where: { $0.hasPrefix(".sudocommander-archive-") }) {
                    try Data("changed".utf8).write(to: path)
                }
            }
            XCTFail("A changed source must prevent publication")
        } catch CopilotFailure.stale { }
        XCTAssertEqual(try Data(contentsOf: path), Data("changed".utf8))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: output.url.path).isEmpty)
    }

    func test_Conversation_IdenticalPanelsExplainMissingTargetBeforeSearching() async throws {
        let session = try await conversation(CopilotStubServer())
        defer { session.toggle(app) }
        let target = app.right.currentURL
        app.right.currentURL = app.left.currentURL
        await app.right.load()
        session.draft = "Suche alle HTML-Dateien und erstelle eine ZIP-Datei"
        try await waitFor { session.preview != nil || !session.hint.isEmpty }
        XCTAssertFalse(session.canSubmit)
        XCTAssertNil(session.preview)
        XCTAssertEqual(session.hint, CopilotFailure.identicalSearchDestination.localizedDescription)
        XCTAssertTrue(app.left.searchQuery.isEmpty)
        app.right.navigate(to: target)
        try await waitFor { self.app.right.currentURL.path == target.path && !self.app.right.isLoading }
        try await waitFor { session.preview?.action == .search }
        XCTAssertTrue(app.left.searchQuery.isEmpty)
    }

    func test_Conversation_ExplicitContainingSearchZipsNestedResultsWithFolderWatching() async throws {
        let session = try await conversation(CopilotStubServer())
        defer { session.toggle(app) }
        app.left.autoReloadSuspended = false
        app.right.autoReloadSuspended = false
        session.draft = "Find files containing index and zip them"
        try await waitFor { session.preview != nil || !session.hint.isEmpty }
        XCTAssertEqual(session.preview?.action, .search)
        guard session.preview?.action == .search else { return }
        session.submit()
        try await waitFor { session.lastSearch?.proposedTarget != nil }
        let search = try XCTUnwrap(session.lastSearch)
        let target = try XCTUnwrap(search.proposedTarget)
        session.archiveSearch(search.messageID, target: target)
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        let files = try ArchiveService.listEntries(archive: target).map(\.path).filter { !$0.hasSuffix("/") }
        XCTAssertEqual(files.sorted(), ["Chapter/index.html", "index.html"])
    }

    func test_Conversation_AmbiguousTypesCannotTurnIntoExtensionsOrZipMarks() throws {
        for text in ["Find all my files and zip them", "Suche alle neuen Dateien und erstelle eine ZIP-Datei",
                     "Markiere alle neuen Dateien und erstelle dann daraus eine ZIP Datei",
                     "Select all large files and then create a ZIP file from them",
                     "Markiere alle html Dateien und erstelle dann daraus eine ZIP Datei und lösche sie",
                     "Find all large files and zip them", "Suche alle großen Dateien und zippe sie"] {
            let command = CopilotParser.parse(text)
            XCTAssertNil(CopilotParser.archiveSearch(text, command: command), text)
            XCTAssertEqual(command, .invalidZIP, text)
        }
        let custom = "Find *.customsuffix and zip them"
        XCTAssertEqual(CopilotParser.archiveSearch(custom, command: CopilotParser.parse(custom)), .action(.search, "*.customsuffix"))
        for text in ["Can you find files containing index and zip them?", "Bitte suche Dateien, die index enthalten und zippe sie"] {
            let query = CopilotParser.archiveSearch(text, command: CopilotParser.parse(text))
            XCTAssertEqual(query, .searchSuggestion(.search, "index", .partialName), text)
        }
    }
}
