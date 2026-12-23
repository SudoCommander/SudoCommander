import XCTest
import AppKit
@testable import SudoCommander

/// Dropping files onto a folder row: the folder is
/// the destination; a drop copies, ⌘ at drop time moves; several files at once.
@MainActor
final class DropOntoFolderTests: XCTestCase {

    private var root: URL!
    private var folder: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DropOntoFolderTests-\(UUID().uuidString)")
        folder = root.appendingPathComponent("3.2")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["a.md", "b.md"] {
            try Data(name.utf8).write(to: root.appendingPathComponent(name))
        }
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func app() -> AppViewModel {
        let suite = "DropOntoFolderTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let persistence = PanelTabsPersistence(defaults: defaults)
        let left = PanelViewModel(side: .left, fallbackURL: root, showHidden: false,
                                  persistence: persistence)
        let right = PanelViewModel(side: .right, fallbackURL: root, showHidden: false,
                                   persistence: persistence)
        return AppViewModel(testingLeft: left, right: right)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(condition(), "Condition not reached in time")
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private var sources: [URL] { ["a.md", "b.md"].map { root.appendingPathComponent($0) } }

    // MARK: - App flow

    func test_DropSeveralFilesOnFolder_CopiesIntoFolder() async throws {
        let app = app()
        app.copyDroppedFiles(sources, to: .left, folder: folder, move: false)
        try await waitUntil { !app.isFileOperationActive }

        for name in ["a.md", "b.md"] {
            XCTAssertTrue(exists(folder.appendingPathComponent(name)), "\(name) not copied into the folder")
            XCTAssertTrue(exists(root.appendingPathComponent(name)), "\(name) original must stay on copy")
        }
        XCTAssertEqual(app.statusMessage, String(localized: "Copied: \(2) items"))
    }

    func test_DropSeveralFilesOnFolderWithMove_MovesIntoFolder() async throws {
        let app = app()
        app.copyDroppedFiles(sources, to: .left, folder: folder, move: true)
        try await waitUntil { !app.isFileOperationActive }

        for name in ["a.md", "b.md"] {
            XCTAssertTrue(exists(folder.appendingPathComponent(name)), "\(name) not moved into the folder")
            XCTAssertFalse(exists(root.appendingPathComponent(name)), "\(name) original must be gone on move")
        }
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("a.md")), Data("a.md".utf8))
        XCTAssertEqual(app.statusMessage, String(localized: "Moved: \(2) items"))
    }

    /// A move to another volume copies first, so it can have notes like a copy
    /// has. The status line dropped them for a move by drop: the source was
    /// gone, and the note about lost metadata never appeared.
    func test_DropWithMove_AcrossVolumes_ShowsTheOperationNotes() async throws {
        let app = app()
        app.operations.volumeComparison = { _, _ in false }   // treat the folder as another volume
        app.operations.allowCloneFastPath = false
        app.operations.copyMetadata = { _, _ in false }
        app.copyDroppedFiles(sources, to: .left, folder: folder, move: true)
        try await waitUntil { !app.isFileOperationActive }

        for name in ["a.md", "b.md"] {
            XCTAssertTrue(exists(folder.appendingPathComponent(name)), "\(name) not moved")
            XCTAssertFalse(exists(root.appendingPathComponent(name)), "\(name) original must be gone")
        }
        XCTAssertEqual(app.statusMessage, String(localized: "Moved: \(2) items") + " · " + String(localized:
            "Permissions, dates or attributes of \(2) item(s) could not be copied completely: \("a.md, b.md")"))
    }

    func test_DropOnFolderThatAlreadyHoldsTheFile_DoesNothing() async throws {
        let inside = folder.appendingPathComponent("c.md")
        try Data("c".utf8).write(to: inside)
        let app = app()
        app.copyDroppedFiles([inside], to: .left, folder: folder, move: true)

        XCTAssertFalse(app.isFileOperationActive)
        XCTAssertTrue(exists(inside))
        XCTAssertEqual(app.statusMessage, String(localized: "Already in the destination folder – nothing moved"))
    }

    /// A tile from a subfolder (recursive search), dropped onto its own panel, must
    /// not be copied into the panel's folder. The table refuses such a drop; the
    /// tile view passes its source panel instead.
    func test_BackgroundDropFromTheSamePanel_CopiesNothing_FromTheOtherPanel_Copies() async throws {
        let sub = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let dragged = sub.appendingPathComponent("x.md")
        try Data("x".utf8).write(to: dragged)
        let copy = root.appendingPathComponent("x.md")
        let app = app()

        app.copyDroppedFiles([dragged], to: .left, from: .left)
        try await waitUntil { !app.isFileOperationActive }
        XCTAssertFalse(exists(copy), "a drop onto its own panel is no copy request")

        app.copyDroppedFiles([dragged], to: .left, from: .right)
        try await waitUntil { !app.isFileOperationActive }
        XCTAssertTrue(exists(copy), "a drop from the other panel still copies")
        XCTAssertTrue(exists(dragged), "the original stays")
    }

    // MARK: - Server panels

    /// A server folder whose path also exists on this Mac. `.invalid` never
    /// resolves, so nothing can connect anywhere.
    private func serverFolder() throws -> URL {
        try XCTUnwrap(RemoteLocation.url(host: "drop-test.invalid", path: folder.path))
    }

    /// The local copy engine works on `url.path`. For a server URL that is a
    /// local path of the same name, so the engine must refuse such a destination.
    func test_LocalCopyAndMove_RefuseAServerFolderAsDestination() async throws {
        let server = try serverFolder()
        let service = FileOperationService()

        do {
            _ = try await service.copy(urls: sources, to: server)
            XCTFail("copy must refuse a server folder")
        } catch let error as FileOperationError {
            XCTAssertEqual(error.message, String(localized: "The destination is not a local path"))
        }
        do {
            _ = try await service.move(urls: sources, to: server)
            XCTFail("move must refuse a server folder")
        } catch let error as FileOperationError {
            XCTAssertEqual(error.message, String(localized: "The destination is not a local path"))
        }

        for name in ["a.md", "b.md"] {
            XCTAssertFalse(exists(folder.appendingPathComponent(name)),
                           "\(name) landed in the local folder of the same path")
            XCTAssertTrue(exists(root.appendingPathComponent(name)), "\(name) original must stay")
        }
    }

    /// A drop onto a panel that shows a server must not copy into the local
    /// folder of the same path; the status line points to F5.
    func test_DropOntoServerPanel_CopiesNothing_AndPointsToF5() async throws {
        let app = app()
        app.right.currentURL = try serverFolder()

        for move in [false, true] {
            app.copyDroppedFiles(sources, to: .right, move: move, from: .left)
            try await waitUntil { !app.isFileOperationActive }

            for name in ["a.md", "b.md"] {
                XCTAssertFalse(exists(folder.appendingPathComponent(name)),
                               "\(name) landed in the local folder of the same path (move: \(move))")
                XCTAssertTrue(exists(root.appendingPathComponent(name)), "\(name) original must stay")
            }
            XCTAssertEqual(app.statusMessage,
                           String(localized: "Dropping onto a server is not available yet — use F5 to copy"))
        }
    }

    // MARK: - Policy

    func test_WantsMove_WithCommandButNotOption() {
        XCTAssertTrue(FolderDropPolicy.wantsMove(.command))
        XCTAssertTrue(FolderDropPolicy.wantsMove([.command, .shift]))
        XCTAssertTrue(FolderDropPolicy.wantsMove([.command, .capsLock]))
        XCTAssertFalse(FolderDropPolicy.wantsMove([]))
        XCTAssertFalse(FolderDropPolicy.wantsMove(.shift))
        XCTAssertFalse(FolderDropPolicy.wantsMove(.option))
        XCTAssertFalse(FolderDropPolicy.wantsMove([.command, .option]), "⌘⌥ is the alias gesture")
    }

    func test_MoveRequested_FromKeyboardOrSystemNarrowedMask() {
        let all: NSDragOperation = [.copy, .move, .generic]
        XCTAssertFalse(FolderDropPolicy.moveRequested(held: [], sourceMask: all))
        XCTAssertTrue(FolderDropPolicy.moveRequested(held: .command, sourceMask: all))
        // Stale keyboard state, but the system narrowed the mask for a held ⌘.
        XCTAssertTrue(FolderDropPolicy.moveRequested(held: [], sourceMask: .generic))
        XCTAssertTrue(FolderDropPolicy.moveRequested(held: [], sourceMask: [.move, .generic]))
        // ⌥ narrows to copy: stays a copy.
        XCTAssertFalse(FolderDropPolicy.moveRequested(held: [], sourceMask: .copy))
    }

    func test_KeyboardStateFlags_MapToModifierFlags() {
        let flags = FolderDropPolicy.modifierFlags([.maskCommand, .maskNonCoalesced])
        XCTAssertEqual(flags, .command)
        XCTAssertTrue(FolderDropPolicy.wantsMove(flags))
        XCTAssertEqual(FolderDropPolicy.modifierFlags([.maskCommand, .maskShift]), [.command, .shift])
        XCTAssertFalse(FolderDropPolicy.wantsMove(FolderDropPolicy.modifierFlags(.maskShift)))
        XCTAssertEqual(FolderDropPolicy.modifierFlags(.maskAlternate), .option)
    }

    func test_MoveBadge_KeepsIconSize() {
        let icon = NSImage(size: NSSize(width: 16, height: 16))
        XCTAssertEqual(FolderDropPolicy.moveBadged(icon).size, icon.size)
    }

    func test_Feedback_CopyByDefault_MoveOnlyWithSourceConsent() {
        let all: NSDragOperation = [.copy, .move, .generic]
        XCTAssertEqual(FolderDropPolicy.feedback(wantsMove: false, sourceMask: all), .copy)
        XCTAssertEqual(FolderDropPolicy.feedback(wantsMove: true, sourceMask: all), .move)
        XCTAssertEqual(FolderDropPolicy.feedback(wantsMove: true, sourceMask: .generic), .generic)
        XCTAssertEqual(FolderDropPolicy.feedback(wantsMove: true, sourceMask: .copy), [])
        XCTAssertEqual(FolderDropPolicy.feedback(wantsMove: false, sourceMask: .move), [])
    }

    func test_TargetFolder_RejectsDraggedFolderAndNonLocalURLs() throws {
        XCTAssertEqual(FolderDropPolicy.targetFolder(folder, dragged: sources), folder)
        XCTAssertNil(FolderDropPolicy.targetFolder(nil, dragged: sources))
        XCTAssertNil(FolderDropPolicy.targetFolder(folder, dragged: [folder]),
                     "A folder must not be a drop target for itself")
        let remote = try XCTUnwrap(URL(string: "sftp://host/home/user/dir"))
        XCTAssertNil(FolderDropPolicy.targetFolder(remote, dragged: sources))
    }
}
