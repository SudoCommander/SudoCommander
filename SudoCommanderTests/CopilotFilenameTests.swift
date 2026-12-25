import XCTest
@testable import SudoCommander

extension CopilotSessionTests {
    private func filenameChat(_ server: CopilotStubServer, direct: Bool = true) async throws -> CopilotSession {
        app.left.autoReloadSuspended = true
        app.right.autoReloadSuspended = true
        try Data("HTML selection".utf8).write(to: root.appendingPathComponent("Test.zip"))
        await app.left.load()
        let item = try XCTUnwrap(app.left.items.first { $0.name == "Test.zip" })
        app.left.setCursor(item.id)
        app.left.setSelection([item.id])
        let session = try await session(server, provider: .local)
        session.model = "local-model"
        session.directMode = direct
        return session
    }

    private func suggestFilename(_ reply: String, in session: CopilotSession, server: CopilotStubServer,
                                 question: String = "Welchen Namen schlägst du für Test.zip vor?") async throws {
        let json = try JSONSerialization.data(withJSONObject: ["action": "none", "argument": "", "message": reply])
        await server.propose(try XCTUnwrap(String(data: json, encoding: .utf8)))
        session.draft = question
        try await waitFor { session.canSubmit }
        session.submit()
        try await waitFor { !session.busy }
        XCTAssertEqual(session.messages.last?.text, reply)
    }

    func test_Filename_GermanFollowUpRenamesExactlyOnceWithoutFolderReview() async throws {
        let server = CopilotStubServer()
        let session = try await filenameChat(server)
        defer { session.toggle(app) }
        let source = root.appendingPathComponent("Test.zip")
        let target = root.appendingPathComponent("Selected-HTML-Files.zip")
        try await suggestFilename("Für Test.zip schlage ich **Selected-HTML-Files.zip** vor.", in: session, server: server)
        session.draft = "Dann benenne die markierte Datei um"
        try await waitFor { session.canSubmit || !session.hint.isEmpty }
        XCTAssertFalse(session.offersAnalysis)
        XCTAssertEqual(session.primaryTitle, String(localized: "Rename"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertFalse(session.canAskForAdvice)
        XCTAssertFalse(app.commandsBlockedBySheet)
        XCTAssertEqual(session.renameOffer?.name.detail, "Test.zip → Selected-HTML-Files.zip")
        try await captureSidebar(session, name: "Copilot-Rename-Follow-Up")
        let button = try XCTUnwrap(session.primarySubmission)
        session.submit(button)
        session.submit(button)
        try await waitFor { !session.busy && !self.app.isFileOperationActive }
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: target), Data("HTML selection".utf8))
        let requests = await server.requests
        XCTAssertEqual(requests.count, 1)
    }
}

extension CopilotSessionTests {
    func test_Filename_OneClickUnderAnswerNeedsNoFurtherMessageOrDirectMode() async throws {
        let server = CopilotStubServer()
        let session = try await filenameChat(server, direct: false)
        defer { session.toggle(app) }
        app.left.clearSelection()
        let source = root.appendingPathComponent("Test.zip")
        let proposed = "Selected HTML Files.zip"
        let target = root.appendingPathComponent(proposed)
        let before = try CopilotFileStamp(source)
        try await suggestFilename("I suggest `Selected HTML Files.zip`.", in: session, server: server,
                                  question: "Can you suggest a name for the archive?")
        let offer = try XCTUnwrap(session.renameOffer)
        XCTAssertEqual(offer.name.target, proposed)
        XCTAssertNil(session.primarySubmission)
        session.submit()
        XCTAssertFalse(app.isFileOperationActive)
        XCTAssertEqual(try CopilotFileStamp(source), before)
        try await captureSidebar(session, name: "Copilot-Rename-Offer")
        app.showHelp = true
        session.renameFile(offer.id)
        app.showHelp = false
        XCTAssertFalse(app.isFileOperationActive)
        session.renameFile(offer.id)
        session.renameFile(offer.id)
        try await waitFor { !self.app.isFileOperationActive && !self.app.left.isLoading }
        XCTAssertEqual(try CopilotFileStamp(target).identity, before.identity)
        XCTAssertEqual(session.messages.last?.text, String(localized: "Renamed: \(proposed)"))
        XCTAssertNil(session.renameOffer)
        XCTAssertNil(app.copilotRenameRequest)
        XCTAssertEqual(app.left.cursorItem?.name, proposed)
        let requests = await server.requests
        XCTAssertEqual(requests.count, 1)
        let body = try XCTUnwrap(requests.first?.httpBody)
        XCTAssertFalse(try XCTUnwrap(String(data: body, encoding: .utf8)).contains("Test.zip"))
    }

    func test_Filename_FollowUpGrammarNeverConsumesAPathOrChain() {
        for input in ["Dann benenne die markierte Datei um", "Benenne sie so um.", "Kannst du die Datei umbenennen?",
                      "Bitte die Datei umbenennen", "Then rename the selected file", "Rename it as suggested.",
                      "Please rename this file", "Can you rename the marked file?"] {
            let draft = CopilotDraft(input, mode: nil)
            XCTAssertTrue(draft.usesFilename, input)
            XCTAssertFalse(draft.analysis || draft.isQuestion || draft.documents, input)
        }
        for input in ["Rename it to Secret.txt", "Benenne die Datei nicht um", "Copy and then rename the file",
                      "Benenne die Datei um und kopiere sie", "Rename selected items", "Rename ../A.zip"] {
            XCTAssertFalse(CopilotDraft(input, mode: nil).usesFilename, input)
        }
    }

    func test_Filename_OnlyOneSafeLiteralWithOriginalExtensionCanBeOffered() async throws {
        let session = try await filenameChat(CopilotStubServer())
        defer { session.toggle(app) }
        func proposal(_ response: String) -> String? {
            CopilotFilename(question: "Wie würdest du Test.zip nennen?", answer: response, panel: app.left)?.target
        }
        for text in ["Test.zip → Selected-HTML-Files.zip", "Ich würde „Selected-HTML-Files.zip“ nehmen.",
                     "Ich würde Test.zip in Selected-HTML-Files.zip umbenennen.",
                     "My suggestion: **`Selected-HTML-Files.zip`**", "Selected-HTML-Files.zip."] {
            XCTAssertEqual(proposal(text), "Selected-HTML-Files.zip", text)
        }
        XCTAssertEqual(proposal("„Meine Auswahl.zip“"), "Meine Auswahl.zip")
        for text in ["Test.zip", "A.zip or B.zip", "`A.zip` oder **B.zip**", "A.zip or A.txt", "Try /tmp/A.zip",
                     "B.exe", ".secret.zip", "a.zip.exe", "`../B.zip`", "Z\u{202e}p.zip", "a.zip/b.zip",
                     "a*.zip", "`file:name.zip`", "No single suggestion", String(repeating: "a", count: 252) + ".zip"] {
            XCTAssertNil(proposal(text), text)
        }
        XCTAssertNil(CopilotFilename(question: "Which formats are supported?", answer: "Open Sample.zip", panel: app.left))
        XCTAssertNil(CopilotFilename(question: "Rename Other.zip?", answer: "New.zip", panel: app.left))
    }

    func test_Filename_ChoiceBeforeReplyCanBeCorrectedLocallyAndNeverAppliesToAnotherRow() async throws {
        let server = CopilotStubServer()
        let session = try await filenameChat(server)
        defer { session.toggle(app) }
        let source = try XCTUnwrap(app.left.cursorID)
        let other = try XCTUnwrap(app.left.items.first { $0.name == "private-name.pdf" })
        app.left.setSelection([other.id, source])
        try await suggestFilename("Test.zip → Result.zip", in: session, server: server)
        XCTAssertNil(session.renameOffer)
        XCTAssertEqual(session.hint, CopilotFilename.missingFile)
        app.left.setSelection([source])
        session.draft = "Rename the marked file"
        try await waitFor { session.renameOffer != nil || !session.hint.isEmpty }
        let offer = try XCTUnwrap(session.renameOffer)
        let button = try XCTUnwrap(session.primarySubmission)
        app.left.setSelection([other.id])
        session.submit(button)
        session.renameFile(offer.id)
        try await waitFor { session.renameOffer == nil }
        XCTAssertFalse(app.isFileOperationActive)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Result.zip").path))
        let requests = await server.requests
        XCTAssertEqual(requests.count, 1)
    }

    func test_Filename_MissingOrAmbiguousSuggestionNeverSendsFollowUp() async throws {
        let server = CopilotStubServer()
        let session = try await filenameChat(server)
        defer { session.toggle(app) }
        try await suggestFilename("Try A.zip or B.zip.", in: session, server: server)
        XCTAssertNil(session.renameOffer)
        for input in ["Dann benenne die markierte Datei um", "Then rename it"] {
            session.draft = input
            try await waitFor { !session.hint.isEmpty || session.canSubmit }
            XCTAssertEqual(session.hint, CopilotFilename.missingName)
            XCTAssertFalse(session.offersAnalysis)
            XCTAssertNil(session.primarySubmission)
            session.submit()
            session.askForAdvice()
            session.clear()
        }
        let requests = await server.requests
        XCTAssertEqual(requests.count, 1)
    }

    func test_Filename_ClearOrModelSwitchRetiresTheButtonAndTheName() async throws {
        let server = CopilotStubServer()
        let session = try await filenameChat(server)
        defer { session.toggle(app) }
        for clear in [true, false] {
            try await suggestFilename("How about “HTML.zip”?", in: session, server: server)
            let offer = try XCTUnwrap(session.renameOffer)
            if clear { session.clear() } else { session.model = "different-model" }
            session.renameFile(offer.id)
            session.draft = "Rename it"
            try await waitFor { !session.hint.isEmpty || session.canSubmit }
            XCTAssertEqual(session.hint, CopilotFilename.missingName)
            XCTAssertNil(session.renameOffer)
            XCTAssertFalse(app.isFileOperationActive)
            session.clear()
        }
        let requests = await server.requests
        XCTAssertEqual(requests.count, 2)
    }

    func test_Filename_ExistingTargetOrDanglingLinkBlocksOfferAndClick() async throws {
        let server = CopilotStubServer()
        let session = try await filenameChat(server)
        defer { session.toggle(app) }
        let name = "Taken.zip"
        let target = root.appendingPathComponent(name)
        try Data("keep".utf8).write(to: target)
        try await suggestFilename("I suggest Taken.zip.", in: session, server: server)
        XCTAssertNil(session.renameOffer)
        XCTAssertTrue(session.hint.contains(name))
        XCTAssertEqual(try Data(contentsOf: target), Data("keep".utf8))
        try FileManager.default.removeItem(at: target)
        try await suggestFilename("I suggest Taken.zip.", in: session, server: server)
        let offer = try XCTUnwrap(session.renameOffer)
        var rejected = false
        app.errorPresenterOverride = { _ in rejected = true }
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: root.appendingPathComponent("missing"))
        session.renameFile(offer.id)
        try await waitFor { !self.app.isFileOperationActive && rejected }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Test.zip").path))
        XCTAssertNoThrow(try FileManager.default.destinationOfSymbolicLink(atPath: target.path))
    }

    func test_Filename_ReplacementAfterPreviewNeverInheritsApproval() async throws {
        let server = CopilotStubServer()
        let session = try await filenameChat(server)
        defer { session.toggle(app) }
        try await suggestFilename("I suggest Result.zip.", in: session, server: server)
        let offer = try XCTUnwrap(session.renameOffer)
        let source = root.appendingPathComponent("Test.zip")
        var rejected = false
        app.errorPresenterOverride = { _ in rejected = true }
        try Data("other file".utf8).write(to: source, options: .atomic)
        session.renameFile(offer.id)
        try await waitFor { !self.app.isFileOperationActive && rejected }
        XCTAssertEqual(try Data(contentsOf: source), Data("other file".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Result.zip").path))
    }
}

extension CopilotSessionTests {
    func test_Filename_LateReplyCannotPrepareARenameForADifferentFile() async throws {
        let server = CopilotStubServer(holdResponse: true)
        let session = try await filenameChat(server)
        defer { session.toggle(app) }
        let other = root.appendingPathComponent("Another.zip")
        try Data("Another".utf8).write(to: other)
        await app.left.load()
        let original = try XCTUnwrap(app.left.items.first { $0.name == "Test.zip" })
        let second = try XCTUnwrap(app.left.items.first { $0.name == "Another.zip" })
        app.left.clearSelection()
        app.left.setCursor(original.id)
        await server.propose(#"{"action":"none","argument":"","message":"I suggest Selection.zip."}"#)
        session.draft = "Can you suggest a name for this archive?"
        try await waitFor { session.readyToAsk }
        session.submit()
        try await waitFor { await server.waiting }
        app.left.setCursor(second.id)
        await server.release()
        try await waitFor { !session.busy }
        XCTAssertEqual(session.messages.last?.text, "I suggest Selection.zip.")
        XCTAssertNil(session.renameOffer)
        session.draft = "Then rename it"
        try await waitFor { !session.hint.isEmpty || session.canSubmit }
        XCTAssertNil(session.renameOffer)
        XCTAssertNil(session.primarySubmission)
        XCTAssertFalse(session.offersAnalysis)
        XCTAssertFalse(app.isFileOperationActive)
    }

    func test_Filename_MarkingOriginalAfterReplyRefreshesOnlyThatSuggestion() async throws {
        let server = CopilotStubServer()
        let session = try await filenameChat(server)
        defer { session.toggle(app) }
        let original = try XCTUnwrap(app.left.cursorID)
        let other = try XCTUnwrap(app.left.items.first { $0.name == "private-name.pdf" })
        app.left.setSelection([other.id])
        try await suggestFilename("For Test.zip I suggest Selection.zip.", in: session, server: server)
        XCTAssertNil(session.renameOffer)
        app.left.setSelection([original])
        try await waitFor { session.renameOffer != nil }
        let first = try XCTUnwrap(session.renameOffer)
        XCTAssertTrue(session.hint.isEmpty)
        app.left.setSelection([other.id])
        session.renameFile(first.id)
        try await waitFor { session.renameOffer == nil }
        app.left.setSelection([original])
        try await waitFor { session.renameOffer != nil }
        XCTAssertNotEqual(first.id, session.renameOffer?.id)
        session.renameFile(first.id)
        XCTAssertFalse(app.isFileOperationActive)
        let requests = await server.requests
        XCTAssertEqual(requests.count, 1)
    }
}

extension CopilotSessionTests {
    func test_Filename_ArchiveAndCopyReferencesNeverUseAnUnrelatedFile() async throws {
        let server = CopilotStubServer()
        let session = try await filenameChat(server)
        defer { session.toggle(app) }
        let pdf = try XCTUnwrap(app.left.items.first { $0.name == "private-name.pdf" })
        app.left.setCursor(pdf.id)
        app.left.setSelection([pdf.id])
        for question in ["Wie soll ich das Archiv nennen?", "Suggest a name for the  archive",
                         "Wie soll ich die  Kopie nennen?", "Name for the   copy?"] {
            XCTAssertNil(CopilotFilename(question: question, answer: "Report.pdf", panel: app.left), question)
        }
        try await suggestFilename("Report.pdf", in: session, server: server, question: "Suggest a name for the file")
        XCTAssertEqual(session.renameOffer?.name.source.name, pdf.name)
        for followUp in ["Dann benenne das Archiv um", "Then rename the  archive", "Benenne die  Kopie um"] {
            session.draft = followUp
            try await waitFor { session.canSubmit || !session.hint.isEmpty }
            XCTAssertNil(session.renameOffer, followUp)
            XCTAssertEqual(session.hint, CopilotFilename.missingFile, followUp)
            XCTAssertFalse(session.offersAnalysis)
        }
        let requests = await server.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertFalse(app.isFileOperationActive)
    }

    func test_Filename_ArchiveFollowUpAcceptsTheSelectedArchive() async throws {
        let server = CopilotStubServer()
        let session = try await filenameChat(server)
        defer { session.toggle(app) }
        try await suggestFilename("Web.zip", in: session, server: server, question: "Wie soll ich das Archiv nennen?")
        session.draft = "Dann benenne das Archiv um"
        try await waitFor { session.canSubmit || !session.hint.isEmpty }
        XCTAssertEqual(session.renameOffer?.name.detail, "Test.zip → Web.zip")
    }

    func test_Filename_ArchiveInOtherPanelCanBeActivatedAfterTheAnswer() async throws {
        let server = CopilotStubServer()
        let session = try await filenameChat(server)
        defer { session.toggle(app) }
        app.activate(.right)
        try await suggestFilename("Für Test.zip schlage ich „Selected-HTML-Files.zip“ vor.", in: session, server: server)
        XCTAssertNil(session.renameOffer)
        app.activate(.left)
        session.draft = "Dann benenne die markierte Datei um"
        try await waitFor { session.renameOffer != nil || !session.hint.isEmpty }
        let offer = try XCTUnwrap(session.renameOffer)
        XCTAssertEqual(offer.name.detail, "Test.zip → Selected-HTML-Files.zip")
        app.activate(.right)
        session.renameFile(offer.id)
        try await waitFor { session.renameOffer == nil }
        XCTAssertFalse(app.isFileOperationActive)
        let requests = await server.requests
        XCTAssertEqual(requests.count, 1)
    }

    func test_Filename_RejectsTruncatedAndAdjacentSuggestions() async throws {
        let session = try await filenameChat(CopilotStubServer())
        defer { session.toggle(app) }
        for text in ["Ich empfehle Selected HTML Files.zip.", "A.zip,B.zip", "A.zip;B.zip", "Use ../`B.zip`",
                     "Use `B.zip`/subfolder", "`A.zip` or `B.zip`", "Do not use Bad.zip"] {
            XCTAssertNil(CopilotFilename(question: "Welcher Name für Test.zip?", answer: text, panel: app.left), text)
        }
    }
}
