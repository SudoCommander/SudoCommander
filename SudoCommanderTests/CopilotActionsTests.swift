import XCTest
@testable import SudoCommander

@MainActor
final class CopilotActionsTests: XCTestCase {
    private var root: URL!
    private var source: URL { root.appendingPathComponent("Source", isDirectory: true) }
    private var destination: URL { root.appendingPathComponent("Test", isDirectory: true) }
    private let files = FileManager.default
    private var settings: UserDefaults?

    override func setUp() async throws {
        root = files.temporaryDirectory.appendingPathComponent("CopilotActions-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: source.appendingPathComponent("temp"), withIntermediateDirectories: true)
        try files.createDirectory(at: destination, withIntermediateDirectories: true)
        for name in ["temp/inner.png", "one.PNG", "two.png", "one.txt", ".one.png"] {
            try Data(name.utf8).write(to: source.appendingPathComponent(name))
        }
    }

    override func tearDown() async throws {
        try files.removeItem(at: root)
    }

    private func app(reversed: Bool = false) async throws -> AppViewModel {
        let suite = "CopilotActionsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let persistence = PanelTabsPersistence(defaults: defaults)
        let left = PanelViewModel(side: .left, fallbackURL: reversed ? destination : source, showHidden: false, persistence: persistence)
        let right = PanelViewModel(side: .right, fallbackURL: reversed ? source : destination, showHidden: false, persistence: persistence)
        settings = defaults
        let model = AppViewModel(testingLeft: left, right: right, showHiddenDefaults: defaults)
        model.confirmationOverride = { _ in XCTFail("Unexpected confirmation"); return false }
        model.promptOverride = { _, _, _ in XCTFail("Unexpected input prompt"); return nil }
        model.errorPresenterOverride = { error in XCTFail(error.localizedDescription) }
        await left.load()
        await right.load()
        XCTAssertTrue(left.hasCurrentListing && right.hasCurrentListing)
        return model
    }

    private func preview(_ command: String, _ app: AppViewModel) async throws -> CopilotPreview {
        let result = await CopilotActions.parse(command, in: app)
        guard case .ready(let value) = result else {
            XCTFail("Expected preview for \(command), got \(result)")
            throw CocoaError(.fileReadUnknown)
        }
        return value
    }

    private func preview(_ action: CopilotAction, _ app: AppViewModel,
                         argument: String = "", direct: Bool = false) async throws -> CopilotPreview {
        let result = await CopilotActions.prepare(action, argument: argument, in: app, direct: direct)
        guard case .ready(let value) = result else {
            XCTFail("Expected preview for \(action), got \(result)")
            throw CocoaError(.fileReadUnknown)
        }
        return value
    }

    private func waitForTransfer(_ app: AppViewModel) async throws {
        for _ in 0..<500 {
            if !app.isFileOperationActive, app.left.hasCurrentListing, app.right.hasCurrentListing { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Transfer did not finish")
    }

    private func assertRefused(_ preview: CopilotPreview, _ app: AppViewModel) async {
        do {
            _ = try await CopilotActions.execute(preview, in: app)
            XCTFail("A stale or blocked preview must not execute")
        } catch {
            XCTAssertFalse(app.isFileOperationActive)
        }
    }

    func test_Parser_ReferencePromptsStayLocalWithSentencePunctuation() {
        XCTAssertEqual(CopilotParser.parse("Markiere alle PDF-Dateien."), .action(.markMask, "*.PDF"))
        XCTAssertEqual(CopilotParser.parse("Vergleiche beide Ordner."), .action(.compare))
        XCTAssertEqual(CopilotParser.parse("Kopiere alle JPG-Dateien auf die andere Seite."), .copyMask("*.JPG", to: nil))
        XCTAssertEqual(CopilotParser.parse("Copy all JPG files to the other side."), .copyMask("*.JPG", to: nil))
        XCTAssertEqual(CopilotParser.parse("Bitte alle PNG kopieren!"), .copyMask("*.PNG", to: nil))
        XCTAssertEqual(CopilotParser.parse("Kopiere den Ordner A nach B."), .copyFolder("A", to: "B."))
        XCTAssertEqual(CopilotParser.parse("Markiere *.png."), .action(.markMask, "*.png."))
        XCTAssertNil(CopilotParser.parse("Kopiere alle PNG außer Rechnungen."))
    }

    func test_Parser_RecognizesBothLanguagesWithoutInferringArbitraryExtensions() {
        XCTAssertEqual(CopilotParser.parse("Bitte alle PNG kopieren"), .copyMask("*.PNG", to: nil))
        XCTAssertEqual(CopilotParser.parse("Bitte alle .png markieren und kopieren"), .copyMask("*.png", to: nil, markMatches: true))
        XCTAssertEqual(CopilotParser.parse("Kopiere alle PDFs"), .copyMask("*.PDF", to: nil))
        XCTAssertEqual(CopilotParser.parse("Please copy all PNG files"), .copyMask("*.PNG", to: nil))
        XCTAssertEqual(CopilotParser.parse("Kopiere alle PNG-Dateien nach rechts"), .copyMask("*.PNG", to: .right))
        XCTAssertEqual(CopilotParser.parse("Copy all PNG files to the left"), .copyMask("*.PNG", to: .left))
        XCTAssertEqual(CopilotParser.parse("Kopiere den Ordner temp nach Test"), .copyFolder("temp", to: "Test"))
        XCTAssertEqual(CopilotParser.parse("Copy folder \"My stuff\" to Test"), .copyFolder("My stuff", to: "Test"))
        XCTAssertEqual(CopilotParser.parse("Auswahl verschieben"), .action(.move))
        XCTAssertEqual(CopilotParser.parse("Copy selection"), .action(.copy))
        XCTAssertEqual(CopilotParser.parse("Markiere nach Maske *.png"), .action(.markMask, "*.png"))
        XCTAssertEqual(CopilotParser.parse("Select *.pdf"), .action(.markMask, "*.pdf"))
        XCTAssertEqual(CopilotParser.parse("Ordner vergleichen"), .action(.compare))
        XCTAssertEqual(CopilotParser.parse("Create a new folder"), .action(.newFolder))
        XCTAssertEqual(CopilotParser.parse("Kopiere den Ordner ../temp nach Test"), .invalid)
        for text in ["Kopiere nicht", "Kopiere Rechnung", "copy all", "copy selection and delete", "Delete everything"] {
            XCTAssertNil(CopilotParser.parse(text), text)
        }
    }

    func test_Parser_MarkAndCopyIsOneLocalTransferWithOneMaskAndDirection() {
        for text in ["markiere alle pdf Dateien und kopiere sie", "Bitte markiere alle pdf-Dateien und kopiere diese!",
                     "Markiere alle .pdf und kopiere sie auf die andere Seite.", "Markiere *.pdf und kopiere sie.",
                     "select all pdf files and copy them", "Please select and copy all pdf files."] {
            XCTAssertEqual(CopilotParser.parse(text), .copyMask("*.pdf", to: nil, markMatches: true), text)
        }
        XCTAssertEqual(CopilotParser.parse("Markiere alle PDFs und kopiere sie nach rechts"),
                       .copyMask("*.PDF", to: .right, markMatches: true))
        XCTAssertEqual(CopilotParser.parse("Mark all *.pdf and copy them to the left"),
                       .copyMask("*.pdf", to: .left, markMatches: true))
        XCTAssertEqual(CopilotParser.parse("Markiere alle *.pdf und kopiere sie nach rechts!"),
                       .copyMask("*.pdf", to: .right, markMatches: true))
        XCTAssertEqual(CopilotParser.parse("Copy all *.pdf."), .copyMask("*.pdf.", to: nil))
        XCTAssertEqual(CopilotParser.parse("Kopiere markierte Dateien"), .action(.copy))
        for text in ["Markiere alle PDFs und kopiere sie nach /tmp", "Select all PDF files and copy them and delete them",
                     "Markiere alle PDFs außer Rechnung und kopiere sie", "Markiere ../*.pdf und kopiere sie"] {
            XCTAssertNotEqual(CopilotParser.parse(text)?.isCopy, true, text)
        }
    }

    func test_NamedSelection_MatchesOnlyVisibleFilesAndKeepsMasksAndExtensions() async throws {
        let chapters = [
            "Kapitel_06.md",
            "Kapitel_60.md"
        ]
        for name in chapters + ["Chapter-006.txt", "Lektoratsbericht.md"] {
            try Data(name.utf8).write(to: source.appendingPathComponent(name))
        }
        try files.createDirectory(at: source.appendingPathComponent("Kapitel 6"), withIntermediateDirectories: false)
        let app = try await app()
        let examples = [
            ("markiere kapitel 6", ["Kapitel_06.md"]), ("markiere Kapitel_06.md", ["Kapitel_06.md"]),
            ("select chapter 6", ["Chapter-006.txt"]), ("markiere den Lektoratsbericht", ["Lektoratsbericht.md"]),
            ("markiere Kapitel_*.md", chapters),
            ("select all png files", ["one.PNG", "two.png"])
        ]
        for (command, names) in examples {
            app.left.clearSelection()
            guard case .ready(let plan) = await CopilotActions.parse(command, in: app, direct: true) else {
                XCTFail("No local preview for " + command)
                continue
            }
            XCTAssertTrue(plan.context.selectionOnly, command)
            XCTAssertTrue(app.left.selection.isEmpty, command)
            _ = try await CopilotActions.execute(plan, in: app)
            XCTAssertEqual(Set(app.left.items.filter { app.left.selection.contains($0.id) }.map(\.name)), Set(names), command)
        }
    }

    func test_NamedSelection_NoMatchStaysLocalAndSwitchingPanelsInvalidatesPreview() async throws {
        let app = try await app()
        guard case .blocked = await CopilotActions.parse("markiere kapitel 7", in: app) else {
            return XCTFail("A missing name must not become a model request")
        }
        let plan = try await preview("select one.txt", app)
        app.activeSide = .right
        do {
            _ = try await CopilotActions.execute(plan, in: app)
            XCTFail("A selection cannot cross panels")
        } catch {
            XCTAssertEqual(error.localizedDescription, String(localized: "The files or panels changed. Request a new preview."))
        }
        XCTAssertTrue(app.left.selection.isEmpty && app.right.selection.isEmpty)
    }

    func test_FolderCopy_UsesNamedDirectionEvenWithActiveTargetAndPreservesUnrelatedMarks() async throws {
        let app = try await app()
        let other = try XCTUnwrap(app.left.items.first { $0.name == "one.txt" })
        app.left.selection = [other.id]
        app.activeSide = .right
        let proposal = try await preview("Kopiere den Ordner temp nach Test", app)
        XCTAssertTrue(proposal.fromLeft)
        XCTAssertFalse(proposal.context.fromLeft)
        XCTAssertTrue(proposal.detail.contains("temp"))
        XCTAssertTrue(proposal.detail.contains("Test"))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), [])
        var confirmations = 0
        app.confirmationOverride = { _ in confirmations += 1; return true }
        _ = try await CopilotActions.execute(proposal, in: app)
        try await waitForTransfer(app)
        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("temp/inner.png")), Data("temp/inner.png".utf8))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), ["temp"])
        XCTAssertEqual(app.activeSide, .right)
        XCTAssertEqual(app.left.selection, [other.id])
    }

    func test_CopyMask_HonorsFlatFilterWithoutAddingMarksOrRecursing() async throws {
        let app = try await app(reversed: true)
        let folder = try await preview("Copy folder temp to Test", app)
        XCTAssertFalse(folder.fromLeft)
        app.activeSide = .right
        app.right.setSearchIncludesSubfolders(false)
        app.right.searchQuery = "one"
        let other = try XCTUnwrap(app.right.items.first { $0.name == "one.txt" })
        app.right.selection = [other.id]
        guard case .blocked = await CopilotActions.parse("Kopiere alle PNG-Dateien nach rechts", in: app) else {
            return XCTFail("The direction conflicts with the active source")
        }
        let proposal = try await preview("Copy all PNG files to the left", app)
        XCTAssertFalse(proposal.fromLeft)
        app.confirmationOverride = { _ in true }
        _ = try await CopilotActions.execute(proposal, in: app)
        try await waitForTransfer(app)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), ["one.PNG"])
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("one.PNG")), Data("one.PNG".utf8))
        XCTAssertEqual(app.right.selection, [other.id])
    }

}

extension CopilotActionsTests {
    func test_MarkAndCopy_PreservesOtherMarksButCopiesOnlyVisibleMatches() async throws {
        let app = try await app(reversed: true)
        app.activate(.right)
        let other = try XCTUnwrap(app.right.items.first { $0.name == "one.txt" })
        app.right.setSelection([other.id])
        guard case .ready(let copy) = await CopilotActions.parse("Select all PNG files and copy them to the left", in: app, direct: true)
        else { return XCTFail("Expected one local transfer") }
        XCTAssertEqual(app.right.selection, [other.id])
        XCTAssertTrue(copy.direct)
        _ = try await CopilotActions.execute(copy, in: app)
        try await waitForTransfer(app)
        let marked = app.right.items.filter { app.right.selection.contains($0.id) }.map(\.name)
        XCTAssertEqual(Set(marked), ["one.txt", "one.PNG", "two.png"])
        XCTAssertEqual(Set(try files.contentsOfDirectory(atPath: destination.path)), ["one.PNG", "two.png"])
    }

    func test_MarkAndCopy_CancelStaleOrWrongDirectionNeverChangesSelection() async throws {
        let app = try await app()
        let command = "Markiere alle PNG-Dateien und kopiere sie"
        let copy = try await preview(command, app)
        var confirmations = 0
        app.confirmationOverride = { _ in confirmations += 1; return false }
        _ = try await CopilotActions.execute(copy, in: app)
        XCTAssertEqual(confirmations, 1)
        XCTAssertTrue(app.left.selection.isEmpty)
        for invalid in [command + " nach links", "Markiere alle PDFs und kopiere sie"] {
            guard case .blocked = await CopilotActions.parse(invalid, in: app, direct: true) else {
                return XCTFail("Expected a blocked copy for " + invalid)
            }
        }
        guard case .ready(let direct) = await CopilotActions.parse(command, in: app, direct: true) else {
            return XCTFail("Missing direct proposal")
        }
        let other = try XCTUnwrap(app.left.items.first { $0.name == "one.txt" })
        app.left.setSelection([other.id])
        await assertRefused(direct, app)
        XCTAssertEqual(app.left.selection, [other.id])
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), [])
    }

    func test_Selection_MoveRequiresMarksAndConfirmationThenRunsTheExistingEngine() async throws {
        let app = try await app()
        let item = try XCTUnwrap(app.left.items.first { $0.name == "one.txt" })
        app.left.setCursor(item.id)
        for action in [CopilotAction.copy, .move, .packZip, .multiRename] {
            guard case .blocked = await CopilotActions.prepare(action, argument: "", in: app) else {
                return XCTFail("Never fall back to the cursor")
            }
        }
        app.left.selection = [item.id]
        let proposal = try await preview("Auswahl verschieben", app)
        app.confirmationOverride = { _ in false }
        _ = try await CopilotActions.execute(proposal, in: app)
        XCTAssertFalse(app.isFileOperationActive)
        XCTAssertTrue(files.fileExists(atPath: item.url.path))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), [])
        app.confirmationOverride = { _ in true }
        _ = try await CopilotActions.execute(proposal, in: app)
        try await waitForTransfer(app)
        XCTAssertFalse(files.fileExists(atPath: item.url.path))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("one.txt")), Data("one.txt".utf8))
    }

    func test_ModelArguments_RejectPathsAndUnrelatedArgumentsAndUseOnlyApprovedMasks() async throws {
        let app = try await app()
        for action in CopilotAction.allCases {
            guard case .blocked = await CopilotActions.prepare(action, argument: "../hidden", in: app) else {
                return XCTFail("A model cannot supply paths for \(action)")
            }
        }
        guard case .ready(let plan) = await CopilotActions.prepare(.markMask, argument: "*.png", in: app) else {
            return XCTFail("A simple pattern should be supported")
        }
        XCTAssertEqual(plan.argument, "*.png")
        XCTAssertTrue(app.left.selection.isEmpty)
        _ = try await CopilotActions.execute(plan, in: app)
        XCTAssertEqual(Set(app.left.selectedOrCursorItems.map(\.name)), ["one.PNG", "two.png"])
        let invert = try await preview("Invert selection", app)
        _ = try await CopilotActions.execute(invert, in: app)
        XCTAssertEqual(app.left.selectedOrCursorItems.map(\.name), ["one.txt"])
        let all = try await preview("Alles markieren", app)
        _ = try await CopilotActions.execute(all, in: app)
        XCTAssertEqual(app.left.selection.count, 4)
        XCTAssertFalse(app.left.selection.contains("__parent__"))
        let clear = try await preview("Clear selection", app)
        _ = try await CopilotActions.execute(clear, in: app)
        XCTAssertTrue(app.left.selection.isEmpty)
    }

    func test_StaleContext_BlocksBothBeforeAndDuringConfirmation() async throws {
        let app = try await app()
        let plan = try await preview("Bitte alle PNG kopieren", app)
        app.showHelp = true
        await assertRefused(plan, app)
        app.showHelp = false
        app.activeSide = .right
        await assertRefused(plan, app)
        app.activeSide = .left
        app.confirmationOverride = { [weak app] _ in
            app?.right.activeTabID = UUID()
            return true
        }
        await assertRefused(plan, app)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), [])
    }

    func test_StaleFile_SamePathAndSizeReplacementAfterPreviewIsRefused() async throws {
        let app = try await app()
        let plan = try await preview("Copy all PNG files", app)
        let path = source.appendingPathComponent("two.png")
        app.confirmationOverride = { _ in
            do { try Data("changed".utf8).write(to: path, options: .atomic) } catch { XCTFail(error.localizedDescription) }
            return true
        }
        await assertRefused(plan, app)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), [])
    }

    func test_Scope_BlocksLinksMissingTargetsAndUnsupportedContexts() async throws {
        try files.createSymbolicLink(at: source.appendingPathComponent("Alias"), withDestinationURL: destination)
        try files.createSymbolicLink(at: source.appendingPathComponent("temp/link"), withDestinationURL: root)
        let app = try await app()
        let link = try XCTUnwrap(app.left.items.first { $0.name == "Alias" })
        app.left.selection = [link.id]
        for text in ["Copy selection", "Copy folder temp to Test", "Copy folder temp to Missing",
                     "Copy folder ../Source to Test", "Copy all PDFs"] {
            guard case .blocked = await CopilotActions.parse(text, in: app) else { return XCTFail(text) }
        }
        app.left.setSearchIncludesSubfolders(true)
        app.left.searchQuery = "one"
        XCTAssertFalse(CopilotActions.context(app).isAvailable)
        app.left.clearSearch()
        app.left.currentURL = try XCTUnwrap(URL(string: "archive://synthetic/items"))
        XCTAssertFalse(CopilotActions.context(app).isAvailable)
        guard case .blocked = await CopilotActions.prepare(.refresh, argument: "", in: app) else {
            return XCTFail("An archive panel must not be used by Copilot")
        }
    }

    func test_FolderCopy_AmbiguousTargetNamesRejectEvenWithOnlyOneMatchingSource() async throws {
        let app = try await app()
        let other = root.appendingPathComponent("Other/Test", isDirectory: true)
        try files.createDirectory(at: other.appendingPathComponent("temp"), withIntermediateDirectories: true)
        app.left.currentURL = other
        await app.left.load()
        guard case .blocked = await CopilotActions.parse("Kopiere den Ordner temp nach Test", in: app) else {
            return XCTFail("Both panel names match the requested destination")
        }
    }

    func test_Compare_UsesQuickComparisonAndSelectionChangesInvalidatePendingActions() async throws {
        let app = try await app()
        let select = try await preview("Select all", app)
        let compare = try await preview("Compare folders", app)
        _ = try await CopilotActions.execute(compare, in: app)
        XCTAssertTrue(app.left.isComparing)
        XCTAssertFalse(app.left.selection.isEmpty)
        await assertRefused(select, app)
    }

    func test_LocalContext_ForModelRequestRejectsStalePanelsAndRootLinks() async throws {
        let app = try await app()
        let context = CopilotActions.context(app)
        try await CopilotActions.validateLocal(context, in: app)
        app.right.activeTabID = UUID()
        do {
            try await CopilotActions.validateLocal(context, in: app)
            XCTFail("A different tab must invalidate a pending request")
        } catch { XCTAssertFalse(app.isFileOperationActive) }
        let link = root.appendingPathComponent("linked", isDirectory: false)
        try files.createSymbolicLink(at: link, withDestinationURL: destination)
        app.right.currentURL = link
        await app.right.load()
        do {
            try await CopilotActions.validateLocal(CopilotActions.context(app), in: app)
            XCTFail("A linked root cannot act as a local folder")
        } catch { XCTAssertFalse(app.isFileOperationActive) }
    }

    func test_PanelCommands_SearchRefreshAndCancelledNewFolderUseTheActivePanel() async throws {
        let app = try await app()
        app.activeSide = .right
        let previous = app.right.searchFocusRequest
        let search = try await preview("Search", app)
        _ = try await CopilotActions.execute(search, in: app)
        XCTAssertNotEqual(previous, app.right.searchFocusRequest)
        let prompted = expectation(description: "Name requested by F7")
        app.promptOverride = { _, _, preset in
            XCTAssertEqual(preset, String(localized: "New Folder"))
            prompted.fulfill()
            return nil
        }
        let folder = try await preview("Neuer Ordner", app)
        _ = try await CopilotActions.execute(folder, in: app)
        await fulfillment(of: [prompted], timeout: 3)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), [])
        let leftGeneration = app.left.loadGeneration
        let rightGeneration = app.right.loadGeneration
        let refresh = try await preview("Refresh", app)
        _ = try await CopilotActions.execute(refresh, in: app)
        try await waitForTransfer(app)
        XCTAssertEqual(app.left.loadGeneration, leftGeneration)
        XCTAssertGreaterThan(app.right.loadGeneration, rightGeneration)
    }

    func test_Catalog_AllActionsPrepareLocallyOnlyFiveUseDirectMode() async throws {
        let app = try await app()
        app.left.navigate(to: source.appendingPathComponent("temp", isDirectory: true))
        try await waitForTransfer(app)
        app.left.navigate(to: source)
        try await waitForTransfer(app)
        app.left.navigate(to: root)
        try await waitForTransfer(app)
        app.left.goBack()
        try await waitForTransfer(app)
        XCTAssertNotNil(app.left.backURL)
        XCTAssertNotNil(app.left.forwardURL)
        let mark = try XCTUnwrap(app.left.items.first { $0.name == "temp" })
        app.left.setSelection([mark.id])
        let directSet: Set<CopilotAction> = [.copy, .move, .markMask, .packZip, .newFolder]
        XCTAssertEqual(CopilotAction.allCases.count, 32)
        let file = try XCTUnwrap(app.left.items.first { $0.name == "one.txt" })
        for action in CopilotAction.allCases {
            app.left.setSelection([[.viewFile, .editFile, .renameFile].contains(action) ? file.id : mark.id])
            let unchanged = CopilotActions.context(app)
            let argument = action == .newFolder ? "Example" : action == .markMask ? "*.png" : ""
            let plan = try await preview(action, app, argument: argument, direct: true)
            XCTAssertEqual(plan.direct, directSet.contains(action), "\(action)")
            XCTAssertEqual(plan.action, action)
            XCTAssertEqual(plan.argument, argument)
            XCTAssertFalse(plan.detail.isEmpty)
            XCTAssertFalse(plan.title.isEmpty)
            XCTAssertEqual(CopilotActions.context(app), unchanged)
        }
        XCTAssertFalse(files.fileExists(atPath: source.appendingPathComponent("Example").path))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), [])
    }

    func test_DirectTransfer_HonorsDirectionAndSkipsOnlyTheExtraConfirmation() async throws {
        let app = try await app()
        let marked = try XCTUnwrap(app.left.items.first { $0.name == "one.txt" })
        app.left.setSelection([marked.id])
        guard case .blocked = await CopilotActions.parse("Kopiere die Markierung nach links", in: app, direct: true) else {
            return XCTFail("Cannot transfer into the active source")
        }
        guard case .ready(let copy) = await CopilotActions.parse("Kopiere die Markierung nach rechts", in: app, direct: true) else {
            return XCTFail("Expected a direct transfer")
        }
        XCTAssertTrue(copy.direct)
        XCTAssertEqual(copy.title, String(localized: "Copy"))
        XCTAssertTrue(copy.detail.contains(source.path))
        XCTAssertTrue(copy.detail.contains(destination.path))
        let move = try await preview(.move, app, direct: true)
        _ = try await CopilotActions.execute(copy, in: app)
        XCTAssertTrue(app.isFileOperationActive)
        guard case .blocked = await CopilotActions.prepare(.refresh, argument: "", in: app) else {
            return XCTFail("Parallel operations must be blocked")
        }
        try await waitForTransfer(app)
        await assertRefused(move, app)
        app.left.setSelection([try XCTUnwrap(app.left.items.first { $0.name == "two.png" }).id])
        let next = try await preview(.move, app, direct: true)
        _ = try await CopilotActions.execute(next, in: app)
        try await waitForTransfer(app)
        XCTAssertTrue(files.fileExists(atPath: marked.url.path))
        XCTAssertFalse(files.fileExists(atPath: source.appendingPathComponent("two.png").path))
        XCTAssertEqual(Set(try files.contentsOfDirectory(atPath: destination.path)), ["one.txt", "two.png"])
    }

    func test_DirectFolder_RequiresFreeVisibleNameAndUsesActiveDirectory() async throws {
        try files.createSymbolicLink(at: destination.appendingPathComponent("Reserved"),
                                     withDestinationURL: root.appendingPathComponent("Gone"))
        let app = try await app()
        app.activeSide = .right
        for name in ["", ".", "..", ".secret", "a/b", "Reserved", "test\nfolder", "folder\u{202E}txt"] {
            guard case .blocked = await CopilotActions.prepare(.newFolder, argument: name, in: app, direct: true) else {
                return XCTFail("Invalid or occupied name: \(name)")
            }
        }
        guard case .blocked = await CopilotActions.prepare(.markMask, argument: "", in: app, direct: true) else {
            return XCTFail("An empty mask is never executable")
        }
        guard case .ready(let create) = await CopilotActions.parse("Erstelle den Ordner Bilder", in: app, direct: true) else {
            return XCTFail("Expected folder creation")
        }
        XCTAssertEqual(create.argument, "Bilder")
        XCTAssertFalse(create.fromLeft)
        _ = try await CopilotActions.execute(create, in: app)
        try await waitForTransfer(app)
        XCTAssertTrue(files.fileExists(atPath: destination.appendingPathComponent("Bilder").path))
        XCTAssertFalse(files.fileExists(atPath: source.appendingPathComponent("Bilder").path))
        guard case .blocked = await CopilotActions.prepare(.newFolder, argument: "Bilder", in: app, direct: true) else {
            return XCTFail("Do not reuse an occupied folder or silently add a suffix")
        }
    }

    func test_NameDialogs_RevalidateFolderAndZipAfterEditing() async throws {
        let app = try await app()
        let folder = try await preview(.newFolder, app, argument: "Preset")
        app.promptOverride = { _, _, preset in
            XCTAssertEqual(preset, "Preset")
            return "../outside"
        }
        await assertRefused(folder, app)
        XCTAssertFalse(files.fileExists(atPath: root.appendingPathComponent("outside").path))
        app.promptOverride = { _, _, _ in "Edited" }
        _ = try await CopilotActions.execute(folder, in: app)
        try await waitForTransfer(app)
        XCTAssertTrue(files.fileExists(atPath: source.appendingPathComponent("Edited").path))
        let item = try XCTUnwrap(app.left.items.first { $0.name == "one.txt" })
        app.left.setSelection([item.id])
        let zip = try await preview(.packZip, app)
        app.promptOverride = { [weak app] _, _, preset in
            XCTAssertEqual(preset, "one.zip")
            app?.left.clearSelection()
            return "Archive"
        }
        await assertRefused(zip, app)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), [])
        app.left.setSelection([item.id])
        let renamed = try await preview(.packZip, app)
        app.promptOverride = { _, _, _ in "Archive" }
        _ = try await CopilotActions.execute(renamed, in: app)
        try await waitForTransfer(app)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), ["Archive.zip"])
    }

    func test_DirectZIP_KeepsExtensionAndRejectsNestedLinksAndOccupiedNames() async throws {
        try files.createSymbolicLink(at: source.appendingPathComponent("temp/link"), withDestinationURL: destination)
        let app = try await app()
        let folder = try XCTUnwrap(app.left.items.first { $0.name == "temp" })
        app.left.setSelection([folder.id])
        guard case .blocked = await CopilotActions.prepare(.packZip, argument: "", in: app, direct: true) else {
            return XCTFail("No links inside an approved ZIP tree")
        }
        let item = try XCTUnwrap(app.left.items.first { $0.name == "one.txt" })
        app.left.setSelection([item.id])
        let zip = try await preview(.packZip, app, direct: true)
        XCTAssertTrue(zip.detail.contains("one.txt.zip"))
        _ = try await CopilotActions.execute(zip, in: app)
        try await waitForTransfer(app)
        let archive = destination.appendingPathComponent("one.txt.zip")
        XCTAssertEqual(try Data(contentsOf: archive).prefix(2), Data("PK".utf8))
        app.left.setSelection([item.id])
        guard case .blocked = await CopilotActions.prepare(.packZip, argument: "", in: app, direct: true) else {
            return XCTFail("The confirmed ZIP name must be free")
        }
    }

    func test_RenamePreview_BindsEachSourceBeforeTheDialogConfirms() async throws {
        let app = try await app()
        let item = try XCTUnwrap(app.left.items.first { $0.name == "one.txt" })
        app.left.setSelection([item.id])
        let rename = try await preview(.multiRename, app)
        XCTAssertNotNil(rename.itemIdentity(item.url))
        XCTAssertNil(rename.itemIdentity(source.appendingPathComponent("two.png")))
        try await rename.validateRename()
        try Data("changed".utf8).write(to: item.url, options: .atomic)
        do {
            try await rename.validateRename()
            XCTFail("A replacement must not inherit the previous identity")
        } catch { XCTAssertFalse(app.isFileOperationActive) }
    }

    func test_SwapAndHistory_KeepInactiveTabsAndPreviewTheActualDestination() async throws {
        let app = try await app()
        let initialTab = try XCTUnwrap(app.left.tabs.first)
        let duplicate = try await preview(.newTab, app)
        _ = try await CopilotActions.execute(duplicate, in: app)
        try await waitForTransfer(app)
        XCTAssertEqual(app.left.tabs.count, 2)
        XCTAssertNotEqual(initialTab.id, app.left.activeTabID)
        XCTAssertEqual(app.left.currentURL, source)
        let swap = try await preview(.swapTabs, app)
        _ = try await CopilotActions.execute(swap, in: app)
        try await waitForTransfer(app)
        XCTAssertEqual(app.left.tabs.first, initialTab)
        XCTAssertEqual(app.left.currentURL, destination)
        XCTAssertEqual(app.right.currentURL, source)
        XCTAssertEqual(app.right.backURL, destination)
        for (action, expected) in [(CopilotAction.back, source), (.forward, destination), (.up, root!)] {
            let navigation = try await preview(action, app)
            XCTAssertEqual(navigation.detail, expected.path)
            _ = try await CopilotActions.execute(navigation, in: app)
            try await waitForTransfer(app)
            XCTAssertEqual(app.left.currentURL.path, expected.path)
        }
        XCTAssertEqual(app.left.tabs.first, initialTab)
    }

    func test_History_BlocksLinksAndReplacementsAtTheRememberedPath() async throws {
        let app = try await app()
        let start = source
        app.left.navigate(to: root)
        try await waitForTransfer(app)
        let back = try await preview(.back, app)
        try files.moveItem(at: start, to: root.appendingPathComponent("former"))
        try files.createSymbolicLink(at: start, withDestinationURL: destination)
        await assertRefused(back, app)
        guard case .blocked = await CopilotActions.prepare(.back, argument: "", in: app) else {
            return XCTFail("Never navigate to a linked history entry")
        }
        XCTAssertEqual(app.left.currentURL.path, root.path)
    }

    func test_Mirror_UsesNamedSideAndQuickCopyNeedsCompleteSelectionInDistinctFolders() async throws {
        let app = try await app()
        let item = try XCTUnwrap(app.left.items.first { $0.name == "one.txt" })
        XCTAssertFalse(CopilotActions.context(app).canQuickCopy)
        app.left.selection = [item.id, "__parent__"]
        XCTAssertFalse(CopilotActions.context(app).canQuickCopy)
        app.left.setSelection([item.id])
        XCTAssertTrue(CopilotActions.context(app).canQuickCopy)
        app.activeSide = .right
        let mirror = try await preview(.showFolderRight, app)
        XCTAssertTrue(mirror.fromLeft)
        _ = try await CopilotActions.execute(mirror, in: app)
        try await waitForTransfer(app)
        XCTAssertEqual(app.right.currentURL, source)
        app.activeSide = .left
        XCTAssertFalse(CopilotActions.context(app).canQuickCopy)
        app.right.goBack()
        try await waitForTransfer(app)
        let reverse = try await preview(.showFolderLeft, app)
        XCTAssertFalse(reverse.fromLeft)
        _ = try await CopilotActions.execute(reverse, in: app)
        try await waitForTransfer(app)
        XCTAssertEqual(app.left.currentURL, destination)
    }

    func test_Sort_UsesTheActiveTabAndChangesInvalidateOtherPreviews() async throws {
        let app = try await app()
        let old = try await preview(.sortName, app)
        let keys: [(CopilotAction, PanelSortKey)] = [(.sortSize, .size), (.sortDate, .modificationDate),
                                                     (.sortExtension, .fileType), (.sortName, .name), (.sortName, .name)]
        for (action, key) in keys {
            let sort = try await preview(action, app)
            _ = try await CopilotActions.execute(sort, in: app)
            XCTAssertEqual(app.left.sortKey, key)
            XCTAssertEqual(app.left.tabs.first?.sortKey, key)
            XCTAssertEqual(app.right.sortKey, .name)
            XCTAssertTrue(app.right.sortAscending)
        }
        XCTAssertFalse(app.left.sortAscending)
        await assertRefused(old, app)
    }

    func test_HiddenActions_SetBothListingsAndRepeatedRequestsKeepTheSameState() async throws {
        try Data("right".utf8).write(to: destination.appendingPathComponent(".other.txt"))
        let app = try await app()
        let defaults = try XCTUnwrap(settings)
        let listings = [(app.left, ".one.png"), (app.right, ".other.txt")]
        for (panel, name) in listings {
            XCTAssertFalse(panel.items.contains { $0.name == name })
        }

        for (command, visible) in [("Zeige versteckte Dateien an.", true), ("Hide hidden files", false)] {
            let plan = try await preview(command, app)
            XCTAssertEqual(plan.action, visible ? .showHidden : .hideHidden)
            XCTAssertNotEqual(app.showHidden, visible)
            _ = try await CopilotActions.execute(plan, in: app)
            try await waitForTransfer(app)
            XCTAssertEqual(app.showHidden, visible)
            XCTAssertEqual(defaults.object(forKey: "SudoCommander.ShowHidden") as? Bool, visible)
            for (panel, name) in listings {
                XCTAssertEqual(panel.showHidden, visible)
                XCTAssertEqual(panel.items.contains { $0.name == name }, visible)
            }
            await assertRefused(plan, app)
            let unchanged = CopilotActions.context(app)
            let repeated = try await preview(command, app)
            _ = try await CopilotActions.execute(repeated, in: app)
            XCTAssertEqual(CopilotActions.context(app), unchanged)
        }
    }

    func test_SearchModes_DiscardOldQueryBeforeSwitchingAndRejectFilteredSync() async throws {
        let app = try await app()
        let quick = try await preview(.quickFilter, app)
        _ = try await CopilotActions.execute(quick, in: app)
        XCTAssertFalse(app.left.searchIncludesSubfolders)
        XCTAssertFalse(app.left.searchInContent)
        app.left.searchQuery = "one"
        for action in [CopilotAction.compare, .sync] {
            guard case .blocked = await CopilotActions.prepare(action, argument: "", in: app) else {
                return XCTFail("Filtered listings must not start \(action)")
            }
        }
        let search = try await preview(.search, app)
        _ = try await CopilotActions.execute(search, in: app)
        XCTAssertTrue(app.left.searchIncludesSubfolders)
        XCTAssertFalse(app.left.searchInContent)
        XCTAssertTrue(app.left.searchQuery.isEmpty)
        XCTAssertFalse(app.left.isRecursiveSearchActive)
    }

    func test_Sync_OnlyOpensAnIndependentLocalPlanWithTheActiveDirection() async throws {
        let app = try await app()
        app.activeSide = .right
        let sync = try await preview(.sync, app, direct: true)
        XCTAssertFalse(sync.direct)
        _ = try await CopilotActions.execute(sync, in: app)
        let dialog = try XCTUnwrap(app.syncRequest)
        XCTAssertTrue(dialog.syncToLeft)
        XCTAssertFalse(dialog.syncToRight)
        XCTAssertFalse(app.isFileOperationActive)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: destination.path), [])
        dialog.cancel()
        app.syncRequest = nil
        app.right.navigate(to: root)
        try await waitForTransfer(app)
        guard case .blocked = await CopilotActions.prepare(.sync, argument: "", in: app) else {
            return XCTFail("Nested folders cannot be synchronized")
        }
    }
}

extension CopilotActionsTests {
    func test_TypedNavigation_OpensChildGoesUpAndAcceptsPathsInTheActiveTab() async throws {
        let child = source.appendingPathComponent("Versuch", isDirectory: true)
        let nested = child.appendingPathComponent("März 2026", isDirectory: true)
        try files.createDirectory(at: nested, withIntermediateDirectories: true)
        let app = try await app(reversed: true)
        app.activate(.right)
        let tab = app.right.activeTabID
        let paths = [
            ("wechsle in den Ordner Versuch", child),
            ("aus Ordner herauswechseln", source),
            ("In Pfad „Versuch/März 2026“ wechseln", nested),
            ("cd ..", child),
            ("Go back", nested),
            ("cd ../..", source),
            ("Enter folder Versuch", child),
            ("Leave this folder", source),
            ("Go to ./Versuch/März 2026", nested),
            ("Wechsle zu ../../", source),
            ("Go to path \"\(nested.path)\"", nested)
        ]
        for (command, target) in paths {
            let from = app.right.currentURL
            let change = try await preview(command, app)
            // The test volume can expose its temporary directory under /var
            // while an absolute user path refers to the same folder under /private/var.
            let expected = try files.attributesOfItem(atPath: target.path)
            let proposed = try files.attributesOfItem(atPath: change.detail)
            for key in [FileAttributeKey.systemNumber, .systemFileNumber] {
                XCTAssertEqual(try XCTUnwrap(proposed[key] as? NSNumber), try XCTUnwrap(expected[key] as? NSNumber))
            }
            XCTAssertEqual(app.right.currentURL, from)
            _ = try await CopilotActions.execute(change, in: app)
            try await waitForTransfer(app)
            XCTAssertEqual(app.right.currentURL.path, change.detail)
            XCTAssertEqual(app.right.activeTabID, tab)
            XCTAssertEqual(app.left.currentURL, destination)
        }
    }

    func test_TypedNavigation_BlocksSubstitutionsInvalidTargetsAndLinkAncestors() async throws {
        let link = source.appendingPathComponent("Alias")
        try files.createSymbolicLink(at: link, withDestinationURL: source)
        let app = try await app()
        for text in ["In Ordner Missing wechseln", "Go to one.txt", "cd Alias", "cd Alias/temp", "cd Alias/../temp",
                     "Wechsle in Pfad smb://invalid/share", "cd //invalid/share", "cd tmp; ls"] {
            guard case .blocked = await CopilotActions.parse(text, in: app) else { return XCTFail(text) }
        }
        let change = try await preview("Go to temp", app)
        let folder = source.appendingPathComponent("temp")
        try files.moveItem(at: folder, to: root.appendingPathComponent("old"))
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        await assertRefused(change, app)
        XCTAssertEqual(app.left.currentURL, source)
        XCTAssertNil(app.left.backURL)
    }

    func test_OpenFolder_UsesOneMarkedFolderOrCursorAndRejectsChangedRows() async throws {
        let app = try await app()
        let child = try XCTUnwrap(app.left.items.first { $0.name == "temp" })
        let file = try XCTUnwrap(app.left.items.first { $0.name == "one.txt" })
        app.left.setCursor(child.id)
        let menu = try await preview(.openFolder, app, direct: true)
        XCTAssertFalse(menu.direct)
        XCTAssertEqual(menu.detail, child.url.path)
        app.left.setCursor(file.id)
        await assertRefused(menu, app)
        for selection: Set<FileItem.ID> in [[], [child.id, file.id], [file.id], ["__parent__"]] {
            app.left.setSelection(selection)
            guard case .blocked = await CopilotActions.parse("In Ordner wechseln", in: app) else { return XCTFail("No single folder") }
        }
        app.left.setSelection([child.id])
        let marked = try await preview("Open the selected folder", app)
        _ = try await CopilotActions.execute(marked, in: app)
        try await waitForTransfer(app)
        XCTAssertEqual(app.left.currentURL.path, child.url.path)
    }

    func test_TypedNavigation_UsesTheRealParentOfSystemAliases() async throws {
        let app = try await app()
        let temporary = try await preview("cd /tmp", app)
        XCTAssertEqual(temporary.detail, "/private/tmp")
        let folder = try await preview("cd /var/folders", app)
        XCTAssertEqual(folder.detail, "/private/var/folders")
        XCTAssertEqual(app.left.currentURL, source)
    }

    func test_TypedNavigation_LocalGrammarPreservesFolderNamesAndDistinguishesHistory() {
        for phrase in ["wechsle in den Ordner Versuch", "Wechsel in den Ordner Versuch.", "In den Ordner Versuch wechseln",
                       "Wechsele in Versuch", "Öffne den Ordner „Versuch“.", "In Pfad Versuch wechseln", "Go into Versuch",
                       "Bitte, wechsle in den Ordner Versuch", "Bitte\twechsle in den Ordner Versuch", "Zum Versuch wechseln",
                       "Please open the folder Versuch", "Enter folder Versuch"] {
            XCTAssertEqual(CopilotParser.parse(phrase), .navigate("Versuch"), phrase)
        }
        for phrase in ["aus dem Ordner herauswechseln", "Raus aus dem Ordner", "Geh eine Ebene höher",
                       "Wechsle in den übergeordneten Ordner", "Go out of the folder", "Go to parent folder", "..", "cd .."] {
            XCTAssertEqual(CopilotParser.parse(phrase), .action(.up), phrase)
        }
        for path in ["~/Downloads", "~", "/Users/Shared", "../Folder with spaces", "./Archive", "/"] {
            XCTAssertEqual(CopilotParser.parse(path), .navigate(path))
            XCTAssertEqual(CopilotParser.parse("Wechsle in Pfad \(path)"), .navigate(path))
        }
        XCTAssertEqual(CopilotParser.parse("Zurück"), .action(.back))
        XCTAssertEqual(CopilotParser.parse("cd Test."), .navigate("Test."))
        XCTAssertEqual(CopilotParser.parse("\"/Users/Shared/Mein Ordner\""), .navigate("/Users/Shared/Mein Ordner"))
        XCTAssertEqual(CopilotParser.parse("Versuch/März 2026"), .navigate("Versuch/März 2026"))
        XCTAssertEqual(CopilotParser.parse("'~/Downloads'"), .navigate("~/Downloads"))
        XCTAssertEqual(CopilotParser.parse("Öffne „Bilder und Videos“"), .navigate("Bilder und Videos"))
        for phrase in ["cd ~anderer", "cd //server/path", "smb://invalid/share", "cd *.png", "cd \u{202e}Ordner",
                       "go to ~/one and then copy", "in Pfad ~/A wechseln und kopiere alle PDFs", "\"~/Unvollständig",
                       "Kannst du bitte in den Ordner Versuch wechseln und zeige die Dateien?"] {
            XCTAssertEqual(CopilotParser.parse(phrase), .invalidNavigation, phrase)
        }
    }
}
