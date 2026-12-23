import XCTest
@testable import SudoCommander

/// Stale panel state:
/// - Navigation clears the previous listing at once. While the new folder
///   loads, `cursorItem` (which falls back to the first item) must not point
///   into the old folder; F8 during a slow remote load would hit the wrong item.
/// - A late comparison result must not switch a panel that has moved on into
///   compare mode, nor replace the user's selection.
@MainActor
final class PanelStaleStateTests: XCTestCase {

    private var tempDir: URL!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PanelStaleStateTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        for name in ["a.txt", "b.txt"] {
            FileManager.default.createFile(
                atPath: tempDir.appendingPathComponent(name).path, contents: Data())
        }
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// Loads `tempDir` and waits until the listing has arrived. Uses a
    /// private UserDefaults suite so the test host (the real app) never
    /// sees test-written tab state.
    private func makeLoadedPanel() async throws -> PanelViewModel {
        let suiteName = "PanelStaleStateTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suiteName) }
        let panel = PanelViewModel(
            side: .left, fallbackURL: tempDir, showHidden: false,
            persistence: PanelTabsPersistence(defaults: defaults))
        panel.reload()   // the app triggers the initial load from AppViewModel
        for _ in 0..<200 where panel.items.filter({ !$0.isParentEntry }).isEmpty {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(panel.items.filter { !$0.isParentEntry }.isEmpty,
                       "precondition: listing of tempDir is present")
        return panel
    }

    func test_Navigate_ClearsItemsImmediately_NoStaleCursorTarget() async throws {
        let panel = try await makeLoadedPanel()
        let other = FileManager.default.temporaryDirectory
        // navigate(to:) runs setCurrentDirectory synchronously; the reload is
        // async. Directly afterwards the old rows must be gone and the
        // cursor fallback must have nothing to offer.
        panel.navigate(to: other)
        XCTAssertTrue(panel.items.isEmpty,
                      "the old listing must not stay visible after navigation")
        XCTAssertNil(panel.cursorItem,
                     "cursorItem must not point at an item of the old folder")
    }

    func test_SetCompareStatus_StaleIDs_DoesNotEnterCompareModeOrTouchSelection() async throws {
        let panel = try await makeLoadedPanel()
        let realID = try XCTUnwrap(panel.items.first { !$0.isParentEntry }).id
        panel.selection = [realID]
        let before = panel.selection

        // Status keyed by the IDs of another folder: a stale comparison result.
        let stale: [FileItem.ID: CompareStatus] = [
            "/somewhere/else/x.txt": .onlyHere,
            "/somewhere/else/y.txt": .differentContent
        ]
        panel.setCompareStatus(stale)

        XCTAssertFalse(panel.isComparing,
                       "a stale result must not activate compare mode")
        XCTAssertEqual(panel.selection, before,
                       "a stale result must not replace the manual selection")
    }

    func test_SetCompareStatus_MatchingIDs_StillWorks() async throws {
        let panel = try await makeLoadedPanel()
        let realID = try XCTUnwrap(panel.items.first { !$0.isParentEntry }).id
        panel.setCompareStatus([realID: .differentContent])
        XCTAssertTrue(panel.isComparing)
        XCTAssertEqual(panel.selection, [realID],
                       "real diffs are still selected automatically")
    }
}

/// A result the test releases by hand: `value()` suspends until `succeed` or
/// `fail`. It holds back a deferred navigation or a remote download.
@MainActor
private final class DelayedNavigationResult<Value> {
    private var continuation: CheckedContinuation<Value, Error>?
    var isWaiting: Bool { continuation != nil }

    func value() async throws -> Value {
        try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func succeed(_ value: Value) {
        guard let continuation else { XCTFail("Navigation resolver did not start"); return }
        self.continuation = nil
        continuation.resume(returning: value)
    }

    func fail(_ error: Error) {
        guard let continuation else { XCTFail("Navigation resolver did not start"); return }
        self.continuation = nil
        continuation.resume(throwing: error)
    }
}

/// Navigation and the panel state around it. A deferred navigation resolves
/// its target asynchronously (archive listing, SMB mount); a newer navigation
/// or tab switch makes an older result stale, and a stale result changes
/// nothing. Also: status notes after a navigation, dialogs that keep a rejected
/// input, folders changed by other programs, and the path editor
/// into an archive.
@MainActor
final class DeferredNavigationTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DeferredNavigationTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func folder(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func panel() -> PanelViewModel {
        let suite = "DeferredNavigationTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return PanelViewModel(side: .left, fallbackURL: root, showHidden: false,
                              persistence: PanelTabsPersistence(defaults: defaults))
    }

    private func app() -> AppViewModel {
        let suite = "DeferredNavigationAppTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let persistence = PanelTabsPersistence(defaults: defaults)
        let left = PanelViewModel(side: .left, fallbackURL: root, showHidden: false,
                                  persistence: persistence)
        let right = PanelViewModel(side: .right, fallbackURL: root, showHidden: false,
                                   persistence: persistence)
        return AppViewModel(testingLeft: left, right: right)
    }

    private func waitForStart<Value>(_ result: DelayedNavigationResult<Value>) async throws {
        for _ in 0..<200 where !result.isWaiting {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(result.isWaiting, "Deferred navigation did not start")
    }

    func test_DeferredNavigation_AtoBtoA_RejectsOldResultAtSameURL() async throws {
        let panel = panel()
        let folderB = try folder("B")
        let folderC = try folder("C")
        let delayed = DelayedNavigationResult<URL>()
        let old = panel.resolveNavigation {
            try await delayed.value()
        } destination: { $0 } onError: { _ in XCTFail("Stale error must stay silent") }
        try await waitForStart(delayed)

        panel.navigate(to: folderB)
        panel.navigate(to: root)
        delayed.succeed(folderC)
        await old.value

        XCTAssertEqual(panel.currentURL, root)
        XCTAssertFalse(panel.canGoForward, "Old completion must not modify history")
    }

    func test_DeferredNavigation_TwoRequestsFromSameURL_OnlyNewestNavigates() async throws {
        let panel = panel()
        let folderB = try folder("B")
        let folderC = try folder("C")
        let firstResult = DelayedNavigationResult<URL>()
        let secondResult = DelayedNavigationResult<URL>()
        let first = panel.resolveNavigation {
            try await firstResult.value()
        } destination: { $0 } onError: { _ in XCTFail("Old request must stay silent") }
        try await waitForStart(firstResult)
        let second = panel.resolveNavigation {
            try await secondResult.value()
        } destination: { $0 } onError: { _ in XCTFail("Unexpected current error") }
        try await waitForStart(secondResult)

        secondResult.succeed(folderB)
        await second.value
        firstResult.succeed(folderC)
        await first.value

        XCTAssertEqual(panel.currentURL, folderB)
        XCTAssertTrue(panel.canGoBack)
    }

    func test_DeferredNavigation_ExplicitSameURLIntent_RejectsOlderResult() async throws {
        let panel = panel()
        let folderC = try folder("C")
        let delayed = DelayedNavigationResult<URL>()
        let old = panel.resolveNavigation {
            try await delayed.value()
        } destination: { $0 } onError: { _ in XCTFail("Stale error must stay silent") }
        try await waitForStart(delayed)

        panel.navigate(to: root)
        delayed.succeed(folderC)
        await old.value

        XCTAssertEqual(panel.currentURL, root)
        XCTAssertFalse(panel.canGoBack)
    }

    func test_DeferredNavigation_SupersededBeforeTaskStarts_DoesNotResolve() async throws {
        let panel = panel()
        let folderB = try folder("B")
        var didResolve = false
        let old = panel.resolveNavigation {
            didResolve = true
            return folderB
        } destination: { $0 } onError: { _ in XCTFail("Unexpected stale error") }

        panel.navigate(to: root)
        await old.value

        XCTAssertFalse(didResolve)
        XCTAssertEqual(panel.currentURL, root)
    }

    func test_DeferredNavigation_TabRoundTrip_RejectsOldResult() async throws {
        let panel = panel()
        let folderC = try folder("C")
        let originalID = panel.activeTabID
        let delayed = DelayedNavigationResult<URL>()
        let old = panel.resolveNavigation {
            try await delayed.value()
        } destination: { $0 } onError: { _ in XCTFail("Stale error must stay silent") }
        try await waitForStart(delayed)

        panel.addTab()
        panel.switchToTab(originalID)
        delayed.succeed(folderC)
        await old.value

        XCTAssertEqual(panel.activeTabID, originalID)
        XCTAssertEqual(panel.currentURL, root)
        XCTAssertFalse(panel.canGoBack)
    }

    func test_DeferredNavigation_StaleFailure_DoesNotShowError() async throws {
        let panel = panel()
        let folderB = try folder("B")
        let delayed = DelayedNavigationResult<URL>()
        var errors = 0
        var invalidations = 0
        let old = panel.resolveNavigation {
            try await delayed.value()
        } destination: { $0 } onError: { _ in errors += 1 } onInvalidated: {
            invalidations += 1
        }
        try await waitForStart(delayed)

        panel.navigate(to: folderB)
        delayed.fail(ArchiveError(message: "obsolete"))
        await old.value

        XCTAssertEqual(errors, 0)
        XCTAssertEqual(invalidations, 1)
        XCTAssertEqual(panel.currentURL, folderB)
    }

    func test_DeferredNavigation_StaleArchiveResult_DoesNotRegisterDestination() async throws {
        let panel = panel()
        let folderB = try folder("B")
        let delayed = DelayedNavigationResult<[ArchiveEntry]>()
        var mounts = 0
        let old = panel.resolveNavigation {
            try await delayed.value()
        } destination: { entries in
            mounts += 1
            return ArchiveLocation.mount(fileURL: self.root.appendingPathComponent("data.zip"), entries: entries)
        } onError: { _ in XCTFail("Stale error must stay silent") }
        try await waitForStart(delayed)

        panel.navigate(to: folderB)
        delayed.succeed([ArchiveEntry(path: "file.txt", isDirectory: false, size: nil)])
        await old.value

        XCTAssertEqual(mounts, 0)
        XCTAssertEqual(panel.currentURL, folderB)
    }

    func test_DeferredNavigation_StatusCompletion_WaitsForDirectoryListing() async throws {
        let panel = panel()
        let folderB = try folder("B")
        let child = folderB.appendingPathComponent("ready.txt")
        XCTAssertTrue(FileManager.default.createFile(atPath: child.path, contents: Data()))
        let loaded = expectation(description: "directory listing completed")
        let task = panel.resolveNavigation {
            folderB
        } destination: { $0 } onNavigate: { url in
            panel.observeNavigationLoad(at: url) { result in
                guard case .success = result else { XCTFail("Expected successful listing"); loaded.fulfill(); return }
                XCTAssertTrue(panel.items.contains { $0.name == "ready.txt" })
                loaded.fulfill()
            }
        } onError: { _ in XCTFail("Unexpected resolution error") }

        await task.value
        await fulfillment(of: [loaded], timeout: 5)
        XCTAssertEqual(panel.currentURL, folderB)
    }

    func test_DeferredNavigation_MissingDirectory_ReportsListingFailure() async throws {
        let panel = panel()
        let missing = root.appendingPathComponent("missing", isDirectory: true)
        let failed = expectation(description: "directory listing failed")
        let task = panel.resolveNavigation {
            missing
        } destination: { $0 } onNavigate: { url in
            panel.observeNavigationLoad(at: url) { result in
                guard case .failure = result else { XCTFail("Expected listing failure"); failed.fulfill(); return }
                XCTAssertNotNil(panel.errorMessage)
                failed.fulfill()
            }
        } onError: { _ in XCTFail("Unexpected resolution error") }

        await task.value
        await fulfillment(of: [failed], timeout: 5)
    }

    func test_DeferredNavigation_NewIntent_CancelsPendingLoadNotice() {
        let panel = panel()
        var abandoned = 0
        panel.observeNavigationLoad(at: root, completion: { _ in
            XCTFail("Obsolete load notice must not fire")
        }, onInvalidated: {
            abandoned += 1
        })

        panel.navigate(to: root)

        XCTAssertEqual(abandoned, 1)
    }

    func test_SMBNavigation_MissingMountListing_DoesNotReportConnected() async throws {
        let app = app()
        let missing = root.appendingPathComponent("missing", isDirectory: true)
        app.smbMounter = { _ in missing }
        app.openSMB(smbURL: URL(string: "smb://fixture.invalid/share")!, side: .left)

        for _ in 0..<200 where app.left.errorMessage == nil {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(app.left.currentURL, missing)
        XCTAssertNotNil(app.left.errorMessage)
        XCTAssertNotEqual(app.statusMessage, String(localized: "Connected: \(missing.path)"))
    }

    func test_SMBNavigation_ReportsConnectedAfterSuccessfulListing() async throws {
        let app = app()
        let mounted = try folder("mounted")
        app.smbMounter = { _ in mounted }
        app.openSMB(smbURL: URL(string: "smb://fixture.invalid/share")!, side: .left)

        let connected = String(localized: "Connected: \(mounted.path)")
        for _ in 0..<200 where app.statusMessage != connected {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(app.statusMessage, connected)
        XCTAssertEqual(app.left.currentURL, mounted)
        XCTAssertNil(app.left.errorMessage)
    }

    func test_ArchiveNavigation_EvictedMount_ReloadRestoresListingAndParent() async throws {
        let panel = panel()
        let payload = root.appendingPathComponent("file.txt")
        XCTAssertTrue(FileManager.default.createFile(atPath: payload.path, contents: Data("x".utf8)))
        let archive = root.appendingPathComponent("data.zip")
        try await ArchiveService.pack(items: [payload], to: archive)
        let archiveRoot = ArchiveLocation.mount(fileURL: archive,
                                                entries: try ArchiveService.listEntries(archive: archive))
        panel.navigate(to: archiveRoot)
        try await waitUntil { panel.items.contains { $0.name == "file.txt" } }

        // Another panel or tab opens enough archives to push this one out.
        for index in 0..<40 {
            _ = ArchiveLocation.mount(fileURL: root.appendingPathComponent("other-\(index).zip"), entries: [])
        }
        panel.reload()
        try await waitUntil { !panel.isLoading && panel.items.contains { $0.name == "file.txt" } }

        XCTAssertTrue(panel.items.contains { $0.name == "file.txt" })
        XCTAssertTrue(panel.items.contains { $0.isParentEntry })
        panel.goUp()
        XCTAssertEqual(panel.currentURL.standardizedFileURL.path, root.standardizedFileURL.path)
    }

    func test_ArchiveNavigation_ActiveTabFollowsIntoArchive_AndIsSavedAtItsFolder() throws {
        let suite = "DeferredNavigationTabTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let persistence = PanelTabsPersistence(defaults: defaults)
        let panel = PanelViewModel(side: .left, fallbackURL: root, showHidden: false,
                                   persistence: persistence)
        let archiveRoot = ArchiveLocation.mount(
            fileURL: root.appendingPathComponent("data.zip"),
            entries: [ArchiveEntry(path: "photos/x.txt", isDirectory: false, size: 1)])
        let photos = archiveRoot.appendingPathComponent("photos", isDirectory: true)

        panel.navigate(to: photos)
        let activeTab = try XCTUnwrap(panel.tabs.first { $0.id == panel.activeTabID })
        XCTAssertEqual(activeTab.url, photos, "the tab follows the panel into the archive")
        XCTAssertEqual(activeTab.title, "photos")
        // Saved at the archive file's folder — never as a dead archive:// position.
        let saved = persistence.restoreTabs(for: "SudoCommander.PanelTabs.left",
                                            fallbackURL: URL(fileURLWithPath: "/"))
        XCTAssertEqual(saved.map(\.url.standardizedFileURL.path), [root.standardizedFileURL.path])

        panel.goUp()
        XCTAssertEqual(panel.currentURL.absoluteString, archiveRoot.absoluteString)
        XCTAssertEqual(panel.tabs.first { $0.id == panel.activeTabID }?.title, "data.zip")
        panel.goUp()   // ".." at the archive root leaves the archive
        XCTAssertEqual(panel.currentURL.standardizedFileURL.path, root.standardizedFileURL.path)
        XCTAssertEqual(panel.tabs.first { $0.id == panel.activeTabID }?.url.standardizedFileURL.path,
                       root.standardizedFileURL.path)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    // MARK: - Folder links, unreadable folders, Escape in the search

    func test_Enter_OnASymbolicLinkToAFolder_OpensTheFolder() async throws {
        let target = try folder("target")
        try Data("x".utf8).write(to: target.appendingPathComponent("inside.txt"))
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let panel = panel()
        panel.reload()   // the panel starts in `root`; navigate(to:) the same folder is a no-op
        try await waitUntil(seconds: 5) { panel.items.contains { $0.name == "link" } }
        let item = try XCTUnwrap(panel.items.first { $0.name == "link" }, "items: \(panel.items.map(\.name))")
        XCTAssertEqual(item.kind, .symbolicLink)

        panel.cursorID = item.id
        panel.enter()
        try await waitUntil(seconds: 5) { panel.items.contains { $0.name == "inside.txt" } }
        XCTAssertEqual(panel.currentURL.standardizedFileURL.path, target.resolvingSymlinksInPath().standardizedFileURL.path,
                       "the panel opens the folder the link points to, as Finder does")
        XCTAssertTrue(panel.items.contains { $0.name == "inside.txt" },
                      "the folder is listed; items: \(panel.items.map(\.name))")
    }

    func test_UnreadableFolder_ReportsNoPermission_AndKeepsTheParentEntry() async throws {
        let locked = try folder("locked")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let panel = panel()

        panel.navigate(to: locked)
        try await waitUntil(seconds: 5) { panel.errorMessage != nil }

        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        XCTAssertEqual(panel.errorMessage, german ? "Keine Berechtigung, den Ordner „locked“ zu lesen."
                                                 : "No permission to read the folder “locked”.")
        XCTAssertEqual(panel.items.map(\.name), [".."], "the way back stays")
    }

    func test_EscapeSearch_ClearsTheTextAndLeavesContentMode() {
        let app = app()
        let panel = app.activePanel
        panel.searchInContent = true
        panel.searchQuery = "aurora"

        // The first Escape stops a running search; the next one clears the
        // text and the content mode. The search may have finished already, so
        // the second Escape is sent only when needed.
        app.escapeSearch(on: panel)
        if !panel.searchQuery.isEmpty { app.escapeSearch(on: panel) }

        XCTAssertEqual(panel.searchQuery, "")
        XCTAssertFalse(panel.searchInContent, "Escape returns to name search; the ✕ button only clears the text")
    }

    // MARK: - Status line, dialogs, search and selection

    /// A navigation or an explicit reload drops a stale "Jump to:", "Search
    /// reset" or error note. A result line stays.
    @MainActor
    func test_Navigation_DropsTransientStatus_KeepsResults() async throws {
        let app = app()
        let other = try folder("other")
        app.statusMessage = String(localized: "Jump to: \("x")")
        app.left.navigate(to: other)
        try await waitUntil(seconds: 3) { app.statusMessage == String(localized: "Ready") }
        XCTAssertEqual(app.statusMessage, String(localized: "Ready"))

        let error = String(localized: "Error: \("boom")")
        app.statusMessage = error
        app.left.navigate(to: root)
        try await waitUntil(seconds: 3) { app.statusMessage == String(localized: "Ready") }
        XCTAssertEqual(app.statusMessage, String(localized: "Ready"), "an old error line does not outlive a navigation")

        let result = "Copied: 3 items"
        app.statusMessage = result
        app.left.navigate(to: other)
        try await waitUntil(seconds: 3) { app.left.currentURL == other }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(app.statusMessage, result, "a result line survives a navigation")

        app.statusMessage = error
        _ = app.handleKey(.reload)
        XCTAssertEqual(app.statusMessage, String(localized: "Ready"), "an explicit reload drops an old error line")
        app.statusMessage = result
        _ = app.handleKey(.reload)
        XCTAssertEqual(app.statusMessage, result)
        app.statusMessage = error
        app.reloadActivePanel()   // toolbar button and menu share this path
        XCTAssertEqual(app.statusMessage, String(localized: "Ready"))
    }

    /// ⌘A in a very large folder must not be quadratic. A lookup per marked id
    /// took 45 s for 30 000 entries.
    func test_SelectAll_InAHugeFolder_IsNotQuadratic() async throws {
        let huge = try folder("huge")
        let count = 20_000
        for index in 0..<count {
            FileManager.default.createFile(atPath: huge.appendingPathComponent("f\(index).dat").path, contents: nil)
        }
        let panel = panel()
        panel.navigate(to: huge)
        try await waitUntil(seconds: 30) { panel.items.count > count }
        let start = Date()
        panel.selectAllVisible()
        panel.setSelection(panel.selection)   // the table's write-back path
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(panel.selection.count, count)
        XCTAssertLessThan(elapsed, 2.0, "select-all over \(count) items took \(elapsed) s")
        panel.clearSelection()
        XCTAssertTrue(panel.selection.isEmpty)
    }

    /// A rejected new name comes back in the Rename dialog instead of being lost.
    @MainActor
    func test_Rename_RejectedName_ReopensThePromptWithTheInput() async throws {
        let home = try folder("home")
        try Data("x".utf8).write(to: home.appendingPathComponent("plain.txt"))
        let app = app()
        app.left.navigate(to: home)
        try await waitUntil(seconds: 3) { app.left.items.contains { $0.name == "plain.txt" } }
        app.left.cursorID = app.left.items.first { $0.name == "plain.txt" }?.id
        var prompts: [String] = []
        app.promptOverride = { _, _, defaultValue in
            prompts.append(defaultValue)
            return prompts.count == 1 ? "bad/name.txt" : "good.txt"
        }
        app.errorPresenterOverride = { _ in }
        try app.renameSelectedItem()
        try await waitUntil(seconds: 4) { FileManager.default.fileExists(atPath: home.appendingPathComponent("good.txt").path) }
        XCTAssertEqual(prompts, ["plain.txt", "bad/name.txt"], "the rejected input is offered again")
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appendingPathComponent("good.txt").path))
    }

    /// A typed destination folder that does not exist is created only after a
    /// confirmation.
    @MainActor
    func test_CopyIntoTypedMissingFolder_AsksBeforeCreating() async throws {
        let home = try folder("home")
        try Data("x".utf8).write(to: home.appendingPathComponent("plain.txt"))
        let app = app()
        app.left.navigate(to: home)
        try await waitUntil(seconds: 3) { app.left.items.contains { $0.name == "plain.txt" } }
        app.left.cursorID = app.left.items.first { $0.name == "plain.txt" }?.id
        let newDir = root.appendingPathComponent("typed-new-folder")
        // A trailing slash makes the typed path a folder; without it the last
        // component would be the new file name (rename on copy).
        app.promptOverride = { _, _, _ in newDir.path + "/" }
        var asked: [String] = []
        app.confirmationOverride = { title in asked.append(title); return false }
        app.startCopy()
        try await waitUntil(seconds: 4) { !asked.isEmpty }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: newDir.path), "declined: nothing is created")
        XCTAssertTrue(asked.first?.contains("typed-new-folder") == true, "\(asked)")

        app.confirmationOverride = { _ in true }
        app.startCopy()
        try await waitUntil(seconds: 6) { FileManager.default.fileExists(atPath: newDir.appendingPathComponent("plain.txt").path) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: newDir.appendingPathComponent("plain.txt").path), "confirmed: folder created and file copied")
    }

    /// The "folder created" note of the destination dialog belongs to the
    /// operation that asked for it. It sat in shared state that only a local
    /// copy or move cleared, so a folder created for a download or an
    /// extraction showed up on the line of a later, unrelated copy.
    @MainActor
    func test_CopyDestination_CreatedFolderNote_DoesNotLeakIntoALaterCopy() async throws {
        let home = try folder("home")
        try Data("x".utf8).write(to: home.appendingPathComponent("plain.txt"))
        let existing = try folder("existing-target")
        let app = app()
        app.left.navigate(to: home)
        try await waitUntil(seconds: 3) { app.left.items.contains { $0.name == "plain.txt" } }
        app.left.cursorID = app.left.items.first { $0.name == "plain.txt" }?.id
        app.confirmationOverride = { _ in true }
        let copiedLine = String(localized: "Copied: \(1) items")

        // A dialog that creates a folder, but whose result no copy uses.
        let unused = root.appendingPathComponent("created-for-download")
        app.promptOverride = { _, _, _ in unused.path + "/" }
        let first = await app.askCopyMoveDestination(
            isMove: false, items: app.left.items.filter { $0.name == "plain.txt" }, defaultDir: home)
        XCTAssertEqual(first?.directory.lastPathComponent, "created-for-download")

        // A later copy into an existing folder does not mention that folder.
        app.promptOverride = { _, _, _ in existing.path + "/" }
        app.startCopy()
        try await waitUntil(seconds: 6) { app.statusMessage.hasPrefix(copiedLine) && !app.isFileOperationActive }
        XCTAssertFalse(app.statusMessage.contains("created-for-download"), app.statusMessage)

        // A copy that created its own folder still says so.
        let fresh = root.appendingPathComponent("created-for-copy")
        app.promptOverride = { _, _, _ in fresh.path + "/" }
        app.startCopy()
        try await waitUntil(seconds: 6) {
            app.statusMessage.hasPrefix(copiedLine) && app.statusMessage.contains("created-for-copy")
        }
    }

    /// A recursive search that hits the lister's cap says so.
    @MainActor
    func test_RecursiveSearch_ReportsTheCap() async throws {
        let home = try folder("home")
        for index in 0..<40 { try Data("x".utf8).write(to: home.appendingPathComponent("hit-\(index).txt")) }
        let previousCap = DirectoryLister.maxSearchResults
        DirectoryLister.maxSearchResults = 25
        defer { DirectoryLister.maxSearchResults = previousCap }
        let panel = panel()
        panel.navigate(to: home)
        try await waitUntil(seconds: 3) { panel.items.contains { $0.name == "hit-0.txt" } }
        panel.searchIncludesSubfolders = true
        panel.searchQuery = "hit-"
        try await waitUntil(seconds: 10) { panel.isRecursiveSearchActive && !panel.isSearchingRecursively }
        XCTAssertEqual(panel.items.filter { !$0.isParentEntry }.count, 25, "the list stops at the cap")
        XCTAssertTrue(panel.searchResultsCapped, "and the panel says so")

        DirectoryLister.maxSearchResults = 100
        panel.searchQuery = "hit-1"
        try await waitUntil(seconds: 10) { !panel.isSearchingRecursively && panel.items.filter { !$0.isParentEntry }.count == 11 }
        XCTAssertFalse(panel.searchResultsCapped, "a complete result is not flagged")
    }

    /// Space marks and moves on — for folders as well as files.
    @MainActor
    func test_Space_OnAFolder_MarksItAndAdvancesTheCursor() async throws {
        let home = try folder("home")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: home.appendingPathComponent("zz.txt"))
        let panel = panel()
        panel.navigate(to: home)
        try await waitUntil(seconds: 3) { panel.items.contains { $0.name == "zz.txt" } }
        let subID = try XCTUnwrap(panel.items.first { $0.name == "sub" }?.id)
        panel.cursorID = subID
        panel.toggleSelectionAtCursor()
        XCTAssertEqual(panel.selection, [subID], "the folder is marked")
        XCTAssertEqual(panel.items.first { $0.id == panel.cursorID }?.name, "zz.txt", "the cursor moved on")
    }

    /// A file path typed into the path editor shows its folder with the
    /// cursor on the file.
    @MainActor
    func test_OpenLocation_WithAFilePath_ShowsItsFolderWithTheCursorOnIt() async throws {
        let home = try folder("home")
        try Data("x".utf8).write(to: home.appendingPathComponent("a.txt"))
        try Data("x".utf8).write(to: home.appendingPathComponent("target.txt"))
        let app = app()
        app.openLocation(home.appendingPathComponent("target.txt"))
        try await waitUntil(seconds: 3) {
            app.left.items.first { $0.id == app.left.cursorID }?.name == "target.txt"
        }
        XCTAssertEqual(app.left.currentURL.standardizedFileURL.path, home.standardizedFileURL.path)
        XCTAssertEqual(app.left.items.first { $0.id == app.left.cursorID }?.name, "target.txt")
    }

    /// A rejected folder name comes back in the dialog instead of being lost.
    @MainActor
    func test_NewFolder_RejectedName_ReopensThePromptWithTheInput() async throws {
        let home = try folder("home")
        let app = app()
        app.left.navigate(to: home)
        try await waitUntil(seconds: 3) { app.left.currentURL == home && app.left.watchedFolderURL == home }
        var prompts: [String] = []
        var errors = 0
        app.promptOverride = { _, _, defaultValue in
            prompts.append(defaultValue)
            return prompts.count == 1 ? "bad/name" : "good"
        }
        app.errorPresenterOverride = { _ in errors += 1 }
        try app.newFolder()
        try await waitUntil(seconds: 4) { FileManager.default.fileExists(atPath: home.appendingPathComponent("good").path) }
        XCTAssertEqual(prompts.count, 2)
        XCTAssertEqual(prompts.last, "bad/name", "the rejected input is offered again")
        XCTAssertEqual(errors, 1, "the error sheet was shown once")
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appendingPathComponent("good").path))
    }

    /// While the name sheet is up, the Finder service ("Show in SudoCommander")
    /// can move the panel to another folder. The new folder belongs where F7
    /// was pressed.
    @MainActor
    func test_NewFolder_PanelMovesWhileTheSheetIsUp_CreatesItWhereF7WasPressed() async throws {
        let home = try folder("home")
        let other = try folder("other")
        let app = app()
        app.left.navigate(to: home)
        try await waitUntil(seconds: 3) { app.left.currentURL == home && app.left.watchedFolderURL == home }
        let left = app.left
        app.promptOverride = { _, _, _ in
            left.navigate(to: other)
            return "NewDir"
        }
        try app.newFolder()
        let created = home.appendingPathComponent("NewDir")
        let misplaced = other.appendingPathComponent("NewDir")
        try await waitUntil(seconds: 4) {
            FileManager.default.fileExists(atPath: created.path) || FileManager.default.fileExists(atPath: misplaced.path)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: created.path), "created in the folder of the F7 press")
        XCTAssertFalse(FileManager.default.fileExists(atPath: misplaced.path), "not in the folder the panel moved to")
    }

    /// "New ▸ Text File" puts the cursor on the new file in the panel that shows
    /// its folder. The active panel may have moved while the name sheet was up.
    @MainActor
    func test_NewFileFromTemplate_PanelMovesWhileTheSheetIsUp_FocusesItWhereItWasCreated() async throws {
        let home = try folder("home")
        let other = try folder("other")
        try Data("x".utf8).write(to: home.appendingPathComponent("a.txt"))
        let app = app()
        app.left.navigate(to: home)
        app.right.navigate(to: home)
        try await waitUntil(seconds: 3) {
            app.left.items.contains { $0.name == "a.txt" } && app.right.items.contains { $0.name == "a.txt" }
        }
        let left = app.left
        app.promptOverride = { _, _, _ in
            left.navigate(to: other)
            return "Note"
        }
        app.createFromTemplate(.text)
        let name = FileTemplate.text.fileName(for: "Note")
        try await waitUntil(seconds: 4) { app.right.cursorItem?.name == name }
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appendingPathComponent(name).path))
        XCTAssertEqual(app.right.cursorItem?.name, name, "the panel showing the folder puts the cursor on the new file")
    }

    /// After removing items, the cursor goes to the next neighbour, or to the
    /// previous one after the last item.
    @MainActor
    func test_FocusTargetAfterRemoving_IsTheNeighbour() async throws {
        let home = try folder("home")
        for name in ["a.txt", "b.txt", "c.txt"] { try Data("x".utf8).write(to: home.appendingPathComponent(name)) }
        let panel = panel()
        panel.navigate(to: home)
        try await waitUntil(seconds: 3) { panel.items.contains { $0.name == "c.txt" } }
        func id(_ name: String) -> FileItem.ID { panel.items.first { $0.name == name }!.id }
        XCTAssertEqual(panel.focusTargetAfterRemoving([id("b.txt")])?.lastPathComponent, "c.txt")
        XCTAssertEqual(panel.focusTargetAfterRemoving([id("c.txt")])?.lastPathComponent, "b.txt")
        XCTAssertEqual(panel.focusTargetAfterRemoving([id("b.txt"), id("c.txt")])?.lastPathComponent, "a.txt")
    }

    // MARK: - External changes (ADR 0018)

    /// A file created by another program appears without ⌘R.
    @MainActor
    func test_ExternalChange_ReloadsThePanel() async throws {
        let watched = try folder("watched")
        let panel = panel()
        panel.navigate(to: watched)
        // The load task arms the watcher before it lists the folder. Wait for
        // that, not for `isLoading`, which is still false before the task starts.
        try await waitUntil(seconds: 3) { panel.watchedFolderURL == watched }
        try Data("x".utf8).write(to: watched.appendingPathComponent("from-terminal.txt"))
        try await waitUntil(seconds: 4) { panel.items.contains { $0.name == "from-terminal.txt" } }
        XCTAssertTrue(panel.items.contains { $0.name == "from-terminal.txt" }, "the panel follows the external change")
    }

    /// While the coordinator's own operation runs, external changes do not
    /// reload the panel: staged temporary names must not flash in the listing.
    /// The change is deferred, not dropped; it lands once the panel is free.
    @MainActor
    func test_ExternalChange_IsDeferredWhileAutoReloadIsSuspended() async throws {
        let watched = try folder("watched")
        let panel = panel()
        panel.navigate(to: watched)
        try await waitUntil(seconds: 3) { panel.watchedFolderURL == watched }
        panel.autoReloadSuspended = true
        try Data("x".utf8).write(to: watched.appendingPathComponent("_sudocommander-inprogress-x.txt"))
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertFalse(panel.items.contains { $0.name.hasPrefix("_sudocommander-inprogress") }, "no reload while suspended")
        panel.autoReloadSuspended = false
        try await waitUntil(seconds: 4) { panel.items.contains { $0.name.hasPrefix("_sudocommander-inprogress") } }
        XCTAssertTrue(panel.items.contains { $0.name.hasPrefix("_sudocommander-inprogress") },
                      "the deferred change is applied without a further event")
    }

    /// A deep comparison that is still hashing defers watcher reloads: its marks
    /// belong to the listing it was computed from. The test checks
    /// `compareInFlight`, the flag that defers them.
    @MainActor
    func test_DeepCompare_DefersExternalReloadsUntilItEnds() async throws {
        let app = app()
        let other = try folder("other")
        try Data("a".utf8).write(to: root.appendingPathComponent("same.txt"))
        try Data("a".utf8).write(to: other.appendingPathComponent("same.txt"))
        app.left.reload()
        app.right.navigate(to: other)
        try await waitUntil(seconds: 3) {
            app.left.items.contains { $0.name == "same.txt" } && app.right.items.contains { $0.name == "same.txt" }
        }
        app.compareDirectoriesDeep()
        XCTAssertTrue(app.left.compareInFlight && app.right.compareInFlight, "suspended while the comparison runs")
        try await waitUntil(seconds: 5) { !app.left.compareInFlight }
        XCTAssertFalse(app.right.compareInFlight, "lifted when the comparison ends")
    }

    /// A folder renamed away and recreated at the same path is a different
    /// directory. The watcher moves to the new one, so later changes there are
    /// seen.
    @MainActor
    func test_Watcher_FollowsAReplacedFolder() async throws {
        let watched = try folder("watched")
        let panel = panel()
        panel.navigate(to: watched)
        try await waitUntil(seconds: 3) { panel.watchedFolderURL == watched }
        try FileManager.default.moveItem(at: watched, to: root.appendingPathComponent("aside"))
        try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: watched.appendingPathComponent("in-new-folder.txt"))
        try await waitUntil(seconds: 4) { panel.items.contains { $0.name == "in-new-folder.txt" } }
        XCTAssertTrue(panel.items.contains { $0.name == "in-new-folder.txt" }, "the rename reloads the replacement")
        try Data("y".utf8).write(to: watched.appendingPathComponent("later.txt"))
        try await waitUntil(seconds: 4) { panel.items.contains { $0.name == "later.txt" } }
        XCTAssertTrue(panel.items.contains { $0.name == "later.txt" }, "the watcher follows the new directory")
    }

    /// The watcher follows a navigation. The folder left behind is no longer
    /// watched, since a change there would reload the new listing for nothing.
    /// Only local folders get a watcher.
    @MainActor
    func test_Watcher_FollowsNavigation_AndSkipsArchives() async throws {
        let first = try folder("first")
        let second = try folder("second")
        let panel = panel()
        panel.navigate(to: first)
        try await waitUntil(seconds: 3) { panel.watchedFolderURL == first }
        XCTAssertEqual(panel.watchedFolderURL, first)
        panel.navigate(to: second)
        try await waitUntil(seconds: 3) { panel.watchedFolderURL == second }
        XCTAssertEqual(panel.watchedFolderURL, second, "the watcher moved with the panel")

        let archive = try archiveFixture()
        panel.enterArchive(archive)
        // The watcher is dropped when the archive load starts; `isLoading` is
        // still false before that task runs, so wait for the drop itself.
        try await waitUntil(seconds: 10) { panel.isInArchive && panel.watchedFolderURL == nil && !panel.isLoading }
        XCTAssertNil(panel.watchedFolderURL, "no watcher inside an archive")
    }

    /// Like `waitUntil(_:)`, with a time limit chosen by the caller: listings
    /// that spawn `tar` are slow on CI runners.
    private func waitUntil(seconds: Double, _ condition: () -> Bool) async throws {
        for _ in 0..<Int(seconds * 200) where !condition() {
            try await Task.sleep(nanoseconds: 5_000_000)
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

    // MARK: - Path editor into an archive

    func test_ArchiveFolder_ResolvesFoldersFilesAndTheRoot() {
        let entries = [
            ArchiveEntry(path: "agenda.md", isDirectory: false, size: 6),
            ArchiveEntry(path: "photos/", isDirectory: true, size: nil),
            ArchiveEntry(path: "photos/2024/team.jpg", isDirectory: false, size: 1)
        ]
        XCTAssertEqual(PanelViewModel.archiveFolder("", in: entries), "")
        XCTAssertEqual(PanelViewModel.archiveFolder("/", in: entries), "")
        XCTAssertEqual(PanelViewModel.archiveFolder("photos", in: entries), "photos")
        XCTAssertEqual(PanelViewModel.archiveFolder("/photos/", in: entries), "photos")
        XCTAssertEqual(PanelViewModel.archiveFolder("photos/2024", in: entries), "photos/2024", "a folder inferred from a deeper entry")
        XCTAssertEqual(PanelViewModel.archiveFolder("photos/2024/team.jpg", in: entries), "photos/2024", "a file leads to its folder")
        XCTAssertEqual(PanelViewModel.archiveFolder("agenda.md", in: entries), "", "a file at the root leads to the root")
        XCTAssertNil(PanelViewModel.archiveFolder("nope", in: entries))
        XCTAssertNil(PanelViewModel.archiveFolder("photo", in: entries), "a prefix of a name is not a folder")
    }

    func test_EnterArchive_WithInsidePath_NavigatesToThatFolder_OrReportsIt() async throws {
        let archive = try archiveFixture()
        let panel = panel()

        panel.enterArchive(archive, insidePath: "photos")
        try await waitUntil(seconds: 5) { ArchiveLocation.isArchive(panel.currentURL) }
        XCTAssertEqual(ArchiveLocation.internalPath(for: panel.currentURL), "photos")
        XCTAssertEqual(ArchiveLocation.fileURL(for: panel.currentURL)?.standardizedFileURL.path, archive.standardizedFileURL.path)

        // A file's path leads to its folder.
        panel.navigate(to: root)
        panel.enterArchive(archive, insidePath: "/photos/group photo.jpg")
        try await waitUntil(seconds: 5) { ArchiveLocation.isArchive(panel.currentURL) }
        XCTAssertEqual(ArchiveLocation.internalPath(for: panel.currentURL), "photos")

        // A folder that is not in the archive: the panel stays, the message names it.
        panel.navigate(to: root)
        panel.errorMessage = nil
        panel.enterArchive(archive, insidePath: "nope")
        try await waitUntil(seconds: 5) { panel.errorMessage != nil }
        XCTAssertEqual(panel.currentURL.standardizedFileURL.path, root.standardizedFileURL.path)
        XCTAssertTrue(panel.errorMessage?.contains("nope") ?? false, panel.errorMessage ?? "no message")
        XCTAssertTrue(panel.errorMessage?.contains("Team Offsite.tar") ?? false)
    }

    func test_OpenLocation_WithAnArchivePathFromTheEditor_EntersTheArchive() async throws {
        let archive = try archiveFixture()
        let app = app()
        let typed = try XCTUnwrap(PathBreadcrumb.resolveTargetURL(rawPath: archive.path + "/photos"))

        app.openLocation(typed)
        try await waitUntil(seconds: 5) { ArchiveLocation.isArchive(app.activePanel.currentURL) }
        XCTAssertEqual(ArchiveLocation.internalPath(for: app.activePanel.currentURL), "photos")
        XCTAssertEqual(ArchiveLocation.displayPath(for: app.activePanel.currentURL),
                       archive.standardizedFileURL.path + "/photos")

        // The archive file itself opens at its root.
        app.activePanel.navigate(to: root)
        app.openLocation(try XCTUnwrap(PathBreadcrumb.resolveTargetURL(rawPath: archive.path)))
        try await waitUntil(seconds: 5) { ArchiveLocation.isArchive(app.activePanel.currentURL) }
        XCTAssertEqual(ArchiveLocation.internalPath(for: app.activePanel.currentURL), "")
    }

    func test_SMBNavigation_BackgroundPanelMount_KeepsActivePanelStatus() async throws {
        let app = app()
        let mounted = try folder("mounted")
        let gate = DelayedNavigationResult<URL>()
        app.smbMounter = { _ in try await gate.value() }
        app.openSMB(smbURL: URL(string: "smb://fixture.invalid/share")!, side: .left)
        try await waitForStart(gate)

        app.activate(.right)
        app.statusMessage = "right panel status"
        gate.succeed(mounted)
        for _ in 0..<200 where app.left.currentURL != mounted || app.left.isLoading {
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        XCTAssertEqual(app.left.currentURL, mounted)
        XCTAssertEqual(app.statusMessage, "right panel status")
    }
}

/// A remote preview that finishes late must not replace a viewer, editor or
/// inspector opened since, nor change the status line. Its download folder is
/// removed.
@MainActor
final class ViewerStaleRequestTests: XCTestCase {
    private func fixture() async throws -> (app: AppViewModel, local: FileItem) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ViewerStaleRequestTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fileURL = root.appendingPathComponent("local.txt")
        try Data("local text".utf8).write(to: fileURL)
        let suite = "ViewerStaleRequestTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            UserDefaults().removePersistentDomain(forName: suite)
        }
        let persistence = PanelTabsPersistence(defaults: defaults)
        let left = PanelViewModel(side: .left, fallbackURL: root, showHidden: false,
                                  persistence: persistence)
        let right = PanelViewModel(side: .right, fallbackURL: root, showHidden: false,
                                   persistence: persistence)
        let app = AppViewModel(testingLeft: left, right: right)
        left.reload()
        for _ in 0..<200 where !left.items.contains(where: { $0.name == "local.txt" }) {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let local = try XCTUnwrap(left.items.first { $0.name == "local.txt" })
        left.setCursor(local.id)
        return (app, local)
    }

    private func remoteItem(_ name: String) -> FileItem {
        let url = URL(string: "sftp://fixture.invalid/tmp/\(name)")!
        return FileItem(id: url.absoluteString, url: url, name: name,
                        displayName: name, kind: .regularFile, size: 11,
                        modificationDate: nil, typeDescription: "Text",
                        isHidden: false, isDirectoryLike: false)
    }

    private func delayedDownload(_ app: AppViewModel, gate: DelayedNavigationResult<Void>,
                                 directory: @escaping (URL) -> Void) {
        app.remotePreviewDownloader = { item, tempDirectory in
            directory(tempDirectory)
            try await gate.value()
            let target = tempDirectory.appendingPathComponent(item.name)
            try Data("remote text".utf8).write(to: target)
            return target
        }
    }

    private func waitForStart(_ gate: DelayedNavigationResult<Void>) async throws {
        for _ in 0..<200 where !gate.isWaiting {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(gate.isWaiting, "Remote preview did not start")
    }

    func test_RemotePreview_LaterLocalInspector_PreservesInspectorAndCleansTemp() async throws {
        let (app, local) = try await fixture()
        let gate = DelayedNavigationResult<Void>()
        var tempDirectory: URL?
        delayedDownload(app, gate: gate) { tempDirectory = $0 }
        app.openRemoteFile(remoteItem("old.txt"), editable: false)
        let old = try XCTUnwrap(app.remotePreviewTask)
        try await waitForStart(gate)

        app.openInspector()
        let status = app.statusMessage
        gate.succeed(())
        await old.value

        XCTAssertEqual(app.inspectorRequest?.url, local.url)
        XCTAssertNil(app.sourceViewerRequest)
        XCTAssertEqual(app.statusMessage, status)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(tempDirectory).path))
    }

    func test_RemotePreview_LaterLocalViewer_PreservesViewerAndCleansTemp() async throws {
        let (app, local) = try await fixture()
        let gate = DelayedNavigationResult<Void>()
        var tempDirectory: URL?
        delayedDownload(app, gate: gate) { tempDirectory = $0 }
        app.openRemoteFile(remoteItem("old.txt"), editable: false)
        let old = try XCTUnwrap(app.remotePreviewTask)
        try await waitForStart(gate)

        try app.quickLook()
        let status = app.statusMessage
        gate.succeed(())
        await old.value

        XCTAssertEqual(app.sourceViewerRequest?.url, local.url)
        XCTAssertEqual(app.statusMessage, status)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(tempDirectory).path))
    }

    func test_RemotePreview_LaterLocalEditor_PreservesEditorAndCleansTemp() async throws {
        let (app, local) = try await fixture()
        let gate = DelayedNavigationResult<Void>()
        var tempDirectory: URL?
        delayedDownload(app, gate: gate) { tempDirectory = $0 }
        app.openRemoteFile(remoteItem("old.txt"), editable: false)
        let old = try XCTUnwrap(app.remotePreviewTask)
        try await waitForStart(gate)

        try app.edit()
        let status = app.statusMessage
        gate.succeed(())
        await old.value

        XCTAssertEqual(app.sourceViewerRequest?.url, local.url)
        XCTAssertEqual(app.sourceViewerRequest?.editable, true)
        XCTAssertEqual(app.statusMessage, status)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(tempDirectory).path))
    }

    func test_RemotePreview_OldFailure_DoesNotReplaceNewInspectorStatus() async throws {
        let (app, _) = try await fixture()
        let gate = DelayedNavigationResult<Void>()
        var oldTempDirectory: URL?
        delayedDownload(app, gate: gate) { oldTempDirectory = $0 }
        app.openRemoteFile(remoteItem("old.txt"), editable: false)
        let old = try XCTUnwrap(app.remotePreviewTask)
        try await waitForStart(gate)

        app.remotePreviewDownloader = { item, directory in
            let target = directory.appendingPathComponent(item.name)
            try Data("new text".utf8).write(to: target)
            return target
        }
        app.openRemoteFileInInspector(remoteItem("new.txt"))
        let current = try XCTUnwrap(app.remotePreviewTask)
        await current.value
        defer {
            if let directory = app.inspectorRequest?.tempDirectory {
                try? FileManager.default.removeItem(at: directory)
            }
        }
        let status = app.statusMessage
        gate.fail(ArchiveError(message: "obsolete download failure"))
        await old.value

        XCTAssertEqual(app.inspectorRequest?.url.lastPathComponent, "new.txt")
        XCTAssertEqual(app.statusMessage, status)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(oldTempDirectory).path))
    }

    func test_RemoteInspector_LaterLocalViewer_PreservesViewerAndCleansTemp() async throws {
        let (app, local) = try await fixture()
        let gate = DelayedNavigationResult<Void>()
        var tempDirectory: URL?
        delayedDownload(app, gate: gate) { tempDirectory = $0 }
        app.openRemoteFileInInspector(remoteItem("old.txt"))
        let old = try XCTUnwrap(app.remotePreviewTask)
        try await waitForStart(gate)

        try app.quickLook()
        let status = app.statusMessage
        gate.succeed(())
        await old.value

        XCTAssertEqual(app.sourceViewerRequest?.url, local.url)
        XCTAssertNil(app.inspectorRequest)
        XCTAssertEqual(app.statusMessage, status)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(tempDirectory).path))
    }
}

/// Logical and on-disk sizes of files, folders and the selection. exFAT rounds
/// every file up to its cluster size, so the logical sum says little about
/// what deleting would free.
@MainActor
final class AllocatedSizeTests: XCTestCase {
    private func panel(at dir: URL) -> PanelViewModel {
        let suite = "AllocatedSizeTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let p = PanelViewModel(side: .left, fallbackURL: dir, showHidden: false,
                               persistence: PanelTabsPersistence(defaults: defaults))
        p.reload()
        return p
    }

    private func waitUntil(_ cond: @escaping () -> Bool) async throws {
        for _ in 0..<300 where !cond() { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(cond(), "condition not met within 6 s")
    }

    func test_Lister_ProvidesAllocatedSizeForFiles() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("alloc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        try Data(repeating: 1, count: 10_000).write(to: dir.appendingPathComponent("f.bin"))

        let items = try await DirectoryLister().list(url: dir, showHidden: false)
        let file = try XCTUnwrap(items.first { $0.name == "f.bin" })
        XCTAssertEqual(file.size, 10_000)
        let allocated = try XCTUnwrap(file.allocatedSize, "the lister must fill in allocatedSize")
        XCTAssertGreaterThanOrEqual(allocated, 0)
    }

    func test_SelectionSummary_SumsFilesAndComputedFolders() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sel-\(UUID().uuidString)")
        let sub = dir.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        try Data(repeating: 1, count: 1_000).write(to: dir.appendingPathComponent("a.bin"))
        try Data(repeating: 1, count: 2_000).write(to: sub.appendingPathComponent("b.bin"))
        try Data(repeating: 1, count: 3_000).write(to: sub.appendingPathComponent("c.bin"))

        let p = panel(at: dir)
        try await waitUntil { p.items.contains { $0.name == "sub" } }
        XCTAssertNil(p.selectionSizeSummary, "no selection, no summary")

        p.selectAllVisible()
        // Folder size is computed asynchronously after marking.
        try await waitUntil { p.selectionSizeSummary?.pending == false }
        let summary = try XCTUnwrap(p.selectionSizeSummary)
        XCTAssertEqual(summary.logical, 6_000, "1000 + (2000 + 3000) logical bytes")
        XCTAssertNotNil(summary.allocated, "local files/folders provide a measured on-disk value")
    }

    func test_FolderSize_ReloadDuringComputation_KeepsNewerResult() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("size-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let panel = panel(at: dir)
        try await waitUntil { panel.items.contains { $0.name == "sub" } }
        let gate = FolderSizeGate()
        panel.folderSizeCalculator = { gate.size(of: $0) }
        let subID = try XCTUnwrap(panel.items.first { $0.name == "sub" }?.id)

        panel.selection = [subID]
        // The folder changes and the panel reloads while the first result is pending.
        try Data().write(to: dir.appendingPathComponent("new.bin"))
        panel.reload()
        try await waitUntil { panel.items.contains { $0.name == "new.bin" } }
        gate.releaseFirst()

        try await waitUntil { panel.folderSizes[subID] == .computed(logical: 2, allocated: 2) }
    }

    /// Packages (.app …) count like folders, whether marked directly or nested
    /// inside a marked folder.
    func test_SelectionSummary_CountsPackagesAndNestedBundles() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pkg-\(UUID().uuidString)")
        let app = dir.appendingPathComponent("X.app/Contents")
        let nested = dir.appendingPathComponent("sub/Y.app/Contents")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        try Data(repeating: 1, count: 1_000).write(to: dir.appendingPathComponent("a.bin"))
        try Data(repeating: 1, count: 7_000).write(to: app.appendingPathComponent("file.bin"))
        try Data(repeating: 1, count: 5_000).write(to: nested.appendingPathComponent("z.bin"))

        let p = panel(at: dir)
        try await waitUntil { p.items.contains { $0.name == "X.app" } }
        let appItem = try XCTUnwrap(p.items.first { $0.name == "X.app" })
        XCTAssertEqual(appItem.kind, .package, "precondition: .app is recognized as a package")

        p.selectAllVisible()
        try await waitUntil { p.selectionSizeSummary?.pending == false }
        let summary = try XCTUnwrap(p.selectionSizeSummary)
        XCTAssertEqual(summary.logical, 13_000, "1000 + X.app(7000) + sub/Y.app(5000)")
    }

    /// No measured on-disk figure → no "(… on disk)" claim.
    func test_SelectionSummary_RemoteItem_HasNoAllocatedValue() {
        let remote = FileItem(id: "sftp://h/x.bin", url: URL(string: "sftp://h/x.bin")!,
                              name: "x.bin", displayName: "x.bin", kind: .regularFile,
                              size: 100, modificationDate: nil, typeDescription: "",
                              isHidden: false, isDirectoryLike: false)
        let local = FileItem(id: "/l/y.bin", url: URL(fileURLWithPath: "/l/y.bin"),
                             name: "y.bin", displayName: "y.bin", kind: .regularFile,
                             size: 50, modificationDate: nil, typeDescription: "",
                             isHidden: false, isDirectoryLike: false, allocatedSize: 4096)
        let summary = SelectionSizeSummary.make(items: [remote, local], selection: [remote.id, local.id], folderSizes: [:])
        XCTAssertEqual(summary?.logical, 150)
        XCTAssertNil(summary?.allocated, "one unmeasured entry makes the on-disk total unknown")
        XCTAssertEqual(summary?.pending, false)
        let onlyLocal = SelectionSizeSummary.make(items: [local], selection: [local.id], folderSizes: [:])
        XCTAssertEqual(onlyLocal?.allocated, 4096)
    }
}

/// First size request blocks until released and returns a stale size;
/// later requests return the current size immediately.
private final class FolderSizeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private let first = DispatchSemaphore(value: 0)

    func size(of url: URL) -> (logical: Int64, allocated: Int64) {
        lock.lock()
        calls += 1
        let call = calls
        lock.unlock()
        guard call == 1 else { return (2, 2) }
        first.wait()
        return (1, 1)
    }

    func releaseFirst() { first.signal() }
}
