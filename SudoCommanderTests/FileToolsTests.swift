import XCTest
import AppKit
import CryptoKit
@testable import SudoCommander

/// Type-ahead jump, SHA-256 checksum, symbolic link / alias.
@MainActor
final class FileToolsTests: XCTestCase {

    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileToolsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("Éclair"), withIntermediateDirectories: true)
        try Data("abc".utf8).write(to: root.appendingPathComponent("abc.txt"))
        try Data().write(to: root.appendingPathComponent("Beta.md"))
        try Data().write(to: root.appendingPathComponent("beta2.md"))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func loadedApp() async throws -> AppViewModel {
        let suite = "FileToolsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let persistence = PanelTabsPersistence(defaults: defaults)
        let left = PanelViewModel(side: .left, fallbackURL: root, showHidden: false, persistence: persistence)
        let right = PanelViewModel(side: .right, fallbackURL: root, showHidden: false, persistence: persistence)
        let app = AppViewModel(testingLeft: left, right: right)
        left.reload()
        right.reload()
        try await waitUntil { left.items.contains { $0.name == "abc.txt" } && right.items.contains { $0.name == "abc.txt" } }
        return app
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(condition(), "Condition not reached in time")
    }

    // MARK: - Type-ahead

    func test_TypeAhead_BufferExtendsWithinTimeout() {
        let t0 = Date()
        XCTAssertEqual(TypeAhead.nextBuffer("b", lastInput: t0, char: "e", now: t0.addingTimeInterval(0.5)), "be")
        XCTAssertEqual(TypeAhead.nextBuffer("be", lastInput: t0, char: "a", now: t0.addingTimeInterval(1.5)), "a")
    }

    func test_TypeAhead_AcceptsPrintableButNotCommanderKeys() {
        for text in ["a", "Z", "7", "_", ".", "é", "("] {
            XCTAssertTrue(TypeAhead.accepts(text), text)
        }
        for text in [" ", "+", "-", "*", "\r", "\t", "\u{F704}", "ab", ""] {
            XCTAssertFalse(TypeAhead.accepts(text), text.debugDescription)
        }
        XCTAssertEqual(KeyCatcherView.typeAheadKey(characters: "B", modifiers: .shift), .typeAhead("B"))
        XCTAssertNil(KeyCatcherView.typeAheadKey(characters: "b", modifiers: .command))
        XCTAssertNil(KeyCatcherView.typeAheadKey(characters: "b", modifiers: .option))
    }

    func test_TypeAhead_JumpsCaseAndDiacriticInsensitive() async throws {
        let app = try await loadedApp()
        let t0 = Date()
        app.typeAhead("b", now: t0)
        app.typeAhead("E", now: t0.addingTimeInterval(0.2))
        app.typeAhead("t", now: t0.addingTimeInterval(0.4))
        app.typeAhead("a", now: t0.addingTimeInterval(0.6))
        app.typeAhead("2", now: t0.addingTimeInterval(0.8))
        XCTAssertEqual(app.left.cursorItem?.name, "beta2.md")

        app.typeAhead("e", now: t0.addingTimeInterval(5))
        XCTAssertEqual(app.left.cursorItem?.name, "Éclair", "e finds É after the timeout reset")

        app.typeAhead("q", now: t0.addingTimeInterval(10))
        XCTAssertEqual(app.left.cursorItem?.name, "Éclair", "no match keeps the cursor")
        XCTAssertEqual(app.statusMessage, String(localized: "No name starts with “\("q")”"))
    }

    func test_Escape_ResetsTypeAheadStatus_ThenClearsSelection() async throws {
        let app = try await loadedApp()
        let beta = try XCTUnwrap(app.left.items.first { $0.name == "Beta.md" })
        app.left.setSelection([beta.id])
        app.typeAhead("a")
        XCTAssertEqual(app.statusMessage, String(localized: "Jump to: \("a")"))

        _ = app.handleKey(.escape)
        XCTAssertEqual(app.statusMessage, String(localized: "Ready"))
        XCTAssertEqual(app.typeAheadBuffer, "")
        XCTAssertEqual(app.left.selection, [beta.id], "first Esc only resets the jump display")

        _ = app.handleKey(.escape)
        XCTAssertTrue(app.left.selection.isEmpty, "second Esc clears the selection as before")
    }

    func test_Escape_AfterOtherStatus_DoesNotSwallowEsc() async throws {
        let app = try await loadedApp()
        let beta = try XCTUnwrap(app.left.items.first { $0.name == "Beta.md" })
        app.typeAhead("a")
        app.left.setSelection([beta.id])
        app.statusMessage = "something else"
        _ = app.handleKey(.escape)
        XCTAssertTrue(app.left.selection.isEmpty)
    }

    // MARK: - Checksum

    func test_SHA256_KnownVectors() async throws {
        let abc = try await ChecksumService.sha256(of: root.appendingPathComponent("abc.txt"))
        XCTAssertEqual(abc, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let empty = try await ChecksumService.sha256(of: root.appendingPathComponent("Beta.md"))
        XCTAssertEqual(empty, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    func test_SHA256_LargerThanOneChunk_ReportsProgress() async throws {
        let url = root.appendingPathComponent("big.bin")
        let bytes = Data(repeating: 0x5A, count: 9 * 1024 * 1024 + 7)
        try bytes.write(to: url)
        final class Last: @unchecked Sendable { var value: Int64 = 0 }
        let last = Last()
        let hash = try await ChecksumService.sha256(of: url) { done in last.value = done }
        let expected = SHA256Reference.hex(bytes)
        XCTAssertEqual(hash, expected)
        XCTAssertEqual(last.value, Int64(bytes.count))
    }

    func test_Checksum_ExtractMatchAndReport() {
        let hash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        XCTAssertEqual(ChecksumService.extractSHA256(from: "SHA256: \(hash.uppercased())  file.dmg"), hash)
        XCTAssertNil(ChecksumService.extractSHA256(from: "no hash here 1234"))
        XCTAssertEqual(ChecksumService.matches(hash, expected: " \(hash)\n"), true)
        XCTAssertEqual(ChecksumService.matches(hash, expected: String(repeating: "0", count: 64)), false)
        XCTAssertNil(ChecksumService.matches(hash, expected: "abc"))
        XCTAssertEqual(ChecksumService.report([.init(name: "a.txt", sha256: hash)]), "\(hash)  a.txt")
    }

    func test_ChecksumCandidates_OnlyLocalFiles() async throws {
        let app = try await loadedApp()
        app.left.selectAllVisible()
        let names = Set(app.checksumCandidates().map(\.name))
        XCTAssertEqual(names, ["abc.txt", "Beta.md", "beta2.md"], "folders are skipped")
    }

    // MARK: - Links

    func test_SymbolicLink_PointsToSource() throws {
        let target = root.appendingPathComponent("Éclair")
        let source = root.appendingPathComponent("abc.txt")
        let link = try LinkService.create(.symbolicLink, to: source, in: target)
        XCTAssertEqual(link.lastPathComponent, "abc.txt")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), source.path)
    }

    func test_Alias_ResolvesToSource_AndAvoidsNameClash() throws {
        let source = root.appendingPathComponent("abc.txt")
        let alias = try LinkService.create(.alias, to: source, in: root)
        XCTAssertEqual(alias.lastPathComponent, "abc 2.txt", "same folder: conflict-free name")
        let resolved = try URL(resolvingAliasFileAt: alias)
        XCTAssertEqual(resolved.resolvingSymlinksInPath().path, source.resolvingSymlinksInPath().path)
        XCTAssertEqual(try String(contentsOf: resolved, encoding: .utf8), "abc")
    }

    func test_CreateLinks_InOtherPanel() async throws {
        let app = try await loadedApp()
        let folder = root.appendingPathComponent("Éclair")
        app.right.navigate(to: folder)
        try await waitUntil { app.right.currentURL.standardizedFileURL == folder.standardizedFileURL }
        let beta = try XCTUnwrap(app.left.items.first { $0.name == "Beta.md" })
        let abc = try XCTUnwrap(app.left.items.first { $0.name == "abc.txt" })
        app.left.setSelection([beta.id, abc.id])

        app.createLinks(.symbolicLink)

        for name in ["Beta.md", "abc.txt"] {
            let link = folder.appendingPathComponent(name)
            let destination = try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
            XCTAssertEqual(URL(fileURLWithPath: destination).resolvingSymlinksInPath().path,
                           root.appendingPathComponent(name).resolvingSymlinksInPath().path)
        }
        XCTAssertEqual(app.statusMessage, String(localized: "Symbolic link(s) created: \(2)"))
    }

    // MARK: - Findings of the in-app test

    /// + - * continue a running type-ahead prefix, so "link-to-…" can be typed
    /// past the dash. At the start of a name and after the pause they keep their
    /// usual meaning. Space keeps marking.
    func test_TypeAhead_PatternKeysContinueARunningPrefix() {
        let t0 = Date()
        let soon = t0.addingTimeInterval(0.4)
        XCTAssertEqual(TypeAhead.continuation(for: .unmarkPattern, buffer: "link", lastInput: t0, now: soon), "-")
        XCTAssertEqual(TypeAhead.continuation(for: .markPattern, buffer: "c", lastInput: t0, now: soon), "+")
        XCTAssertEqual(TypeAhead.continuation(for: .invertMarks, buffer: "a", lastInput: t0, now: soon), "*")
        XCTAssertNil(TypeAhead.continuation(for: .unmarkPattern, buffer: "", lastInput: t0, now: soon),
                     "at the start of a name: Deselect by Pattern")
        XCTAssertNil(TypeAhead.continuation(for: .unmarkPattern, buffer: "link", lastInput: t0,
                                            now: t0.addingTimeInterval(1.5)), "after the pause")
        XCTAssertNil(TypeAhead.continuation(for: .space, buffer: "link", lastInput: t0, now: soon), "Space marks")
    }

    func test_TypeAhead_DashInTheMiddleOfAName_Jumps() async throws {
        try Data().write(to: root.appendingPathComponent("link-to-docs"))
        try Data().write(to: root.appendingPathComponent("link-to-readme.txt"))
        let app = try await loadedApp()
        app.left.reload()
        try await waitUntil { app.left.items.contains { $0.name == "link-to-readme.txt" } }
        for char in "link" { app.typeAhead(String(char)) }
        XCTAssertTrue(app.handleKey(.unmarkPattern))
        for char in "to-r" {
            if char == "-" { XCTAssertTrue(app.handleKey(.unmarkPattern)) } else { app.typeAhead(String(char)) }
        }
        XCTAssertEqual(app.typeAheadBuffer, "link-to-r")
        XCTAssertEqual(app.left.cursorItem?.name, "link-to-readme.txt")
    }

    /// The hashes sit in a monospaced, selectable block without hyphenation.
    /// NSAlert's informative text hyphenated a 64-character hash at the line
    /// break ("…b41e-"), and the hyphen read like part of the checksum.
    func test_ChecksumAlert_ShowsHashesUnhyphenated() throws {
        let hash = String(repeating: "0123456789abcdef", count: 4)
        let text = ChecksumService.report([.init(name: "file.txt", sha256: hash)])
        let alert = AppViewModel.makeChecksumAlert(title: String(localized: "SHA-256 Checksum"), text: text, note: nil)
        XCTAssertFalse(alert.informativeText.contains(hash))
        let field = try XCTUnwrap(alert.accessoryView as? NSTextField)
        XCTAssertEqual(field.stringValue, text)
        XCTAssertTrue(field.isSelectable)
        let style = try XCTUnwrap(field.attributedStringValue.attribute(.paragraphStyle, at: 0,
                                                                         effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(style.hyphenationFactor, 0)
        XCTAssertFalse(style.usesDefaultHyphenation)
        XCTAssertEqual(style.lineBreakMode, .byCharWrapping)
        XCTAssertGreaterThan(field.frame.height, 0, "the accessory view has a size of its own")
    }

    /// The keyboard help lists ⌘⇧W. Its F2 row says that marked items take
    /// precedence over the item under the cursor.
    func test_HelpView_ListsCloseWindow_AndTheRenameTarget() {
        let rows = HelpView.groups.flatMap(\.rows)
        XCTAssertTrue(rows.contains { $0.keys == "⌘⇧W" && $0.action == "Close Window" })
        XCTAssertEqual(rows.first { $0.keys == "F2" }?.action,
                       "Rename the marked item, or the item under the cursor if nothing is marked")
    }

    private final class MixedVolumeListing: DirectoryLister {
        override func list(url: URL, showHidden: Bool) async throws -> [FileItem] {
            var items = try await super.list(url: url, showHidden: showHidden)
            for index in items.indices { items[index].volumeMayLackTrash = items[index].name == "Beta.md" }
            return items
        }
    }

    func test_DeleteLabel_FollowsMarksBeforeCursorOnMixedVolumes() async throws {
        let suite = "MixedVolumeListing-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let panel = PanelViewModel(side: .left, fallbackURL: root, showHidden: false, lister: MixedVolumeListing(),
                                   persistence: PanelTabsPersistence(defaults: defaults))
        await panel.load()
        let local = try XCTUnwrap(panel.items.first { $0.name == "abc.txt" })
        let mounted = try XCTUnwrap(panel.items.first { $0.name == "Beta.md" })
        panel.setCursor(mounted.id)
        XCTAssertTrue(panel.usesDeleteLabel)
        panel.setSelection([local.id])
        XCTAssertFalse(panel.usesDeleteLabel)
        panel.setSelection([local.id, mounted.id])
        XCTAssertTrue(panel.usesDeleteLabel)
        panel.setCursor(local.id)
        XCTAssertTrue(panel.usesDeleteLabel)
        panel.clearSelection()
        XCTAssertFalse(panel.usesDeleteLabel)
    }

    func test_F8_DoesNotSendMixedVolumesToPartialPermanentDeletion() async throws {
        let app = try await loadedApp()
        let files = app.left.items.filter { $0.kind == .regularFile }
        XCTAssertGreaterThan(files.count, 1)
        let first = try XCTUnwrap(files.first)
        XCTAssertEqual(app.localDeleteRoute(for: files) { _ in true }, .trash)
        XCTAssertEqual(app.localDeleteRoute(for: files) { _ in false }, .permanent)
        XCTAssertEqual(app.localDeleteRoute(for: files) { $0 == first.url }, .mixed)
        XCTAssertEqual(app.localDeleteRoute(for: files.reversed()) { $0 == first.url }, .mixed)
    }

    func test_F8_IdentifiesEqualNamesInDifferentSearchFolders() async throws {
        let app = try await loadedApp()
        let item = try XCTUnwrap(app.left.items.first { $0.name == "abc.txt" })
        let hits = ["A", "B"].map { folder in
            FileItem(id: folder, url: root.appendingPathComponent(folder).appendingPathComponent(item.name),
                     name: item.name, displayName: item.name, kind: .regularFile, size: 3, modificationDate: nil,
                     typeDescription: "Text", isHidden: false, isDirectoryLike: false, isRecursiveSearchResult: true)
        }
        let text = AppViewModel.trashConfirmation(items: hits, side: .right).informativeText
        XCTAssertTrue(text.contains("A/abc.txt"))
        XCTAssertTrue(text.contains("B/abc.txt"))
    }

    func test_F8Confirmation_IdentifiesTheSourcePanelAndItsItems() async throws {
        let app = try await loadedApp()
        let item = try XCTUnwrap(app.right.items.first { $0.name == "abc.txt" })
        for side in PanelSide.allCases {
            let alert = AppViewModel.trashConfirmation(items: [item], side: side)
            let label = side == .left ? String(localized: "Left") : String(localized: "Right")
            XCTAssertTrue(alert.informativeText.contains(label), alert.informativeText)
            XCTAssertTrue(alert.informativeText.contains(item.name), alert.informativeText)
            XCTAssertEqual(alert.buttons.last?.keyEquivalent, "\u{1b}")
        }
    }

    func test_DeleteMenu_MatchesServerAndLocalActionWithoutConnecting() async throws {
        let app = try await loadedApp()
        let panel = app.left
        panel.setCursor(try XCTUnwrap(panel.items.first { $0.name == "abc.txt" }).id)
        XCTAssertEqual(AppCommands.deleteTitle(panel: panel, functionKey: true), String(localized: "F8 Move to Trash"))
        XCTAssertEqual(AppCommands.deleteTitle(panel: panel, functionKey: false), String(localized: "Move to Trash"))
        panel.currentURL = try XCTUnwrap(RemoteLocation.url(host: "qa@server.invalid", path: "/test"))
        XCTAssertTrue(panel.isRemote)
        XCTAssertEqual(AppCommands.deleteTitle(panel: panel, functionKey: true), String(localized: "F8 Delete"))
        XCTAssertEqual(AppCommands.deleteTitle(panel: panel, functionKey: false), String(localized: "Delete"))
    }

    /// F8 reads "Trash" in a local panel, where it moves to the Trash. On an SSH
    /// server it reads "Delete", because it deletes for good there.
    func test_FunctionKeyBar_F8LabelFollowsThePanel() {
        XCTAssertEqual(FunctionKeyBar.trashLabel(useDelete: false), String(localized: "Trash"))
        XCTAssertEqual(FunctionKeyBar.trashLabel(useDelete: true), String(localized: "Delete"))
    }

    /// The column navigator follows the panel's hidden-files setting, so a hidden
    /// folder can be reached through it.
    func test_ColumnBrowser_FollowsTheHiddenFilesSetting() throws {
        let folder = root.appendingPathComponent("with-hidden")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".config"),
                                                withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent("a.txt"))
        XCTAssertEqual(ColumnBrowserView.entries(of: folder, showHidden: false).map(\.lastPathComponent), ["a.txt"])
        XCTAssertEqual(ColumnBrowserView.entries(of: folder, showHidden: true).map(\.lastPathComponent),
                       [".config", "a.txt"])
    }

    /// A listing that started before the cache was cleared must not fill the cache
    /// when it finishes late. The cache may belong to another root or hidden-files
    /// setting by then.
    func test_ColumnBrowser_DropsAListingFromBeforeTheCacheWasCleared() {
        let coordinator = ColumnBrowserView.Coordinator(ColumnBrowserView(rootURL: root, onChoose: { _ in }))
        let started = coordinator.generation
        coordinator.clearCache()
        XCTAssertFalse(coordinator.store([(url: root.appendingPathComponent("abc.txt"), isDirectory: false)],
                                         for: root, startedIn: started), "a stale listing is dropped")
        XCTAssertTrue(coordinator.store([], for: root, startedIn: coordinator.generation))
    }

    /// F5 or ⌘V onto a symbolic link to the source is skipped as the same file,
    /// without a conflict question. The status line names the skip, and the link
    /// stays as it was.
    func test_Copy_OntoLinkToTheSource_NamesTheSkip() async throws {
        let source = root.appendingPathComponent("abc.txt")
        let folder = root.appendingPathComponent("Éclair")
        let link = folder.appendingPathComponent("abc.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        let service = FileOperationService()
        _ = try await service.copy(urls: [source], to: folder, conflictResolver: { _, _ in
            XCTFail("the same file is no conflict to ask about")
            return nil
        })
        XCTAssertEqual(AppViewModel.skippedEntriesSuffix(service), " · " + String(localized:
            "\(1) items skipped: the destination is the source or a link to it"))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), source.path)
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "abc")
    }

    func test_SHA256_FIFO_RejectsImmediatelyWithoutHanging() async throws {
        let fifo = root.appendingPathComponent("pipe.fifo")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        do {
            _ = try await ChecksumService.sha256(of: fifo)
            XCTFail("FIFO must be rejected instead of hanging open()")
        } catch {
            // Expected error
        }
    }

    func test_ChecksumCandidates_ExcludesPackagesAndFIFOs_IncludesRegularSymlinks() async throws {
        let bundle = root.appendingPathComponent("Sample.app/Contents")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try Data("bin".utf8).write(to: bundle.appendingPathComponent("Info.plist"))
        let fifo = root.appendingPathComponent("pipe.fifo")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        let fileLink = root.appendingPathComponent("link-abc.txt")
        try FileManager.default.createSymbolicLink(at: fileLink, withDestinationURL: root.appendingPathComponent("abc.txt"))
        let dirLink = root.appendingPathComponent("link-dir")
        try FileManager.default.createSymbolicLink(at: dirLink, withDestinationURL: root.appendingPathComponent("Éclair"))

        let app = try await loadedApp()
        app.left.selectAllVisible()
        let names = Set(app.checksumCandidates().map(\.name))
        XCTAssertEqual(names, ["abc.txt", "Beta.md", "beta2.md", "link-abc.txt"])
    }
}

/// Independent SHA-256 via CryptoKit's one-shot API, to check the streaming path.
enum SHA256Reference {
    static func hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
