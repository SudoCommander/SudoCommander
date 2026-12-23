import XCTest
@testable import SudoCommander

/// Hands out a search stream the test feeds by hand and counts list/search calls.
private final class ControlledLister: DirectoryLister {
    private(set) var searchCalls = 0
    private(set) var listCalls = 0
    private(set) var continuation: AsyncThrowingStream<FileItem, Error>.Continuation?
    var beforeList: (@Sendable () async -> Void)?
    var simulateUnreadable = false
    private(set) var lastEngine: SearchEngine?
    private(set) var tracker: SearchProgress?

    override func list(url: URL, showHidden: Bool) async throws -> [FileItem] {
        listCalls += 1
        await beforeList?()
        if simulateUnreadable { throw CocoaError(.fileReadNoPermission) }
        return try await super.list(url: url, showHidden: showHidden)
    }

    override func searchRecursively(
        rootURL: URL,
        query: String,
        showHidden: Bool,
        extensions: [String] = [],
        engine: SearchEngine? = nil,
        limit: Int? = nil,
        progress: SearchProgress? = nil,
        onSkippedErrors: (@Sendable (Int) -> Void)? = nil
    ) -> AsyncThrowingStream<FileItem, Error> {
        searchCalls += 1
        lastEngine = engine
        tracker = progress
        let (stream, continuation) = AsyncThrowingStream<FileItem, Error>.makeStream()
        self.continuation = continuation
        return stream
    }
}

private actor ListPause {
    let entered: XCTestExpectation
    private var gate: CheckedContinuation<Void, Never>?
    init(_ entered: XCTestExpectation) { self.entered = entered }
    func wait() async { await withCheckedContinuation { gate = $0; entered.fulfill() } }
    func release() { gate?.resume(); gate = nil }
}

/// A server or archive filters its current listing. Its controls must leave the
/// local folder preference intact, both in memory and when the panel reopens.
@MainActor
final class SearchScopePreferenceTests: XCTestCase {
    func test_RemoteAndArchiveToggle_PreservesLocalSubfolderPreference() throws {
        let suite = "SearchScope-\(UUID().uuidString)"
        let store = PanelTabsPersistence(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        defer { store.defaults.removePersistentDomain(forName: suite) }
        let service = RemoteFileService(commandRunner: { _, _ in
            XCTFail("Filtering a synthetic listing must not contact a server")
            throw CancellationError()
        })
        func panel(_ url: URL) -> PanelViewModel {
            PanelViewModel(side: .left, fallbackURL: url, showHidden: false, lister: ControlledLister(),
                           remote: service, persistence: store)
        }
        let local = URL(fileURLWithPath: "/synthetic-local", isDirectory: true)
        let remote = try XCTUnwrap(RemoteLocation.url(host: "fixture.invalid", path: "/docs"))
        let archive = try XCTUnwrap(URL(string: "\(ArchiveLocation.scheme)://fixture/docs"))
        for location in [remote, archive] {
            for initial in [false, true] {
                let original = panel(local)
                if original.searchIncludesSubfolders != initial { original.toggleSubfolderSearch() }
                original.searchInContent = true
                let filter = panel(location)
                XCTAssertEqual(filter.searchIncludesSubfolders, initial)
                filter.searchQuery = "sample"
                XCTAssertEqual(filter.effectiveSearchQuery, "sample", "Disabled content mode must allow name filtering")
                filter.searchQuery = "text:explicit"
                XCTAssertEqual(filter.activeContentSearchText, "explicit", "Keep explicit unsupported queries visible")
                filter.toggleSubfolderSearch()
                XCTAssertFalse(filter.isRecursiveSearchActive)
                XCTAssertEqual(filter.searchIncludesSubfolders, initial, "Active panel at \(location)")
                XCTAssertEqual(panel(local).searchIncludesSubfolders, initial, "Local preference after \(location)")
                let app = AppViewModel(testingLeft: filter, right: original)
                app.escapeSearch(on: filter)
                XCTAssertTrue(panel(local).searchInContent, "Leaving a nonlocal filter must preserve the local mode")
            }
        }
    }
}

/// Interrupting a long recursive search: clicking into the result list, the
/// first Escape and returning to the app must neither empty the list nor
/// restart the search.
@MainActor
final class RecursiveSearchInterruptTests: XCTestCase {

    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecursiveSearchInterrupt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: root.appendingPathComponent("flat.txt").path, contents: Data())
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makePanel(_ lister: DirectoryLister = ControlledLister(), side: PanelSide = .left) async throws -> PanelViewModel {
        let suite = "RecursiveSearchInterrupt-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let panel = PanelViewModel(side: side, fallbackURL: root, showHidden: false, lister: lister,
                                   persistence: PanelTabsPersistence(defaults: defaults))
        panel.setSearchIncludesSubfolders(true)
        panel.reload()
        try await waitUntil { !panel.isLoading && self.names(panel).contains("flat.txt") }
        return panel
    }

    /// Starts a recursive search and delivers the given matches through the controlled stream.
    private func startSearch(_ panel: PanelViewModel, lister: ControlledLister, hits: [String]) async throws {
        panel.searchQuery = ".msg"
        XCTAssertTrue(panel.isSearchingRecursively)
        try await feed(lister, hits)
        try await waitUntil { self.names(panel) == Set(hits) }
    }

    /// Yields each match after the panel's 50 ms flush interval, so every one reaches the list.
    private func feed(_ lister: ControlledLister, _ hits: [String]) async throws {
        for name in hits {
            try await Task.sleep(nanoseconds: 60_000_000)
            lister.continuation?.yield(hit(name))
        }
    }

    private func hit(_ name: String) -> FileItem {
        let url = root.appendingPathComponent("sub/\(name)")
        return FileItem(id: url.path, url: url, name: name, displayName: name,
                        kind: .regularFile, size: 1, modificationDate: nil,
                        typeDescription: "", isHidden: false, isDirectoryLike: false,
                        isRecursiveSearchResult: true)
    }

    private func names(_ panel: PanelViewModel) -> Set<String> {
        Set(panel.items.filter { !$0.isParentEntry }.map(\.name))
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), "Condition not reached in time")
    }

    func test_ProgressPublishesAnEarlyHitEvenIfTheStreamThenFallsSilent() async throws {
        let lister = ControlledLister()
        let panel = try await makePanel(lister)
        panel.searchQuery = "early"
        lister.continuation?.yield(hit("early.txt"))
        try await waitUntil { panel.searchProgress != nil }
        XCTAssertTrue(panel.isSearchingRecursively)
        XCTAssertEqual(panel.visibleObjectCount, 1)
        XCTAssertTrue(panel.stopRunningSearch())
        XCTAssertEqual(names(panel), ["early.txt"])
    }

    func test_ProgressIdentifiesNetworkWaitAndTracksTheRemainingFile() throws {
        let tracker = SearchProgress(content: SearchQueryParser.parse("text:needle"), started: 0)
        tracker.setEngine(.filesystem)
        XCTAssertFalse(tracker.snapshot(now: 6).waitingForNetwork)
        tracker.setNetworkVolume(true)
        XCTAssertFalse(tracker.snapshot(now: 4).waitingForNetwork)
        XCTAssertTrue(tracker.snapshot(now: 5).waitingForNetwork)
        let slow = root.appendingPathComponent("slow.txt")
        let fast = root.appendingPathComponent("fast.txt")
        tracker.discoveredFile()
        tracker.discoveredFile()
        tracker.checkingFile(fast)
        tracker.checkingFile(slow)
        tracker.checkedFile(fast)
        XCTAssertEqual(tracker.snapshot().location, slow)
        XCTAssertFalse(tracker.snapshot().waitingForNetwork)
        XCTAssertNil(tracker.snapshot().fraction)
        tracker.finishedDiscovery()
        XCTAssertEqual(tracker.snapshot().fraction, 0.5)
        XCTAssertEqual(tracker.snapshot(now: 3661).clock, "1:01:01")
    }

    func test_ProgressWithNoMatches_IsIndependentPerPanelAndFreezesOnStop() async throws {
        let first = ControlledLister(), second = ControlledLister()
        let left = try await makePanel(first), right = try await makePanel(second, side: .right)
        left.searchQuery = "absent"
        right.searchQuery = "other"
        let walk = try XCTUnwrap(first.tracker), index = try XCTUnwrap(second.tracker)
        walk.setEngine(.filesystem)
        index.setEngine(.spotlight)
        XCTAssertNil(left.searchProgress, "Do not flash the running indicator immediately")
        let last = root.appendingPathComponent("sub/two.txt")
        walk.visited(root.appendingPathComponent("one.txt"))
        walk.visited(last)
        try await waitUntil { left.searchProgress?.entriesChecked == 2 && right.searchProgress?.engine == .spotlight }
        XCTAssertEqual(left.visibleObjectCount, 0)
        XCTAssertEqual(left.searchProgress?.location, last)
        XCTAssertNil(right.searchProgress?.location)
        XCTAssertEqual(right.searchProgress?.entriesChecked, 0)

        XCTAssertTrue(left.stopRunningSearch())
        let stopped = try XCTUnwrap(left.searchProgress)
        XCTAssertEqual(stopped.entriesChecked, 2)
        walk.visited(root.appendingPathComponent("late.txt"))
        let clock = try XCTUnwrap(right.searchProgress).elapsed
        try await waitUntil { (right.searchProgress?.elapsed ?? 0) > clock }
        XCTAssertTrue(right.isSearchingRecursively)
        XCTAssertEqual(left.searchProgress?.elapsed, stopped.elapsed)
        XCTAssertEqual(left.searchProgress?.entriesChecked, 2)
        left.clearSearch()
        XCTAssertNil(left.searchProgress)
        right.clearSearch()
    }

    func test_ProgressReplacement_IgnoresOldWalkAndWaitsForFinalContentTotal() async throws {
        let lister = ControlledLister()
        let panel = try await makePanel(lister)
        panel.searchQuery = "first"
        let old = try XCTUnwrap(lister.tracker)
        old.setEngine(.filesystem)
        old.visited(root.appendingPathComponent("previous"))
        try await waitUntil { panel.searchProgress?.entriesChecked == 1 }

        panel.searchQuery = "text:second"
        XCTAssertNil(panel.searchProgress)
        let current = try XCTUnwrap(lister.tracker)
        XCTAssertFalse(old === current)
        current.setEngine(.filesystem)
        current.discoveredFile()
        current.checkingFile(root.appendingPathComponent("first.txt"))
        current.checkedFile(root.appendingPathComponent("first.txt"))
        let pending = root.appendingPathComponent("next.txt")
        current.discoveredFile()
        current.checkingFile(pending)
        old.visited(root.appendingPathComponent("stale"))
        try await waitUntil { panel.searchProgress?.filesChecked == 1 }
        XCTAssertNil(panel.searchProgress?.totalFiles, "More files could be discovered")
        XCTAssertEqual(panel.searchProgress?.location, pending)
        XCTAssertEqual(panel.searchProgress?.entriesChecked, 0)
        current.finishedDiscovery()
        try await waitUntil { panel.searchProgress?.totalFiles == 2 }
        XCTAssertEqual(panel.searchProgress?.filesChecked, 1)
        current.checkedFile(pending)
        lister.continuation?.finish()
        try await waitUntil { !panel.isSearchingRecursively }
        XCTAssertEqual(panel.searchProgress?.filesChecked, 2)
        XCTAssertEqual(panel.searchProgress?.totalFiles, 2)
        panel.setSearchIncludesSubfolders(false)
        XCTAssertNil(panel.searchProgress)
        panel.clearSearch()
    }

    func test_ProgressCountsNonMatchesAndOnlyChecksEligibleFileContents() async throws {
        let folder = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("needle".utf8).write(to: folder.appendingPathComponent("yes.txt"))
        try Data("different".utf8).write(to: folder.appendingPathComponent("no.txt"))
        try Data("needle".utf8).write(to: folder.appendingPathComponent("ignored.log"))
        let panel = try await makePanel(DirectoryLister())
        panel.showHidden = true // Force a real filesystem walk even in an indexed test directory.
        panel.searchQuery = "absent"
        try await waitUntil { !panel.isSearchingRecursively }
        XCTAssertEqual(panel.visibleObjectCount, 0)
        XCTAssertEqual(panel.searchProgress?.engine, .filesystem)
        XCTAssertEqual(panel.searchProgress?.entriesChecked, 5, "The folder and all four files were examined")
        XCTAssertNil(panel.searchProgress?.totalFiles)

        panel.searchQuery = "text:needle *.txt >3B"
        try await waitUntil { !panel.isSearchingRecursively }
        XCTAssertEqual(names(panel), ["yes.txt"])
        XCTAssertEqual(panel.searchProgress?.entriesChecked, 5)
        XCTAssertEqual(panel.searchProgress?.filesChecked, 2, "Skip ignored.log and the empty flat.txt")
        XCTAssertEqual(panel.searchProgress?.totalFiles, 2)
    }

    /// Regression: the SwiftUI search field writes its unchanged text back when it
    /// loses focus (click into the list). That write restarted the search and
    /// emptied the list.
    func test_UnchangedQueryWrite_DuringRunningSearch_KeepsSearchAndMatches() async throws {
        let lister = ControlledLister()
        let panel = try await makePanel(lister)
        try await startSearch(panel, lister: lister, hits: ["a.msg", "b.msg"])

        panel.searchQuery = ".msg"
        panel.searchInContent = false

        XCTAssertEqual(lister.searchCalls, 1, "an unchanged value must not restart the search")
        XCTAssertTrue(panel.isSearchingRecursively)
        XCTAssertEqual(names(panel), ["a.msg", "b.msg"])
        try await feed(lister, ["c.msg"])
        try await waitUntil { self.names(panel) == ["a.msg", "b.msg", "c.msg"] }
    }

    func test_StopRunningSearch_KeepsMatches_AndIgnoresLateResults() async throws {
        let lister = ControlledLister()
        let panel = try await makePanel(lister)
        try await startSearch(panel, lister: lister, hits: ["a.msg", "b.msg"])

        XCTAssertTrue(panel.stopRunningSearch())
        XCTAssertFalse(panel.isSearchingRecursively)
        XCTAssertFalse(panel.isLoading)
        XCTAssertTrue(panel.recursiveSearchStopped)
        XCTAssertEqual(names(panel), ["a.msg", "b.msg"])

        try await feed(lister, ["late.msg"])
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(names(panel), ["a.msg", "b.msg"], "the stopped stream must not add matches")
        XCTAssertFalse(panel.stopRunningSearch(), "nothing left to stop")

        panel.clearSearch()
        XCTAssertFalse(panel.recursiveSearchStopped)
        XCTAssertEqual(names(panel), ["flat.txt"])
    }

    func test_Escape_FirstStopsRunningSearch_SecondClearsIt() async throws {
        let lister = ControlledLister()
        let panel = try await makePanel(lister)
        let other = try await makePanel(DirectoryLister())
        let app = AppViewModel(testingLeft: panel, right: other)
        app.activate(.left)
        try await startSearch(panel, lister: lister, hits: ["a.msg", "b.msg"])

        _ = app.handleKey(.escape)
        XCTAssertTrue(panel.isSearching, "the first Escape keeps the search")
        XCTAssertTrue(panel.recursiveSearchStopped)
        XCTAssertEqual(names(panel), ["a.msg", "b.msg"])

        _ = app.handleKey(.escape)
        XCTAssertFalse(panel.isSearching, "the second Escape clears it")
        XCTAssertEqual(names(panel), ["flat.txt"])
    }

    /// A fast second F2 can run after the first rename has committed but before
    /// its directory read has returned. Both spellings refer to the same entry.
    func test_F2_SecondRenameBeforeListingReturnsUsesTheNewUnicodeSpelling() async throws {
        let decomposed = "U\u{0308}bung.txt", composed = "\u{00DC}bung.txt"
        let contents = Data("same content".utf8)
        try POSIXFileSystem.createFile(in: root, name: decomposed, contents: contents)
        var original = stat()
        XCTAssertEqual(lstat(root.appendingPathComponent(decomposed).path, &original), 0)
        func checkEntry(_ expected: String, line: UInt = #line) {
            let listing = POSIXFileSystem.storedNameListing(in: root)
            XCTAssertTrue(listing.twins.isEmpty, line: line)
            XCTAssertEqual(listing.names.count, 2, "Only the fixture and flat.txt should exist", line: line)
            guard let stored = listing.names[expected] else { return XCTFail("Missing entry", line: line) }
            XCTAssertEqual(Array(stored.utf8), Array(expected.utf8), line: line)
            let url = root.appendingPathComponent(stored)
            var actual = stat()
            XCTAssertEqual(lstat(url.path, &actual), 0, line: line)
            XCTAssertEqual(actual.st_dev, original.st_dev, line: line)
            XCTAssertEqual(actual.st_ino, original.st_ino, line: line)
            XCTAssertEqual(try Data(contentsOf: url), contents, line: line)
        }
        checkEntry(decomposed)
        let lister = ControlledLister()
        let panel = try await makePanel(lister), peer = try await makePanel()
        let app = AppViewModel(testingLeft: panel, right: peer)
        panel.setCursor(try XCTUnwrap(panel.items.first { $0.name.utf8.elementsEqual(decomposed.utf8) }?.id))
        let entered = expectation(description: "first rename committed, panel listing suspended")
        let pause = ListPause(entered)
        lister.beforeList = { await pause.wait() }
        let second = expectation(description: "second F2 prompt before the listing returns")
        var presets = [[UInt8]]()
        app.errorPresenterOverride = { XCTFail("Unexpected rename error: \($0)") }
        app.promptOverride = { _, _, preset in
            presets.append(Array(preset.utf8))
            switch presets.count {
            case 1: return composed
            case 2: second.fulfill(); return decomposed
            default: XCTFail("Unexpected repeated prompt"); return nil
            }
        }
        XCTAssertTrue(app.handleKey(.f2))
        await fulfillment(of: [entered], timeout: 3)
        lister.beforeList = nil
        XCTAssertTrue(panel.isLoading)
        checkEntry(composed)
        XCTAssertTrue(app.handleKey(.f2))
        await fulfillment(of: [second], timeout: 3)
        await pause.release()
        try await waitUntil { !panel.isLoading }
        XCTAssertEqual(presets, [Array(decomposed.utf8), Array(composed.utf8)])
        checkEntry(decomposed)
    }

    func test_F2_DoesNotRenameAReplacementThatAppearedDuringThePrompt() async throws {
        let panel = try await makePanel(), peer = try await makePanel()
        let app = AppViewModel(testingLeft: panel, right: peer)
        let original = try XCTUnwrap(panel.items.first { $0.name == "flat.txt" })
        XCTAssertNotNil(original.listedInode)
        panel.setCursor(original.id)
        let saved = root.appendingPathComponent("saved.txt")
        let destination = root.appendingPathComponent("renamed.txt")
        let replacement = Data("different file".utf8)
        var prompted = false
        var rejected = false
        app.promptOverride = { _, _, _ in
            guard !prompted else { return nil }
            prompted = true
            do {
                try FileManager.default.moveItem(at: original.url, to: saved)
                try replacement.write(to: original.url)
            } catch { XCTFail("Unable to replace fixture: \(error)") }
            return destination.lastPathComponent
        }
        app.errorPresenterOverride = { _ in rejected = true }
        XCTAssertTrue(app.handleKey(.f2))
        try await waitUntil { rejected || FileManager.default.fileExists(atPath: destination.path) }
        XCTAssertTrue(rejected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(try Data(contentsOf: original.url), replacement)
        XCTAssertEqual(try Data(contentsOf: saved), Data())
    }

    func test_F2_DeepSearchHitIsReplacedOnlyIfNewNameMatches_AndOtherPanelRefreshes() async throws {
        let nested = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let old = nested.appendingPathComponent("note-before.txt")
        try Data("fixture".utf8).write(to: old)
        let panel = try await makePanel(DirectoryLister()), other = try await makePanel(DirectoryLister())
        other.navigate(to: nested)
        let app = AppViewModel(testingLeft: panel, right: other)
        panel.searchQuery = "note"
        try await waitUntil { !panel.isLoading && self.names(panel) == ["note-before.txt"] && self.names(other) == ["note-before.txt"] }
        for name in ["note-after.txt", "unrelated.txt"] {
            let item = try XCTUnwrap(panel.items.first { !$0.isParentEntry })
            panel.setCursor(item.id)
            app.promptOverride = { _, _, _ in name }
            try app.renameSelectedItem()
            let allHits = name.hasPrefix("note") ? [name] : []
            try await waitUntil { self.names(other) == [name] && !panel.isLoading &&
                panel.items.filter { !$0.isParentEntry }.map(\.name) == allHits }
            XCTAssertEqual(try Data(contentsOf: nested.appendingPathComponent(name)), Data("fixture".utf8))
        }
    }

    func test_F2_OldPromptCannotClearOrRestartADifferentSearchOrSameFolderTab() async throws {
        for changeTab in [false, true] {
            let original = root.appendingPathComponent(changeTab ? "rename-tab.txt" : "rename-query.txt")
            try Data("fixture".utf8).write(to: original)
            let panel = try await makePanel(DirectoryLister()), other = try await makePanel(DirectoryLister())
            let app = AppViewModel(testingLeft: panel, right: other)
            panel.searchQuery = original.lastPathComponent
            try await waitUntil { !panel.isLoading && self.names(panel) == [original.lastPathComponent] }
            panel.setCursor(try XCTUnwrap(panel.items.first?.id))
            var savedGeneration: UInt64?
            var selected: FileItem.ID?
            app.promptOverride = { _, _, _ in
                if changeTab { panel.addTab() }
                panel.searchQuery = "flat"
                try? await self.waitUntil { !panel.isLoading && self.names(panel) == ["flat.txt"] }
                selected = panel.items.first?.id
                panel.setSelection(Set([selected].compactMap { $0 }))
                savedGeneration = panel.loadGeneration
                return changeTab ? "done-tab.txt" : "done-query.txt"
            }
            try app.renameSelectedItem()
            try await waitUntil { !FileManager.default.fileExists(atPath: original.path) }
            XCTAssertEqual(panel.loadGeneration, try XCTUnwrap(savedGeneration), "the stale prompt must not schedule a reload")
            XCTAssertEqual(panel.selection, [try XCTUnwrap(selected)])
            XCTAssertEqual(panel.searchQuery, "flat")
        }
    }

    func test_F2_SameSearchReloadedDuringPrompt_StillReflectsRename() async throws {
        let dir = root.appendingPathComponent("deep")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let old = dir.appendingPathComponent("hit-old.txt")
        try Data("fixture".utf8).write(to: old)
        let owner = try await makePanel(DirectoryLister()), peer = try await makePanel(DirectoryLister())
        let app = AppViewModel(testingLeft: owner, right: peer)
        owner.searchQuery = "hit"
        try await waitUntil { !owner.isLoading && self.names(owner) == ["hit-old.txt"] }
        owner.setCursor(try XCTUnwrap(owner.items.first?.id))
        app.promptOverride = { _, _, _ in
            let oldGeneration = owner.recursiveSearchGeneration
            owner.reload()
            try? await self.waitUntil { owner.recursiveSearchGeneration > oldGeneration && !owner.isLoading &&
                self.names(owner) == ["hit-old.txt"] }
            return "hit-new.txt"
        }
        try app.renameSelectedItem()
        try await waitUntil { !owner.isLoading && self.names(owner) == ["hit-new.txt"] }
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
    }

    func test_F2_InFlightSameRootListingDoesNotReintroduceStaleIndexResults() async throws {
        let dir = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: dir.appendingPathComponent("old.msg"))
        let lister = ControlledLister()
        let owner = try await makePanel(lister), peer = try await makePanel(DirectoryLister())
        let app = AppViewModel(testingLeft: owner, right: peer)
        try await startSearch(owner, lister: lister, hits: ["old.msg"])
        lister.continuation?.finish()
        try await waitUntil { !owner.isLoading }
        owner.setCursor(try XCTUnwrap(owner.items.first?.id))
        let entered = expectation(description: "listing suspended before search restart")
        let pause = ListPause(entered)
        lister.beforeList = { await pause.wait() }
        app.promptOverride = { _, _, _ in
            owner.reload()
            await self.fulfillment(of: [entered], timeout: 2)
            return "new.msg"
        }
        try app.renameSelectedItem()
        try await waitUntil { self.names(owner) == ["new.msg"] }
        lister.beforeList = nil
        await pause.release()
        try await waitUntil { lister.searchCalls == 2 }
        // The filesystem sees the published name; the simulated index has not indexed it yet.
        if lister.lastEngine == .filesystem { try await feed(lister, ["new.msg"]) }
        lister.continuation?.finish()
        try await waitUntil { !owner.isLoading }
        XCTAssertEqual(names(owner), ["new.msg"])
    }

    func test_F2_BothPanelsSearchingFromAnAncestorLoseTheOldDeepPath() async throws {
        let nested = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: nested.appendingPathComponent("old.msg"))
        let owner = try await makePanel(DirectoryLister()), peer = try await makePanel(DirectoryLister())
        let app = AppViewModel(testingLeft: owner, right: peer)
        owner.searchQuery = ".msg"
        peer.searchQuery = ".msg"
        try await waitUntil { !owner.isLoading && !peer.isLoading && self.names(owner) == ["old.msg"] &&
            self.names(peer) == ["old.msg"] }
        owner.setCursor(try XCTUnwrap(owner.items.first?.id))
        app.promptOverride = { _, _, _ in "new.msg" }
        try app.renameSelectedItem()
        try await waitUntil { self.names(owner) == ["new.msg"] && self.names(peer) == ["new.msg"] }
        XCTAssertEqual(try Data(contentsOf: nested.appendingPathComponent("new.msg")), Data("fixture".utf8))
    }

    func test_F2_AChangedQueryAlreadyShowingTheOldFileRetainsItsOwnSelection() async throws {
        let dir = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: dir.appendingPathComponent("old.txt"))
        let owner = try await makePanel(DirectoryLister()), peer = try await makePanel(DirectoryLister())
        let app = AppViewModel(testingLeft: owner, right: peer)
        owner.searchQuery = "old"
        try await waitUntil { !owner.isLoading && self.names(owner) == ["old.txt"] }
        owner.setCursor(try XCTUnwrap(owner.items.first?.id))
        var keptID: FileItem.ID?
        app.promptOverride = { _, _, _ in
            owner.searchQuery = ".txt"
            try? await self.waitUntil { !owner.isLoading && self.names(owner) == ["old.txt", "flat.txt"] }
            keptID = owner.items.first { $0.name == "flat.txt" }?.id
            owner.setSelection(Set([keptID].compactMap { $0 }))
            return "new.txt"
        }
        try app.renameSelectedItem()
        try await waitUntil { self.names(owner) == ["new.txt", "flat.txt"] }
        XCTAssertEqual(owner.searchQuery, ".txt")
        XCTAssertEqual(owner.selection, [try XCTUnwrap(keptID)])
    }

    func test_F2_StoppedSearchRenamesOnlyDeliveredHitsWithoutRestartingTheSearch() async throws {
        let dir = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in ["old.msg", "never-delivered.msg"] { try Data(name.utf8).write(to: dir.appendingPathComponent(name)) }
        let lister = ControlledLister()
        let owner = try await makePanel(lister), peer = try await makePanel(DirectoryLister())
        let app = AppViewModel(testingLeft: owner, right: peer)
        try await startSearch(owner, lister: lister, hits: ["old.msg"])
        XCTAssertTrue(owner.stopRunningSearch())
        owner.setCursor(try XCTUnwrap(owner.items.first?.id))
        app.promptOverride = { _, _, _ in "new.msg" }
        try app.renameSelectedItem()
        try await waitUntil { self.names(owner) == ["new.msg"] }
        XCTAssertTrue(owner.recursiveSearchStopped)
        XCTAssertEqual(lister.searchCalls, 1)
        XCTAssertFalse(owner.isSearchingRecursively)
    }

    func test_F2_OtherSearchInPhysicalParentCanGainHitThatOnlyMatchesTheNewName() async throws {
        let dir = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("owned".utf8).write(to: dir.appendingPathComponent("before.txt"))
        let owner = try await makePanel(DirectoryLister()), peer = try await makePanel(DirectoryLister())
        let app = AppViewModel(testingLeft: owner, right: peer)
        peer.navigate(to: dir)
        peer.searchQuery = "after"
        owner.searchQuery = "before"
        try await waitUntil { !owner.isLoading && !peer.isLoading && self.names(owner) == ["before.txt"] && self.names(peer).isEmpty }
        owner.setCursor(try XCTUnwrap(owner.items.first?.id))
        app.promptOverride = { _, _, _ in "after.txt" }
        try app.renameSelectedItem()
        try await waitUntil { self.names(owner).isEmpty && self.names(peer) == ["after.txt"] }
        XCTAssertEqual(peer.items.filter { !$0.isParentEntry }.count, 1)
    }

    func test_AppActivation_KeepsRecursiveSearch_AndRefreshesListingAfterwards() async throws {
        let lister = ControlledLister()
        let panel = try await makePanel(lister)
        try await startSearch(panel, lister: lister, hits: ["a.msg"])
        let listCallsBefore = lister.listCalls

        panel.reloadAfterAppActivation()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(lister.searchCalls, 1, "returning to the app must not restart the search")
        XCTAssertEqual(lister.listCalls, listCallsBefore)
        XCTAssertTrue(panel.isSearchingRecursively)
        XCTAssertEqual(names(panel), ["a.msg"])

        // Another app changed the folder meanwhile: ending the search re-reads it.
        FileManager.default.createFile(atPath: root.appendingPathComponent("new.txt").path, contents: Data())
        panel.clearSearch()
        try await waitUntil { self.names(panel) == ["flat.txt", "new.txt"] }
    }

    func test_AppActivation_WithoutSearch_Reloads() async throws {
        let lister = ControlledLister()
        let panel = try await makePanel(lister)
        let listCallsBefore = lister.listCalls
        FileManager.default.createFile(atPath: root.appendingPathComponent("new.txt").path, contents: Data())

        panel.reloadAfterAppActivation()
        try await waitUntil { self.names(panel) == ["flat.txt", "new.txt"] }
        XCTAssertEqual(lister.listCalls, listCallsBefore + 1)
    }

    func test_AppActivationPreservesComparisonAndDefersDuringAnOperation() async throws {
        let lister = ControlledLister()
        let panel = try await makePanel(lister)
        let file = try XCTUnwrap(panel.items.first { !$0.isParentEntry })
        panel.setCompareStatus([file.id: .onlyHere])
        panel.reloadAfterAppActivation()
        XCTAssertTrue(panel.isComparing)
        XCTAssertTrue(panel.externalChange.pendingReloadAfterCompare)
        XCTAssertFalse(panel.externalChange.retryScheduled)
        panel.clearCompareState()
        try await waitUntil { !panel.isLoading }
        let count = lister.listCalls
        panel.autoReloadSuspended = true
        panel.reloadAfterAppActivation()
        XCTAssertTrue(panel.externalChange.retryScheduled)
        XCTAssertEqual(lister.listCalls, count)
        panel.autoReloadSuspended = false
        try await waitUntil { lister.listCalls > count }
    }

    func test_FailedListingDuringRecursiveSearchReplacesStaleHitsWithTheWayBack() async throws {
        let lister = ControlledLister()
        let panel = try await makePanel(lister)
        try await startSearch(panel, lister: lister, hits: ["old.msg"])
        lister.simulateUnreadable = true
        await panel.load()
        XCTAssertNotNil(panel.errorMessage)
        XCTAssertEqual(panel.items.map(\.name), [".."])
        XCTAssertEqual(panel.items.first?.url.resolvingSymlinksInPath().path,
                       root.deletingLastPathComponent().resolvingSymlinksInPath().path)
        XCTAssertTrue(panel.recursiveSearchItems.isEmpty)
        XCTAssertEqual(panel.searchQuery, ".msg")
    }

    func test_FailedRecursiveListingRecoversOnActivationAfterAccessReturns() async throws {
        let lister = ControlledLister(), panel = try await makePanel(lister)
        try await startSearch(panel, lister: lister, hits: ["old.msg"])
        lister.simulateUnreadable = true
        await panel.load()
        let count = lister.searchCalls
        lister.simulateUnreadable = false
        panel.reloadAfterAppActivation()
        try await waitUntil { lister.searchCalls > count }
        guard lister.searchCalls > count else { return }
        XCTAssertNil(panel.errorMessage)
        XCTAssertEqual(panel.searchQuery, ".msg")
        try await feed(lister, ["new.msg"])
        try await waitUntil { self.names(panel) == ["new.msg"] }
    }

    func test_BothComparisonsRefuseAnOlderOrUnreadableListingAndAcceptItsRecovery() async throws {
        let lister = ControlledLister(), panel = try await makePanel(lister)
        let other = try await makePanel()
        let folder = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([1]).write(to: folder.appendingPathComponent("other.txt"))
        other.navigate(to: folder)
        try await waitUntil { self.names(other) == ["other.txt"] }
        let app = AppViewModel(testingLeft: panel, right: other)
        let ready = String(localized: "Comparison needs two successfully loaded folders")
        func assertUnavailable() {
            app.compareDirectories()
            XCTAssertEqual(app.statusMessage, ready)
            app.compareDirectoriesDeep()
            XCTAssertFalse(panel.compareInFlight)
            XCTAssertEqual(app.statusMessage, ready)
        }
        let entered = expectation(description: "reload started")
        let pause = ListPause(entered)
        lister.beforeList = { await pause.wait() }
        lister.simulateUnreadable = true
        panel.reload()
        assertUnavailable() // queued, before load() starts
        await fulfillment(of: [entered], timeout: 2)
        assertUnavailable() // directory read is already in flight
        await pause.release()
        try await waitUntil { panel.errorMessage != nil && !panel.isLoading }
        assertUnavailable() // ".." is not a successfully read empty folder
        lister.beforeList = nil
        lister.simulateUnreadable = false
        await panel.load()
        app.compareDirectories()
        XCTAssertTrue(panel.isComparing && other.isComparing)
    }
}
