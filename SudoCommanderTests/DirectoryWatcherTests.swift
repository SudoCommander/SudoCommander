import XCTest
@testable import SudoCommander

/// The folder watcher behind the panels' automatic reload.
final class DirectoryWatcherTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func touch(_ name: String) throws {
        try Data("x".utf8).write(to: folder.appendingPathComponent(name))
    }

    /// A burst of changes becomes ONE callback, after the debounce.
    func test_BurstOfChanges_ReportsOnce() async throws {
        let fired = expectation(description: "one coalesced change")
        var count = 0
        let watcher = try XCTUnwrap(DirectoryWatcher(url: folder, debounce: 0.15) {
            count += 1
            if count == 1 { fired.fulfill() }
        })
        for index in 0..<8 { try touch("f\(index).txt") }
        await fulfillment(of: [fired], timeout: 3)
        try await Task.sleep(nanoseconds: 400_000_000)   // room for wrongly separate callbacks
        XCTAssertEqual(count, 1, "eight creates within the debounce window are one change")
        watcher.cancel()
    }

    /// Later changes are reported again — the watcher is not one-shot.
    func test_ChangesAfterTheDebounce_ReportAgain() async throws {
        let second = expectation(description: "second change")
        var count = 0
        let watcher = try XCTUnwrap(DirectoryWatcher(url: folder, debounce: 0.1) {
            count += 1
            if count == 2 { second.fulfill() }
        })
        try touch("a.txt")
        try await Task.sleep(nanoseconds: 400_000_000)
        try touch("b.txt")
        await fulfillment(of: [second], timeout: 3)
        watcher.cancel()
    }

    /// After `cancel()` nothing is reported, and a pending callback is dropped.
    func test_Cancel_StopsReports() async throws {
        var count = 0
        let watcher = try XCTUnwrap(DirectoryWatcher(url: folder, debounce: 0.1) { count += 1 })
        try touch("a.txt")
        watcher.cancel()
        try touch("b.txt")
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(count, 0)
    }

    func test_MissingFolder_YieldsNoWatcher() {
        XCTAssertNil(DirectoryWatcher(url: folder.appendingPathComponent("missing")) {})
    }

    /// Opens `path` for writing once a reader waits, after `delay`: the
    /// counterpart that lets a blocked `open` of the FIFO return.
    private func releaseFIFO(_ path: String, after delay: TimeInterval) {
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
            for _ in 0..<100 {
                let descriptor = open(path, O_WRONLY | O_NONBLOCK)
                if descriptor >= 0 {
                    usleep(200_000)
                    close(descriptor)
                    return
                }
                usleep(50_000)
            }
        }
    }

    /// A folder on an unresponsive network volume blocked `open` in the
    /// watcher on the main thread: the app froze, at launch too. Opening
    /// a FIFO blocks the same way until a writer appears. The test releases it
    /// itself once it has checked the panel; a fallback writer after ten
    /// seconds makes the old code fail here instead of hanging, and the
    /// five-second bound leaves room for a slow CI runner.
    @MainActor
    func test_Panel_StaysResponsive_WhileTheFolderDoesNotOpen() async throws {
        let stuck = folder.appendingPathComponent("stuck")
        XCTAssertEqual(mkfifo(stuck.path, 0o600), 0)
        let suite = "DirectoryWatcherTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let panel = PanelViewModel(side: .left, fallbackURL: folder, showHidden: false,
                                   persistence: PanelTabsPersistence(defaults: defaults))
        panel.reload()
        for _ in 0..<200 where panel.watchedFolderURL == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(panel.watchedFolderURL?.path, folder.path)

        releaseFIFO(stuck.path, after: 10)
        let start = Date()
        panel.navigate(to: stuck)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "the main actor waited for open")
        XCTAssertTrue(panel.isLoading, "the load waits for the folder")
        XCTAssertNil(panel.watchedFolderURL, "the previous folder's watcher is gone")

        releaseFIFO(stuck.path, after: 0)
        for _ in 0..<500 where panel.isLoading { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(panel.isLoading, "the load goes on once open returns")
    }

    @MainActor
    private func makeTestPanel(at root: URL) -> PanelViewModel {
        let suite = "DirectoryWatcherTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return PanelViewModel(side: .left, fallbackURL: root, showHidden: false,
                              persistence: PanelTabsPersistence(defaults: defaults))
    }

    @MainActor
    private func waitUntil(seconds: Double, _ condition: () -> Bool) async throws {
        for _ in 0..<Int(seconds * 200) where !condition() {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    @MainActor
    func test_ExternalChange_WhileComparing_DefersWithoutTimerAndFlushesOnClear() async throws {
        let watched = folder.appendingPathComponent("cmp-watch", isDirectory: true)
        try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: watched.appendingPathComponent("a.txt"))
        let panel = makeTestPanel(at: folder)
        panel.navigate(to: watched)
        try await waitUntil(seconds: 3) { panel.items.contains { $0.name == "a.txt" } && panel.watchedFolderURL == watched }
        let fileID = try XCTUnwrap(panel.items.first { $0.name == "a.txt" }?.id)
        panel.setCompareStatus([fileID: .onlyHere])
        XCTAssertTrue(panel.isComparing)

        try Data("b".utf8).write(to: watched.appendingPathComponent("b.txt"))
        try await waitUntil(seconds: 3) { panel.externalChange.pendingReloadAfterCompare }
        XCTAssertTrue(panel.externalChange.pendingReloadAfterCompare)
        XCTAssertFalse(panel.externalChange.retryScheduled, "compare mode must not run a 2 Hz retry loop")
        XCTAssertFalse(panel.items.contains { $0.name == "b.txt" })

        panel.clearCompareState()
        try await waitUntil(seconds: 3) { panel.items.contains { $0.name == "b.txt" } }
        XCTAssertTrue(panel.items.contains { $0.name == "b.txt" }, "clearing compare flushes the deferred external change")
    }

    @MainActor
    func test_PendingCursorURL_ClearedWhenTargetMissingAfterReload() async throws {
        let home = folder.appendingPathComponent("cursor-clear", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data("1".utf8).write(to: home.appendingPathComponent("alpha.txt"))
        try Data("2".utf8).write(to: home.appendingPathComponent("zeta.txt"))
        let missing = home.appendingPathComponent("ghost.txt")
        let panel = makeTestPanel(at: folder)
        panel.navigate(to: home)
        try await waitUntil(seconds: 3) { panel.items.contains { $0.name == "zeta.txt" } }

        let beforeGen = panel.loadGeneration
        panel.reload(focusURL: missing)
        try await waitUntil(seconds: 3) { panel.loadGeneration > beforeGen + 1 && !panel.isLoading }
        let zetaID = try XCTUnwrap(panel.items.first { $0.name == "zeta.txt" }?.id)
        panel.setCursor(zetaID)

        try Data("3".utf8).write(to: missing)
        let gen2 = panel.loadGeneration
        panel.reload()
        try await waitUntil(seconds: 3) {
            panel.loadGeneration > gen2 + 1 && panel.items.contains { $0.name == "ghost.txt" } && !panel.isLoading
        }
        XCTAssertEqual(panel.cursorItem?.name, "zeta.txt", "stale pendingCursorURL must be cleared after a load misses it")
    }

    @MainActor
    func test_Enter_OnSymlinkToPackage_DoesNotNavigateInsideBundle() async throws {
        let home = folder.appendingPathComponent("pkg-symlink", isDirectory: true)
        let appBundle = home.appendingPathComponent("Fake.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appBundle.appendingPathComponent("Contents"),
                                                withIntermediateDirectories: true)
        let link = home.appendingPathComponent("LinkToApp")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: appBundle)

        let panel = makeTestPanel(at: folder)
        panel.navigate(to: home)
        try await waitUntil(seconds: 3) { panel.items.contains { $0.name == "LinkToApp" } }
        let values = try link.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        XCTAssertTrue(values.isDirectory == true && values.isPackage == true)
        let linkItem = try XCTUnwrap(panel.items.first { $0.name == "LinkToApp" })
        XCTAssertEqual(linkItem.kind, .symbolicLink)
        panel.setCursor(linkItem.id)
        var opened: [URL] = []
        panel.enter { opened.append($0) }
        XCTAssertEqual(opened.map { $0.standardizedFileURL.path }, [link.standardizedFileURL.path],
                       "hand the link to the external opener once without actually launching the test bundle")
        XCTAssertEqual(panel.currentURL.standardizedFileURL.path, home.standardizedFileURL.path,
                       "symlink to .app package must not navigate inside the bundle")
    }
}
