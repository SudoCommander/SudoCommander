import XCTest
@testable import SudoCommander

extension CopilotSessionTests {
    func test_FileCopy_BlueCursorCopiesOneFileLocallyWithoutMarking() async throws {
        let file = try XCTUnwrap(app.left.items.first { $0.kind == .regularFile })
        app.left.setCursor(file.id)
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        session.directMode = true
        session.draft = "Bitte kopiere die Datei"
        try await waitFor { session.preview != nil || session.readyToAsk || !session.hint.isEmpty }
        XCTAssertFalse(session.readyToAsk)
        let preview = try XCTUnwrap(session.preview)
        XCTAssertEqual(preview.action, .copy)
        XCTAssertTrue(preview.detail.contains(file.name))
        let destination = app.right.currentURL.appendingPathComponent(file.name)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        try await captureSidebar(session, name: "Copilot-Cursor-Copy")
        session.submit(try XCTUnwrap(session.primarySubmission))
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        XCTAssertEqual(try Data(contentsOf: destination), try Data(contentsOf: file.url))
        XCTAssertTrue(app.left.selection.isEmpty)
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_FileCopy_QuickCopyUsesBlueFileAndMoveRequiresPreview() async throws {
        let file = try XCTUnwrap(app.left.items.first { $0.kind == .regularFile })
        app.left.setCursor(file.id)
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        session.directMode = true
        let button = CopilotCopyButton(direct: true, source: .left, context: CopilotActions.context(app))
        XCTAssertTrue(button.enabled)
        XCTAssertTrue(button.help.contains(file.name))
        try await captureSidebar(session, name: "Copilot-Cursor-Button")
        session.choose(.move)
        try await waitFor { !session.busy }
        XCTAssertEqual(session.preview?.action, .move)
        XCTAssertFalse(app.isFileOperationActive)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.url.path))
        session.cancel()
        session.choose(.copy)
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        let target = app.right.currentURL.appendingPathComponent(file.name)
        XCTAssertEqual(try Data(contentsOf: target), try Data(contentsOf: file.url))
        XCTAssertTrue(app.left.selection.isEmpty)
    }

    func test_FileCopy_OnlyWholeSingleFileCommandsUseTheCursor() async throws {
        let file = try XCTUnwrap(app.left.items.first { $0.kind == .regularFile })
        app.left.setCursor(file.id)
        for text in ["Bitte kopiere die Datei", "Kopiere diese Datei nach rechts!", "Kannst du bitte die Datei kopieren?",
                     "Kopiere die aktive Datei", "Kopieren", "Copy", "Please copy the file", "Copy this file to the right",
                     "Could you copy the highlighted file?", "Copy the current file to the other side."] {
            guard case .ready(let preview) = await CopilotActions.parse(text, in: app) else { return XCTFail(text) }
            XCTAssertEqual(preview.action, .copy, text)
            XCTAssertFalse(preview.direct)
            XCTAssertTrue(preview.detail.contains(file.name), text)
        }
        for text in ["Kopiere die Datei nach links", "Kopiere die Datei nicht", "Copy this file and delete it",
                     "Copy selected files", "Kopiere alle markierten Dateien", "Copy selection", "Copy the folder"] {
            if case .ready = await CopilotActions.parse(text, in: app, direct: true) { XCTFail(text) }
        }
        let suggested = try XCTUnwrap(CopilotSuggestion("Copy"))
        guard case .blocked = await CopilotActions.resolve(suggested.request, in: app, direct: true, fromModel: true) else {
            return XCTFail("A model cannot select the cursor row")
        }
        app.left.setSelection([file.id])
        guard case .ready = await CopilotActions.resolve(suggested.request, in: app, direct: true, fromModel: true) else {
            return XCTFail("A copy of explicit marks can still be proposed")
        }
    }

    func test_FileCopy_MarksTakePrecedenceAndSingularDoesNotCopyMultipleItems() async throws {
        app.left.autoReloadSuspended = true
        let otherURL = root.appendingPathComponent("second.txt")
        try Data("second".utf8).write(to: otherURL)
        await app.left.load()
        let file = try XCTUnwrap(app.left.items.first { $0.kind == .regularFile && $0.name != "second.txt" })
        let other = try XCTUnwrap(app.left.items.first { $0.name == "second.txt" })
        app.left.setCursor(file.id)
        app.left.setSelection([other.id])
        guard case .ready(let marked) = await CopilotActions.parse("Copy the file", in: app) else {
            return XCTFail("Expected one marked file")
        }
        XCTAssertTrue(marked.detail.contains(other.name))
        XCTAssertFalse(marked.detail.contains(file.name))
        let marks: Set<FileItem.ID> = [file.id, other.id]
        app.left.setSelection(marks)
        guard case .blocked = await CopilotActions.parse("Kopiere die Datei", in: app, direct: true) else {
            return XCTFail("Singular must not start a batch")
        }
        guard case .ready(let multiple) = await CopilotActions.parse("Copy", in: app, direct: true) else {
            return XCTFail("Generic copy uses all marks")
        }
        _ = try await CopilotActions.execute(multiple, in: app)
        try await waitFor { !self.app.isFileOperationActive }
        let names = try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path)
        XCTAssertEqual(Set(names), [file.name, other.name])
        XCTAssertEqual(app.left.selection, marks)
    }

    func test_FileCopy_CursorChangesExpireBothButtonAndPreview() async throws {
        let folder = try await makeChatFolder()
        let file = try XCTUnwrap(app.left.items.first { $0.kind == .regularFile })
        let parent = try XCTUnwrap(app.left.items.first(where: \.isParentEntry))
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        session.directMode = true
        app.left.setCursor(file.id)
        let initialButton = CopilotCopyButton(direct: true, source: .left, context: CopilotActions.context(app))
        session.draft = "Copy the file"
        try await waitFor { session.preview != nil }
        let submission = try XCTUnwrap(session.primarySubmission)
        for id in [folder.id, parent.id, nil, "missing"] {
            app.left.cursorID = id
            session.submit(submission)
            let button = CopilotCopyButton(direct: true, source: .left, context: CopilotActions.context(app))
            XCTAssertFalse(button.enabled)
            XCTAssertFalse(initialButton.matches(button, for: .copy))
            guard case .blocked = await CopilotActions.parse("Copy the file", in: app, direct: true) else {
                return XCTFail("No ordinary file is highlighted")
            }
        }
        XCTAssertFalse(session.busy)
        XCTAssertFalse(app.isFileOperationActive)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path).isEmpty)
    }

    func test_FileCopy_CursorPreviewStillRequiresConfirmationAndRejectsReplacedFiles() async throws {
        app.left.autoReloadSuspended = true
        let file = try XCTUnwrap(app.left.items.first { $0.kind == .regularFile })
        app.left.setCursor(file.id)
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        session.directMode = false
        let button = CopilotCopyButton(direct: false, source: .left, context: CopilotActions.context(app))
        XCTAssertTrue(button.enabled)
        XCTAssertTrue(button.help.contains(file.name))
        session.choose(.copy)
        try await waitFor { session.preview != nil }
        var confirmations = 0
        app.confirmationOverride = { _ in confirmations += 1; return false }
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertEqual(confirmations, 1)
        session.directMode = true
        session.draft = "Kopiere die Datei"
        try await waitFor { session.preview != nil }
        try Data("different".utf8).write(to: file.url, options: .atomic)
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertFalse(app.isFileOperationActive)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path).isEmpty)
        session.draft = "Copy"
        try await waitFor { !session.hint.isEmpty }
        XCTAssertEqual(session.hint, CopilotFailure.stale.localizedDescription)
        XCTAssertNil(session.primaryCopyOffer)
    }

    func test_FolderUX_DestinationMarkedBeforeRequestCanBeCorrected() async throws {
        let folder = try await makeChatFolder()
        let destination = try XCTUnwrap(app.left.items.first { $0.name == "private-target" })
        app.left.selection = [destination.id]
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        session.draft = "Kopiere den Ordner"
        try await waitFor { !session.hint.isEmpty }
        XCTAssertNil(session.preview)
        XCTAssertEqual(session.primaryTitle, String(localized: "Choose Folder…"))
        XCTAssertTrue(session.composerHint.contains("Ziel") || session.composerHint.contains("destination"))
        XCTAssertFalse(session.initialCopyOffer?.folders.contains(destination) ?? true)
        app.left.selection = [folder.id]
        try await waitFor { session.preview != nil || session.hint == CopilotDraft.panelChangeHint }
        XCTAssertEqual(session.preview?.action, .copy)
        XCTAssertFalse(app.isFileOperationActive)
    }

    func test_FolderUX_ChangingAMarkAfterASelfCopyBlockRecoversThePreview() async throws {
        let folder = try await makeChatFolder()
        let destination = try XCTUnwrap(app.left.items.first { $0.name == "private-target" })
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        session.draft = "Copy the folder"
        try await waitFor { session.initialCopyOffer != nil }
        app.left.selection = [destination.id]
        try await waitFor { session.initialCopyOffer?.markedDestination == true }
        XCTAssertFalse(try XCTUnwrap(session.initialCopyOffer).folders.contains(destination))
        XCTAssertNil(session.preview)
        app.left.selection = [folder.id]
        try await waitFor { session.preview != nil || session.hint == CopilotDraft.panelChangeHint }
        XCTAssertEqual(session.preview?.action, .copy)
        XCTAssertFalse(app.isFileOperationActive)
    }

    func test_FolderUX_AnUnsuccessfulSelectionDoesNotLoseTheCopy() async throws {
        let folder = try await makeChatFolder()
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        session.draft = "Copy the folder"
        try await waitFor { session.initialCopyOffer != nil }
        session.draft = "Mark absent.pdf"
        try await waitFor { !session.hint.isEmpty }
        XCTAssertNil(session.initialCopyOffer)
        XCTAssertNil(session.preview)
        app.left.selection = [folder.id]
        session.draft = "ist markiert"
        try await waitFor { session.preview != nil || session.readyToAsk || !session.hint.isEmpty }
        XCTAssertEqual(session.preview?.action, .copy)
    }

    func test_FolderUX_SourceAndOppositeSideNeverBecomeAFolderName() {
        XCTAssertEqual(CopilotParser.parse("Kopiere den Ordner von links auf die andere Seite"), .copyActiveFolder(nil, to: .right))
        XCTAssertEqual(CopilotParser.parse("Copy the folder from right to the other side"), .copyActiveFolder(nil, to: .left))
        XCTAssertEqual(CopilotParser.parse("Kopiere den Ordner Test 4 von links ins andere Panel"), .copyFromPanel("Test 4", .left))
        XCTAssertEqual(CopilotParser.parse("Copy the folder Test 4 from the right to the other panel"), .copyFromPanel("Test 4", .right))
        XCTAssertEqual(CopilotParser.parse("Kopiere den Ordner „von links“ ins andere Panel"), .copyActiveFolder("von links"))
    }

    func test_FolderUX_ChooseOneFolderKeepsMarksAndCommitsOnlyThatRow() async throws {
        let folder = try await makeChatFolder()
        let other = try XCTUnwrap(app.left.items.first { $0.name == "Test 40" })
        let server = CopilotStubServer()
        let session = try await session(server, provider: .offline)
        defer { session.toggle(app) }
        session.directMode = true
        let marks: Set<FileItem.ID> = [folder.id, other.id]
        app.left.selection = marks
        session.draft = "Copy the folder from left to right"
        try await waitFor { session.initialCopyOffer != nil }
        try await pressCommandReturn(session)
        let offer = try XCTUnwrap(session.folderPicker)
        app.showHelp = true
        session.reviewCopy(offer, folder: other)
        XCTAssertFalse(session.busy)
        app.showHelp = false
        session.reviewCopy(offer, folder: other)
        try await waitFor { session.preview != nil }
        XCTAssertTrue(try XCTUnwrap(session.preview).detail.contains(other.name))
        let target = app.right.currentURL
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        session.submit(try XCTUnwrap(session.primarySubmission))
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [other.name])
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("Test 40/contents.txt")), Data("Test 40".utf8))
        XCTAssertEqual(app.left.selection, marks)
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_FolderUX_PickerAndAdviceExpireOnEditsOrSelectionChanges() async throws {
        let folder = try await makeChatFolder()
        let other = try XCTUnwrap(app.left.items.first { $0.name == "Test 40" })
        let server = CopilotStubServer()
        let session = openingAccount(try savedChatGPT(), server)
        defer { session.toggle(app) }
        try await waitFor { !session.busy }
        session.dismissWelcome()
        app.left.selection = [folder.id, other.id]
        session.draft = "Kopiere den Ordner"
        try await waitFor { session.copyAdviceSubmission != nil }
        let advice = try XCTUnwrap(session.copyAdviceSubmission)
        session.submit(try XCTUnwrap(session.primarySubmission))
        let offer = try XCTUnwrap(session.folderPicker)
        app.left.selection = [folder.id]
        session.reviewCopy(offer, folder: other)
        XCTAssertFalse(session.busy)
        try await waitFor { session.preview != nil }
        XCTAssertNil(session.folderPicker)
        session.draft = "What can I do here?"
        session.submit(advice)
        session.reviewCopy(offer, folder: other)
        XCTAssertFalse(session.busy)
        XCTAssertNil(session.preview)
        XCTAssertEqual(session.draft, "What can I do here?")
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_FolderUX_QuickCursorChangesAndAnotherMarkRenewThePreview() async throws {
        let folder = try await makeChatFolder()
        let other = try XCTUnwrap(app.left.items.first { $0.name == "Test 40" })
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        session.directMode = true
        session.draft = "Copy selection"
        try await waitFor { session.initialCopyOffer != nil }
        app.left.setCursor(other.id)
        await Task.yield()
        try await Task.sleep(for: .milliseconds(30))
        app.left.selection = [folder.id]
        try await waitFor { session.preview != nil || session.hint == CopilotDraft.panelChangeHint }
        guard let first = session.preview else { return XCTFail(session.hint) }
        XCTAssertEqual(first.context.selectionCount, 1)
        let once = try XCTUnwrap(session.primarySubmission)
        app.left.selection = [folder.id, other.id]
        try await waitFor { session.preview?.context.selectionCount == 2 || session.hint == CopilotDraft.panelChangeHint }
        XCTAssertEqual(session.preview?.context.selectionCount, 2)
        session.submit(once)
        XCTAssertFalse(app.isFileOperationActive)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path).isEmpty)
        app.activate(.right)
        try await waitFor { session.preview == nil }
        XCTAssertNil(session.primaryCopyOffer)
    }

    func test_FolderUX_AnotherMarkAfterReviewUsesANewConfirmation() async throws {
        let folder = try await makeChatFolder()
        let other = try XCTUnwrap(app.left.items.first { $0.name == "Test 40" })
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        session.directMode = true
        session.draft = "Kopiere die Auswahl"
        try await waitFor { session.initialCopyOffer != nil }
        app.left.selection = [folder.id]
        try await waitFor { session.preview != nil }
        let first = try XCTUnwrap(session.primarySubmission)
        app.left.selection = [folder.id, other.id]
        try await waitFor { session.preview?.context.selectionCount == 2 || session.hint == CopilotDraft.panelChangeHint }
        session.submit(first)
        XCTAssertEqual(session.preview?.context.selectionCount, 2)
        XCTAssertFalse(app.isFileOperationActive)
    }

    func test_FolderUX_OmittedNameChecksDirectionAndPreservesPatternReply() async throws {
        let folder = try await makeChatFolder()
        for text in ["Kopiere den Ordner von links nach rechts", "Copy the folder from left to right"] {
            XCTAssertEqual(CopilotParser.parse(text), .copyActiveFolder(nil, to: .right))
        }
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        session.draft = "Kopiere den Ordner"
        try await waitFor { session.initialCopyOffer != nil }
        session.draft = "Select by pattern"
        try await waitFor { session.offersPattern }
        session.submit()
        session.argument = "Test 4"
        session.cancel()
        app.left.selection = [folder.id]
        session.draft = "ist markiert"
        try await waitFor { session.preview != nil || session.readyToAsk || !session.hint.isEmpty }
        XCTAssertEqual(session.preview?.action, .copy)
    }

    func test_FolderUX_QuickTransfersKeepTheDraftAndTheNextSubmission() async throws {
        let folder = try await makeChatFolder()
        let server = CopilotStubServer()
        let session = openingAccount(try savedChatGPT(), server)
        defer { session.toggle(app) }
        try await waitFor { !session.busy }
        session.dismissWelcome()
        for (command, direct, marked) in [(CopilotAction.move, true, false), (.move, true, true), (.copy, false, true)] {
            session.directMode = direct
            app.left.selection = marked ? [folder.id] : []
            let question = "Welche Möglichkeiten habe ich hier?"
            session.draft = question
            let displayed = try XCTUnwrap(session.primarySubmission)
            XCTAssertNotNil(session.transferHint)
            if !marked { try await captureSidebar(session, name: "Copilot-Draft") }
            session.choose(command)
            try await waitFor { !session.busy }
            XCTAssertEqual(session.draft, question)
            XCTAssertEqual(session.primarySubmission, displayed)
            XCTAssertNil(session.preview)
            XCTAssertFalse(app.isFileOperationActive)
            session.clear()
        }
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_FolderUX_ClarifyWrongOrMultipleMarksAfterChatGPTAsks() async throws {
        let folder = try await makeChatFolder()
        let other = try XCTUnwrap(app.left.items.first { $0.name == "Test 40" })
        let file = try XCTUnwrap(app.left.items.first { $0.kind == .regularFile })
        let server = CopilotStubServer()
        let session = openingAccount(try savedChatGPT(), server)
        defer { session.toggle(app) }
        try await waitFor { !session.busy }
        session.dismissWelcome()
        session.directMode = true
        var hints = Set<String>()
        for ids in [[file.id], [folder.id, other.id]] {
            session.clear()
            app.left.selection = []
            session.draft = "Kopiere den Ordner"
            try await waitFor { session.copyAdviceSubmission != nil }
            await server.propose(#"{"action":"none","argument":"","message":"Could you mark the folder in the left pane?"}"#)
            session.submit(try XCTUnwrap(session.copyAdviceSubmission))
            try await waitFor { !session.busy }
            app.left.selection = Set(ids)
            session.draft = "ist markiert"
            hints.insert(session.hint)
            XCTAssertEqual(session.messages.count, 2)
            let displayed = try XCTUnwrap(session.primarySubmission)
            XCTAssertFalse(session.sendsDraftOnly)
            XCTAssertNil(session.preview)
            XCTAssertEqual(app.left.selection, Set(ids))
            let label = ids.count == 1 ? "Copilot-Wrong-Mark" : "Copilot-Two-Folders"
            try await captureSidebar(session, name: label)
            session.submit(displayed)
            let offer = try XCTUnwrap(session.folderPicker)
            XCTAssertEqual(Set(offer.folders.map(\.id)), [folder.id, other.id])
            session.reviewCopy(offer, folder: file)
            XCTAssertNil(session.preview)
            session.reviewCopy(offer, folder: folder)
            try await waitFor { !session.busy }
            session.submit(displayed)
            XCTAssertEqual(session.preview?.action, .copy)
            XCTAssertTrue(try XCTUnwrap(session.preview).detail.contains("Test 4"))
            XCTAssertEqual(app.left.selection, Set(ids))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path).isEmpty)
        }
        XCTAssertEqual(hints.count, 2)
        let requests = await server.requests
        XCTAssertEqual(requests.count, 2)
    }

    func test_FolderUX_PoliteShortAndDirectedCopiesUseTheSameExactFolder() async throws {
        _ = try await makeChatFolder()
        let server = CopilotStubServer()
        let session = try await session(server, provider: .offline)
        defer { session.toggle(app) }
        for text in ["Kopiere Test 4 nach rechts", "Kannst du bitte den Ordner Test 4 nach rechts kopieren?",
                     "Bitte kopiere den Ordner Test 4 von links nach rechts", "Könntest du Test 4 nach rechts kopieren?",
                     "Could you please copy Test 4 to the right?", "Copy folder “Test 4” from left to right"] {
            session.draft = text
            try await waitFor { session.preview != nil || session.readyToAsk || !session.hint.isEmpty }
            XCTAssertEqual(session.preview?.action, .copy, text)
            XCTAssertEqual(session.preview?.fromLeft, true, text)
            XCTAssertTrue(session.preview?.detail.contains("Test 4") == true, text)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path).isEmpty)
    }

    func test_FolderUX_HighlightNamesTheActionAndSeparatesCursorFromMark() async throws {
        let folder = try await makeChatFolder()
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        session.draft = "Kopiere den Ordner"
        try await waitFor { !session.hint.isEmpty }
        XCTAssertEqual(session.initialCopyOffer?.item?.id, folder.id)
        try await captureSidebar(session, name: "Copilot-First-Mark")
        session.draft = "ist markiert"
        XCTAssertEqual(session.primaryTitle, String(localized: "Mark and Review Copy"))
        XCTAssertTrue(session.hint.contains(folder.name))
        XCTAssertTrue(session.hint.contains("orange") || session.hint.contains("Orange"))
        XCTAssertTrue(app.left.selection.isEmpty)
    }

    func test_FolderUX_InitialShortcutMarksOnlyAndFollowsManualMarking() async throws {
        let folder = try await makeChatFolder()
        let other = try XCTUnwrap(app.left.items.first { $0.name == "Test 40" })
        let server = CopilotStubServer()
        let session = openingAccount(try savedChatGPT(), server)
        defer { session.toggle(app) }
        try await waitFor { !session.busy }
        session.dismissWelcome()
        session.directMode = true
        session.draft = "Kopiere den Ordner"
        try await waitFor { session.initialCopyOffer != nil }
        let old = session.primarySubmission
        app.left.setCursor(other.id)
        session.submit(old)
        XCTAssertTrue(app.left.selection.isEmpty)
        try await waitFor { session.initialCopyOffer?.item == other || session.hint == CopilotDraft.panelChangeHint }
        XCTAssertEqual(session.initialCopyOffer?.item, other)
        app.left.selection = [folder.id]
        try await waitFor { session.preview != nil || session.hint == CopilotDraft.panelChangeHint }
        XCTAssertEqual(session.preview?.action, .copy)
        session.clear()
        app.left.selection = []
        app.left.setCursor(folder.id)
        session.draft = "Copy the folder"
        try await waitFor { session.sendsDraftOnly || session.questionState == .offerAdvice }
        try await captureSidebar(session, name: "Copilot-Initial-Connected")
        guard case .local = session.primarySubmission else { return XCTFail("Expected a local review") }
        try await pressCommandReturn(session)
        try await waitFor { session.preview != nil }
        XCTAssertEqual(app.left.selection, [folder.id])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path).isEmpty)
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_FolderUX_ShortFormsDoNotConsumePronounsFilesOrContradictions() async throws {
        _ = try await makeChatFolder()
        for text in ["Kopiere ihn nach rechts", "Copy it to the right", "Kopiere das nach rechts",
                     "Copy these to the left", "Kopiere bericht.pdf nach rechts", "Copy private-name.pdf to the right"] {
            XCTAssertFalse(CopilotParser.parse(text)?.isCopy == true, text)
        }
        for text in ["Kopiere den Ordner Test 4 von links nach links", "Copy Test 4 from right to right",
                     "Kopiere Test 4 und lösche Test 40 nach rechts", "Copy ../Test 4 to right"] {
            guard case .ready = await CopilotActions.parse(text, in: app, direct: true) else { continue }
            XCTFail(text)
        }
        app.activate(.right)
        let result = await CopilotActions.parse("Kopiere den Ordner Test 4 von links nach rechts", in: app, direct: true)
        guard case .ready(let preview) = result else { return XCTFail("Explicit source and destination were lost") }
        XCTAssertTrue(preview.fromLeft)
        XCTAssertEqual(preview.action, .copy)
    }

    func test_FolderUX_SelectionMenuRetainsPendingCopyOnlyOnTheOriginalPanels() async throws {
        _ = try await makeChatFolder()
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        await server.propose(#"{"action":"none","argument":"","message":"Could you mark the items?"}"#)
        session.draft = "Copy selection"
        try await waitFor { session.canAskForAdvice && session.questionState == .offerAdvice }
        session.askForAdvice()
        try await waitFor { !session.busy }
        session.choose(.markMask)
        session.argument = "*.pdf"
        try await waitFor { session.preview != nil }
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertEqual(app.left.selection.count, 1)
        session.draft = "ist markiert"
        try await waitFor { session.preview != nil || session.readyToAsk || !session.hint.isEmpty }
        XCTAssertEqual(session.preview?.action, .copy)
        let requests = await server.requests
        XCTAssertEqual(requests.count, 1)
    }
}
