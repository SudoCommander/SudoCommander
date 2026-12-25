import XCTest
@testable import SudoCommander

extension CopilotSessionTests {
    private func fileSession(_ server: CopilotStubServer, direct: Bool = true) async throws -> CopilotSession {
        app.left.autoReloadSuspended = true
        app.right.autoReloadSuspended = true
        try Data("HTML selection".utf8).write(to: root.appendingPathComponent("Test.zip"))
        await app.left.load()
        let item = try XCTUnwrap(app.left.items.first { $0.name == "Test.zip" })
        app.left.setCursor(item.id)
        app.left.clearSelection()
        let chat = try await session(server, provider: .local)
        chat.model = "local-model"
        chat.directMode = direct
        return chat
    }

    func test_FileIntent_CopyAsUsesOppositePanelWithoutListOrSecondRename() async throws {
        let server = CopilotStubServer()
        let chat = try await fileSession(server)
        defer { chat.toggle(app) }
        let source = root.appendingPathComponent("Test.zip")
        let destination = app.right.currentURL.appendingPathComponent("HTML.zip")
        let before = try CopilotFileStamp(source)
        chat.draft = "kopiere die Datei Test.zip in den rechten Panel Bereich und benenne sie in HTML.zip um"
        try await waitFor { chat.preview != nil || chat.offersAnalysis || chat.readyToAsk || !chat.hint.isEmpty }
        XCTAssertFalse(chat.offersAnalysis)
        XCTAssertFalse(chat.readyToAsk)
        let preview = try XCTUnwrap(chat.preview)
        XCTAssertEqual(preview.action, .copy)
        XCTAssertTrue(preview.detail.contains("Test.zip") && preview.detail.contains("HTML.zip"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        try await captureSidebar(chat, name: "Copilot-Copy-As")
        let button = try XCTUnwrap(chat.primarySubmission)
        chat.submit(button)
        chat.submit(button)
        try await waitFor { !chat.busy && !self.app.isFileOperationActive }
        XCTAssertEqual(try CopilotFileStamp(source), before)
        XCTAssertEqual(try Data(contentsOf: destination), Data("HTML selection".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: app.right.currentURL.appendingPathComponent("Test.zip").path))
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_FileIntent_TypedNameRenamesCursorWithoutModel() async throws {
        let server = CopilotStubServer()
        let chat = try await fileSession(server, direct: false)
        defer { chat.toggle(app) }
        chat.draft = "Benenne die Datei in HTML.zip um"
        try await waitFor { chat.preview != nil || chat.offersAnalysis || chat.readyToAsk || !chat.hint.isEmpty }
        XCTAssertFalse(chat.offersAnalysis || chat.readyToAsk)
        XCTAssertEqual(chat.primaryTitle, String(localized: "Rename"))
        guard !chat.readyToAsk else { return }
        chat.submit()
        try await waitFor { !chat.busy && !self.app.isFileOperationActive }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Test.zip").path))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("HTML.zip")), Data("HTML selection".utf8))
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }
}

extension CopilotSessionTests {
    private func readyFile(_ text: String, _ chat: CopilotSession) async throws -> CopilotPreview {
        chat.draft = text
        try await waitFor { chat.preview != nil || chat.readyToAsk || chat.offersAnalysis || !chat.hint.isEmpty }
        XCTAssertFalse(chat.offersAnalysis || chat.readyToAsk)
        return try XCTUnwrap(chat.preview, chat.hint + " " + text)
    }

    private func finishFile(_ chat: CopilotSession) async throws {
        chat.submit(try XCTUnwrap(chat.primarySubmission))
        try await waitFor { !chat.busy && !self.app.isFileOperationActive && !self.app.left.isLoading && !self.app.right.isLoading }
    }

    func test_FileIntent_UsesLastCopyOnOppositeSideAndPreservesExtension() async throws {
        let chat = try await fileSession(CopilotStubServer())
        defer { chat.toggle(app) }
        let source = root.appendingPathComponent("Test.zip")
        let copy = app.right.currentURL.appendingPathComponent("Test.zip")
        let original = try CopilotFileStamp(source)
        _ = try await readyFile("Bitte kopiere die Datei", chat)
        try await finishFile(chat)
        let identity = try CopilotFileStamp(copy).identity
        XCTAssertEqual(app.activeSide, .left)
        let next = try await readyFile("Dann benenne die Kopie in xyz um", chat)
        XCTAssertFalse(next.fromLeft)
        XCTAssertTrue(next.detail.contains("xyz.zip"))
        try await finishFile(chat)
        XCTAssertEqual(try CopilotFileStamp(source), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertEqual(try CopilotFileStamp(app.right.currentURL.appendingPathComponent("xyz.zip")).identity, identity)
    }

    func test_FileIntent_NewArchiveCanBeNamedEvenWithSourceFilesMarked() async throws {
        let chat = try await fileSession(CopilotStubServer())
        defer { chat.toggle(app) }
        app.left.setSelection(Set(app.left.items.filter { $0.kind == .regularFile }.map(\.id)))
        _ = try await readyFile("Compress selection as ZIP", chat)
        try await finishFile(chat)
        let next = try await readyFile("Benenne das Archiv in Auswahl.zip um", chat)
        XCTAssertFalse(next.fromLeft)
        try await finishFile(chat)
        let entries = try ArchiveService.listEntries(archive: app.right.currentURL.appendingPathComponent("Auswahl.zip"))
        XCTAssertEqual(Set(entries.map(\.path)), ["Test.zip", "private-name.pdf"])
    }

    func test_FileIntent_MoveIsNeverTheCopyAndNewTargetCannotReplaceOriginal() async throws {
        let chat = try await fileSession(CopilotStubServer())
        defer { chat.toggle(app) }
        let plan = try await readyFile("Move the file to the right as Archive.zip", chat)
        XCTAssertEqual(plan.action, .move)
        try await finishFile(chat)
        let other = app.right.currentURL.appendingPathComponent("Archive.zip")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Test.zip").path))
        XCTAssertEqual(try Data(contentsOf: other), Data("HTML selection".utf8))
        chat.draft = "Rename the copy to Next.zip"
        try await waitFor { !chat.hint.isEmpty }
        XCTAssertNil(chat.preview)
        XCTAssertFalse(chat.canSubmit)
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    func test_FileIntent_StaleCopyIsNotReplacedByNewFileAtSamePath() async throws {
        let chat = try await fileSession(CopilotStubServer())
        defer { chat.toggle(app) }
        _ = try await readyFile("Copy the file as Other.zip", chat)
        try await finishFile(chat)
        app.right.autoReloadSuspended = true
        let destination = app.right.currentURL.appendingPathComponent("Other.zip")
        try Data("changed".utf8).write(to: destination, options: .atomic)
        await app.right.load()
        chat.draft = "Rename the copy to Next.zip"
        try await waitFor { !chat.hint.isEmpty }
        XCTAssertNil(chat.preview)
        XCTAssertEqual(try Data(contentsOf: destination), Data("changed".utf8))
    }

    func test_FileIntent_StalePreviewBusySheetAndConflictStopNamedCopy() async throws {
        let chat = try await fileSession(CopilotStubServer())
        defer { chat.toggle(app) }
        let destination = app.right.currentURL.appendingPathComponent("Other.zip")
        let preview = try await readyFile("Kopiere sie als Other.zip", chat)
        app.showHelp = true
        XCTAssertNil(chat.primarySubmission)
        app.showHelp = false
        try Data("keep".utf8).write(to: destination)
        do {
            _ = try await CopilotActions.execute(preview, in: app)
            XCTFail("Occupied target accepted")
        } catch { }
        XCTAssertFalse(app.isFileOperationActive)
        XCTAssertEqual(try Data(contentsOf: destination), Data("keep".utf8))
        chat.draft = "Copy Test.zip as Other.zip"
        try await waitFor { !chat.hint.isEmpty }
        XCTAssertNil(chat.preview)
        let other = try await readyFile("Rename Test.zip to Name.zip", chat)
        try Data("stale".utf8).write(to: root.appendingPathComponent("Test.zip"), options: .atomic)
        do {
            _ = try await CopilotActions.execute(other, in: app)
            XCTFail("Replaced source accepted")
        } catch { }
        XCTAssertFalse(app.isFileOperationActive)
    }

    func test_FileIntent_ExplicitMarksBeatCursorAndCountMustMatch() async throws {
        let chat = try await fileSession(CopilotStubServer())
        defer { chat.toggle(app) }
        let ids = Set(app.left.items.filter { $0.kind == .regularFile }.map(\.id))
        let pdf = try XCTUnwrap(app.left.items.first { $0.name == "private-name.pdf" })
        app.left.setSelection([pdf.id])
        let preview = try await readyFile("Rename the file to Report", chat)
        XCTAssertTrue(preview.detail.contains("Report.pdf"))
        let old = try XCTUnwrap(chat.primarySubmission)
        app.left.setSelection(ids)
        chat.submit(old)
        XCTAssertFalse(app.isFileOperationActive)
        for text in ["Kopiere die Datei als Auswahl.zip", "Benenne die Datei in Bericht um", "Kopiere diese drei Dateien",
                     "Kopiere die Datei Unknown.zip als New.zip", "Kopiere Test.zip nach links als New.zip"] {
            chat.draft = text
            try await waitFor { !chat.hint.isEmpty || chat.readyToAsk }
            XCTAssertNil(chat.preview, text)
            XCTAssertFalse(chat.canSubmit || chat.offersAnalysis || chat.readyToAsk, text)
        }
        let counted = try await readyFile("Kopiere diese zwei Dateien", chat)
        XCTAssertEqual(counted.action, .copy)
        try await finishFile(chat)
        let files = try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path)
        XCTAssertEqual(Set(files), ["Test.zip", "private-name.pdf"])
    }

    func test_FileIntent_EditorViewerAndPanelSwitchUseCommander() async throws {
        let chat = try await fileSession(CopilotStubServer())
        defer { chat.toggle(app) }
        let file = root.appendingPathComponent("Notes.txt")
        try Data("sample".utf8).write(to: file)
        await app.left.load()
        for (command, editable) in [("Zeige Notes.txt", false), ("Edit Notes.txt", true)] {
            _ = try await readyFile(command, chat)
            try await finishFile(chat)
            XCTAssertEqual(app.sourceViewerRequest?.url.resolvingSymlinksInPath(), file.resolvingSymlinksInPath())
            XCTAssertEqual(app.sourceViewerRequest?.editable, editable)
            app.sourceViewerRequest = nil
        }
        _ = try await readyFile("Wechsle ins rechte Panel", chat)
        try await finishFile(chat)
        XCTAssertEqual(app.activeSide, .right)
    }
}

extension CopilotSessionTests {
    private var fileReply: String {
        """
        {"action":"file","argument":{"kind":"copy","role":"current","source":"","side":"","name":"Bericht.zip","count":""},"message":""}
        """
    }

    func test_FileIntent_ConversationalModelResolvesOnlyAfterClickAndKeepsCursorNamePrivate() async throws {
        let server = CopilotStubServer()
        let chat = try await fileSession(server, direct: false)
        defer { chat.toggle(app) }
        await server.propose(fileReply)
        chat.draft = "Leg mir bitte drüben eine Kopie von der Datei an und nenne sie Bericht.zip."
        try await waitFor { chat.canSubmit }
        XCTAssertTrue(chat.readyToAsk)
        guard chat.readyToAsk else { return }
        chat.submit()
        try await waitFor { !chat.busy }
        let preview = try XCTUnwrap(chat.preview, chat.notice + chat.hint)
        XCTAssertEqual(preview.action, .copy)
        XCTAssertTrue(chat.fromModel && preview.detail.contains("Test.zip") && preview.detail.contains("Bericht.zip"))
        let target = app.right.currentURL.appendingPathComponent("Bericht.zip")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        let requests = await server.requests
        XCTAssertEqual(requests.count, 1)
        let raw = try XCTUnwrap(String(data: XCTUnwrap(requests.first?.httpBody), encoding: .utf8))
        for marker in ["Test.zip", "private-name", "private-target", root.lastPathComponent, "HTML selection"] {
            XCTAssertFalse(raw.contains(marker))
        }
        try await captureSidebar(chat, name: "Copilot-Model-Copy-As")
        try await finishFile(chat)
        XCTAssertEqual(try Data(contentsOf: target), Data("HTML selection".utf8))
    }

    func test_FileIntent_ModelRejectsPathsInventedNamesExtraKeysAndTextOnlyAdvice() async throws {
        let question = "Could you make a copy named Bericht.zip?"
        XCTAssertEqual(try CopilotClient.parse(fileReply, question: question), .file(.init(kind: .copy, name: "Bericht.zip")))
        for substitution in ["../Bericht.zip", "Bericht.zip.exe", "Erfunden.zip", ".hidden", "X.zip/Report.zip"] {
            let reply = fileReply.replacingOccurrences(of: "Bericht.zip", with: substitution)
            XCTAssertThrowsError(try CopilotClient.parse(reply, question: question))
        }
        for question in ["Copy it as /tmp/Bericht.zip", "Copy it as Alt-Bericht.zip", "Copy it as Bericht.zip.exe"] {
            XCTAssertThrowsError(try CopilotClient.parse(fileReply, question: question))
        }
        for invalid in [fileReply.replacingOccurrences(of: "copy", with: "delete"),
                        fileReply.replacingOccurrences(of: "current", with: "named"),
                        fileReply.replacingOccurrences(of: "\"count\"", with: "\"direct\":true,\"count\"")] {
            XCTAssertThrowsError(try CopilotClient.parse(invalid, question: question))
        }
        let server = CopilotStubServer()
        await server.propose(fileReply)
        let client = CopilotClient { try await server.respond($0) }
        let input = CopilotModelInput(prompt: question, fromLeft: nil, count: nil, german: false)
        do {
            _ = try await client.ask(input, endpoint: CopilotEndpoint(.local, address: "http://localhost:1234/v1"), model: "test", token: "")
            XCTFail("Text-only advice cannot propose file actions")
        } catch CopilotServiceError.searchOnly { }
    }

    func test_FileIntent_PanelSwitchDuringModelReplyInvalidatesProposal() async throws {
        let server = CopilotStubServer(holdResponse: true)
        let chat = try await fileSession(server)
        defer { chat.toggle(app) }
        await server.propose(fileReply)
        chat.draft = "Mach mir drüben eine Kopie namens Bericht.zip"
        try await waitFor { chat.readyToAsk }
        chat.submit()
        try await waitFor { await server.waiting }
        app.toggleActivePanel()
        await server.release()
        try await waitFor { !chat.busy }
        XCTAssertNil(chat.preview)
        XCTAssertFalse(app.isFileOperationActive)
    }

    func test_FileIntent_ImmediateShortcutCopiesOnlyTheTypedSourceAndTarget() async throws {
        let chat = try await fileSession(CopilotStubServer())
        defer { chat.toggle(app) }
        let other = try XCTUnwrap(app.left.items.first { $0.name == "private-name.pdf" })
        app.left.setCursor(other.id)
        chat.draft = "Kopiere die Datei Test.zip und benenne sie in HTML.zip um"
        let submission = try XCTUnwrap(chat.primarySubmission)
        chat.submit(submission)
        try await waitFor { !chat.busy && !self.app.isFileOperationActive }
        XCTAssertEqual(try Data(contentsOf: app.right.currentURL.appendingPathComponent("HTML.zip")), Data("HTML selection".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.url.path))
    }
}

extension CopilotSessionTests {
    func test_FileIntent_ConversationalNameForCopyStaysOnTheResultSide() async throws {
        let server = CopilotStubServer()
        let chat = try await fileSession(server)
        defer { chat.toggle(app) }
        _ = try await readyFile("Kopiere die Datei", chat)
        try await finishFile(chat)
        await server.propose(#"{"action":"none","argument":"","message":"Ich empfehle „Webseiten.zip“."}"#)
        chat.draft = "Welchen Namen empfiehlst du für die Kopie?"
        try await waitFor { chat.readyToAsk }
        chat.submit()
        try await waitFor { !chat.busy }
        let offer = try XCTUnwrap(chat.renameOffer, chat.hint)
        XCTAssertFalse(offer.request.preview.fromLeft)
        chat.draft = "Dann benenne die Kopie um"
        try await waitFor { chat.renameOffer != nil || !chat.hint.isEmpty }
        XCTAssertFalse(chat.offersAnalysis)
        XCTAssertEqual(chat.renameOffer?.name.target, "Webseiten.zip")
        try await finishFile(chat)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Test.zip").path))
        let entries = try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path)
        XCTAssertEqual(entries, ["Webseiten.zip"])
        let requests = await server.requests
        XCTAssertEqual(requests.count, 1)
        let raw = try XCTUnwrap(String(data: XCTUnwrap(requests.first?.httpBody), encoding: .utf8))
        XCTAssertFalse(raw.contains("Test.zip"))
    }
}
