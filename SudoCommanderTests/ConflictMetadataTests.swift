import AppKit
import XCTest
@testable import SudoCommander

@MainActor
final class ConflictMetadataTests: XCTestCase {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("conflict-metadata-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private let host = RemoteEndpoint(hostname: "fixture", user: "tester", port: 2222)

    private func info(directory: Bool, link: Bool = false, size: Int64? = nil) -> ConflictItemMetadata {
        ConflictItemMetadata(isDirectory: directory, isSymbolicLink: link, size: size, modificationDate: nil, hasTrash: false)
    }

    func test_RemoteMetadata_LocalPathCollision_UsesServerTypeSizeDateAndPort() async throws {
        let root = try fixture(), local = root.appendingPathComponent("entry")
        try Data("local content is different".utf8).write(to: local)
        let remote = try XCTUnwrap(RemoteLocation.url(host: host, path: local.path))
        let service = RemoteFileService(commandRunner: { executable, args in
            XCTAssertEqual(executable, "/usr/bin/ssh")
            let portIndex = try XCTUnwrap(args.firstIndex(of: "Port=2222"))
            XCTAssertEqual(args[portIndex - 1], "-o")
            XCTAssertTrue(args.contains("tester@fixture"))
            return (0, Data("d\t4096\t1234.500000000\n".utf8), Data())
        })
        let result = try await ConflictItemMetadata.read(at: remote, remoteService: service)
        XCTAssertTrue(result.isDirectory)
        XCTAssertNil(result.size, "Directory inode size is not folder content size")
        XCTAssertEqual(result.modificationDate, Date(timeIntervalSince1970: 1234.5))
        XCTAssertFalse(result.hasTrash)
        XCTAssertEqual(try Data(contentsOf: local), Data("local content is different".utf8))
    }

    func test_RemoteMetadata_LocalDirectoryCollision_DoesNotInventRemoteFolder() async throws {
        let root = try fixture(), remote = try XCTUnwrap(RemoteLocation.url(host: host, path: root.path))
        let service = RemoteFileService(commandRunner: { _, _ in (0, Data("f\t8765\t1\n".utf8), Data()) })
        let result = try await ConflictItemMetadata.read(at: remote, remoteService: service)
        XCTAssertFalse(result.isDirectory)
        XCTAssertEqual(result.size, 8765)
        let (alert, _) = AppViewModel.makeConflictAlert(destinationURL: remote, source: info(directory: false), destination: result)
        let name = root.lastPathComponent
        XCTAssertEqual(alert.messageText, String(localized: "File already exists: \(name)"))
        XCTAssertTrue(alert.buttons[0].isEnabled)
        XCTAssertTrue(alert.buttons[0].hasDestructiveAction)
        XCTAssertTrue(alert.informativeText.contains(ByteCountFormatter.string(fromByteCount: 8765, countStyle: .file)))
    }

    func test_ConflictAlert_RemoteDirectory_MergesFoldersAndProtectsAgainstFiles() throws {
        let remote = try XCTUnwrap(RemoteLocation.url(host: host, path: "/folder"))
        for sourceDirectory in [false, true] {
            let (alert, _) = AppViewModel.makeConflictAlert(destinationURL: remote,
                source: info(directory: sourceDirectory), destination: info(directory: true))
            let name = "folder"
            XCTAssertEqual(alert.messageText, String(localized: "Folder already exists: \(name)"))
            XCTAssertEqual(alert.buttons[0].isEnabled, sourceDirectory)
            XCTAssertFalse(alert.buttons[0].hasDestructiveAction)
            if sourceDirectory { XCTAssertEqual(alert.buttons[0].title, String(localized: "Merge")) }
        }
    }

    func test_ConflictAlert_RemoteDirectorySymlink_OffersNoUnusableMerge() throws {
        let remote = try XCTUnwrap(RemoteLocation.url(host: host, path: "/link"))
        let (alert, _) = AppViewModel.makeConflictAlert(destinationURL: remote,
            source: info(directory: true), destination: info(directory: true, link: true))
        XCTAssertFalse(alert.buttons[0].isEnabled)
        XCTAssertFalse(alert.buttons[0].hasDestructiveAction)
        XCTAssertTrue(alert.buttons[1].isEnabled)
        XCTAssertTrue(alert.buttons[2].isEnabled)
    }

    func test_ConflictDetails_UnknownSize_IsNotPresentedAsZeroBytes() {
        let text = ConflictPromptPlan.detailsText(srcSize: nil, srcMtime: nil, dstSize: nil, dstMtime: nil)
        XCTAssertEqual(text.filter { $0 == "?" }.count, 4)
        XCTAssertFalse(text.contains(ByteCountFormatter.string(fromByteCount: 0, countStyle: .file)))
    }

    /// Runs the remote metadata script in a local `/bin/sh` instead of over SSH.
    /// On macOS this exercises the script's BSD `stat` branch with real output.
    private func shellService(root: URL) -> RemoteFileService {
        RemoteFileService(commandRunner: { executable, args in
            XCTAssertEqual(executable, "/usr/bin/ssh")
            let command = try XCTUnwrap(args.last)
            XCTAssertTrue(command.contains(root.path))
            let process = Process(), output = Pipe(), errors = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            let error = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, data, error)
        })
    }

    func test_RemoteMetadata_ActualBSDShell_HandlesQuotedFileAndFractionalDate() async throws {
        let root = try fixture(), file = root.appendingPathComponent("file '\n\t[é]")
        try Data("contents".utf8).write(to: file)
        let expected = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
        let response = try await shellService(root: root).entryMetadata(host: host, path: file.path)
        let result = try XCTUnwrap(response)
        XCTAssertFalse(result.isDirectory)
        XCTAssertFalse(result.isSymbolicLink)
        XCTAssertEqual(result.size, 8)
        XCTAssertEqual(try XCTUnwrap(result.modificationDate).timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 0.000001)
    }

    func test_RemoteMetadata_ActualBSDShell_DistinguishesDirectoryAndLinkKinds() async throws {
        let root = try fixture(), directory = root.appendingPathComponent("directory")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let directoryLink = root.appendingPathComponent("directory-link"), dangling = root.appendingPathComponent("dangling")
        try FileManager.default.createSymbolicLink(at: directoryLink, withDestinationURL: directory)
        try FileManager.default.createSymbolicLink(atPath: dangling.path, withDestinationPath: "absent")
        let service = shellService(root: root)
        for (entry, isDirectory, isLink) in [(directory, true, false), (directoryLink, true, true), (dangling, false, true)] {
            let response = try await service.entryMetadata(host: host, path: entry.path)
            let value = try XCTUnwrap(response)
            XCTAssertEqual(value.isDirectory, isDirectory)
            XCTAssertEqual(value.isSymbolicLink, isLink)
        }
        let absent = try await service.entryMetadata(host: host, path: root.appendingPathComponent("absent").path)
        XCTAssertNil(absent)
    }

    func test_RemoteMetadata_MissingOrFailedLookup_NeverFallsBackToLocalFile() async throws {
        let root = try fixture(), remote = try XCTUnwrap(RemoteLocation.url(host: host, path: root.path))
        for code: Int32 in [44, 255] {
            let service = RemoteFileService(commandRunner: { _, _ in (code, Data(), Data("injected failure".utf8)) })
            do {
                _ = try await ConflictItemMetadata.read(at: remote, remoteService: service)
                XCTFail("A remote lookup failure must not be guessed from local data")
            } catch { XCTAssertFalse(error is CancellationError) }
        }
    }

    func test_RemoteMetadata_MalformedOutput_IsRejected() {
        for output in ["", "f\t2\t1", "f\t2\t1\nextra", "x\t2\t1\n", "f\t-1\t1\n", "f\t2\tnan\n",
                       "d\t2\tinf\n", "f\t2\t1\textra\n"] {
            XCTAssertThrowsError(try ConflictItemMetadata.parseRemote(Data(output.utf8), path: "/fixture"))
        }
        XCTAssertThrowsError(try ConflictItemMetadata.parseRemote(Data([255, 10]), path: "/fixture"))
    }

    func test_ConflictMetadata_UnsupportedURL_NeverReadsItsLocalPath() async throws {
        let root = try fixture()
        var parts = URLComponents()
        parts.scheme = "https"; parts.host = "example.invalid"; parts.path = root.path
        do {
            _ = try await ConflictItemMetadata.read(at: XCTUnwrap(parts.url))
            XCTFail("Only file and supported remote URLs may be inspected")
        } catch let error as CocoaError { XCTAssertEqual(error.code, .fileReadUnsupportedScheme) }
    }

    func test_ConflictMetadata_LocalFileAndDirectory_ReturnActualValues() async throws {
        let root = try fixture(), file = root.appendingPathComponent("file")
        try Data("12345".utf8).write(to: file)
        let localFile = try await ConflictItemMetadata.read(at: file)
        let localDirectory = try await ConflictItemMetadata.read(at: root)
        XCTAssertEqual(localFile.size, 5)
        XCTAssertFalse(localFile.isDirectory)
        XCTAssertTrue(localDirectory.isDirectory)
        XCTAssertNil(localDirectory.size)
    }

    func test_ConflictMetadata_PreCancelled_DoesNotStartLookup() async throws {
        let url = try XCTUnwrap(RemoteLocation.url(host: host, path: "/entry"))
        let service = RemoteFileService(commandRunner: { _, _ in XCTFail("Cancelled lookup launched SSH"); return (1, Data(), Data()) })
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ConflictItemMetadata.read(at: url, remoteService: service)
        }
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError { }
    }

    func test_ConflictMetadata_LocalDirectoryLink_MatchesLocalCopyVersusUploadSemantics() async throws {
        let root = try fixture(), target = root.appendingPathComponent("folder"), link = root.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let localCopy = try await ConflictItemMetadata.read(at: link)
        let upload = try await ConflictItemMetadata.read(at: link, followingLocalDirectoryLinks: true)
        XCTAssertFalse(localCopy.isDirectory, "Local operations copy the link entry rather than merging its referent")
        XCTAssertTrue(localCopy.isSymbolicLink)
        XCTAssertTrue(upload.isDirectory, "Directory upload follows its source link")
        XCTAssertTrue(upload.isSymbolicLink)
        let (alert, _) = AppViewModel.makeConflictAlert(destinationURL: target, source: localCopy, destination: info(directory: true))
        XCTAssertFalse(alert.buttons[0].isEnabled, "A local link entry cannot replace a real folder")
    }

    func test_ConflictMetadata_CancelledReply_DoesNotBecomeDialogMetadata() async throws {
        let url = try XCTUnwrap(RemoteLocation.url(host: host, path: "/entry"))
        let service = RemoteFileService(commandRunner: { _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return (0, Data("f\t1\t1\n".utf8), Data())
        })
        let task = Task { try await ConflictItemMetadata.read(at: url, remoteService: service) }
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError { }
    }
    /// The keyboard focus lands on the default button once the sheet is up.
    /// The folder conflict needs this: its four short buttons sit side by side.
    /// The file conflict stacks its buttons and must keep working.
    func test_ConflictSheet_FocusesTheDefaultButtonAfterPresentation() async throws {
        let root = try fixture()
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false   // the sheet animation still refers to it after close()
        parent.orderFrontRegardless()
        addTeardownBlock { parent.close() }
        for directory in [true, false] {
            let (alert, _) = AppViewModel.makeConflictAlert(destinationURL: root.appendingPathComponent("entry"),
                                                            source: info(directory: directory),
                                                            destination: info(directory: directory))
            let presentation = Task { await AppViewModel.presentSheetAlert(alert, on: parent) }
            for _ in 0..<100 where alert.window.firstResponder !== alert.buttons.first {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let kind = directory ? "folder" : "file"
            XCTAssertTrue(alert.window.initialFirstResponder === alert.buttons.first, "\(kind): initial first responder")
            XCTAssertTrue(alert.window.firstResponder === alert.buttons.first,
                          "\(kind) conflict: focus on \(String(describing: alert.window.firstResponder))")
            alert.buttons.last?.performClick(nil)
            _ = await presentation.value
        }
    }
}

/// The conflict details name folders instead of showing "?".
final class ConflictDetailsTextTests: XCTestCase {
    func test_DetailsText_NamesFoldersAndSpellsOutDestination() {
        let text = ConflictPromptPlan.detailsText(srcSize: nil, srcMtime: Date(), dstSize: 12, dstMtime: Date(),
                                                  srcIsDir: true, dstIsDir: false)
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        let lines = text.components(separatedBy: "\n")
        let bytes = ByteCountFormatter.string(fromByteCount: 12, countStyle: .file)
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines.first?.hasPrefix(german ? "Quelle: Ordner · " : "Source: folder · ") == true, text)
        XCTAssertTrue(lines.last?.hasPrefix(german ? "Ziel:" : "Destination:") == true, text)
        XCTAssertTrue(lines.last?.contains("\(bytes) · ") == true, text)
        XCTAssertFalse(text.contains("?"), text)
    }
}
