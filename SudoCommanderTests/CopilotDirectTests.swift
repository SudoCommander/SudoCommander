import XCTest
@testable import SudoCommander

/// All paths including redirected, replaced and cancelled outputs live in a
/// disposable folder. No app, real user folders or external volumes are required.
final class CopilotDirectTests: XCTestCase {
    private let files = FileManager.default
    private var root: URL!
    private var source: URL { root.appendingPathComponent("Source", isDirectory: true) }
    private var destination: URL { root.appendingPathComponent("Output", isDirectory: true) }
    private var document: URL { source.appendingPathComponent("Document.pdf") }
    private var target: URL { destination.appendingPathComponent("Document.pdf.zip") }

    override func setUpWithError() throws {
        root = files.temporaryDirectory.appendingPathComponent("CopilotDirect-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: source, withIntermediateDirectories: true)
        try files.createDirectory(at: destination, withIntermediateDirectories: false)
        try Data("test bytes".utf8).write(to: document)
    }

    override func tearDownWithError() throws {
        if let root { try files.removeItem(at: root) }
    }

    func test_Pack_ExistingWriteOnlyDropFolder_DoesNotRequireAListing() async throws {
        try files.setAttributes([.posixPermissions: 0o300], ofItemAtPath: destination.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destination.path) }
        try await ArchiveService.pack(items: [document], to: target)
        XCTAssertTrue(files.fileExists(atPath: target.path))
    }

    func test_Pack_DestinationParentReplaced_DoesNotPublishOrDeleteOtherFile() async throws {
        let moved = root.appendingPathComponent("moved", isDirectory: true)
        let other = root.appendingPathComponent("other", isDirectory: true)
        try files.createDirectory(at: other, withIntermediateDirectories: false)
        let marker = Data("foreign".utf8)
        var foreignFile: URL?
        do {
            try await ArchiveService.pack(items: [document], to: target, beforePublish: {
                let name = try XCTUnwrap(self.files.contentsOfDirectory(atPath: self.destination.path).first)
                try self.files.moveItem(at: self.destination, to: moved)
                try self.files.createSymbolicLink(at: self.destination, withDestinationURL: other)
                let foreign = other.appendingPathComponent(name)
                try marker.write(to: foreign)
                foreignFile = foreign
            })
            XCTFail("No publication through a redirected destination")
        } catch is ArchiveError {}
        XCTAssertTrue(try files.contentsOfDirectory(atPath: moved.path).isEmpty)
        XCTAssertFalse(files.fileExists(atPath: target.path))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(foreignFile)), marker)
    }

    func test_Pack_StagingFileTruncatedInPlace_CannotBePublished() async throws {
        do {
            try await ArchiveService.pack(items: [document], to: target) {
                let name = try XCTUnwrap(self.files.contentsOfDirectory(atPath: self.destination.path).first)
                let stream = try FileHandle(forWritingTo: self.destination.appendingPathComponent(name))
                try stream.truncate(atOffset: 3)
                try stream.close()
            }
            XCTFail("Truncated staging file was published")
        } catch is ArchiveError {}
        XCTAssertTrue(try files.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    func test_Pack_StagingNameReused_DoesNotPublishOrCleanUpAnotherWritersFile() async throws {
        let parked = root.appendingPathComponent("parked")
        let marker = Data("replacement".utf8)
        var replacement: URL?
        do {
            try await ArchiveService.pack(items: [document], to: target, beforePublish: {
                let name = try XCTUnwrap(self.files.contentsOfDirectory(atPath: self.destination.path).first)
                let stage = self.destination.appendingPathComponent(name)
                try self.files.moveItem(at: stage, to: parked)
                try marker.write(to: stage)
                replacement = stage
            })
            XCTFail("A different file took the temporary name")
        } catch is ArchiveError {}
        XCTAssertFalse(files.fileExists(atPath: target.path))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(replacement)), marker)
        XCTAssertTrue(files.fileExists(atPath: parked.path))
    }

    func test_ZIP_SingleKeepsExtension_MultipleUseSourceFolderAndIncludeOnlySelectedEntries() async throws {
        let folder = source.appendingPathComponent("Marked", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("inner".utf8).write(to: folder.appendingPathComponent("inside.txt"))
        try Data("unselected".utf8).write(to: source.appendingPathComponent("ignore.txt"))
        let single = try CopilotDirect.zipTarget(sources: [document], sourceDirectory: source, destination: destination)
        XCTAssertEqual(single.path, target.path)
        try await CopilotDirect.pack(sources: [document], sourceDirectory: source, target: single)
        XCTAssertEqual(try ArchiveService.listEntries(archive: target).map(\.path), ["Document.pdf"])
        let multiple = try CopilotDirect.zipTarget(sources: [folder, document], sourceDirectory: source, destination: destination)
        XCTAssertEqual(multiple.lastPathComponent, "Source.zip")
        try await CopilotDirect.pack(sources: [folder, document], sourceDirectory: source, target: multiple)
        let entries = try ArchiveService.listEntries(archive: multiple)
        XCTAssertEqual(Set(entries.map(\.path)), ["Document.pdf", "Marked/", "Marked/inside.txt"])
        XCTAssertEqual(Set(try files.contentsOfDirectory(atPath: destination.path)), ["Source.zip", "Document.pdf.zip"])
    }

    func test_ZIP_SourceFolderSwappedAndRestored_CannotPublishReplacementBytes() async throws {
        let parked = root.appendingPathComponent("Parked", isDirectory: true)
        let alternate = root.appendingPathComponent("Alternate", isDirectory: true)
        let returned = root.appendingPathComponent("Returned", isDirectory: true)
        let original = try Data(contentsOf: document)
        let expected = try CopilotFileStamp(document)
        try files.createDirectory(at: alternate, withIntermediateDirectories: false)
        try Data("other data".utf8).write(to: alternate.appendingPathComponent(document.lastPathComponent))
        do {
            try await CopilotDirect.pack(sources: [document], sourceDirectory: source, target: target,
                                         checkSources: { [source, document] in
                let files = FileManager.default
                guard try CopilotFileStamp(document) == expected else { throw CopilotAnalysisError.stale }
                // Exchange the parent once, immediately after the source check.
                guard files.fileExists(atPath: alternate.path) else { return }
                try files.moveItem(at: source, to: parked)
                try files.moveItem(at: alternate, to: source)
            }, beforePublish: { [files, source] in
                try files.moveItem(at: source, to: returned)
                try files.moveItem(at: parked, to: source)
            })
        } catch is FileOperationError, is ArchiveError, CopilotAnalysisError.stale {
            XCTAssertFalse(files.fileExists(atPath: alternate.path))
            XCTAssertTrue(try files.contentsOfDirectory(atPath: destination.path).isEmpty)
            return
        }
        XCTAssertTrue(files.fileExists(atPath: returned.path))
        let unpacked = root.appendingPathComponent("Unpacked", isDirectory: true)
        try await ArchiveService.extract(archive: target, to: unpacked)
        XCTAssertEqual(try Data(contentsOf: unpacked.appendingPathComponent(document.lastPathComponent)), original)
    }

    func test_ZIP_ConcurrentDestinationLink_BlocksPublicationEvenIfDangling() async throws {
        let absent = root.appendingPathComponent("absent")
        do {
            try await CopilotDirect.pack(sources: [document], sourceDirectory: source, target: target, beforePublish: {
                try self.files.createSymbolicLink(at: self.target, withDestinationURL: absent)
            })
            XCTFail("A newly added symbolic link must not be overwritten")
        } catch is ArchiveError {}
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: target.path), absent.path)
        XCTAssertFalse(files.fileExists(atPath: absent.path))
        XCTAssertThrowsError(try CopilotDirect.requireAvailable(target))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), [target.lastPathComponent])
    }

    func test_ZIP_ExistingDestination_RequiresNewExplicitName() async throws {
        let original = Data("existing".utf8)
        try original.write(to: target)
        do {
            try await CopilotDirect.pack(sources: [document], sourceDirectory: source, target: target)
            XCTFail("An existing file cannot be replaced or silently renamed")
        } catch is POSIXFileSystemError {}
        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), [target.lastPathComponent])
        let explicit = destination.appendingPathComponent("Different.zip")
        do {
            try await CopilotDirect.pack(sources: [document], sourceDirectory: source, target: explicit)
            XCTFail("Direct mode must use the exact preview name")
        } catch is FileOperationError {}
        try await CopilotDirect.pack(sources: [document], sourceDirectory: source, target: explicit, customName: true)
        XCTAssertEqual(try ArchiveService.listEntries(archive: explicit).map(\.path), ["Document.pdf"])
        XCTAssertEqual(try Data(contentsOf: target), original)
    }

    func test_ZIP_NestedDestinationAndUnrelatedOrLinkedSource_Refused() async throws {
        let folder = source.appendingPathComponent("selected", isDirectory: true)
        let nested = folder.appendingPathComponent("sub", isDirectory: true)
        try files.createDirectory(at: nested, withIntermediateDirectories: true)
        let link = source.appendingPathComponent("alias")
        try files.createSymbolicLink(at: link, withDestinationURL: folder)
        for (input, output) in [(folder, nested), (folder, folder), (link, destination), (nested, destination)] {
            let url = try CopilotDirect.zipTarget(sources: [input], sourceDirectory: source, destination: output)
            do {
                try await CopilotDirect.pack(sources: [input], sourceDirectory: source, target: url)
                XCTFail("Unsafe ZIP request")
            } catch {
                XCTAssertFalse(files.fileExists(atPath: url.path))
            }
        }
        XCTAssertTrue(try files.contentsOfDirectory(atPath: destination.path).isEmpty)
        XCTAssertTrue(try files.contentsOfDirectory(atPath: nested.path).isEmpty)
    }

    func test_ZIP_CancelledBeforePublish_LeavesDestinationEmpty() async throws {
        let task = Task {
            try await CopilotDirect.pack(sources: [document], sourceDirectory: source, target: target, beforePublish: {
                withUnsafeCurrentTask { $0?.cancel() }
            })
        }
        do {
            try await task.value
            XCTFail("No publication after cancellation")
        } catch is CancellationError {}
        XCTAssertTrue(try files.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    func test_Folder_SingleVisibleComponentOnly_DoesNotOverwriteOrRedirect() throws {
        for name in ["", ".", "..", "sub/child", "../other", "path\\child", "a\0b", "/tmp", ".hidden", "name\n"] {
            XCTAssertThrowsError(try CopilotDirect.createFolder(name: name, directory: destination))
        }
        let folder = destination.appendingPathComponent("März", isDirectory: true)
        try CopilotDirect.createFolder(name: "März", directory: destination)
        let marker = folder.appendingPathComponent("keep")
        try Data("keep".utf8).write(to: marker)
        XCTAssertThrowsError(try CopilotDirect.createFolder(name: "März", directory: destination))
        XCTAssertEqual(try Data(contentsOf: marker), Data("keep".utf8))
        let link = destination.appendingPathComponent("new")
        let absent = root.appendingPathComponent("absent")
        try files.createSymbolicLink(at: link, withDestinationURL: absent)
        XCTAssertThrowsError(try CopilotDirect.createFolder(name: "new", directory: destination))
        XCTAssertFalse(files.fileExists(atPath: absent.path))
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link.path), absent.path)
    }

    func test_StaleDirectoryIdentity_DisallowsCreationAndZIP_AfterReplacement() async throws {
        let old = try CopilotDirectory(destination)
        try files.moveItem(at: destination, to: root.appendingPathComponent("old"))
        try files.createDirectory(at: destination, withIntermediateDirectories: false)
        XCTAssertThrowsError(try old.check())
        XCTAssertThrowsError(try CopilotDirect.createFolder(name: "New", directory: destination, directoryID: old.identity))
        do {
            try await CopilotDirect.pack(sources: [document], sourceDirectory: source, target: target,
                                         destinationID: old.identity)
            XCTFail("A new directory at the same path must not inherit the authorization")
        } catch is FileOperationError {}
        XCTAssertTrue(try files.contentsOfDirectory(atPath: destination.path).isEmpty)
    }
}

/// Exercise typed ZIP commands with real panel listings and disposable files.
@MainActor
extension CopilotDirectTests {
    private func zipDefaults() throws -> UserDefaults {
        let suite = "CopilotZIP-" + UUID().uuidString
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private func zipApp(reversed: Bool = false) async throws -> AppViewModel {
        try files.createDirectory(at: source.appendingPathComponent("temp"), withIntermediateDirectories: true)
        for name in ["temp/inner.png", "one.PNG", "two.png", "one.txt", ".one.png"] {
            try Data(name.utf8).write(to: source.appendingPathComponent(name))
        }
        let defaults = try zipDefaults()
        let tabs = PanelTabsPersistence(defaults: defaults)
        let left = PanelViewModel(side: .left, fallbackURL: reversed ? destination : source, showHidden: false, persistence: tabs)
        let right = PanelViewModel(side: .right, fallbackURL: reversed ? source : destination, showHidden: false, persistence: tabs)
        let app = AppViewModel(testingLeft: left, right: right, showHiddenDefaults: defaults)
        app.confirmationOverride = { _ in XCTFail("Unexpected confirmation"); return false }
        app.promptOverride = { _, _, _ in XCTFail("Unexpected name prompt"); return nil }
        app.errorPresenterOverride = { XCTFail($0.localizedDescription) }
        await left.load()
        await right.load()
        app.activate(reversed ? .right : .left)
        return app
    }

    private func zipSession(_ app: AppViewModel) async throws -> CopilotSession {
        let client = CopilotClient { _ in
            XCTFail("A local ZIP request must never contact a model")
            throw CopilotServiceError.invalid
        }
        let session = CopilotSession(defaults: try zipDefaults(), client: client, keys: CopilotKeys(inMemory: true))
        session.toggle(app)
        session.provider = .local
        try await waitForZIP { !session.busy }
        session.model = "local-model"
        return session
    }

    private func waitForZIP(_ condition: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("ZIP action timed out", line: line)
    }

    func test_LocalSelection_UnusablePeerDoesNotBlockMarkingOrReadItsRoot() async throws {
        for name in ["one.zip", "two.ZIP", "skip.zip.bak"] {
            try Data().write(to: source.appendingPathComponent(name))
        }
        for reversed in [false, true] {
            let app = try await zipApp(reversed: reversed)
            let local = app.activePanel
            let peer = reversed ? app.left : app.right
            // A mounted share also presents as a file URL. A missing root
            // proves that no filesystem validation touches the unrelated side.
            peer.currentURL = root.appendingPathComponent("Unavailable", isDirectory: true)
            XCTAssertTrue(CopilotActions.context(app).isAvailable)
            let text = reversed ? "Select all ZIP files" : "markiere alle .zip Dateien"
            guard case .ready(let preview) = await CopilotActions.parse(text, in: app) else {
                return XCTFail("Selection cannot require a usable second folder")
            }
            XCTAssertEqual(preview.action, .markMask)
            peer.isLoading = true
            _ = try await CopilotActions.execute(preview, in: app)
            XCTAssertEqual(Set(local.items.filter { local.selection.contains($0.id) }.map(\.name)), ["one.zip", "two.ZIP"])
            XCTAssertTrue(peer.selection.isEmpty)
            let transfers = ["Copy all ZIP files", "Pack all ZIP files", "Move selection", "Markiere alle ZIP-Dateien und kopiere sie"]
            for loading in [true, false] {
                peer.isLoading = loading
                for input in transfers {
                    guard case .blocked = await CopilotActions.parse(input, in: app, direct: true) else { return XCTFail(input) }
                }
            }
        }
    }

    func test_LocalSelection_PassiveReloadKeepsDraftAndPreview() async throws {
        try Data().write(to: source.appendingPathComponent("one.zip"))
        let app = try await zipApp()
        let session = try await zipSession(app)
        session.draft = "markiere alle .zip Dateien"
        app.right.reload()
        try await waitForZIP { session.preview != nil || !session.hint.isEmpty }
        guard session.preview?.action == .markMask else { return XCTFail("A passive reload cancelled the selection draft") }
        await app.right.load()
        await Task.yield()
        XCTAssertTrue(session.canSubmit)
        session.submit()
        try await waitForZIP { !session.busy }
        let item = try XCTUnwrap(app.left.items.first { $0.name == "one.zip" })
        XCTAssertEqual(app.left.selection, [item.id])
        XCTAssertTrue(app.right.selection.isEmpty)
    }

    func test_LocalSelection_OnlyChangesMarksEvenIfPeerIsBusyOrRemote() async throws {
        let app = try await zipApp()
        let session = try await zipSession(app)
        let file = try XCTUnwrap(app.left.items.first { $0.name == "Document.pdf" })
        let existing = try XCTUnwrap(app.left.items.first { $0.name == "one.txt" })
        app.left.setSelection([existing.id])
        app.right.currentURL = try XCTUnwrap(URL(string: "smb://test.invalid/share"))
        app.right.isLoading = true
        session.draft = "Markiere alle .pdf Dateien"
        XCTAssertTrue(session.isLocalDraft)
        XCTAssertTrue(session.canSubmit)
        session.submit()
        try await waitForZIP { !session.busy }
        XCTAssertEqual(app.left.selection, [file.id, existing.id])
        for action in [CopilotAction.unmark, .selectAll, .invert] {
            session.choose(action)
            try await waitForZIP { !session.busy }
            XCTAssertEqual(session.preview?.action, action)
            session.submit()
            try await waitForZIP { !session.busy }
            XCTAssertEqual(app.left.selection.contains(file.id), action == .selectAll)
            XCTAssertTrue(app.right.selection.isEmpty)
        }
        session.choose(.markMask)
        session.argument = "*.txt"
        app.right.isLoading = false
        try await waitForZIP { session.preview != nil || !session.hint.isEmpty }
        XCTAssertEqual(session.preview?.action, .markMask)
        session.submit()
        try await waitForZIP { !session.busy }
        XCTAssertTrue(app.left.selection.contains(existing.id))
    }

    func test_LocalSelection_RejectsSideChangesStaleFilesAndModelFallback() async throws {
        let app = try await zipApp()
        let session = try await zipSession(app)
        app.right.currentURL = root.appendingPathComponent("Unavailable", isDirectory: true)
        guard case .blocked = await CopilotActions.prepare(.markMask, argument: "*.pdf", in: app, fromModel: true) else {
            return XCTFail("Model suggestions require both local panels")
        }
        session.draft = "Select all PDFs"
        try await waitForZIP { session.preview != nil || !session.hint.isEmpty }
        let plan = try XCTUnwrap(session.preview)
        let local = try XCTUnwrap(session.primarySubmission)
        app.activate(.right)
        session.submit(local)
        XCTAssertFalse(session.canSubmit)
        XCTAssertTrue(session.isLocalDraft)
        XCTAssertNil(session.primarySubmission)
        try await waitForZIP { session.sendsDraftOnly }
        XCTAssertEqual(session.primaryTitle, String(localized: "Send to \(session.provider.title)"))
        XCTAssertNotEqual(session.primarySubmission, local)
        session.submit(local)
        session.submit()
        XCTAssertFalse(session.busy)
        XCTAssertTrue(session.messages.isEmpty)
        app.activate(.left)
        try Data("other".utf8).write(to: document, options: .atomic)
        do {
            _ = try await CopilotActions.execute(plan, in: app)
            XCTFail("An exchanged file must not inherit a selection")
        } catch {
            XCTAssertTrue(app.left.selection.isEmpty && app.right.selection.isEmpty)
        }
        app.left.isLoading = true
        guard case .blocked(let reason) = await CopilotActions.parse("Markiere *.pdf", in: app) else {
            return XCTFail("The active panel must be ready")
        }
        let expected = String(localized: "To select items, open a local folder in the active panel and clear any subfolder search.")
        XCTAssertEqual(reason, expected)
    }

    func test_LocalSelection_SeparatedExtensionStaysLocalWithoutChangingWriteCommands() {
        for command in ["markiere alle .\nhtml Dateien", "markiere alle . html Dateien", "Select all . zip files"] {
            let mask = command.hasSuffix("files") ? "*.zip" : "*.html"
            XCTAssertEqual(CopilotParser.parse(command), .action(.markMask, mask))
        }
        for command in ["Markiere alle . zip und kopiere sie", "Markiere . ./Datei", "Select all . zip or pdf files"] {
            XCTAssertNil(CopilotParser.parse(command)?.localSelection)
            XCTAssertNotEqual(CopilotParser.parse(command)?.isCopy, true)
        }
    }

    func test_SearchZIP_GermanDraftPreviewsAndArchivesOnlyMatchingVisibleFileNames() async throws {
        let hits = ["Kanban.html", "Kanban Kopie.html", "kanban03.html", "MeinKANBAN_bereinigt.html"]
        for name in hits + [".Kanban.txt", "Notes.txt"] {
            try Data("Kanban".utf8).write(to: source.appendingPathComponent(name))
        }
        let folder = source.appendingPathComponent("Kanban-Folder", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data().write(to: folder.appendingPathComponent("nested-Kanban.txt"))
        try files.createSymbolicLink(at: source.appendingPathComponent("Kanban-Link.txt"), withDestinationURL: document)
        let app = try await zipApp()
        let unrelated = try XCTUnwrap(app.left.items.first { $0.name == "Document.pdf" })
        app.left.setSelection([unrelated.id])
        let session = try await zipSession(app)
        defer { session.toggle(app) }
        session.directMode = true
        session.draft = "suche nach Kanban und erstelle eine ZIP Datei"
        try await waitForZIP { session.preview != nil || !session.hint.isEmpty || session.readyToAsk }
        let preview = try XCTUnwrap(session.preview, session.hint)
        XCTAssertEqual(preview.action, .packZip)
        XCTAssertEqual(session.primaryTitle, String(localized: "Create ZIP"))
        let summary = try XCTUnwrap(preview.detail.split(separator: "\n").first)
        XCTAssertTrue(summary.contains("Kanban"))
        XCTAssertTrue(summary.contains("4"))
        XCTAssertTrue(preview.detail.contains("Source.zip"))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), [])
        XCTAssertTrue(app.left.searchQuery.isEmpty)
        session.submit()
        try await waitForZIP { !session.busy && !app.isFileOperationActive }
        XCTAssertEqual(app.left.selection, [unrelated.id])
        XCTAssertTrue(app.left.searchQuery.isEmpty)
        let archive = destination.appendingPathComponent("Source.zip")
        XCTAssertEqual(try ArchiveService.listEntries(archive: archive).map(\.path).sorted(), hits.sorted())
    }

    func test_SearchZIP_ZipDieDateienUsesMarksRatherThanAnExtensionOrTheCursor() async throws {
        for name in ["Kanban.html", "Kanban Kopie.html", "unrelated.die"] {
            try Data(name.utf8).write(to: source.appendingPathComponent(name))
        }
        let app = try await zipApp()
        let session = try await zipSession(app)
        defer { session.toggle(app) }
        session.directMode = true
        let text = "zip die Dateien"
        let cursor = try XCTUnwrap(app.left.items.first { $0.name == "Document.pdf" })
        app.left.setCursor(cursor.id)
        XCTAssertEqual(CopilotParser.parse(text), .action(.packZip))
        guard case .blocked = await CopilotActions.parse(text, in: app, direct: true) else {
            return XCTFail("No selection means no archive, even with a .die file")
        }
        session.draft = "markiere kanban"
        session.submit()
        try await waitForZIP { !session.busy }
        XCTAssertEqual(app.left.items.filter { app.left.selection.contains($0.id) }.map(\.name), ["Kanban.html"])
        app.left.setCursor(cursor.id)
        session.draft = text
        try await waitForZIP { session.preview != nil || !session.hint.isEmpty }
        let preview = try XCTUnwrap(session.preview, session.hint)
        XCTAssertEqual(preview.action, .packZip)
        XCTAssertTrue(preview.detail.contains("Kanban.html.zip"))
        session.submit()
        try await waitForZIP { !session.busy && !app.isFileOperationActive }
        let archive = destination.appendingPathComponent("Kanban.html.zip")
        XCTAssertEqual(try ArchiveService.listEntries(archive: archive).map(\.path), ["Kanban.html"])
    }

    func test_SearchZIP_PreservesRightPanelFilterAndCustomName() async throws {
        let app = try await zipApp(reversed: true)
        app.right.setSearchIncludesSubfolders(false)
        app.right.searchQuery = "one"
        let text = "Find files containing PNG in the name and zip them"
        guard case .ready(let zip) = await CopilotActions.parse(text, in: app) else { return XCTFail(text) }
        XCTAssertFalse(zip.fromLeft)
        XCTAssertFalse(zip.direct)
        app.promptOverride = { _, _, preset in
            XCTAssertEqual(preset, "one.zip")
            return "Images"
        }
        _ = try await CopilotActions.execute(zip, in: app)
        try await waitForZIP { !app.isFileOperationActive }
        XCTAssertEqual(app.right.searchQuery, "one")
        let archive = destination.appendingPathComponent("Images.zip")
        XCTAssertEqual(try ArchiveService.listEntries(archive: archive).map(\.path), ["one.PNG"])
    }

    func test_SearchZIP_NoFallbackToMarksOrModelAndNoOverwrite() async throws {
        let app = try await zipApp()
        let other = try XCTUnwrap(app.left.items.first { $0.name == "Document.pdf" })
        app.left.setSelection([other.id])
        let text = "Find one and zip them"
        let request = try XCTUnwrap(CopilotParser.parse(text))
        guard case .blocked = await CopilotActions.resolve(request, in: app, direct: true, fromModel: true),
              case .blocked = await CopilotActions.parse("Find absent and zip them", in: app, direct: true),
              case .ready(let zip) = await CopilotActions.parse(text, in: app, direct: true) else { return XCTFail(text) }
        let target = destination.appendingPathComponent("Source.zip")
        try Data("keep".utf8).write(to: target)
        do {
            _ = try await CopilotActions.execute(zip, in: app)
            XCTFail("Destination appeared after the preview")
        } catch {
            XCTAssertFalse(app.isFileOperationActive)
        }
        XCTAssertEqual(try Data(contentsOf: target), Data("keep".utf8))
        XCTAssertEqual(app.left.selection, [other.id])
    }

    func test_ZIPByPattern_PacksOnlyVisibleMatchesWithoutPriorSelection() async throws {
        try files.createDirectory(at: source.appendingPathComponent("folder.png"), withIntermediateDirectories: false)
        try files.createSymbolicLink(at: source.appendingPathComponent("link.png"),
                                     withDestinationURL: source.appendingPathComponent("one.txt"))
        let app = try await zipApp()
        XCTAssertTrue(app.left.selection.isEmpty)
        let command = "verpacke alle png files in ein zip paket"
        guard case .ready(let zip) = await CopilotActions.parse(command, in: app, direct: true) else {
            return XCTFail("Expected a single local ZIP command for the PNG files")
        }
        XCTAssertEqual(zip.action, .packZip)
        XCTAssertTrue(zip.direct)
        XCTAssertTrue(zip.detail.contains("*.png"))
        XCTAssertTrue(zip.detail.contains("Source.zip"))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), [])
        _ = try await CopilotActions.execute(zip, in: app)
        try await waitForZIP { !app.isFileOperationActive }
        XCTAssertTrue(app.left.selection.isEmpty)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), ["Source.zip"])
        let archive = destination.appendingPathComponent("Source.zip")
        let extracted = root.appendingPathComponent("Extracted")
        XCTAssertEqual(try ArchiveService.listEntries(archive: archive).map(\.path).sorted(), ["one.PNG", "two.png"])
        try await ArchiveService.extract(archive: archive, to: extracted)
        for name in ["one.PNG", "two.png"] {
            XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent(name)), Data(name.utf8))
        }
    }

    func test_ZIPByPattern_RespectsActiveFilterAndMarksOnlyOnExplicitRequestAfterNameDialog() async throws {
        let app = try await zipApp(reversed: true)
        app.right.setSearchIncludesSubfolders(false)
        app.right.searchQuery = "one"
        let other = try XCTUnwrap(app.right.items.first { $0.name == "one.txt" })
        let image = try XCTUnwrap(app.right.items.first { $0.name == "one.PNG" })
        app.right.setSelection([other.id])
        guard case .ready(let zip) = await CopilotActions.parse("Select all PNG files and zip them", in: app) else {
            return XCTFail("Expected one local ZIP proposal")
        }
        XCTAssertFalse(zip.fromLeft)
        XCTAssertFalse(zip.direct)
        XCTAssertEqual(app.right.selection, [other.id])
        app.promptOverride = { _, _, _ in nil }
        _ = try await CopilotActions.execute(zip, in: app)
        XCTAssertEqual(app.right.selection, [other.id])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), [])
        app.promptOverride = { _, _, preset in
            XCTAssertEqual(preset, "one.zip")
            return "Images"
        }
        _ = try await CopilotActions.execute(zip, in: app)
        try await waitForZIP { !app.isFileOperationActive }
        XCTAssertEqual(app.right.selection, [other.id, image.id])
        let archive = destination.appendingPathComponent("Images.zip")
        XCTAssertEqual(try ArchiveService.listEntries(archive: archive).map(\.path), ["one.PNG"])
    }

    func test_ZIPByPattern_NoFallbackToMarksOrModelArgumentsAndNoOverwrite() async throws {
        let app = try await zipApp()
        let other = try XCTUnwrap(app.left.items.first { $0.name == "one.txt" })
        app.left.setSelection([other.id])
        guard case .blocked = await CopilotActions.parse("Zip all JPGs", in: app, direct: true),
              case .blocked = await CopilotActions.prepare(.packZip, argument: "*.png", in: app, direct: true) else {
            return XCTFail("No selection fallback or model-supplied mask")
        }
        let command = "Markiere alle PNG-Dateien und packe sie in ein ZIP"
        guard case .ready(let zip) = await CopilotActions.parse(command, in: app, direct: true) else {
            return XCTFail("Missing ZIP preview")
        }
        let archive = destination.appendingPathComponent("Source.zip")
        try Data("keep".utf8).write(to: archive)
        do {
            _ = try await CopilotActions.execute(zip, in: app)
            XCTFail("The target appeared after the preview")
        } catch {
            XCTAssertFalse(app.isFileOperationActive)
        }
        guard case .blocked = await CopilotActions.parse(command, in: app, direct: true) else {
            return XCTFail("Never overwrite an existing archive")
        }
        XCTAssertEqual(try Data(contentsOf: archive), Data("keep".utf8))
        XCTAssertEqual(app.left.selection, [other.id])
    }

    func test_ZIPByPattern_ImmediateSubmitCreatesOneArchiveWithoutModelOrExtraPrompts() async throws {
        let app = try await zipApp()
        let unrelated = try XCTUnwrap(app.left.items.first { $0.name == "Document.pdf" })
        app.left.setSelection([unrelated.id])
        let session = try await zipSession(app)
        session.directMode = true
        let destination = app.right.currentURL
        let name = "Source.zip"
        session.draft = "verpacke alle png files in ein zip paket"
        XCTAssertTrue(session.canSubmit)
        XCTAssertEqual(session.primaryTitle, String(localized: "Create ZIP"))
        session.submit()
        try await waitForZIP { !session.busy && !app.isFileOperationActive }
        XCTAssertEqual(session.messages.count, 2)
        XCTAssertEqual(app.left.selection, [unrelated.id])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [name])
        let entries = try ArchiveService.listEntries(archive: destination.appendingPathComponent(name))
        XCTAssertEqual(entries.map(\.path).sorted(), ["one.PNG", "two.png"])
    }

    func test_ZIPByPattern_NormalSubmitOpensOnlyNameDialogAndTypingDoesNothing() async throws {
        let app = try await zipApp()
        let session = try await zipSession(app)
        var prompts = 0
        app.promptOverride = { _, _, _ in prompts += 1; return "Report" }
        session.draft = "Zip all PDFs"
        try await waitForZIP { session.preview != nil }
        XCTAssertEqual(prompts, 0)
        XCTAssertEqual(session.primaryTitle, String(localized: "Create ZIP…"))
        session.draft = "Pack all pdf files into a zip"
        session.submit()
        try await waitForZIP { !session.busy && !app.isFileOperationActive }
        XCTAssertEqual(prompts, 1)
        let archive = app.right.currentURL.appendingPathComponent("Report.zip")
        XCTAssertEqual(try ArchiveService.listEntries(archive: archive).map(\.path), ["Document.pdf"])
    }

    func test_ZIPByPattern_EditedOrInvalidDraftCannotPackMarksOrReachModel() async throws {
        let app = try await zipApp()
        let session = try await zipSession(app)
        session.directMode = true
        session.draft = "Zip all PDFs"
        session.submit()
        session.draft = "Zip all *.pdf into /tmp/archive.zip"
        try await waitForZIP { !session.hint.isEmpty }
        XCTAssertFalse(session.canSubmit)
        XCTAssertNil(session.preview)
        XCTAssertFalse(session.offersAnalysis)
        XCTAssertFalse(session.offersDocuments)
        session.submit()
        XCTAssertTrue(session.messages.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: app.right.currentURL.path), [])
    }
}

/// A real exFAT target exercises both ZIP publication policies and their cleanup.
/// The source is always a separate seven-byte file on the local test host.
final class ArchiveExFATTests: XCTestCase {
    private let payload = Data("DE-APFS".utf8)
    private var source: URL!
    private var output: URL!
    private var volume: URL!

    override func setUpWithError() throws {
        let mount = try TestDiskVolume.archiveExFAT(for: self)
        volume = mount
        let folder = mount.deletingLastPathComponent().appendingPathComponent("Source", isDirectory: true)
        let input = folder.appendingPathComponent("Probe.txt")
        let destination = mount.appendingPathComponent("Ziel", isDirectory: true)
        guard mkdir(folder.path, 0o700) == 0, mkdir(destination.path, 0o700) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        try payload.write(to: input, options: .withoutOverwriting)
        let stamp = try CopilotFileStamp(input)
        let parent = try CopilotFileStamp(folder).identity
        addTeardownBlock {
            guard try CopilotFileStamp(folder).identity == parent, try CopilotFileStamp(input) == stamp else {
                return XCTFail("Archive source changed")
            }
            XCTAssertEqual(unlink(input.path), 0)
            XCTAssertEqual(rmdir(folder.path), 0)
        }
        source = input
        output = destination
    }

    /// Foundation can hide AppleDouble entries. Check the actual directory, including
    /// orphaned ._ sidecars of a temporary archive after a rename or a failure.
    private func names() throws -> Set<String> {
        let stream = try XCTUnwrap(opendir(output.path))
        defer { closedir(stream) }
        var entries = Set<String>()
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                if errno != 0 { throw CocoaError(.fileReadUnknown) }
                return entries
            }
            let length = Int(item.pointee.d_namlen)
            let name = try withUnsafeBytes(of: &item.pointee.d_name) {
                try XCTUnwrap(String(bytes: $0.prefix(length), encoding: .utf8))
            }
            if name != "." && name != ".." { entries.insert(name) }
        }
    }

    private func assertContents(_ target: URL) async throws {
        XCTAssertEqual(try ArchiveService.listEntries(archive: target).map(\.path), ["Probe.txt"])
        let extracted = volume.appendingPathComponent("Extracted", isDirectory: true)
        try await ArchiveService.extract(archive: target, to: extracted)
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("Probe.txt")), payload)
        XCTAssertEqual(try Data(contentsOf: source), payload)
    }

    private func assertPublished(_ target: URL) async throws {
        var entries = try names()
        let sidecar = "._" + target.lastPathComponent
        if entries.remove(sidecar) != nil {
            let metadata = try Data(contentsOf: output.appendingPathComponent(sidecar))
            XCTAssertTrue(metadata.starts(with: [0, 5, 0x16, 7]))
        }
        XCTAssertEqual(entries, [target.lastPathComponent])
        try await assertContents(target)
    }

    /// Probe the same syscall in a separate directory. A driver without RENAME_EXCL
    /// must refuse Copilot publication, but ordinary Compress must still work.
    private func supportsExclusiveRename() throws -> Bool {
        let probe = volume.appendingPathComponent("Capability", isDirectory: true)
        guard mkdir(probe.path, 0o700) == 0 else { throw CocoaError(.fileWriteUnknown) }
        try payload.write(to: probe.appendingPathComponent("first"), options: .withoutOverwriting)
        let expected = try CopilotFileStamp(probe).identity
        let folder = open(probe.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(folder) }
        var actual = stat()
        guard fstat(folder, &actual) == 0, actual.st_dev == expected.device,
              actual.st_ino == expected.inode else { throw CocoaError(.fileReadUnknown) }
        if renameatx_np(folder, "first", folder, "second", UInt32(RENAME_EXCL)) == 0 { return true }
        let code = errno
        guard code == ENOTSUP || code == EINVAL else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
        return false
    }

    func test_OrdinaryCompress_PublishesOriginalBytesWithoutStagingDebris() async throws {
        let target = output.appendingPathComponent("Probe.zip")
        do {
            try await ArchiveService.pack(items: [source], to: target)
        } catch {
            XCTAssertEqual(try names(), [], "A failed pack must also remove temporary AppleDouble files")
            throw error
        }
        try await assertPublished(target)
    }

    func test_Copilot_RequiresExclusivePublicationWithoutStagingDebris() async throws {
        let target = output.appendingPathComponent("Probe.txt.zip")
        let supported = try supportsExclusiveRename()
        do {
            try await CopilotDirect.pack(sources: [source], sourceDirectory: source.deletingLastPathComponent(), target: target)
        } catch let error as ArchiveError {
            XCTAssertFalse(supported, error.localizedDescription)
            let command = String(localized: "Compress (ZIP)")
            XCTAssertEqual(error.localizedDescription, String(localized:
                "This volume cannot safely create a ZIP with Copilot. Use “\(command)” instead."))
            XCTAssertTrue(String(localized: "Compress (ZIP) …").hasPrefix(command) && error.localizedDescription.contains(command),
                          "The suggested action must match the name in the File menu")
            XCTAssertEqual(try names(), [])
            XCTAssertEqual(try Data(contentsOf: source), payload)
            return
        }
        XCTAssertTrue(supported, "Copilot must not fall back to ordinary rename")
        try await assertPublished(target)
    }

    func test_ReusedStagingName_DoesNotPublishOrDeleteTheReplacement() async throws {
        let target = output.appendingPathComponent("Probe.zip")
        let parked = volume.appendingPathComponent("Parked.zip")
        var replaced: URL?
        var marker = Data()
        do {
            try await ArchiveService.pack(items: [source], to: target, beforePublish: {
                let candidates = try self.names().filter { $0.hasPrefix(".sudocommander-archive-") && $0.hasSuffix(".tmp") }
                XCTAssertEqual(candidates.count, 1)
                let stage = self.output.appendingPathComponent(try XCTUnwrap(candidates.first))
                let original = try Data(contentsOf: stage)
                marker = Data(repeating: 0x7A, count: original.count)
                try FileManager.default.moveItem(at: stage, to: parked)
                try marker.write(to: stage, options: .withoutOverwriting)
                replaced = stage
            })
            XCTFail("Another file took the staging name")
        } catch is ArchiveError {}
        let replacement = try XCTUnwrap(replaced)
        XCTAssertFalse(marker.isEmpty)
        XCTAssertFalse(try names().contains(target.lastPathComponent))
        XCTAssertEqual(try Data(contentsOf: replacement), marker)
        try await assertContents(parked)
    }

    func test_CancelledBeforePublication_LeavesNoTemporaryOrAppleDoubleFile() async throws {
        let target = output.appendingPathComponent("Probe.zip")
        do {
            try await ArchiveService.pack(items: [source], to: target) { throw CancellationError() }
            XCTFail("Cancelled ZIP published")
        } catch is CancellationError {}
        XCTAssertEqual(try names(), [])
        XCTAssertEqual(try Data(contentsOf: source), payload)
    }

    func test_MissingSecondSource_CleansUpPartialOutput() async throws {
        let missing = source.deletingLastPathComponent().appendingPathComponent("Missing.txt")
        let target = output.appendingPathComponent("Probe.zip")
        do {
            try await ArchiveService.pack(items: [source, missing], to: target)
            XCTFail("An incomplete ZIP was published")
        } catch is ArchiveError {}
        XCTAssertEqual(try names(), [])
        XCTAssertEqual(try Data(contentsOf: source), payload)
    }
}
