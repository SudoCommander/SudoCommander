import XCTest
@testable import SudoCommander

@MainActor
final class CopilotRenameTests: XCTestCase {
    private let files = FileManager.default
    private var app: AppViewModel!
    private var folder: URL!
    private var root: URL!
    private var suite: String!

    override func setUp() async throws {
        suite = "CopilotRenameTests-" + UUID().uuidString
        root = files.temporaryDirectory.appendingPathComponent(suite)
        folder = root.appendingPathComponent("Source", isDirectory: true)
        let target = root.appendingPathComponent("Other", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try files.createDirectory(at: target, withIntermediateDirectories: true)
        for name in ["Alpha.txt", "Beta.txt", "Gamma.tar.gz"] {
            try Data(name.utf8).write(to: folder.appendingPathComponent(name))
        }
        let persistence = PanelTabsPersistence(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let left = PanelViewModel(side: .left, fallbackURL: folder, showHidden: false, persistence: persistence)
        let right = PanelViewModel(side: .right, fallbackURL: target, showHidden: false, persistence: persistence)
        app = AppViewModel(testingLeft: left, right: right)
        app.errorPresenterOverride = { error in XCTFail(error.localizedDescription) }
        await left.load()
        await right.load()
        app.activate(.left)
        left.selection = Set(left.items.filter { !$0.isParentEntry }.map(\.id))
    }

    override func tearDown() async throws {
        app.copilotRenameRequest = nil
        app = nil
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try files.removeItem(at: root)
    }

    private func dialog() async throws -> CopilotRenameRequest {
        let result = await CopilotActions.prepare(.multiRename, argument: "", in: app, direct: true)
        guard case .ready(let preview) = result else { throw CopilotRenameRequest.stale }
        XCTAssertFalse(preview.direct)
        _ = try await CopilotActions.execute(preview, in: app)
        return try XCTUnwrap(app.copilotRenameRequest)
    }

    private func assertOriginals(line: UInt = #line) throws {
        for name in ["Alpha.txt", "Beta.txt", "Gamma.tar.gz"] {
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name)), Data(name.utf8), line: line)
        }
    }

    func test_Rename_RequiresSeparateDialogAndUsesOnlyPreviewedNames() async throws {
        let request = try await dialog()
        XCTAssertTrue(app.commandsBlockedBySheet)
        XCTAssertFalse(app.handleKey(.tab))
        XCTAssertEqual(app.activeSide, .left)
        let rule = CopilotRenameRule(prefix: "Foto_", suffix: "_DE", find: "Beta", replacement: "Mai", numbered: true, first: 3)
        let expected = ["Foto_03_Alpha_DE.txt", "Foto_04_Mai_DE.txt", "Foto_05_Gamma_DE.tar.gz"]
        XCTAssertEqual(request.rows(for: rule).map(\.target), expected)
        let count = try await request.validate(rule)
        XCTAssertEqual(count, 3)
        try assertOriginals()
        app.confirmCopilotRename(request, rule: rule)
        XCTAssertNil(app.copilotRenameRequest)
        for _ in 0..<300 where app.isFileOperationActive {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(app.isFileOperationActive)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path).sorted(), expected)
        for (old, name) in zip(request.items, expected) {
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name)), Data(old.name.utf8))
        }
        app.confirmCopilotRename(request, rule: CopilotRenameRule(prefix: "other_"))
        XCTAssertFalse(app.isFileOperationActive)
    }

    func test_Rename_RejectsConflictsInvalidComponentsAndDanglingLinksBeforeAnyWrite() async throws {
        try files.createSymbolicLink(at: folder.appendingPathComponent("X_Beta.txt"),
                                    withDestinationURL: root.appendingPathComponent("gone"))
        await app.left.load()
        app.left.selection = Set(app.left.items.filter { $0.kind == .regularFile }.map(\.id))
        let request = try await dialog()
        for rule in [CopilotRenameRule(prefix: "X_"), CopilotRenameRule(prefix: "../"),
                     CopilotRenameRule(find: "Beta", replacement: "Alpha"),
                     CopilotRenameRule(prefix: String(repeating: "ä", count: 128))] {
            do {
                _ = try await request.run(rule) { _ in XCTFail("No rename should have started") }
                XCTFail("Conflicting targets must be rejected")
            } catch { try assertOriginals() }
        }
        XCTAssertFalse(files.fileExists(atPath: folder.appendingPathComponent("X_Alpha.txt").path))
    }

    func test_Rename_SuffixCannotGiveAnExtensionlessFileANewExtension() async throws {
        let readme = folder.appendingPathComponent("README")
        let contents = Data("original".utf8)
        try contents.write(to: readme)
        await app.left.load()
        app.left.selection = Set(app.left.items.filter { $0.kind == .regularFile }.map(\.id))
        let request = try await dialog()
        let count = try await request.validate(CopilotRenameRule(suffix: "_copy"))
        XCTAssertEqual(count, 4)
        let rule = CopilotRenameRule(suffix: ".txt")
        do {
            _ = try await request.validate(rule)
            XCTFail("The preview must reject adding an extension to README")
        } catch is FileOperationError {}
        do {
            _ = try await request.run(rule) { _ in XCTFail("The entire batch must stop before its first write") }
            XCTFail("The batch changed a file extension")
        } catch is FileOperationError {}
        try assertOriginals()
        XCTAssertEqual(try Data(contentsOf: readme), contents)
        XCTAssertFalse(files.fileExists(atPath: folder.appendingPathComponent("README.txt").path))
    }

    func test_Rename_ChangedPanelOrCancelledSheetCannotBeReused() async throws {
        let cancelled = try await dialog()
        app.copilotRenameRequest = nil
        app.confirmCopilotRename(cancelled, rule: CopilotRenameRule(prefix: "X_"))
        XCTAssertFalse(app.isFileOperationActive)
        let second = try await dialog()
        app.left.selection = []
        app.confirmCopilotRename(second, rule: CopilotRenameRule(prefix: "Y_"))
        XCTAssertFalse(app.isFileOperationActive)
        XCTAssertNil(app.copilotRenameRequest)
        try assertOriginals()
    }

    func test_Rename_ConcurrentSourceEditAfterPreflightStopsAtChangedFile() async throws {
        let request = try await dialog()
        let beta = folder.appendingPathComponent("Beta.txt")
        let changed = Data("updated in place".utf8)
        do {
            _ = try await request.run(CopilotRenameRule(prefix: "X_")) { progress in
                if progress.currentItem == 1 {
                    do {
                        let writer = try FileHandle(forWritingTo: beta)
                        try writer.write(contentsOf: changed)
                        try writer.close()
                    } catch { XCTFail(error.localizedDescription) }
                }
            }
            XCTFail("The changed source was renamed")
        } catch {
            XCTAssertEqual(try Data(contentsOf: beta), changed)
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("X_Alpha.txt")), Data("Alpha.txt".utf8))
            XCTAssertTrue(files.fileExists(atPath: folder.appendingPathComponent("Gamma.tar.gz").path))
        }
    }

    func test_Rename_ReplacedResultStopsBatchWithoutUndoOrSuccess() async throws {
        let request = try await dialog()
        let renamed = folder.appendingPathComponent("X_Alpha.txt")
        let saved = root.appendingPathComponent("saved.txt")
        let replacement = Data("replacement".utf8)
        do {
            _ = try await request.run(CopilotRenameRule(prefix: "X_")) { progress in
                guard progress.currentItem == 1 else { return }
                do {
                    try FileManager.default.moveItem(at: renamed, to: saved)
                    try replacement.write(to: renamed)
                } catch { XCTFail(error.localizedDescription) }
            }
            XCTFail("A changed result cannot be reported as a successful batch")
        } catch let error as FileOperationError {
            let notice = String(localized: "The result could not be verified. Check the affected paths before continuing.")
            XCTAssertTrue(error.localizedDescription.contains(notice))
            XCTAssertTrue(error.localizedDescription.contains("X_Alpha.txt"))
        }
        XCTAssertEqual(try Data(contentsOf: saved), Data("Alpha.txt".utf8))
        XCTAssertEqual(try Data(contentsOf: renamed), replacement)
        XCTAssertFalse(files.fileExists(atPath: folder.appendingPathComponent("Alpha.txt").path))
        for name in ["Beta.txt", "Gamma.tar.gz"] {
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name)), Data(name.utf8))
        }
    }

    func test_Rename_ConcurrentTargetCreationAfterPreflightNeverOverwrites() async throws {
        let request = try await dialog()
        let rule = CopilotRenameRule(prefix: "X_")
        let foreign = folder.appendingPathComponent("X_Beta.txt")
        do {
            _ = try await request.run(rule) { progress in
                if progress.currentItem == 1 { try? Data("foreign".utf8).write(to: foreign) }
            }
            XCTFail("Late collision must stop the batch")
        } catch {
            XCTAssertEqual(try Data(contentsOf: foreign), Data("foreign".utf8))
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("X_Alpha.txt")), Data("Alpha.txt".utf8))
            for name in ["Beta.txt", "Gamma.tar.gz"] {
                XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name)), Data(name.utf8))
            }
        }
    }
}
