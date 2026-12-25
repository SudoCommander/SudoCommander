import XCTest
@testable import SudoCommander

extension CopilotSessionTests {
    func test_FolderChat_LoadsSavedLoginOnEveryOpenWithoutSendingDraft() async throws {
        let fixture = try savedChatGPT()
        let server = CopilotStubServer()
        let session = openingAccount(fixture, server)
        defer { session.toggle(app) }
        for count in 1...2 {
            if count > 1 { session.toggle(app) }
            try await waitFor { !session.busy }
            XCTAssertEqual(fixture.readCount, count)
            XCTAssertFalse(session.accountPending)
            XCTAssertTrue(session.canAsk)
            XCTAssertEqual(session.model, "test-model")
            session.dismissWelcome()
            if count == 1 { session.toggle(app) }
        }
        let sent = await server.requests
        XCTAssertTrue(sent.isEmpty)
    }

    func makeChatFolder() async throws -> FileItem {
        app.left.autoReloadSuspended = true
        app.right.autoReloadSuspended = true
        for name in ["Test 4", "Test 40"] {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data(name.utf8).write(to: folder.appendingPathComponent("contents.txt"))
        }
        await app.left.load()
        await app.right.load()
        let item = try XCTUnwrap(app.left.items.first { $0.name == "Test 4" })
        app.left.setCursor(item.id)
        XCTAssertTrue(app.left.selection.isEmpty)
        return item
    }

    func test_FolderChat_CopiesExactVisibleFolderWithoutMarksOrModel() async throws {
        _ = try await makeChatFolder()
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        session.directMode = true
        session.draft = "Bitte kopiere den Ordner Test 4"
        try await waitFor { session.preview != nil || session.readyToAsk || !session.hint.isEmpty }
        let plan = try XCTUnwrap(session.preview, session.hint)
        XCTAssertEqual(plan.action, .copy)
        XCTAssertTrue(plan.fromLeft && plan.direct)
        let target = app.right.currentURL
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        try await captureSidebar(session, name: "Copilot-Folder-Copy")
        session.submit(try XCTUnwrap(session.primarySubmission))
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), ["Test 4"])
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("Test 4/contents.txt")), Data("Test 4".utf8))
        let sent = await server.requests
        XCTAssertTrue(sent.isEmpty)
    }

    func test_FolderChat_MarkedReplyContinuesCopyAfterModelQuestion() async throws {
        let folder = try await makeChatFolder()
        let server = CopilotStubServer()
        await server.propose(#"{"action":"none","argument":"","message":"Could you mark the folder in the left pane?"}"#)
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        session.directMode = true
        session.draft = "Bitte kopiere die Auswahl"
        try await waitFor { session.copyAdviceSubmission != nil }
        session.submit(try XCTUnwrap(session.copyAdviceSubmission))
        try await waitFor { !session.busy }
        app.left.selection = [folder.id]
        session.draft = "ist markiert"
        try await waitFor { session.readyToAsk || session.preview != nil || !session.hint.isEmpty }
        let plan = try XCTUnwrap(session.preview, session.hint)
        XCTAssertEqual(plan.action, .copy)
        XCTAssertTrue(plan.detail.contains("Test 4"))
        let target = app.right.currentURL
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        session.submit(try XCTUnwrap(session.primarySubmission))
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), ["Test 4"])
        let sent = await server.requests
        XCTAssertEqual(sent.count, 1)
    }

    func test_FolderChat_ChatGPTReceivesPriorExchangeAndClearRemovesIt() async throws {
        let server = CopilotStubServer()
        let session = openingAccount(try savedChatGPT(), server)
        defer { session.toggle(app) }
        try await waitFor { !session.busy }
        session.dismissWelcome()
        let first = "What would be a good way to view the project?"
        let answer = "Which part of the project?"
        await server.propose(#"{"action":"none","argument":"","message":"Which part of the project?"}"#)
        for text in [first, "The notes", "An unrelated question"] {
            if text == "An unrelated question" { session.clear() }
            session.draft = text
            session.submit(try XCTUnwrap(session.primarySubmission))
            try await waitFor { !session.busy }
        }
        let sent = await server.requests
        let inputs = try sent.map { request -> [[String: String]] in
            let body = try XCTUnwrap(request.httpBody)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            return try XCTUnwrap(payload["input"] as? [[String: String]])
        }
        XCTAssertEqual(inputs.map { $0.compactMap { $0["content"] } }, [[first], [first, answer, "The notes"], ["An unrelated question"]])
        XCTAssertEqual(inputs.dropFirst().first?.compactMap { $0["role"] }, ["user", "assistant", "user"])
    }

    func test_FolderChat_UnparsedQuestionAndGermanReplyUseSameModelButNeedCopyConfirmation() async throws {
        let folder = try await makeChatFolder()
        let server = CopilotStubServer()
        let session = openingAccount(try savedChatGPT(), server)
        defer { session.toggle(app) }
        try await waitFor { !session.busy }
        session.dismissWelcome()
        session.directMode = true
        await server.propose(#"{"action":"none","argument":"","message":"Could you mark the “Test 4” folder in the left pane?"}"#)
        session.draft = "Could you get Test 4 over to the other side for me?"
        session.submit(try XCTUnwrap(session.primarySubmission))
        try await waitFor { !session.busy }
        XCTAssertNil(session.preview)
        app.left.selection = [folder.id]
        await server.propose(#"{"action":"copy","argument":"","message":""}"#)
        session.draft = "ist markiert"
        try await captureSidebar(session, name: "Copilot-Folder-Reply")
        session.submit(try XCTUnwrap(session.primarySubmission))
        try await waitFor { !session.busy }
        let requests = await server.requests
        XCTAssertEqual(requests.count, 2)
        let data = try XCTUnwrap(requests.last?.httpBody)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let inputs = try XCTUnwrap(payload["input"] as? [[String: String]])
        XCTAssertEqual(inputs.compactMap { $0["content"] }, session.messages.prefix(3).map(\.text))
        XCTAssertEqual(inputs.last?["content"], "ist markiert")
        XCTAssertTrue(session.fromModel)
        XCTAssertEqual(session.preview?.action, .copy)
        XCTAssertTrue(try XCTUnwrap(session.preview).detail.contains("Test 4"))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path).isEmpty)
    }

    func test_FolderChat_LiteralFolderWinsAndMissingFolderNeverFallsBackToAnotherMark() async throws {
        let item = try await makeChatFolder()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Test 4!"), withIntermediateDirectories: false)
        await app.left.load()
        app.left.selection = [item.id]
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        session.directMode = true
        session.draft = "Copy folder Test 4!"
        try await waitFor { session.preview != nil || !session.hint.isEmpty }
        let preview = try XCTUnwrap(session.preview)
        XCTAssertTrue(preview.detail.contains("Test 4!"))
        session.draft = "Copy folder Missing"
        try await waitFor { !session.hint.isEmpty }
        session.draft = "ist markiert"
        try await Task.sleep(for: .milliseconds(210))
        XCTAssertNil(session.preview)
        XCTAssertFalse(session.canSubmit)
    }

    func test_FolderChat_BlueCursorOffersLocalMarkInsteadOfSendingIsolatedReply() async throws {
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
        session.draft = "ist markiert"
        XCTAssertFalse(session.sendsDraftOnly)
        XCTAssertFalse(session.canAskForAdvice)
        XCTAssertTrue(session.hint.contains("Test 4"))
        let displayed = try XCTUnwrap(session.primarySubmission)
        guard case .local = displayed else { return XCTFail("The reply must stay local") }
        XCTAssertNil(session.preview)
        app.left.setCursor(other.id)
        session.submit(displayed)
        XCTAssertTrue(app.left.selection.isEmpty)
        try await waitFor { session.hint.contains("Test 40") }
        app.left.setCursor(folder.id)
        try await waitFor { !session.hint.contains("Test 40") && session.hint.contains("Test 4") }
        try await captureSidebar(session, name: "Copilot-Folder-Mark")
        let current = try XCTUnwrap(session.primarySubmission)
        session.submit(current)
        try await waitFor { session.preview != nil }
        session.submit(current)
        XCTAssertEqual(app.left.selection, [folder.id])
        XCTAssertEqual(session.preview?.action, .copy)
        XCTAssertTrue(try XCTUnwrap(session.preview).detail.contains("Test 4"))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path).isEmpty)
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_FolderChat_MarkedFolderWithDirectionAndPunctuation() {
        XCTAssertEqual(CopilotParser.parse("Kopiere den Ordner."), .copyActiveFolder(nil))
        XCTAssertEqual(CopilotParser.parse("Copy the folder!"), .copyActiveFolder(nil))
        XCTAssertEqual(CopilotParser.parse("Kopiere den Ordner nach rechts"), .copyActiveFolder(nil, to: .right))
        XCTAssertEqual(CopilotParser.parse("Copy the folder to the left."), .copyActiveFolder(nil, to: .left))
        XCTAssertEqual(CopilotParser.parse("Kopiere den Ordner auf die andere Seite"), .copyActiveFolder(nil))
        XCTAssertEqual(CopilotParser.parse("Kopiere den Ordner Test 4 ins andere Panel."), .copyActiveFolder("Test 4"))
        XCTAssertEqual(CopilotParser.parse("Kopiere den Ordner „Test 4“ auf die andere Seite"), .copyActiveFolder("Test 4"))
        XCTAssertEqual(CopilotParser.parse("Kopiere den Ordner „Test 4 ins andere Panel“"), .copyActiveFolder("Test 4 ins andere Panel"))
        XCTAssertEqual(CopilotParser.parse("Kopiere den Ordner „nach rechts“"), .copyActiveFolder("nach rechts"))
    }

    func test_FolderChat_OfflineMarkNeedsOneRealFolderThenOffersACopy() async throws {
        let folder = try await makeChatFolder()
        let other = try XCTUnwrap(app.left.items.first { $0.name == "Test 40" })
        let file = try XCTUnwrap(app.left.items.first { $0.kind == .regularFile })
        let server = CopilotStubServer()
        let session = try await session(server, provider: .offline)
        defer { session.toggle(app) }
        session.draft = "Kopiere den Ordner"
        try await waitFor { !session.hint.isEmpty }
        session.draft = "ist markiert"
        XCTAssertNil(session.preview)
        XCTAssertEqual(session.primaryTitle, String(localized: "Mark and Review Copy"))
        XCTAssertTrue(session.hint.contains(folder.name))
        for ids in [[file.id], [folder.id, other.id]] {
            app.left.selection = Set(ids)
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertNil(session.preview)
            XCTAssertEqual(session.primaryTitle, String(localized: "Choose Folder…"))
            session.submit(try XCTUnwrap(session.primarySubmission))
            XCTAssertNotNil(session.folderPicker)
            XCTAssertNil(session.preview)
            XCTAssertEqual(app.left.selection, Set(ids))
        }
        app.left.selection = [folder.id]
        try await waitFor { session.preview != nil }
        XCTAssertFalse(try XCTUnwrap(session.preview).direct)
        XCTAssertTrue(try XCTUnwrap(session.preview).detail.contains("Test 4"))
        let displayed = session.primarySubmission
        app.left.selection = [other.id]
        session.submit(displayed)
        try await waitFor { session.preview == nil }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path).isEmpty)
        let requests = await server.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_FolderChat_MarkingDuringReplyPreservesIntentAndRequiresReview() async throws {
        let folder = try await makeChatFolder()
        let other = try XCTUnwrap(app.left.items.first { $0.name == "Test 40" })
        let server = CopilotStubServer(holdResponse: true)
        await server.propose(#"{"action":"none","argument":"","message":"Could you mark the items?"}"#)
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        session.directMode = true
        session.draft = "Copy selection to the right"
        try await waitFor { session.copyAdviceSubmission != nil }
        session.submit(try XCTUnwrap(session.copyAdviceSubmission))
        try await waitFor { await server.waiting }
        app.left.selection = [folder.id, other.id]
        try await Task.sleep(for: .milliseconds(50))
        await server.release()
        try await waitFor { !session.busy }
        session.draft = "Marked!"
        XCTAssertNil(session.primarySubmission)
        try await waitFor { session.preview != nil || session.readyToAsk || !session.hint.isEmpty }
        let preview = try XCTUnwrap(session.preview, session.hint)
        XCTAssertEqual(preview.action, .copy)
        XCTAssertEqual(preview.context.selectionCount, 2)
        XCTAssertTrue(preview.fromLeft)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path).isEmpty)
    }

    func test_FolderChat_ExactNamesIncludingConjunctionsPunctuationAndDirections() async throws {
        _ = try await makeChatFolder()
        let server = CopilotStubServer()
        let session = try await session(server, provider: .offline)
        defer { session.toggle(app) }
        XCTAssertEqual(CopilotParser.parse("Kopiere den Ordner Fotos und Videos nach Backup"),
                       .copyFolder("Fotos und Videos", to: "Backup"))
        XCTAssertEqual(CopilotParser.parse("Please copy the folder “Test 4” to the right"), .copyActiveFolder("Test 4", to: .right))
        XCTAssertEqual(CopilotParser.parse("Kopiere Ordner „Reise nach Rom“"), .copyActiveFolder("Reise nach Rom"))
        for text in ["Bitte kopiere den Ordner Test 4.", "Kopiere den Ordner Test 4!", "Copy folder Test 4 to the right."] {
            session.draft = text
            try await waitFor { session.preview != nil || !session.hint.isEmpty || session.readyToAsk }
            XCTAssertEqual(session.preview?.action, .copy, text)
            XCTAssertTrue(session.preview?.detail.contains("Test 4") == true, text)
        }
        for text in ["Copy folder Test 4 to the left", "Kopiere den Ordner Test 4 und lösche Test 40",
                     "Copy folder ../Test 4", "Copy folder Test", "Copy folder Test 4 to nowhere"] {
            session.draft = text
            try await waitFor { session.preview != nil || !session.hint.isEmpty || session.readyToAsk || session.offersAnalysis }
            XCTAssertNil(session.preview, text)
        }
    }

    func test_FolderChat_PendingCopyCannotFollowNavigationOrClear() async throws {
        let folder = try await makeChatFolder()
        let session = try await session(CopilotStubServer(), provider: .offline)
        defer { session.toggle(app) }
        for change in ["clear", "switch", "reload"] {
            app.left.selection = []
            session.draft = "Copy selection"
            try await waitFor { !session.hint.isEmpty }
            switch change {
            case "clear": session.clear()
            case "switch": app.activate(.right); app.activate(.left)
            default: await app.right.load()
            }
            try await Task.sleep(for: .milliseconds(60))
            app.left.selection = [folder.id]
            session.draft = "ist markiert"
            try await Task.sleep(for: .milliseconds(220))
            XCTAssertNil(session.preview, change)
            XCTAssertFalse(session.canSubmit, change)
        }
    }

    func test_FolderChat_HistoryIsBoundedAndIsolatedFromAdviceAndLocalOperations() async throws {
        let server = CopilotStubServer()
        await server.propose(#"{"action":"none","argument":"","message":"Tell me more."}"#)
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        func send(_ text: String) async throws {
            session.draft = text
            try await waitFor { session.primarySubmission != nil }
            session.submit(try XCTUnwrap(session.primarySubmission))
            try await waitFor { !session.busy }
        }
        for index in 1...5 { try await send("Question \(index)") }
        try await send("Find ../secret")
        try await send("Next topic")
        session.model = "another-model"
        try await send("Model changed")
        try await send("Mark all PDFs")
        try await send("After the local operation")
        let requests = await server.requests
        let sent = try requests.map { request -> [String] in
            let body = try XCTUnwrap(request.httpBody)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let messages = try XCTUnwrap(payload["messages"] as? [[String: String]])
            return messages.dropFirst().compactMap { $0["content"] }
        }
        XCTAssertEqual(sent.prefix(5).map(\.count), [1, 3, 5, 7, 7])
        XCTAssertEqual(sent.dropFirst(4).first?.first, "Question 2")
        XCTAssertEqual(Array(sent.dropFirst(5)), [["Find ../secret"], ["Next topic"], ["Model changed"], ["After the local operation"]])
    }

    func test_Adoption_GermanSearchAfterTermOffersNameSearchWithoutNetwork() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        session.directMode = true
        session.draft = "summary suchen"
        try await waitFor { session.preview != nil || session.readyToAsk || !session.hint.isEmpty }
        XCTAssertEqual(session.preview?.searchMode, .partialName)
        XCTAssertEqual(session.preview?.argument, "summary")
        XCTAssertFalse(session.readyToAsk)
        XCTAssertTrue(app.left.searchQuery.isEmpty)
        let sent = await server.requests
        XCTAssertTrue(sent.isEmpty)
    }

    func test_Adoption_QuestionMarkKeepsStandardSearchAndLiteralTermsDistinct() {
        XCTAssertEqual(CopilotParser.parse("Dateien suchen?"), .action(.search))
        XCTAssertEqual(CopilotParser.parse("Bitte Dateien suchen?"), .action(.search))
        XCTAssertEqual(CopilotParser.parse("summary suchen?"), .searchSuggestion(.search, "summary", .partialName))
        XCTAssertNil(CopilotParser.parse("Wie suchen?"))
    }

    func test_Adoption_ValidSuggestionWithoutExplanationUsesReviewedCommandAsLabel() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        let command = "Find files containing summary"
        await server.propose(#"{"action":"suggest","argument":"\#(command)","message":""}"#)
        session.draft = "Any ideas about summary?"
        session.submit()
        try await waitFor { !session.busy }
        let message = try XCTUnwrap(session.messages.last, session.notice)
        XCTAssertEqual(message.text, command)
        XCTAssertTrue(session.canAdopt(message, at: 0))
        session.editSuggestion(message.id, at: 0)
        try await waitFor { session.preview?.searchMode == .partialName }
        XCTAssertEqual(session.preview?.argument, "summary")
        XCTAssertTrue(app.left.searchQuery.isEmpty)
        let copy = try CopilotClient.parse(#"{"action":"suggest","argument":"copy selection","message":"  "}"#)
        XCTAssertTrue(copy.requiresPanels)
        XCTAssertThrowsError(try CopilotClient.parse(#"{"action":"suggest","argument":"open ../","message":""}"#))
    }

    func test_Adoption_OfferInsteadOfInstructionsToRetypeTheSearch() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        await server.propose(#"{"action":"suggest","argument":"Find files containing summary","message":"Look in file names?"}"#)
        session.draft = "What could I do with summary?"
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertEqual(session.messages.last?.text, "Look in file names?", session.notice)
        let message = try XCTUnwrap(session.messages.last)
        XCTAssertTrue(session.canAdopt(message, at: 0))
        XCTAssertTrue(session.draft.isEmpty)
        XCTAssertFalse(session.canSubmit)
        session.editSuggestion(message.id, at: 0)
        try await waitFor { session.preview?.searchMode == .partialName }
        XCTAssertEqual(session.draft, "Find files containing summary")
        XCTAssertEqual(session.preview?.argument, "summary")
        let sent = await server.requests
        XCTAssertEqual(sent.count, 1)
        let body = try XCTUnwrap(sent.first?.httpBody)
        XCTAssertFalse(try XCTUnwrap(String(data: body, encoding: .utf8)).contains("suggest typing"))
        XCTAssertTrue(app.left.searchQuery.isEmpty)
    }

    func test_Adoption_ReviewThenExplicitSearchFindsFilesWithoutRepeatingTheQuestion() async throws {
        app.left.autoReloadSuspended = true
        app.right.autoReloadSuspended = true
        defer { app.left.autoReloadSuspended = false; app.right.autoReloadSuspended = false }
        try Data().write(to: root.appendingPathComponent("Meeting Summary.md"))
        try Data().write(to: root.appendingPathComponent("private-target/summary_2026.txt"))
        try Data("summary".utf8).write(to: root.appendingPathComponent("Notes.txt"))
        await app.left.load()
        await app.right.load()
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.directMode = true
        session.model = "local-model"
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        let command = german ? "Suche nach Dateien, die summary enthalten" : "Find files containing summary"
        let question = german ? "Wo finde ich summary?" : "Where can I find summary?"
        let answer = german ? "In Dateinamen nach „summary“ suchen?" : "Look for “summary” in file names?"
        await server.propose(#"{"action":"suggest","argument":"\#(command)","message":"\#(answer)"}"#)
        session.draft = question
        session.submit()
        try await waitFor { !session.busy }
        let reply = try XCTUnwrap(session.messages.last)
        XCTAssertTrue(session.canAdopt(reply, at: 0))
        try await captureSidebar(session, name: "Copilot-Adopt")
        session.editSuggestion(reply.id, at: 0)
        session.editSuggestion(reply.id, at: 0)
        try await waitFor { session.preview?.searchMode == .partialName }
        XCTAssertEqual(session.draft, command)
        XCTAssertFalse(session.canAdopt(reply, at: 0))
        XCTAssertTrue(session.canSubmit)
        XCTAssertTrue(app.left.searchQuery.isEmpty && app.right.searchQuery.isEmpty)
        try await captureSidebar(session, name: "Copilot-Adopted", checkPicker: true)
        session.submit()
        try await waitFor { !session.busy && !self.app.left.isLoading }
        XCTAssertEqual(hits(), ["Meeting Summary.md", "summary_2026.txt"])
        XCTAssertNil(app.left.activeContentSearchText)
        let sent = await server.requests
        XCTAssertEqual(sent.count, 1)
    }

    func test_Adoption_QuotedSearchInOlderModelReplyPreservesNameAndOffersModes() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        let answer = "To search for “summary” as part of a filename, type “Find files containing summary” "
            + "in Copilot and choose the filename option."
        await server.propose(#"{"action":"none","argument":"","message":"\#(answer)"}"#)
        session.draft = "summary suchen"
        try await waitFor { session.canAskForAdvice }
        session.askForAdvice()
        try await waitFor { !session.busy }
        let message = try XCTUnwrap(session.messages.last)
        XCTAssertEqual(message.suggestions.map(\.command), ["Find files containing summary"])
        session.editSuggestion(message.id, at: 0)
        try await waitFor { session.preview?.searchMode == .partialName }
        session.selectSearchMode(.content, for: try XCTUnwrap(session.preview))
        try await waitFor { session.preview?.searchMode == .content }
        XCTAssertTrue(app.left.searchQuery.isEmpty)
        XCTAssertFalse(app.left.searchInContent)
        XCTAssertEqual(session.preview?.argument, "summary")
        let sent = await server.requests
        XCTAssertEqual(sent.count, 1)
    }

    func test_Adoption_PreservesNewInputAndIgnoresStaleButtonsOrSheets() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        await server.propose(#"{"action":"suggest","argument":"Find summary in file contents in this folder only","message":"Here?"}"#)
        session.draft = "What about summary?"
        session.submit()
        try await waitFor { !session.busy }
        let message = try XCTUnwrap(session.messages.last)
        session.draft = "my unsent text"
        session.adopt(message.id, at: 0)
        session.editSuggestion(message.id, at: 0)
        XCTAssertEqual(session.draft, "my unsent text")
        session.draft = ""
        app.showHelp = true
        session.adopt(message.id, at: 0)
        session.editSuggestion(message.id, at: 0)
        app.showHelp = false
        session.editSuggestion(message.id, at: -1)
        session.editSuggestion(message.id, at: 1)
        session.editSuggestion(UUID(), at: 0)
        XCTAssertTrue(session.draft.isEmpty)
        app.activate(.right)
        session.adopt(message.id, at: 0)
        session.editSuggestion(message.id, at: 0)
        try await waitFor { session.preview?.searchMode == .content }
        XCTAssertEqual(session.preview?.action, .quickFilter)
        XCTAssertEqual(session.preview?.fromLeft, false)
        XCTAssertTrue(app.right.searchQuery.isEmpty && !app.right.searchInContent)
        session.clear()
        session.adopt(message.id, at: 0)
        session.editSuggestion(message.id, at: 0)
        XCTAssertTrue(session.draft.isEmpty)
        XCTAssertNil(session.preview)
    }

    func test_Adoption_ReviewOfDirectCopyRequiresTwoDistinctClicksAndOriginalPanels() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        session.directMode = true
        let file = try XCTUnwrap(app.left.items.first { $0.kind == .regularFile })
        app.left.setSelection([file.id])
        let target = app.right.currentURL.appendingPathComponent(file.name)
        await server.propose(#"{"action":"suggest","argument":"Copy selection","message":"Copy the selected items?"}"#)
        session.draft = "What can I do with these?"
        session.submit()
        try await waitFor { !session.busy }
        let message = try XCTUnwrap(session.messages.last)
        XCTAssertTrue(session.canAdopt(message, at: 0))
        XCTAssertFalse(session.canSubmit)
        session.editSuggestion(message.id, at: 0)
        session.editSuggestion(message.id, at: 0)
        try await waitFor { session.preview?.action == .copy }
        XCTAssertTrue(session.fromModel)
        XCTAssertTrue(session.canSubmit)
        XCTAssertFalse(app.isFileOperationActive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        app.activate(.right)
        try await waitFor { session.preview == nil }
        app.activate(.left)
        session.editSuggestion(message.id, at: 0)
        session.submit()
        XCTAssertFalse(session.canAdopt(message, at: 0))
        XCTAssertFalse(session.busy)
        XCTAssertFalse(session.canSubmit)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func test_Adoption_AdviceDoesNotGrantFileActionsOrInventory() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        session.directMode = true
        for value in ["Copy selection", "Mark *.pdf", "New folder Test"] {
            await server.propose(#"{"action":"suggest","argument":"\#(value)","message":"Try this"}"#)
            session.draft = "Find summary"
            try await waitFor { session.preview != nil }
            session.askForAdvice()
            try await waitFor { !session.busy }
            XCTAssertTrue(session.messages.isEmpty)
            XCTAssertNil(app.copilotAnalysis)
            XCTAssertFalse(session.notice.isEmpty)
            XCTAssertFalse(app.isFileOperationActive)
            XCTAssertTrue(app.left.selection.isEmpty)
        }
    }

    func test_Adoption_UnrecognizedSuggestionKeepsAdviceButNeverStartsAnAction() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        let reason = "Try a shorter name."
        for command in ["Find files containing terms and conditions", "Find files containing R&D", "Find files containing C#",
                        "Analyze Folder", "Analyze Documents", "Open folder ../", "Copy all PNG files"] {
            session.clear()
            await server.propose(#"{"action":"suggest","argument":"\#(command)","message":"\#(reason)"}"#)
            session.draft = "Where are my terms and conditions?"
            session.submit()
            try await waitFor { !session.busy }
            XCTAssertEqual(session.messages.last?.text, reason, command)
            XCTAssertEqual(session.messages.last?.suggestions, [], command)
            XCTAssertTrue(session.notice.isEmpty, command)
            XCTAssertFalse(session.canSubmit)
            XCTAssertNil(app.copilotAnalysis)
            XCTAssertNil(session.preview)
            XCTAssertFalse(app.isFileOperationActive)
        }
    }

    func test_Adoption_QuotedMultiwordLiteralInAdviceStaysOneEditableSearch() async throws {
        let server = CopilotStubServer()
        let session = try await session(server, provider: .local)
        defer { session.toggle(app) }
        session.model = "local-model"
        let command = "Find files containing “terms and conditions”"
        await server.propose(#"{"action":"suggest","argument":"\#(command)","message":"Try file names?"}"#)
        session.draft = "Find files containing terms and conditions"
        try await waitFor { session.canAskForAdvice }
        session.askForAdvice()
        try await waitFor { !session.busy }
        let message = try XCTUnwrap(session.messages.last)
        session.editSuggestion(message.id, at: 0)
        try await waitFor { session.preview?.searchMode == .partialName }
        XCTAssertEqual(session.draft, command)
        XCTAssertEqual(session.preview?.argument, "terms and conditions")
        XCTAssertTrue(app.left.searchQuery.isEmpty)
        let sent = await server.requests
        let body = try XCTUnwrap(sent.first?.httpBody)
        let instructions = try XCTUnwrap(String(data: body, encoding: .utf8))
        XCTAssertTrue(instructions.contains("terms and conditions”"))
        XCTAssertFalse(instructions.contains("active side"))
    }

    func test_Adoption_QuotedCommandsAreBoundedSearchDraftsOnly() throws {
        let answer = "„Suche nach summary“, \"Find summary\", `Find summary in file contents`, “Find file summary”"
        let offers = CopilotSuggestion.quotedSearches(in: answer, question: "summary suchen")
        XCTAssertEqual(offers.map(\.request), [.searchSuggestion(.search, "summary", .partialName),
                                                .searchSuggestion(.search, "summary", .content), .action(.search, "summary")])
        let unsafe = "“Copy selection” “Sort by size” “Find README.md” “Find summary and move” `Find text:summary`"
        XCTAssertTrue(CopilotSuggestion.quotedSearches(in: unsafe, question: "summary").isEmpty)
        for command in ["Find ../private", "Find text:secret", "Copy all PNG files", "Open folder ../", "Copy selection\nMove",
                        "Analyze Folder", "Analyze Documents", "Delete", "Mark secret.pdf", "Find sum\u{202E}mary", "Find"] {
            XCTAssertNil(CopilotSuggestion(command), command)
        }
        XCTAssertEqual(CopilotSuggestion("Nach Größe sortieren")?.request, .action(.sortSize))
        XCTAssertEqual(CopilotSuggestion("Suche im Inhalt nach summary")?.request, .searchSuggestion(.search, "summary", .content))
        XCTAssertEqual(CopilotParser.parse("Bitte nach „Meeting Summary“ suchen"),
                       .searchSuggestion(.search, "Meeting Summary", .partialName))
        XCTAssertNil(CopilotParser.parse("Wie kann ich Dateien suchen?"))
        for question in ["Wie suchen?", "Wo suchen?", "Was suchen?", "Warum suchen?"] {
            XCTAssertNil(CopilotParser.parse(question), question)
        }
        XCTAssertEqual(CopilotParser.parse("Dateien suchen"), .action(.search))
    }

    func test_Adoption_ChatGPTStreamOffersSuggestedSortWithoutExecutingItOrAskingAgain() async throws {
        let server = CopilotStubServer()
        let session = openingAccount(try savedChatGPT(), server)
        defer { session.toggle(app) }
        try await waitFor { !session.busy }
        session.dismissWelcome()
        await server.propose(#"{"action":"suggest","argument":"Sort by size","message":"Largest files first?"}"#)
        session.draft = "Which order might help?"
        session.submit()
        try await waitFor { !session.busy }
        let message = try XCTUnwrap(session.messages.last)
        XCTAssertTrue(session.canAdopt(message, at: 0))
        XCTAssertNil(session.preview)
        session.editSuggestion(message.id, at: 0)
        try await waitFor { session.preview?.action == .sortSize }
        XCTAssertTrue(session.fromModel)
        XCTAssertTrue(session.canSubmit)
        XCTAssertEqual(session.messages.count, 2)
        let sent = await server.requests
        XCTAssertEqual(sent.map { $0.url?.lastPathComponent }, ["responses"])
        let body = try XCTUnwrap(sent.first?.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let text = try XCTUnwrap(json["text"] as? [String: Any])
        let format = try XCTUnwrap(text["format"] as? [String: Any])
        let schema = try XCTUnwrap(format["schema"] as? [String: Any])
        let properties = try XCTUnwrap(schema["properties"] as? [String: [String: Any]])
        let actions = try XCTUnwrap(properties["action"]?["enum"] as? [String])
        XCTAssertTrue(actions.contains("suggest"))
        XCTAssertFalse(actions.contains("openFolder"))
    }

    func test_Adoption_RejectsCredentialInEitherSuggestionField() async throws {
        let endpoint = try CopilotEndpoint(.api, address: "https://api.openai.com/v1")
        let input = CopilotModelInput(prompt: "Which kind of search?", fromLeft: true, count: 0, german: false)
        for (command, message) in [("Find synthetic", "Try this"), ("Find summary", "synthetic")] {
            let server = CopilotStubServer()
            await server.propose(#"{"action":"suggest","argument":"\#(command)","message":"\#(message)"}"#)
            let client = CopilotClient { try await server.respond($0) }
            do {
                _ = try await client.ask(input, endpoint: endpoint, model: "test", token: "synthetic")
                XCTFail("No echoed credential in suggestion or text")
            } catch { XCTAssertEqual(error as? CopilotServiceError, .invalid) }
        }
    }
}
