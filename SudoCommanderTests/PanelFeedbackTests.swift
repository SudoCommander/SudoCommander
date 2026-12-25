import XCTest
@testable import SudoCommander

/// What the panels and the status line show after a command:
/// - a comparison ends in both panels, and stale notes go;
/// - an empty file's size is a number, not "Zero KB";
/// - the cursor stays on a search hit;
/// - commands on ".." say that nothing is selected;
/// - F3 and F4 inside an archive say what is possible there;
/// - a right-click below the rows or on ".." shows the folder menu;
/// - inside an archive the context menus disable what does not work there;
/// - F3 and F4 on a link to a text file open its target;
/// - sorting by size uses the computed folder sizes.
@MainActor
final class PanelFeedbackTests: XCTestCase {

    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PanelFeedbackTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    func folder(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func panel() -> PanelViewModel {
        let suite = "PanelFeedbackTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return PanelViewModel(side: .left, fallbackURL: root, showHidden: false,
                              persistence: PanelTabsPersistence(defaults: defaults))
    }

    func app(remote: RemoteFileService = .shared, comparator: DirectoryComparator = DirectoryComparator()) -> AppViewModel {
        let suite = "PanelFeedbackAppTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let persistence = PanelTabsPersistence(defaults: defaults)
        let left = PanelViewModel(side: .left, fallbackURL: root, showHidden: false, remote: remote, persistence: persistence)
        let right = PanelViewModel(side: .right, fallbackURL: root, showHidden: false, remote: remote, persistence: persistence)
        return AppViewModel(testingLeft: left, right: right, comparator: comparator)
    }

    @nonobjc func waitUntil(seconds: Double, _ condition: () -> Bool) async throws {
        for _ in 0..<Int(seconds * 200) where !condition() {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func test_F2_ActuallyStoresTheRequestedUnicodeSpellingLocally() async throws {
        let old = "U\u{0308}bung.txt", new = "\u{00DC}bung.txt"
        let bytes = Data("same content".utf8)
        try POSIXFileSystem.createFile(in: root, name: old, contents: bytes)
        let url = root.appendingPathComponent(old)
        XCTAssertEqual(Array(POSIXFileSystem.storedName(of: url).utf8), Array(old.utf8))
        let app = app()
        app.left.reload()
        try await waitUntil(seconds: 2) { app.left.items.contains { $0.name == old } }
        let item = try XCTUnwrap(app.left.items.first { $0.name == old })
        app.left.setCursor(item.id)
        app.promptOverride = { _, _, _ in new }
        try app.renameSelectedItem()
        try await waitUntil(seconds: 2) { POSIXFileSystem.storedName(of: url).utf8.elementsEqual(new.utf8) }
        XCTAssertEqual(Array(POSIXFileSystem.storedName(of: url).utf8), Array(new.utf8))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        try await waitUntil(seconds: 2) { app.statusMessage.utf8.elementsEqual(String(localized: "Renamed: \(new)").utf8) }
        app.promptOverride = { _, _, _ in old }
        try app.renameSelectedItem()
        try await waitUntil(seconds: 2) { POSIXFileSystem.storedName(of: url).utf8.elementsEqual(old.utf8) }
        XCTAssertEqual(Array(POSIXFileSystem.storedName(of: url).utf8), Array(old.utf8))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func test_F2_ConfirmingExistingNameWithOuterSpacesDoesNotRenameTheFile() async throws {
        let original = " notes ", bytes = Data("unchanged".utf8)
        try POSIXFileSystem.createFile(in: root, name: original, contents: bytes)
        let app = app()
        app.left.reload()
        try await waitUntil(seconds: 2) { app.left.items.contains { $0.name == original } }
        app.left.setCursor(try XCTUnwrap(app.left.items.first { $0.name == original }).id)
        let prompt = expectation(description: "user confirms the supplied name unchanged")
        app.promptOverride = { _, _, value in
            XCTAssertEqual(value, original); prompt.fulfill(); return value
        }
        try app.renameSelectedItem()
        await fulfillment(of: [prompt], timeout: 2)
        // The rename syscall (if attempted) runs synchronously on the main actor after the prompt.
        await Task.yield()
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(original)), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("notes").path))
    }

    func test_UntouchedRenameKeepsOriginalBytesEvenIfTheFieldNormalizesItsText() {
        let original = "U\u{0308}.txt", normalized = "\u{00DC}.txt"
        let untouched = PromptTextState.acceptedRename(preset: original, field: normalized, edited: false)
        let changed = PromptTextState.acceptedRename(preset: original, field: normalized, edited: true)
        XCTAssertEqual(Array(untouched.utf8), Array(original.utf8))
        XCTAssertEqual(Array(changed.utf8), Array(normalized.utf8))
    }

    func test_PromptFieldDistinguishesInitializationFromAnAppKitTextChange() {
        let field = PromptTextField(frame: .zero)
        field.stringValue = "U\u{0308}.txt"
        XCTAssertFalse(field.hasTextEdits)
        field.textDidChange(Notification(name: NSText.didChangeNotification, object: NSTextView(frame: .zero)))
        XCTAssertTrue(field.hasTextEdits)
    }

    func test_DelayedPromptSelectionDoesNotReapplyRangesAfterTheTextChanges() throws {
        let preset = "📁 Übung.txt"
        for value in ["", "x", preset.decomposedStringWithCanonicalMapping] {
            XCTAssertNil(PromptTextState.initialRanges(preset: preset, editor: value, edited: false, selectBaseName: true))
        }
        XCTAssertNil(PromptTextState.initialRanges(preset: preset, editor: preset, edited: true, selectBaseName: true))
        let snapshot = try XCTUnwrap(PromptTextState.initialRanges(preset: preset, editor: preset, edited: false, selectBaseName: true))
        XCTAssertEqual(snapshot.selection, NSRange(location: 0, length: ("📁 Übung" as NSString).length))
        XCTAssertEqual(snapshot.end, NSRange(location: (preset as NSString).length, length: 0))
        XCTAssertNil(PromptTextState.initialRanges(preset: preset, editor: preset, edited: false, selectBaseName: false)?.selection)
    }

    func test_RemoteF2_PreservesDistinctNameBytesThroughThePromptAndTransport() async throws {
        let old = "U\u{0308}bung.txt", new = "\u{00DC}bung.txt"
        let sent = expectation(description: "a no-clobber rename with the two exact paths")
        let renamed = expectation(description: "user sees success only after transport acknowledgement")
        let service = RemoteFileService(commandRunner: { _, args in
            if args.last?.hasPrefix("find ") == true {
                return (0, Data("f\tf\t7\t1.0\t\(old)\0".utf8), Data())
            }
            return (0, Data(), Data()) // target absent on this simulated byte-sensitive server
        }, publicationRunner: { _, requests in
            guard requests.count == 1, case let .rename(source, target) = requests[0] else {
                XCTFail("expected an exclusive SFTP rename"); return .rejected(code: 4, detail: "test")
            }
            XCTAssertEqual(Array(source.utf8), Array(("/test/" + old).utf8))
            XCTAssertEqual(Array(target.utf8), Array(("/test/" + new).utf8))
            sent.fulfill()
            return .committed
        })
        let app = app(remote: service)
        app.left.navigate(to: try XCTUnwrap(RemoteLocation.url(host: "fixture.invalid", path: "/test")))
        try await waitUntil(seconds: 2) { app.left.items.contains { $0.name == old } }
        app.left.setCursor(try XCTUnwrap(app.left.items.first { $0.name == old }).id)
        app.promptOverride = { _, _, _ in new }
        let observer = app.$statusMessage.sink { status in
            if status.utf8.elementsEqual(String(localized: "Renamed: \(new)").utf8) { renamed.fulfill() }
        }
        try app.renameSelectedItem()
        await fulfillment(of: [sent, renamed], timeout: 3, enforceOrder: true)
        withExtendedLifetime(observer) {}
    }

    func test_CopyTarget_SelfNestingAppliesOnlyToLocalFolderSources() async throws {
        let source = try folder("source"), inside = try folder("source/dest")
        let keep = inside.appendingPathComponent("keep")
        try Data("untouched".utf8).write(to: keep)
        let app = app()
        app.promptOverride = { _, _, _ in inside.path + "/" }
        app.errorPresenterOverride = { _ in } // never open a real alert in this test
        for scheme in ["archive", "sftp", "file"] {
            var parts = URLComponents()
            parts.scheme = scheme
            parts.host = scheme == "file" ? "" : "fixture.invalid"
            parts.path = source.path
            let url = try XCTUnwrap(parts.url)
            let item = FileItem(id: url.absoluteString, url: url, name: "source", displayName: "source",
                                kind: .directory, size: nil, modificationDate: nil, typeDescription: "",
                                isHidden: false, isDirectoryLike: true)
            let target = await app.askCopyMoveDestination(isMove: false, items: [item], defaultDir: inside)
            if scheme == "file" {
                XCTAssertNil(target, "a genuinely nested local destination must still be refused")
            } else {
                XCTAssertEqual(target?.directory.standardizedFileURL.path, inside.standardizedFileURL.path, scheme)
                XCTAssertEqual(target?.singleName, "source", scheme)
            }
            XCTAssertEqual(try Data(contentsOf: keep), Data("untouched".utf8))
        }
    }

    func test_FailedRemoteRootHasNoPhantomParentAndChildKeepsItsRealParent() async throws {
        let service = RemoteFileService(commandRunner: { _, _ in (1, Data(), Data("test listing unavailable".utf8)) })
        let app = app(remote: service)
        for path in ["/", "/parent/child"] {
            let url = try XCTUnwrap(RemoteLocation.url(host: "fixture.invalid", path: path))
            app.left.navigate(to: url)
            let loaded = expectation(description: "listing reports its failure")
            app.left.observeNavigationLoad(at: url, completion: { result in
                if case .success = result { XCTFail("expected a simulated listing failure") }
                loaded.fulfill()
            })
            await fulfillment(of: [loaded], timeout: 2)
            XCTAssertNotNil(app.left.errorMessage)
            if path == "/" {
                XCTAssertTrue(app.left.items.isEmpty)
            } else {
                let parent = try XCTUnwrap(app.left.items.first { $0.isParentEntry })
                XCTAssertEqual(RemoteLocation.remotePath(for: parent.url), "/parent")
                XCTAssertEqual(RemoteLocation.endpoint(for: parent.url), RemoteLocation.endpoint(for: url))
            }
        }
    }

    func test_ArchiveListingHonorsHiddenToggleForBothFilesAndFoldersAtEachLevel() async throws {
        let entries = [".invisible", ".secret/inner", "plain", "dir/.child", "dir/visible"]
            .map { ArchiveEntry(path: $0, isDirectory: false) }
        let archive = ArchiveLocation.mount(fileURL: root.appendingPathComponent("fixture.zip"), entries: entries)
        let panel = app().left
        for (url, visible, hidden) in [(archive, ["..", "plain", "dir"], [".invisible", ".secret"]),
                                       (archive.appendingPathComponent("dir"), ["..", "visible"], [".child"])] {
            panel.navigate(to: url)
            for show in [false, true, false] {
                panel.updateHidden(show)
                let loaded = expectation(description: "archive listing applied the requested hidden preference")
                panel.observeNavigationLoad(at: url, completion: { result in
                    if case .failure(let error) = result { XCTFail(error.localizedDescription) }
                    loaded.fulfill()
                })
                await fulfillment(of: [loaded], timeout: 2)
                XCTAssertEqual(Set(panel.items.map(\.name)), Set(visible + (show ? hidden : [])))
            }
        }
    }

    func test_BatchCopyAndMove_TrailingSlashMakesStarFolderTheActualTarget() async throws {
        for move in [false, true] {
            let prefix = move ? "move" : "copy"
            let source = try folder(prefix + "/source"), parent = try folder(prefix + "/dest")
            let target = try folder(prefix + "/dest/2026*Archive")
            let sentinel = parent.appendingPathComponent("keep")
            try Data("untouched".utf8).write(to: sentinel)
            for name in ["a.txt", "b.txt"] { try Data(name.utf8).write(to: source.appendingPathComponent(name)) }
            let app = app()
            app.left.navigate(to: source)
            app.right.navigate(to: parent)
            try await waitUntil(seconds: 3) { !app.left.isLoading && app.left.items.contains { $0.name == "b.txt" } &&
                !app.right.isLoading && app.right.items.contains { $0.name == "keep" } }
            app.left.setSelection(Set(app.left.items.filter { !$0.isParentEntry }.map(\.id)))
            app.promptOverride = { _, _, _ in target.path + "/" }
            app.errorPresenterOverride = { error in XCTFail(error.localizedDescription) }
            if move { try app.startMoveOrRename() } else { app.startCopy() }
            try await waitUntil(seconds: 5) {
                !app.isFileOperationActive && [target, parent].contains { FileManager.default.fileExists(atPath: $0.appendingPathComponent("b.txt").path) }
            }
            for name in ["a.txt", "b.txt"] {
                XCTAssertEqual(try? Data(contentsOf: target.appendingPathComponent(name)), Data(name.utf8), prefix)
                XCTAssertFalse(FileManager.default.fileExists(atPath: parent.appendingPathComponent(name).path))
                XCTAssertEqual(FileManager.default.fileExists(atPath: source.appendingPathComponent(name).path), !move)
            }
            XCTAssertEqual(try Data(contentsOf: sentinel), Data("untouched".utf8))
        }
    }

    func test_F4LocalASCIIPDFNeverReachesWritableSourceEditor() async throws {
        let url = root.appendingPathComponent("sample.pdf")
        let bytes = TextFileClassifierTests.onePageASCIIPDF
        try bytes.write(to: url)
        let app = app()
        app.left.reload()
        try await waitUntil(seconds: 3) { app.left.items.contains { $0.name == "sample.pdf" } }
        app.left.setCursor(try XCTUnwrap(app.left.items.first { $0.name == "sample.pdf" }?.id))
        var external: [URL] = []
        try app.edit(openExternally: { external.append($0) }) // no real default application
        XCTAssertNil(app.sourceViewerRequest)
        XCTAssertEqual(external.map { $0.resolvingSymlinksInPath().path }, [url.resolvingSymlinksInPath().path])
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func test_RemotePDFUsesTheReadOnlyDocumentViewerForF3AndF4() async throws {
        let bytes = TextFileClassifierTests.onePageASCIIPDF
        let url = try XCTUnwrap(URL(string: "sftp://fixture.invalid/sample.pdf"))
        let item = FileItem(id: url.absoluteString, url: url, name: "sample.pdf", displayName: "sample.pdf",
                            kind: .regularFile, size: Int64(bytes.count), modificationDate: nil, typeDescription: "",
                            isHidden: false, isDirectoryLike: false)
        for editable in [false, true] {
            let app = app()
            let stamp = try XCTUnwrap(RemoteEditorBinding.Stamp("1:2:3:4:5:\(bytes.count):1:1"))
            app.remoteEditorInspector = { selected in
                RemoteEditorBinding(selectedURL: selected, kind: .file, path: "/sample.pdf", entry: stamp, target: stamp)
            } // even an otherwise writable, verified binding must not admit a PDF
            var downloaded: URL?
            app.remotePreviewDownloader = { _, dir in
                let file = dir.appendingPathComponent("sample.pdf")
                try bytes.write(to: file)
                downloaded = file
                return file
            }
            app.openRemoteFile(item, editable: editable)
            try await waitUntil(seconds: 3) { app.remotePreviewTask == nil }
            let local = try XCTUnwrap(downloaded)
            XCTAssertNil(app.sourceViewerRequest)
            XCTAssertEqual(app.pdfViewerRequest?.url, local)
            XCTAssertEqual(try Data(contentsOf: local), bytes)
            var displayed = app.pdfViewerRequest
            XCTAssertEqual(displayed?.remoteCopy?.directory, local.deletingLastPathComponent())
            app.pdfViewerRequest = nil
            XCTAssertNotNil(displayed, "the presented sheet still owns its copy")
            XCTAssertTrue(FileManager.default.fileExists(atPath: local.path))
            displayed = nil
            XCTAssertFalse(FileManager.default.fileExists(atPath: local.deletingLastPathComponent().path))
        }
    }

    func test_RemoteOfficeAndTextTakeDifferentRoutesWithTheSameVerifiedBinding() async throws {
        let bytes = Data("fixture: entirely text-like bytes".utf8)
        let stamp = try XCTUnwrap(RemoteEditorBinding.Stamp("1:2:3:4:5:\(bytes.count):1:1"))
        for name in ["demo.doc", "demo.docx", "demo.odt", "notes.txt"] {
            let app = app()
            let url = try XCTUnwrap(URL(string: "sftp://fixture.invalid/" + name))
            let item = FileItem(id: url.absoluteString, url: url, name: name, displayName: name,
                                kind: .regularFile, size: Int64(bytes.count), modificationDate: nil,
                                typeDescription: "", isHidden: false, isDirectoryLike: false)
            app.remoteEditorInspector = { RemoteEditorBinding(selectedURL: $0, kind: .file, path: "/" + name,
                                                             entry: stamp, target: stamp) }
            var copy: URL?
            app.remotePreviewDownloader = { source, directory in
                let target = directory.appendingPathComponent(source.name)
                try bytes.write(to: target)
                copy = target
                return target
            }
            app.openRemoteFile(item, editable: true)
            try await waitUntil(seconds: 3) { app.remotePreviewTask == nil }
            let local = try XCTUnwrap(copy)
            if name == "notes.txt" {
                let request = try XCTUnwrap(app.sourceViewerRequest)
                XCTAssertTrue(request.editable)
                XCTAssertNotNil(request.remoteBinding)
                XCTAssertNil(app.richDocViewerRequest)
                try FileManager.default.removeItem(at: local.deletingLastPathComponent())
            } else {
                XCTAssertNil(app.sourceViewerRequest)
                XCTAssertEqual(app.richDocViewerRequest?.url, local)
                XCTAssertEqual(try Data(contentsOf: local), bytes)
                app.richDocViewerRequest = nil
                XCTAssertFalse(FileManager.default.fileExists(atPath: local.path))
            }
        }
    }

    /// A tar archive in `root` with agenda.md and photos/group photo.jpg.
    private func archiveFixture() throws -> URL {
        let source = try folder("src")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("photos"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: source.appendingPathComponent("photos/group photo.jpg"))
        try Data("agenda".utf8).write(to: source.appendingPathComponent("agenda.md"))
        let archive = root.appendingPathComponent("Team Offsite.tar")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-cf", archive.path, "-C", source.path, "."]
        try tar.run()
        tar.waitUntilExit()
        XCTAssertEqual(tar.terminationStatus, 0)
        return archive
    }

    /// A comparison ends in both panels together. One panel's "Comparison"
    /// button, a reload (as after a synchronization) or a navigation must not
    /// leave the other panel's markers or the "Compared · …" line behind.
    func test_Comparison_EndsInBothPanels_AndDropsItsStatus() async throws {
        let leftFolder = try folder("cmpL")
        let rightFolder = try folder("cmpR")
        try Data("left".utf8).write(to: leftFolder.appendingPathComponent("same.txt"))
        try Data("left only".utf8).write(to: leftFolder.appendingPathComponent("onlyL.txt"))
        try Data("right side".utf8).write(to: rightFolder.appendingPathComponent("same.txt"))
        let app = app()
        app.left.navigate(to: leftFolder)
        app.right.navigate(to: rightFolder)
        try await waitUntil(seconds: 3) {
            app.left.items.contains { $0.name == "onlyL.txt" } && app.right.items.contains { $0.name == "same.txt" }
        }
        let compared = String(localized: "Compared · \("")")

        app.compareDirectories()
        XCTAssertTrue(app.left.isComparing && app.right.isComparing)
        XCTAssertTrue(app.statusMessage.hasPrefix(compared))
        app.right.clearCompareState()                 // the "Comparison" button of one panel
        XCTAssertFalse(app.left.isComparing, "the other panel's markers go as well")
        XCTAssertEqual(app.statusMessage, String(localized: "Ready"))

        app.compareDirectories()
        XCTAssertTrue(app.left.isComparing && app.right.isComparing)
        app.left.reload()                             // what a synchronization does
        app.right.reload()
        XCTAssertFalse(app.left.isComparing || app.right.isComparing)
        XCTAssertEqual(app.statusMessage, String(localized: "Ready"))

        try await waitUntil(seconds: 3) { app.left.hasCurrentListing && app.right.hasCurrentListing }
        app.compareDirectories()
        app.left.navigate(to: root)
        try await waitUntil(seconds: 3) { !app.right.isComparing }
        XCTAssertFalse(app.right.isComparing, "a navigation in one panel ends the pair")
        XCTAssertEqual(app.statusMessage, String(localized: "Ready"))
    }

    func test_Comparison_SeparatesFileContentFromFolderNamesAndQuickMatches() async throws {
        let lhs = try folder("left"), rhs = try folder("right")
        for dir in [lhs, rhs] {
            let subfolder = dir.appendingPathComponent("Sub", isDirectory: true)
            try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: false)
            let content = Data((dir == lhs ? "A" : "B").utf8)
            try content.write(to: subfolder.appendingPathComponent("nested.txt"))
            try Data("same".utf8).write(to: dir.appendingPathComponent("same.txt"))
            for index in 1...3 { try content.write(to: dir.appendingPathComponent("pair-\(index).txt")) }
        }
        let comparison = app()
        comparison.left.navigate(to: lhs)
        comparison.right.navigate(to: rhs)
        try await waitUntil(seconds: 3) { comparison.left.hasCurrentListing && comparison.right.hasCurrentListing }
        let folders = String(localized: "\(1) folders matched by name only")
        let quick = [String(localized: "\(4) matches by name and size"), folders].joined(separator: " · ")
        comparison.compareDirectories()
        XCTAssertEqual(comparison.statusMessage, String(localized: "Compared · \(quick)"))
        XCTAssertTrue(comparison.left.selection.isEmpty && comparison.right.selection.isEmpty)
        comparison.compareDirectoriesDeep()
        try await waitUntil(seconds: 3) { !comparison.left.compareInFlight }
        let deep = [String(localized: "\(3) different"), String(localized: "\(1) files with matching content"), folders]
            .joined(separator: " · ")
        XCTAssertEqual(comparison.statusMessage, String(localized: "Compared · \(deep)"))
        for panel in [comparison.left, comparison.right] {
            let changes = panel.items.filter { $0.name.hasPrefix("pair-") }.map(\.id)
            XCTAssertEqual(panel.selection, Set(changes))
            XCTAssertEqual(changes.count, 3)
        }
    }

    func test_UnverifiedPairsAreMarkedOnBothSidesButNotSelectedOrAdvertisedAsVerified() async throws {
        let lhs = try folder("left"), rhs = try folder("right")
        for dir in [lhs, rhs] { try Data([0]).write(to: dir.appendingPathComponent("cannot-read")) }
        try Data([0]).write(to: lhs.appendingPathComponent("only-left"))
        let comparison = app(comparator: DirectoryComparator(hashFile: { _ in throw CocoaError(.fileReadNoPermission) }))
        comparison.left.navigate(to: lhs)
        comparison.right.navigate(to: rhs)
        try await waitUntil(seconds: 3) { comparison.left.hasCurrentListing && comparison.right.hasCurrentListing }
        comparison.compareDirectoriesDeep()
        try await waitUntil(seconds: 3) { !comparison.left.compareInFlight }
        for panel in [comparison.left, comparison.right] {
            let unknown = try XCTUnwrap(panel.items.first { $0.name == "cannot-read" })
            XCTAssertEqual(panel.compareStatus[unknown.id], .unverified)
            XCTAssertFalse(panel.selection.contains(unknown.id))
        }
        let onlyLeft = try XCTUnwrap(comparison.left.items.first { $0.name == "only-left" })
        XCTAssertEqual(comparison.left.selection, [onlyLeft.id])
        XCTAssertTrue(comparison.statusMessage.contains(String(localized: "\(1) not verified")))
        XCTAssertFalse(comparison.statusMessage.contains(String(localized: "\(1) files with matching content")))
    }

    /// An empty file's size starts with "0", not "Zero KB". Other sizes keep
    /// the system's file-size format.
    func test_EmptyFileSize_IsANumber() {
        let empty = FileItem(id: "/x/empty.txt", url: URL(fileURLWithPath: "/x/empty.txt"), name: "empty.txt",
                             displayName: "empty.txt", kind: .regularFile, size: 0, modificationDate: nil,
                             typeDescription: "", isHidden: false, isDirectoryLike: false)
        XCTAssertTrue(empty.sizeDescription.hasPrefix("0"), empty.sizeDescription)
        XCTAssertFalse(ByteCountFormatter.fileSize(0).localizedCaseInsensitiveContains("zero"))
        XCTAssertEqual(ByteCountFormatter.fileSize(10), ByteCountFormatter.string(fromByteCount: 10, countStyle: .file))
    }

    func test_ClearingTheSearch_KeepsTheCursorOnTheHit() async throws {
        let home = try folder("search-home")
        for name in ["alpha.txt", "beta.txt", "gamma.txt"] {
            try Data("x".utf8).write(to: home.appendingPathComponent(name))
        }
        let panel = panel()
        panel.setSearchIncludesSubfolders(false)
        panel.navigate(to: home)
        try await waitUntil(seconds: 3) { panel.items.contains { $0.name == "gamma.txt" } }
        panel.searchQuery = "gam"
        let hit = try XCTUnwrap(panel.items.first { $0.name == "gamma.txt" })
        XCTAssertEqual(panel.cursorID, hit.id, "typing puts the cursor on the first hit")
        panel.searchQuery = ""
        XCTAssertEqual(panel.cursorItem?.name, "gamma.txt")
    }

    /// F8 (trash), F2 (rename) and ⌘D (duplicate) on ".." report "Nothing
    /// selected".
    func test_CommandsOnTheParentEntry_SayNothingIsSelected() async throws {
        let home = try folder("parent-home")
        try Data("x".utf8).write(to: home.appendingPathComponent("file.txt"))
        let app = app()
        app.left.navigate(to: home)
        try await waitUntil(seconds: 3) { app.left.items.contains { $0.name == "file.txt" } }
        app.left.cursorID = app.left.items.first { $0.isParentEntry }?.id
        let nothing = String(localized: "Nothing selected")
        app.statusMessage = ""
        try app.startTrash()
        XCTAssertEqual(app.statusMessage, nothing)
        app.statusMessage = ""
        try app.renameSelectedItem()
        XCTAssertEqual(app.statusMessage, nothing)
        app.statusMessage = ""
        app.startDuplicate()
        XCTAssertEqual(app.statusMessage, nothing)
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.path), "nothing happened to the folder")
    }

    func test_Navigation_DropsNewTabAndViewerNotes() async throws {
        let app = app()
        let other = try folder("other")
        for note in [String(localized: "New tab: \("/Volumes/X")"), String(localized: "PDF: \("doc.pdf")"),
                     String(localized: "Source: \("readme.txt")")] {
            app.statusMessage = note
            app.left.navigate(to: app.left.currentURL == other ? root : other)
            try await waitUntil(seconds: 3) { app.statusMessage == String(localized: "Ready") }
            XCTAssertEqual(app.statusMessage, String(localized: "Ready"), note)
        }
    }

    func test_CopilotSelectionStatus_EndsWhenBothPanelsSwitchToUnmarkedTabs() async throws {
        let documents = try folder("Documents")
        for name in ["one.md", "two.md"] { try Data().write(to: root.appendingPathComponent(name)) }
        let model = app()
        for panel in [model.left, model.right] { await panel.load() }
        guard case .ready(let plan) = await CopilotActions.parse("Select *.md", in: model) else { return XCTFail("Missing preview") }
        _ = try await CopilotActions.execute(plan, in: model)
        XCTAssertEqual(model.left.selection.count, 2)
        XCTAssertEqual(model.statusMessage, String(localized: "\(2) items selected"))
        for side in [PanelSide.right, .left] {
            model.activate(side)
            let tab = FilePanelTab(url: documents)
            model.activePanel.tabs.append(tab)
            model.activePanel.switchToTab(tab.id)
            XCTAssertTrue(model.activePanel.selection.isEmpty)
        }
        try await waitUntil(seconds: 3) { CopilotActions.context(model).isAvailable }
        guard case .blocked(let missing) = await CopilotActions.parse("Copy", in: model) else {
            return XCTFail("An empty folder has neither a cursor file nor a selection")
        }
        XCTAssertEqual(missing, CopilotFailure.copySource.localizedDescription)
        guard case .blocked(let reason) = await CopilotActions.parse("Copy selection", in: model) else {
            return XCTFail("An explicit selection still needs marks")
        }
        XCTAssertEqual(reason, String(localized: "Mark the files or folders first."))
        XCTAssertEqual(model.statusMessage, String(localized: "Ready"))
    }

    func test_SelectionStatus_EndsOnSideOrTabChangeEvenForTheSameFolder() async throws {
        try Data().write(to: root.appendingPathComponent("one.md"))
        let model = app()
        await model.left.load()
        model.handleKey(.selectAll)
        XCTAssertEqual(model.statusMessage, String(localized: "\(1) items selected"))
        model.handleKey(.tab)
        XCTAssertEqual(model.statusMessage, String(localized: "Ready"))
        model.activate(.left)
        model.applyPattern("*.md", select: true, to: model.left)
        XCTAssertEqual(model.statusMessage, String(localized: "\(1) items selected"))
        model.left.addTab()
        XCTAssertEqual(model.statusMessage, String(localized: "Ready"))
    }

    func test_SelectionStatus_ExplicitReloadClearsCountButLaterOperationResultsStay() async throws {
        try Data().write(to: root.appendingPathComponent("one.md"))
        let model = app()
        await model.left.load()
        model.handleKey(.selectAll)
        model.reloadActivePanel()
        XCTAssertEqual(model.statusMessage, String(localized: "Ready"))
        model.applyPattern("*.md", select: true, to: model.left)
        let result = String(localized: "Copied: \(1) items")
        model.statusMessage = result
        model.left.addTab()
        model.activate(.right)
        model.dropTransientStatus()
        XCTAssertEqual(model.statusMessage, result)
    }

    func test_Navigation_ClearsInvalidAddressWithoutEchoingTheInput() {
        let model = app()
        for message in [String(localized: "Invalid server address"), String(localized: "Invalid path or server address")] {
            model.statusMessage = message
            model.dropTransientStatus()
            XCTAssertEqual(model.statusMessage, String(localized: "Ready"))
        }
    }

    /// Inside an archive, F3 says that viewing is not available yet. F4 keeps
    /// its own note about editing.
    func test_ViewInsideArchive_SaysViewingIsNotAvailable() async throws {
        let archive = try archiveFixture()
        let app = app()
        app.left.enterArchive(archive, insidePath: "")
        try await waitUntil(seconds: 5) { app.left.isInArchive && app.left.items.contains { $0.name == "agenda.md" } }
        app.left.cursorID = app.left.items.first { $0.name == "agenda.md" }?.id
        app.perform(.view)
        XCTAssertEqual(app.statusMessage,
                       String(localized: "Files inside an archive can't be viewed — copy them out first (F5)."))
        app.perform(.edit)
        XCTAssertEqual(app.statusMessage,
                       String(localized: "In archives, only navigating & copying out (F5) — to edit, copy out first."))
    }

    /// A right-click below the rows shows the folder menu, not the item menu of
    /// the cursor row with "Move to Trash".
    func test_RightClickBelowTheRows_ShowsTheFolderMenu() throws {
        var sortedBy: PanelSortKey?
        let url = URL(fileURLWithPath: "/x/file.txt")
        let item = FileItem(id: url.path, url: url, name: "file.txt", displayName: "file.txt", kind: .regularFile,
                            size: 1, modificationDate: nil, typeDescription: "", isHidden: false, isDirectoryLike: false)
        let table = NativeFileTableView(
            items: [item], cursorID: item.id, selection: [item.id], folderSizes: [:], isActive: true,
            sortKey: .name, sortAscending: true,
            onActivate: {}, onCursor: { _ in }, onSelection: { _ in }, onSort: { sortedBy = $0 }, onDoubleClick: {},
            onContextTerminalHere: {}, devTools: [], onContextOpenInTool: { _ in }, onContextRename: {},
            onContextCopyName: {}, onContextCopyNameAndPath: {}, onContextRevealInFolder: {}, onContextDuplicate: {},
            onContextRevealInFinder: {}, onContextGetInfo: {}, onContextCut: {}, onContextCopy: {}, onContextPaste: {},
            onContextDelete: {}, onContextPackArchive: {}, onContextExtractArchive: {}, onContextNewFolder: {},
            onContextNewFile: { _ in }, onDropFiles: { _, _, _ in })
        let menu = NSMenu()
        let coordinator = table.makeCoordinator()   // kept: menu items hold their target weakly
        coordinator.menuNeedsUpdate(menu)           // no table → no clicked row

        let titles = Set(menu.items.map(\.title))
        XCTAssertTrue(titles.isSuperset(of: [String(localized: "New"), String(localized: "Paste"),
                                             String(localized: "Open Terminal Here"), String(localized: "Sort By")]))
        XCTAssertTrue(titles.isDisjoint(with: [String(localized: "Move to Trash"), String(localized: "Rename"),
                                               String(localized: "Duplicate"), String(localized: "Copy"),
                                               String(localized: "Cut"), String(localized: "Open")]),
                      "no command for the marked item: \(titles)")
        let sortMenu = try XCTUnwrap(menu.items.first { $0.title == String(localized: "Sort By") }?.submenu)
        XCTAssertEqual(sortMenu.items.first { $0.state == .on }?.title, String(localized: "Name"))
        let bySize = try XCTUnwrap(sortMenu.items.firstIndex { $0.title == String(localized: "Size") })
        sortMenu.performActionForItem(at: bySize)
        XCTAssertEqual(sortedBy, .size)
        withExtendedLifetime(coordinator) {}
    }

    /// A right-click on ".." counts as a click on the folder itself. It shows
    /// the folder menu, as below the rows, and keeps marks and cursor. ".." is
    /// never marked, so treating it as an item row cleared the marks.
    func test_RightClickOnTheParentRow_ShowsTheFolderMenu_AndKeepsTheMarks() {
        var selections: [Set<FileItem.ID>] = []
        var cursors: [FileItem.ID] = []
        let parentEntry = FileItem(id: "__parent__", url: URL(fileURLWithPath: "/x"), name: "..", displayName: "..",
                                   kind: .parent, size: nil, modificationDate: nil, typeDescription: "",
                                   isHidden: false, isDirectoryLike: true)
        let url = URL(fileURLWithPath: "/x/y/file.txt")
        let file = FileItem(id: url.path, url: url, name: "file.txt", displayName: "file.txt", kind: .regularFile,
                            size: 1, modificationDate: nil, typeDescription: "", isHidden: false, isDirectoryLike: false)
        let table = NativeFileTableView(
            items: [parentEntry, file], cursorID: file.id, selection: [file.id], folderSizes: [:], isActive: true,
            sortKey: .name, sortAscending: true,
            onActivate: {}, onCursor: { cursors.append($0) }, onSelection: { selections.append($0) }, onSort: { _ in },
            onDoubleClick: {}, onContextTerminalHere: {}, devTools: [], onContextOpenInTool: { _ in }, onContextRename: {},
            onContextCopyName: {}, onContextCopyNameAndPath: {}, onContextRevealInFolder: {}, onContextDuplicate: {},
            onContextRevealInFinder: {}, onContextGetInfo: {}, onContextCut: {}, onContextCopy: {}, onContextPaste: {},
            onContextDelete: {}, onContextPackArchive: {}, onContextExtractArchive: {}, onContextNewFolder: {},
            onContextNewFile: { _ in }, onDropFiles: { _, _, _ in })
        let coordinator = table.makeCoordinator()   // kept: menu items hold their target weakly
        let tableView = ClickedRowTableView()
        tableView.fixedClickedRow = 0                // the ".." row
        coordinator.tableView = tableView
        let menu = NSMenu()
        coordinator.menuNeedsUpdate(menu)

        XCTAssertEqual(selections, [], "the marks stay")
        XCTAssertEqual(cursors, [], "the cursor stays")
        let titles = Set(menu.items.map(\.title))
        XCTAssertTrue(titles.isSuperset(of: [String(localized: "New"), String(localized: "Paste"),
                                             String(localized: "Open Terminal Here"), String(localized: "Sort By")]),
                      "the folder menu: \(titles)")
        XCTAssertTrue(titles.isDisjoint(with: [String(localized: "Move to Trash"), String(localized: "Rename"),
                                               String(localized: "Open"), String(localized: "Copy")]),
                      "no command for an item: \(titles)")
        withExtendedLifetime((coordinator, tableView)) {}
    }

    /// Inside an archive the panel only navigates and copies out. The item menu
    /// keeps "Open" and "Reveal in Finder" and disables the rest, and it offers
    /// no "Extract" for an archive inside the archive. The folder menu keeps
    /// only "Sort By".
    func test_ContextMenusInsideAnArchive_DisableWhatDoesNotWorkThere() throws {
        let url = try XCTUnwrap(URL(string: "\(ArchiveLocation.scheme)://id/inner.zip"))
        let item = FileItem(id: url.absoluteString, url: url, name: "inner.zip", displayName: "inner.zip",
                            kind: .regularFile, size: 1, modificationDate: nil, typeDescription: "", isHidden: false,
                            isDirectoryLike: false)
        XCTAssertTrue(item.isArchiveEntry)
        func table(inArchive: Bool) -> NativeFileTableView {
            NativeFileTableView(
                items: [item], cursorID: item.id, selection: [], folderSizes: [:], isActive: true,
                sortKey: .name, sortAscending: true, isInArchive: inArchive,
                onActivate: {}, onCursor: { _ in }, onSelection: { _ in }, onSort: { _ in }, onDoubleClick: {},
                onContextTerminalHere: {}, devTools: [DevToolMenuEntry(id: "tool", title: "Tool")],
                onContextOpenInTool: { _ in }, onContextRename: {},
                onContextCopyName: {}, onContextCopyNameAndPath: {}, onContextRevealInFolder: {}, onContextDuplicate: {},
                onContextRevealInFinder: {}, onContextGetInfo: {}, onContextCut: {}, onContextCopy: {}, onContextPaste: {},
                onContextDelete: {}, onContextPackArchive: {}, onContextExtractArchive: {}, onContextNewFolder: {},
                onContextNewFile: { _ in }, onDropFiles: { _, _, _ in })
        }
        func enabledTitles(_ menu: NSMenu) -> Set<String> {
            Set(menu.items.filter { !$0.isSeparatorItem && $0.isEnabled }.map(\.title))
        }
        let everywhere: Set<String> = [String(localized: "Open"), String(localized: "Reveal in Finder")]
        let outsideOnly: Set<String> = [
            String(localized: "New"), String(localized: "Rename"), String(localized: "Copy Name"),
            String(localized: "Copy Name + Path"), String(localized: "Duplicate"), String(localized: "Get Info"),
            String(localized: "Compress (ZIP) …"), String(localized: "Open Terminal Here"),
            String(localized: "Open in …"), String(localized: "Cut"), String(localized: "Copy"),
            String(localized: "Paste"), String(localized: "Move to Trash")]

        for inArchive in [true, false] {
            let coordinator = table(inArchive: inArchive).makeCoordinator()
            let tableView = ClickedRowTableView()
            tableView.fixedClickedRow = 0
            coordinator.tableView = tableView
            let itemMenu = NSMenu()
            coordinator.menuNeedsUpdate(itemMenu)
            let titles = Set(itemMenu.items.map(\.title))
            XCTAssertTrue(titles.isSuperset(of: everywhere.union(outsideOnly)), "the item menu: \(titles)")
            XCTAssertEqual(enabledTitles(itemMenu), inArchive ? everywhere : everywhere.union(outsideOnly),
                           "inside an archive: \(inArchive)")
            XCTAssertFalse(titles.contains(String(localized: "Extract")), "an archive entry cannot be extracted in place")

            let folderMenu = NSMenu()
            coordinator.fillFolderMenu(folderMenu)
            let folderCommands: Set<String> = [String(localized: "New"), String(localized: "Paste"),
                                               String(localized: "Open Terminal Here"), String(localized: "Open in …")]
            XCTAssertEqual(enabledTitles(folderMenu),
                           inArchive ? [String(localized: "Sort By")] : folderCommands.union([String(localized: "Sort By")]),
                           "inside an archive: \(inArchive)")
            withExtendedLifetime((coordinator, tableView)) {}
        }
    }

    /// F3 and F4 on a symbolic link to a text file open the built-in viewer and
    /// editor on the link's target. The editor replaces the file at its path when
    /// it saves, so that path must not be the link.
    func test_ViewAndEdit_OnALinkToATextFile_OpenTheTarget() async throws {
        let folder = try folder("links")
        let target = folder.appendingPathComponent("notes.txt")
        try Data("text".utf8).write(to: target)
        let link = folder.appendingPathComponent("shortcut")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let app = app()
        app.left.navigate(to: folder)
        try await waitUntil(seconds: 5) { app.left.items.contains { $0.name == "shortcut" } }
        let item = try XCTUnwrap(app.left.items.first { $0.name == "shortcut" })
        XCTAssertEqual(item.kind, .symbolicLink)
        app.left.cursorID = item.id

        app.perform(.view)
        let viewer = try XCTUnwrap(app.sourceViewerRequest, "F3 must open the built-in viewer")
        XCTAssertEqual(viewer.url.path, target.resolvingSymlinksInPath().path)
        XCTAssertFalse(viewer.editable)

        app.sourceViewerRequest = nil
        app.perform(.edit)
        let editor = try XCTUnwrap(app.sourceViewerRequest, "F4 must open the built-in editor")
        XCTAssertEqual(editor.url.path, target.resolvingSymlinksInPath().path)
        XCTAssertTrue(editor.editable)
    }

    func test_FinderAlias_OpensTheRegularTargetAndNeverTheBookmarkAsText() async throws {
        let aliases = try folder("aliases")
        let target = root.appendingPathComponent("notes.txt")
        try Data("target".utf8).write(to: target)
        let alias = try LinkService.create(.alias, to: target, in: aliases)
        let raw = try Data(contentsOf: alias)
        let symlink = aliases.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: alias)
        XCTAssertFalse(TextFileClassifier.isTextLike(alias))
        let app = app()
        app.left.navigate(to: aliases)
        try await waitUntil(seconds: 5) { app.left.items.contains { $0.kind == .alias } }
        for path in [alias, symlink] {
            app.left.cursorID = try XCTUnwrap(app.left.items.first { $0.name == path.lastPathComponent }).id
            try app.quickLook()
            XCTAssertEqual(app.sourceViewerRequest?.url.path, target.resolvingSymlinksInPath().path)
            XCTAssertEqual(app.sourceViewerRequest?.editable, false)
            app.sourceViewerRequest = nil
            try app.edit { _ in XCTFail("No external open") }
            XCTAssertEqual(app.sourceViewerRequest?.url.path, target.resolvingSymlinksInPath().path)
            XCTAssertEqual(app.sourceViewerRequest?.editable, true)
            app.sourceViewerRequest = nil
        }
        try FileManager.default.removeItem(at: target)
        app.left.cursorID = try XCTUnwrap(app.left.items.first { $0.kind == .alias }).id
        try app.edit { _ in XCTFail("Broken alias must not launch another application") }
        XCTAssertNil(app.sourceViewerRequest)
        XCTAssertEqual(try Data(contentsOf: alias), raw)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func test_FinderAlias_RejectsFolderAndDoesNotLaunchBinaryTargetInAnExternalApp() async throws {
        let aliases = try folder("shortcuts")
        let directory = try folder("folder.txt")
        let binary = root.appendingPathComponent("binary.bin")
        try Data([0, 0xFE, 0, 1]).write(to: binary)
        let app = app()
        for target in [directory, binary] {
            try LinkService.create(.alias, to: target, in: aliases)
        }
        app.left.navigate(to: aliases)
        try await waitUntil(seconds: 5) { app.left.items.filter { $0.kind == .alias }.count == 2 }
        for target in [directory, binary] {
            app.left.cursorID = try XCTUnwrap(app.left.items.first { $0.name == target.lastPathComponent }).id
            try app.edit { _ in XCTFail("No external open") }
            XCTAssertNil(app.sourceViewerRequest)
            XCTAssertFalse(app.statusMessage.isEmpty)
        }
    }

    /// Sorting by size uses the computed folder sizes, since folders have no
    /// size of their own. A folder still being computed counts as
    /// 0. Files keep their own size.
    func test_SortBySize_UsesComputedFolderSizes() {
        func item(_ name: String, folder: Bool, size: Int64? = nil) -> FileItem {
            let url = root.appendingPathComponent(name)
            return FileItem(id: url.path, url: url, name: name, displayName: name,
                            kind: folder ? .directory : .regularFile, size: size, modificationDate: nil,
                            typeDescription: "", isHidden: false, isDirectoryLike: folder)
        }
        let items = [item("Alpha", folder: true), item("Beta", folder: true), item("Gamma", folder: true),
                     item("x.bin", folder: false, size: 10), item("y.bin", folder: false, size: 5)]
        let sizes: [FileItem.ID: FolderSizeState] = [items[0].id: .computed(logical: 100, allocated: 4096),
                                                     items[1].id: .computed(logical: 300, allocated: 4096),
                                                     items[2].id: .computing]
        func names(ascending: Bool) -> [String] {
            CommanderSortComparator.sorted(items, key: .size, ascending: ascending, groupingActive: false,
                                           foldersFirst: true, folderSizes: sizes).map(\.name)
        }
        XCTAssertEqual(names(ascending: false), ["Beta", "Alpha", "Gamma", "x.bin", "y.bin"])
        XCTAssertEqual(names(ascending: true), ["Gamma", "Alpha", "Beta", "y.bin", "x.bin"])
    }

    /// Marking folders starts their size computation. The panel re-sorts once
    /// the sizes are in.
    func test_SortBySize_PanelResortsWhenFolderSizesArrive() async throws {
        for (name, bytes) in [("big", 3000), ("mid", 2000), ("small", 1)] {
            let sub = try folder("sizes/\(name)")
            try Data(count: bytes).write(to: sub.appendingPathComponent("data.bin"))
        }
        let panel = panel()
        panel.navigate(to: root.appendingPathComponent("sizes"))
        try await waitUntil(seconds: 5) { panel.items.filter { !$0.isParentEntry }.count == 3 }
        panel.setSort(.size)
        panel.setSort(.size)   // second click: descending
        XCTAssertFalse(panel.sortAscending)
        XCTAssertEqual(panel.items.filter { !$0.isParentEntry }.map(\.name), ["small", "mid", "big"],
                       "before the sizes are known: by name, descending")
        panel.selectAllVisible()
        try await waitUntil(seconds: 5) { panel.items.filter { !$0.isParentEntry }.map(\.name) == ["big", "mid", "small"] }
        XCTAssertEqual(panel.items.filter { !$0.isParentEntry }.map(\.name), ["big", "mid", "small"])
    }

    func test_CopyMoveAndDeepCompare_RefuseArchiveDestinations_AndPanelsSameDirectoryDistinguishesArchives() async throws {
        let archive = try archiveFixture()
        try Data("hello".utf8).write(to: root.appendingPathComponent("local.txt"))
        let app = app()
        app.left.reload()
        app.right.enterArchive(archive, insidePath: "")
        try await waitUntil(seconds: 5) {
            app.left.items.contains { $0.name == "local.txt" }
                && app.right.isInArchive
                && app.right.items.contains { $0.name == "agenda.md" }
        }
        app.activate(.left)
        app.left.cursorID = app.left.items.first { $0.name == "local.txt" }?.id
        XCTAssertFalse(app.panelsSameDirectory(), "local root and archive root must never compare as equal")

        try app.startCopy()
        XCTAssertEqual(app.statusMessage, String(localized: "Not possible in an archive (read-only)"))
        app.statusMessage = ""
        try app.startMoveOrRename()
        XCTAssertEqual(app.statusMessage, String(localized: "Not possible in an archive (read-only)"))

        app.compareDirectoriesDeep()
        XCTAssertEqual(app.statusMessage, String(localized: "Compare by content is only available for local folders."))
        XCTAssertFalse(app.left.compareInFlight || app.right.compareInFlight)

        app.isColumnNavigatorOpen = true
        XCTAssertTrue(app.commandsBlockedBySheet, "open column navigator must block background panel shortcuts")
        app.isColumnNavigatorOpen = false
        XCTAssertFalse(app.commandsBlockedBySheet)
    }

    func test_ContextMenu_SnapshotsClickedItemAcrossLiveReload() throws {
        let targetURL = URL(fileURLWithPath: "/x/target.txt")
        let target = FileItem(id: targetURL.path, url: targetURL, name: "target.txt", displayName: "target.txt",
                              kind: .regularFile, size: 1, modificationDate: nil, typeDescription: "",
                              isHidden: false, isDirectoryLike: false)
        let insertedURL = URL(fileURLWithPath: "/x/00_new.txt")
        let inserted = FileItem(id: insertedURL.path, url: insertedURL, name: "00_new.txt", displayName: "00_new.txt",
                                kind: .regularFile, size: 1, modificationDate: nil, typeDescription: "",
                                isHidden: false, isDirectoryLike: false)
        var lastCursor: FileItem.ID?
        var deleteCount = 0
        func makeTable(_ items: [FileItem]) -> NativeFileTableView {
            NativeFileTableView(
                items: items, cursorID: lastCursor, selection: [], folderSizes: [:], isActive: true,
                sortKey: .name, sortAscending: true,
                onActivate: {}, onCursor: { lastCursor = $0 }, onSelection: { _ in }, onSort: { _ in },
                onDoubleClick: {}, onContextTerminalHere: {}, devTools: [], onContextOpenInTool: { _ in },
                onContextRename: {}, onContextCopyName: {}, onContextCopyNameAndPath: {}, onContextRevealInFolder: {},
                onContextDuplicate: {}, onContextRevealInFinder: {}, onContextGetInfo: {}, onContextCut: {},
                onContextCopy: {}, onContextPaste: {}, onContextDelete: { deleteCount += 1 },
                onContextPackArchive: {}, onContextExtractArchive: {}, onContextNewFolder: {},
                onContextNewFile: { _ in }, onDropFiles: { _, _, _ in })
        }
        let coordinator = makeTable([target]).makeCoordinator()
        let tableView = ClickedRowTableView()
        tableView.fixedClickedRow = 0
        coordinator.tableView = tableView
        let menu = NSMenu()
        coordinator.menuNeedsUpdate(menu)

        // Live reload prepends 00_new.txt at row 0 while the context menu is still open.
        coordinator.parent = makeTable([inserted, target])
        let deleteIndex = try XCTUnwrap(menu.items.firstIndex { $0.title == String(localized: "Move to Trash") })
        menu.performActionForItem(at: deleteIndex)
        XCTAssertEqual(deleteCount, 1)
        XCTAssertEqual(lastCursor, target.id, "context action must target the snapshotted item, not row 0's new occupant")

        // If the snapshotted target itself vanished before click, abort instead of hitting another item.
        coordinator.parent = makeTable([inserted])
        menu.performActionForItem(at: deleteIndex)
        XCTAssertEqual(deleteCount, 1, "vanished context target must abort rather than delete another row")
        withExtendedLifetime((coordinator, tableView)) {}
    }

    func test_ContextMenu_RemotePanel_DisablesLocalOnlyCommandsAndLabelsDelete() throws {
        let url = try XCTUnwrap(URL(string: "sftp://alice@box/var/log/app.log"))
        let item = FileItem(id: url.absoluteString, url: url, name: "app.log", displayName: "app.log",
                            kind: .regularFile, size: 12, modificationDate: nil, typeDescription: "Log",
                            isHidden: false, isDirectoryLike: false)
        let table = NativeFileTableView(
            items: [item], cursorID: item.id, selection: [], folderSizes: [:], isActive: true,
            sortKey: .name, sortAscending: true, isRemote: true,
            onActivate: {}, onCursor: { _ in }, onSelection: { _ in }, onSort: { _ in }, onDoubleClick: {},
            onContextTerminalHere: {}, devTools: [DevToolMenuEntry(id: "tool", title: "Tool")],
            onContextOpenInTool: { _ in }, onContextRename: {},
            onContextCopyName: {}, onContextCopyNameAndPath: {}, onContextRevealInFolder: {}, onContextDuplicate: {},
            onContextRevealInFinder: {}, onContextGetInfo: {}, onContextCut: {}, onContextCopy: {}, onContextPaste: {},
            onContextDelete: {}, onContextPackArchive: {}, onContextExtractArchive: {}, onContextNewFolder: {},
            onContextNewFile: { _ in }, onDropFiles: { _, _, _ in })
        let coordinator = table.makeCoordinator()
        let tableView = ClickedRowTableView()
        tableView.fixedClickedRow = 0
        coordinator.tableView = tableView
        let menu = NSMenu()
        coordinator.menuNeedsUpdate(menu)

        let enabled = Set(menu.items.filter { !$0.isSeparatorItem && $0.isEnabled }.map(\.title))
        XCTAssertEqual(enabled, [
            String(localized: "New"),
            String(localized: "Open"),
            String(localized: "Rename"),
            String(localized: "Copy Name"),
            String(localized: "Copy Name + Path"),
            String(localized: "Delete")
        ])
        XCTAssertFalse(menu.items.contains { $0.title == String(localized: "Move to Trash") })
        let newSub = try XCTUnwrap(menu.items.first { $0.title == String(localized: "New") }?.submenu)
        XCTAssertEqual(newSub.items.first { $0.title == String(localized: "Folder") }?.isEnabled, true)
        XCTAssertTrue(newSub.items.dropFirst(2).allSatisfy { !$0.isEnabled }, "file templates are local-only")
        withExtendedLifetime((coordinator, tableView)) {}
    }

    func test_QuitOrZoomResetAndColumnNavigatorSides() {
        let app = app()
        XCTAssertFalse(app.hasZoomableViewerOpen)
        app.sourceViewerRequest = SourceViewerRequest(url: root.appendingPathComponent("a.txt"), editable: false)
        XCTAssertTrue(app.hasZoomableViewerOpen)
        let before = app.viewerZoomResetToken
        app.performQuitOrZoomResetCommand()
        XCTAssertEqual(app.viewerZoomResetToken, before + 1)

        app.setColumnNavigatorOpen(true, for: .left)
        app.setColumnNavigatorOpen(true, for: .right)
        app.setColumnNavigatorOpen(false, for: .left)
        XCTAssertTrue(app.isColumnNavigatorOpen, "closing left must not clear right's open popover")
        app.setColumnNavigatorOpen(false, for: .right)
        XCTAssertFalse(app.isColumnNavigatorOpen)
    }
}

extension PanelFeedbackTests {
    func test_SyncGuardStatus_ExpiresWhenEitherPanelChangesFolder() throws {
        let parent = try folder("A")
        let child = try folder("A/Child")
        let sibling = try folder("B")
        let ready = String(localized: "Ready")
        let model = app()
        // Keep the left side active, so one pass changes only the inactive panel.
        for panel in [model.right, model.left] {
            model.left.navigate(to: parent)
            model.right.navigate(to: parent)
            model.perform(.synchronizeDirectories)
            XCTAssertNil(model.syncRequest)
            XCTAssertEqual(model.statusMessage, String(localized: "Both panels show the same folder — nothing to synchronize."))
            panel.navigate(to: child)
            XCTAssertEqual(model.statusMessage, ready)

            model.perform(.synchronizeDirectories)
            XCTAssertNil(model.syncRequest)
            let nested = String(localized: "Source and destination are nested within each other — synchronizing is not possible.")
            XCTAssertEqual(model.statusMessage, nested)
            panel.goUp()
            XCTAssertEqual(model.statusMessage, ready)
            panel.goBack()
            panel.goForward()
            panel.navigate(to: sibling)
            XCTAssertNil(SyncGuard.validate(source: model.left.currentURL, destination: model.right.currentURL))
            XCTAssertEqual(model.statusMessage, ready)
        }
    }

    func test_SyncGuardStatus_NeverClearsALaterResult() throws {
        let model = app()
        let other = try folder("other")
        for result in [String(localized: "Copied: \(1) items"), String(localized: "Synchronized: \(1) entries")] {
            model.perform(.synchronizeDirectories)
            XCTAssertNil(model.syncRequest)
            model.statusMessage = result
            model.right.navigate(to: other)
            model.left.navigate(to: other)
            XCTAssertEqual(model.statusMessage, result)
            model.right.goBack()
            model.left.goBack()
        }
    }
}

/// A table whose last right-click hit a fixed row (`clickedRow` is read-only).
private final class ClickedRowTableView: NSTableView {
    var fixedClickedRow = -1
    override var clickedRow: Int { fixedClickedRow }
}
