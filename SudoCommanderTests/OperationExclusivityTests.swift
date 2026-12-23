import Combine
import XCTest
@testable import SudoCommander

/// File operations and the commands around them:
/// - A second operation while one runs is refused with a status hint. The
///   running one continues, and its completion (the panel reload) still runs.
/// - The progress banner publishes few updates and is gone once
///   the operation has ended.
/// - Commands do not act on the panels while a viewer or the editor covers
///   them. ⌘⌫ in focused text deletes to the start of the line.
@MainActor
final class OperationExclusivityTests: XCTestCase {

    /// Thread-safe flags shared between the test and the `@Sendable` operation.
    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: Bool] = [:]
        func set(_ key: String) { lock.lock(); values[key] = true; lock.unlock() }
        func has(_ key: String) -> Bool { lock.lock(); defer { lock.unlock() }; return values[key] ?? false }
    }

    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OperationExclusivityTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    func test_PartiallyConfirmedRemoteMove_ReportsCountReleasesBannerAndAllowsNextOperation() async throws {
        let model = app(), done = expectation(description: "partial move refreshed the panels")
        model.runAsyncOperation(kind: .move, destinationName: nil,
                                operation: { _ in throw InterruptedRemoteMove(completed: 1, total: 2) },
                                successMessage: { _ in "unexpected success" }, completion: { done.fulfill() })
        await fulfillment(of: [done], timeout: 3)
        try await waitUntil { !model.isFileOperationActive }
        XCTAssertEqual(model.statusMessage, InterruptedRemoteMove(completed: 1, total: 2).localizedDescription)
        guard case .idle = model.operationState else { return XCTFail("the file-operation banner must be gone") }
        let next = expectation(description: "a new operation can complete")
        model.runAsyncOperation(kind: .copy, destinationName: nil, operation: { _ in 1 }, successMessage: { _ in "done" },
                                completion: { next.fulfill() })
        await fulfillment(of: [next], timeout: 3)
        XCTAssertEqual(model.statusMessage, "done")
    }

    private func app(comparator: DirectoryComparator = DirectoryComparator()) -> AppViewModel {
        let suite = "OperationExclusivityTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let persistence = PanelTabsPersistence(defaults: defaults)
        let left = PanelViewModel(side: .left, fallbackURL: root, showHidden: false,
                                  persistence: persistence)
        let right = PanelViewModel(side: .right, fallbackURL: root, showHidden: false,
                                   persistence: persistence)
        return AppViewModel(testingLeft: left, right: right, comparator: comparator)
    }

    /// Starts an operation that waits, cancellably, until `probe` holds
    /// `<prefix>.release`. It records `.started`, `.cancelled`, `.finished` and
    /// `.completion` under the same prefix.
    private func startGated(_ app: AppViewModel, probe: Probe, prefix: String,
                            kind: AppViewModel.OperationKind = .copy) {
        app.runAsyncOperation(
            kind: kind,
            destinationName: nil,
            operation: { _ in
                probe.set("\(prefix).started")
                do {
                    while !probe.has("\(prefix).release") {
                        try await Task.sleep(nanoseconds: 2_000_000)
                    }
                } catch {
                    probe.set("\(prefix).cancelled")
                    throw error
                }
                probe.set("\(prefix).finished")
                return 1
            },
            successMessage: { _ in "\(prefix) done" },
            completion: { probe.set("\(prefix).completion") }
        )
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(condition(), "Condition not reached in time")
    }

    private func comparisonApp(_ gate: Probe) async throws -> AppViewModel {
        let app = app(comparator: DirectoryComparator(hashFile: { _ in
            gate.set("hash.started")
            do {
                while !gate.has("hash.release") { try await Task.sleep(nanoseconds: 2_000_000) }
                try Task.checkCancellation()
            } catch {
                gate.set("hash.cancelled")
                throw error
            }
            return Data([1])
        }))
        let other = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        for dir in [root!, other] { try Data([1]).write(to: dir.appendingPathComponent("one.file")) }
        app.left.reload()
        app.right.navigate(to: other)
        try await waitUntil {
            app.left.items.contains { $0.name == "one.file" } && app.right.items.contains { $0.name == "one.file" }
        }
        return app
    }

    private func loadMatchingPairs(_ names: [String], in app: AppViewModel) async throws {
        for (panel, folder) in [(app.left, "A"), (app.right, "B")] {
            let directory = root.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            for name in names { try Data([1]).write(to: directory.appendingPathComponent(name)) }
            panel.navigate(to: directory)
        }
        try await waitUntil {
            [app.left, app.right].allSatisfy {
                $0.hasCurrentListing && $0.directoryItems.filter { !$0.isParentEntry }.count == names.count
            }
        }
    }

    func test_DeepCompareCoalescesFastPairsWithoutSkippingContentChecks() async throws {
        let app = app(), count = 64
        try await loadMatchingPairs((1...count).map { "\($0).txt" }, in: app)
        app.progressPublishInterval = 30 // Long enough to measure publishes independently of machine speed.
        var positions = [Int]()
        let subscription = app.$operationState.dropFirst().sink { state in
            if case .running(.compare, let position, _, _, _, _, _, _) = state { positions.append(position) }
        }
        defer { subscription.cancel() }
        app.compareDirectoriesDeep()
        try await waitUntil { !app.isDeepCompareActive }
        XCTAssertEqual(positions, [0, 1], "Publish the start and the first pair without redrawing the window for every pair")
        XCTAssertEqual(app.statusMessage, CompareSummary(onlyLeftCount: 0, onlyRightCount: 0, differentCount: 0,
                                                         identicalCount: count, contentMatchCount: count).localizedSummary)
        XCTAssertEqual(app.operationState, .idle)
    }

    func test_DeepComparePublishesLatestPositionWhileALaterPairIsStillHashing() async throws {
        let gate = Probe()
        defer { gate.set("release") }
        let app = app(comparator: DirectoryComparator(hashFile: { url in
            if url.lastPathComponent == "c.txt" {
                gate.set("third")
                while !gate.has("release") { try await Task.sleep(for: .milliseconds(2)) }
            }
            return Data([1])
        }))
        try await loadMatchingPairs(["a.txt", "b.txt", "c.txt"], in: app)
        app.compareDirectoriesDeep()
        try await waitUntil {
            guard case .running(.compare, 3, 3, _, _, _, _, _) = app.operationState else { return false }
            return gate.has("third")
        }
        _ = app.handleKey(.escape)
        try await waitUntil { !app.isDeepCompareActive }
        XCTAssertEqual(app.statusMessage, String(localized: "Comparison cancelled"))
        XCTAssertEqual(app.operationState, .idle)
    }

    func test_DeepCompareRegainsItsBannerAndEscapeAfterAnOverlappingCopyFinishes() async throws {
        let gate = Probe(), app = try await comparisonApp(gate)
        defer { gate.set("hash.release"); gate.set("copy.release") }
        app.operationDisplayDelaySeconds = 0
        startGated(app, probe: gate, prefix: "copy")
        try await waitUntil { gate.has("copy.started") && app.isOperationRunning }
        app.compareDirectoriesDeep()
        try await waitUntil { gate.has("hash.started") }
        gate.set("copy.release")
        try await waitUntil { gate.has("copy.completion") && !app.isFileOperationActive }
        if case .running(.compare, 1, 1, _, _, _, _, _) = app.operationState {} else {
            XCTFail("the still-running content comparison must resume at its actual progress")
        }
        _ = app.handleKey(.escape)
        try await waitUntil { gate.has("hash.cancelled") && !app.left.compareInFlight }
        XCTAssertFalse(app.isOperationRunning)
    }

    func test_DeepCompareDropsLateResultAfterReloadOrNewSearchAtTheSameURL() async throws {
        for changeSearch in [false, true] {
            let gate = Probe(), app = try await comparisonApp(gate)
            defer { gate.set("hash.release") }
            app.compareDirectoriesDeep()
            try await waitUntil { gate.has("hash.started") }
            if changeSearch {
                app.left.setSearchIncludesSubfolders(true)
                app.left.searchQuery = "one"
            } else {
                app.left.updateHidden(true)
            }
            gate.set("hash.release")
            try await waitUntil { !app.left.compareInFlight }
            XCTAssertFalse(app.left.isComparing)
            XCTAssertFalse(app.right.isComparing)
        }
    }

    func test_QuickCompareSupersedesAnOlderDeepCompareWithoutCancellingACopy() async throws {
        let gate = Probe(), app = try await comparisonApp(gate)
        defer { gate.set("hash.release"); gate.set("copy.release") }
        app.compareDirectoriesDeep()
        try await waitUntil { gate.has("hash.started") }
        app.compareDirectories()
        let quickSummary = app.statusMessage
        gate.set("hash.release")
        try await waitUntil { !app.left.compareInFlight }
        XCTAssertEqual(app.statusMessage, quickSummary)
        try await waitUntil { gate.has("hash.cancelled") }
        startGated(app, probe: gate, prefix: "copy")
        try await waitUntil { gate.has("copy.started") }
        app.compareDirectories()
        XCTAssertTrue(app.isFileOperationActive)
        XCTAssertFalse(gate.has("copy.cancelled"))
        XCTAssertNotEqual(app.statusMessage, quickSummary)
        gate.set("copy.release")
        try await waitUntil { gate.has("copy.completion") }
    }

    func test_DeepResultFinishingDuringACopyIsNotPublishedAsVerified() async throws {
        let gate = Probe(), app = try await comparisonApp(gate)
        defer { gate.set("hash.release"); gate.set("copy.release") }
        startGated(app, probe: gate, prefix: "copy")
        try await waitUntil { gate.has("copy.started") }
        app.compareDirectoriesDeep()
        try await waitUntil { gate.has("hash.started") }
        gate.set("hash.release")
        try await waitUntil { !app.left.compareInFlight }
        XCTAssertTrue(app.isFileOperationActive)
        XCTAssertFalse(app.left.isComparing || app.right.isComparing)
        XCTAssertFalse(app.statusMessage.hasPrefix(String(localized: "Compared · \("")")))
        gate.set("copy.release")
        try await waitUntil { gate.has("copy.completion") }
    }

    func test_ProgressWaitsForDisplayDelayAndFirstShowsTheLatestSnapshot() async throws {
        let app = app(), gate = Probe()
        defer { gate.set("display"); gate.set("finish") }
        app.waitForOperationDisplay = { _ in
            while !gate.has("display") { try await Task.sleep(nanoseconds: 2_000_000) }
        }
        app.runAsyncOperation(kind: .copy, destinationName: "dest", operation: { progress in
            for item in 1...2 {
                await progress(OperationProgress(currentItem: item, totalItems: 3, itemName: "item\(item)", bytesDone: 0, bytesTotal: nil))
            }
            gate.set("progress.complete")
            while !gate.has("finish") { try await Task.sleep(nanoseconds: 2_000_000) }
            return 2
        }, successMessage: { _ in "done" }, completion: {})
        try await waitUntil { gate.has("progress.complete") }
        XCTAssertFalse(app.isOperationRunning, "engine callbacks must not bypass the display delay")
        gate.set("display")
        try await waitUntil { app.isOperationRunning }
        if case .running(.copy, 2, 3, "item2", _, _, _, _) = app.operationState {} else {
            XCTFail("the first visible banner must contain the latest buffered progress")
        }
        gate.set("finish")
        try await waitUntil { !app.isFileOperationActive }
    }

    func test_SecondOperationWhileRunning_IsRefusedAndFirstCompletes() async throws {
        let app = app()
        let probe = Probe()
        startGated(app, probe: probe, prefix: "first")
        try await waitUntil { probe.has("first.started") }

        app.runAsyncOperation(
            kind: .delete,
            destinationName: nil,
            operation: { _ in probe.set("second.started"); return 1 },
            successMessage: { _ in "second done" },
            completion: { probe.set("second.completion") }
        )
        let verb = AppViewModel.OperationKind.copy.localizedVerb
        XCTAssertEqual(app.statusMessage,
                       String(localized: "\(verb) still running – wait until it finishes or press Esc to cancel"))

        probe.set("first.release")
        try await waitUntil { probe.has("first.completion") }

        XCTAssertTrue(probe.has("first.finished"))
        XCTAssertFalse(probe.has("first.cancelled"), "The running operation must not be cancelled")
        XCTAssertFalse(probe.has("second.started"), "The refused operation must not run")
        XCTAssertFalse(probe.has("second.completion"))
        XCTAssertEqual(app.statusMessage, "first done")
        XCTAssertFalse(app.isFileOperationActive)
    }

    func test_SyncDoesNotOpenWhileCopyOrMoveOwnsThePanels() async throws {
        for kind in [AppViewModel.OperationKind.copy, .move] {
            let app = app(), probe = Probe()
            let left = root.appendingPathComponent(UUID().uuidString)
            let other = root.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            app.left.navigate(to: left)
            app.right.navigate(to: other)
            startGated(app, probe: probe, prefix: "first", kind: kind)
            try await waitUntil { probe.has("first.started") }
            app.startDirectorySync()
            XCTAssertNil(app.syncRequest)
            XCTAssertTrue(app.isFileOperationActive)
            probe.set("first.release")
            try await waitUntil { !app.isFileOperationActive }
            XCTAssertTrue(probe.has("first.finished"))
            XCTAssertFalse(probe.has("first.cancelled"))
        }
    }

    func test_OperationAfterFinishedOne_Runs() async throws {
        let app = app()
        let probe = Probe()
        probe.set("first.release")
        startGated(app, probe: probe, prefix: "first")
        try await waitUntil { probe.has("first.completion") }

        startGated(app, probe: probe, prefix: "second")
        probe.set("second.release")
        try await waitUntil { probe.has("second.completion") }
        XCTAssertEqual(app.statusMessage, "second done")
    }

    func test_CancelledCopy_LabelsLastPositionEvenBeforeTheBannerAppears() async throws {
        let app = app()
        let done = expectation(description: "cancelled copy finished")
        app.runAsyncOperation(kind: .copy, destinationName: nil, operation: { progress in
            await progress(OperationProgress(currentItem: 20, totalItems: 800, itemName: "20.txt", bytesDone: 19, bytesTotal: 800))
            throw CancellationError()
        }, successMessage: { _ in "unexpected success" }, completion: { done.fulfill() })
        await fulfillment(of: [done], timeout: 3)
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        XCTAssertEqual(app.statusMessage, german ? "Kopieren abgebrochen · Letzte Position 20 von 800"
                                                 : "Copy cancelled · Last position 20 of 800")
    }

    func test_CancelledTransfers_NameTheActionWithAndWithoutProgress() async {
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        let cases: [(AppViewModel.OperationKind, String)] = [
            (.download, german ? "Herunterladen abgebrochen" : "Download cancelled"),
            (.upload, german ? "Upload abgebrochen" : "Upload cancelled")
        ]
        for (kind, message) in cases {
            for started in [false, true] {
                let app = app()
                let done = expectation(description: "\(kind) cancelled, progress: \(started)")
                app.runAsyncOperation(kind: kind, destinationName: nil, operation: { progress in
                    if started {
                        await progress(OperationProgress(currentItem: 1, totalItems: 1, itemName: "file.txt",
                                                         bytesDone: 0, bytesTotal: nil))
                    }
                    throw CancellationError()
                }, successMessage: { _ in "unexpected success" }, completion: { done.fulfill() })
                await fulfillment(of: [done], timeout: 3)
                let position = german ? " · Letzte Position 1 von 1" : " · Last position 1 of 1"
                XCTAssertEqual(app.statusMessage, message + (started ? position : ""))
            }
        }
    }

    func test_OperationAfterEscCancel_Runs() async throws {
        let app = app()
        let probe = Probe()
        startGated(app, probe: probe, prefix: "first")
        try await waitUntil { probe.has("first.started") }

        app.cancelCurrentOperation()
        try await waitUntil { !app.isFileOperationActive }
        XCTAssertTrue(probe.has("first.cancelled"))
        let german = Bundle(for: AppViewModel.self).preferredLocalizations.first == "de"
        XCTAssertEqual(app.statusMessage, german ? "Kopieren abgebrochen" : "Copy cancelled")

        probe.set("second.release")
        startGated(app, probe: probe, prefix: "second")
        try await waitUntil { probe.has("second.completion") }
        XCTAssertEqual(app.statusMessage, "second done")
    }

    /// The banner publishes at most about ten states per second, however many
    /// snapshots the engine reports. One window render per snapshot cost about
    /// 40 ms per small file.
    func test_ProgressSnapshots_AreCoalescedIntoFewPublishes() async throws {
        let app = app()
        app.operationDisplayDelaySeconds = 0
        var published = 0
        let subscription = app.$operationState.dropFirst().sink { state in
            if case .running = state { published += 1 }
        }
        defer { subscription.cancel() }
        let probe = Probe()
        app.runAsyncOperation(
            kind: .copy, destinationName: nil,
            operation: { progress in
                for index in 1...200 {
                    await progress(OperationProgress(currentItem: index, totalItems: 200, itemName: "f\(index)",
                                                     bytesDone: 0, bytesTotal: nil))
                    try await Task.sleep(nanoseconds: 1_000_000)
                }
                return 200
            },
            successMessage: { _ in "done" },
            completion: { probe.set("completion") })
        try await waitUntil { probe.has("completion") }
        XCTAssertGreaterThanOrEqual(published, 1, "the banner is shown")
        XCTAssertLessThan(published, 20, "200 snapshots must not become 200 banner updates (got \(published))")
        XCTAssertFalse(app.isFileOperationActive)
        if case .running = app.operationState { XCTFail("no banner after the operation") }
    }

    /// The banner appears only after a display delay. An operation that ends as
    /// the delay fires must not get a banner: nothing would take it down.
    func test_OperationEndingBeforeTheDisplayDelay_LeavesNoBanner() async throws {
        let app = app()
        app.operationDisplayDelaySeconds = 0
        app.runAsyncOperation(kind: .duplicate, destinationName: nil,
                              operation: { _ in 1 }, successMessage: { _ in "done" }, completion: {})
        try await waitUntil { !app.isFileOperationActive }
        try await Task.sleep(nanoseconds: 100_000_000)   // let a late delay task fire
        if case .running = app.operationState {
            XCTFail("a banner stayed up after the operation ended")
        }
    }

    // MARK: - Commands while a sheet covers the panels

    /// Loads the left panel with the file `name` and puts the cursor on it.
    private func appWithCursor(on name: String) async throws -> AppViewModel {
        try "line\n".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        let app = app()
        app.left.reload()
        try await waitUntil { app.left.items.contains { $0.name == name } }
        app.left.setCursor(try XCTUnwrap(app.left.items.first { $0.name == name }).id)
        return app
    }

    func test_FeedbackBlocksPanelCommandsUntilDismissal() {
        let model = app()
        var invocations = 0
        for topic in FeedbackTopic.allCases {
            model.feedbackTopic = topic
            XCTAssertTrue(model.panelCommandsDisabled)
            XCTAssertTrue(model.commandsBlockedBySheet)
            model.panelCommand { invocations += 1 }
            model.startOnboarding()
            XCTAssertNil(model.onboardingStepIndex)
            model.feedbackTopic = nil
        }
        XCTAssertEqual(invocations, 0)
        model.panelCommand { invocations += 1 }
        XCTAssertEqual(invocations, 1)
    }

    func test_ViewCommandsRespectTheTourButRemainAvailableWithASheet() async throws {
        let app = try await appWithCursor(on: "visible.txt")
        let hidden = app.showHidden
        try Data().write(to: root.appendingPathComponent("added.txt"))
        app.startOnboarding()
        XCTAssertTrue(app.viewCommandsDisabled)
        app.toggleHiddenFiles()
        XCTAssertEqual(app.showHidden, hidden)
        app.onboardingStepIndex = nil
        app.showHelp = true
        XCTAssertFalse(app.viewCommandsDisabled)
        app.toggleHiddenFiles()
        XCTAssertEqual(app.showHidden, !hidden)
        app.reloadActivePanel()
        try await waitUntil { app.left.items.contains { $0.name == "added.txt" } }
        XCTAssertTrue(app.showHelp)
        XCTAssertTrue(app.panelCommandsDisabled)
    }

    func test_TourKeepsTheCopyPromptAndPathEditorClosedUntilItEnds() async throws {
        let app = try await appWithCursor(on: "tour.txt")
        var prompts = 0
        app.promptOverride = { _, _, _ in
            prompts += 1
            return nil
        }
        let pathRequest = app.pathEditRequest
        app.startOnboarding()
        XCTAssertEqual(app.onboardingStepIndex, 0)
        app.handleKey(.f5)
        app.perform(.copy) // ⌘5
        app.panelCommand { app.pathEditRequest += 1 } // ⇧⌘G
        // A local copy schedules its destination prompt on the main actor.
        await Task { @MainActor in }.value
        XCTAssertEqual(prompts, 0)
        XCTAssertEqual(app.pathEditRequest, pathRequest)

        app.showHelp = true
        XCTAssertFalse(app.handleKey(.enter), "a real sheet still takes priority")
        XCTAssertEqual(app.onboardingStepIndex, 0)
        app.showHelp = false
        XCTAssertTrue(app.handleKey(.enter))
        XCTAssertEqual(app.onboardingStepIndex, 1)
        XCTAssertTrue(app.handleKey(.backspace))
        XCTAssertEqual(app.onboardingStepIndex, 0)

        app.onboardingStepIndex = nil // leave the user's didOnboard preference alone
        app.panelCommand { app.pathEditRequest += 1 }
        XCTAssertEqual(app.pathEditRequest, pathRequest + 1)
        app.perform(.copy)
        try await waitUntil { prompts > 0 }
        XCTAssertEqual(prompts, 1)
    }

    /// ⌘3 ("F3 View" in the File menu) must not act while the F4 editor is
    /// open. Replacing the editable request with a read-only one cleared the
    /// sheet's dirty state, so closing it dropped unsaved changes without asking.
    func test_ViewCommand_WhileTheEditorIsOpen_KeepsTheEditableRequest() async throws {
        let app = try await appWithCursor(on: "a.txt")
        app.sourceViewerRequest = SourceViewerRequest(url: root.appendingPathComponent("a.txt"), editable: true)
        let opened = try XCTUnwrap(app.sourceViewerRequest)
        app.perform(.view)
        XCTAssertEqual(app.sourceViewerRequest?.id, opened.id, "the open editor must not be replaced")
        XCTAssertEqual(app.sourceViewerRequest?.editable, true)
    }

    /// A file command from the menu must not act on the panels behind an open
    /// viewer. Here: New Folder, whose name prompt would appear on top of it.
    func test_FileCommand_WhileAViewerIsOpen_IsRefused() async throws {
        let app = try await appWithCursor(on: "a.txt")
        app.sourceViewerRequest = SourceViewerRequest(url: root.appendingPathComponent("a.txt"), editable: false)
        var prompted = false
        app.promptOverride = { _, _, _ in
            prompted = true
            return "NewDir"
        }
        app.perform(.newFolder)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(prompted, "no prompt while the viewer is open")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("NewDir").path))
    }

    func test_CloseTabShortcut_WhileAViewerIsOpen_KeepsTheTab() async throws {
        let app = try await appWithCursor(on: "a.txt")
        _ = app.handleKey(.newTab)
        XCTAssertEqual(app.activePanel.tabs.count, 2)
        app.sourceViewerRequest = SourceViewerRequest(url: root.appendingPathComponent("a.txt"), editable: false)
        _ = app.handleKey(.closeTab)
        XCTAssertEqual(app.activePanel.tabs.count, 2, "the tab behind the viewer stays")
    }

    /// Menu commands that call the model directly (New File, links, Go to
    /// Folder, selection by pattern …) run through `panelCommand`.
    func test_PanelCommand_WhileAViewerIsOpen_DoesNotRun() async throws {
        let app = try await appWithCursor(on: "a.txt")
        var runs = 0
        app.panelCommand { runs += 1 }
        XCTAssertEqual(runs, 1)
        app.sourceViewerRequest = SourceViewerRequest(url: root.appendingPathComponent("a.txt"), editable: false)
        app.panelCommand { runs += 1 }
        XCTAssertEqual(runs, 1, "no panel command while the viewer is open")
    }

    /// In text, ⌘⌫ deletes to the beginning of the line. Menu key equivalents
    /// come before the focused view, so the "Move to Trash" item took the key:
    /// ⌘⌫ in the editor or the search field asked to trash the panel selection.
    func test_DeleteShortcut_InFocusedText_DeletesToTheLineStart() async throws {
        let app = try await appWithCursor(on: "a.txt")
        let scrollView = NSTextView.scrollableTextView()
        let textView = try XCTUnwrap(scrollView.documentView as? NSTextView)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        textView.string = "line one\nline two"
        textView.setSelectedRange(NSRange(location: 17, length: 0))
        app.deleteShortcut(firstResponder: textView)
        XCTAssertEqual(textView.string, "line one\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("a.txt").path))
    }
}
