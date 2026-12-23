import XCTest
@testable import SudoCommander

/// Both panels use disposable local state, including the simulated server listing.
extension PanelFeedbackTests {
    func test_RemoteDeleteCompletion_RefreshesBothListingsButKeepsNewTabsSelection() async throws {
        actor Listing {
            var names = ["first", "middle", "last"]
            func removeFirst() { names.removeFirst() }
            func rows() -> Data { Data(names.map { "f\tf\t1\t1.0\t\($0)\0" }.joined().utf8) }
        }
        let listing = Listing()
        let app = app(remote: RemoteFileService(commandRunner: { _, _ in (0, await listing.rows(), Data()) }))
        let origin = try XCTUnwrap(URL(string: "sftp://fixture.invalid/test"))
        for panel in [app.left, app.right] { panel.navigate(to: origin) }
        try await waitUntil(seconds: 2) { app.left.items.count == 4 && app.right.items.count == 4 }
        let removed = try XCTUnwrap(app.left.items.first { $0.name == "first" }?.id)
        let tab = app.left.activeTabID
        app.left.addTab() // same folder, but it must keep its own cursor and marks
        try await waitUntil(seconds: 2) { app.left.items.count == 4 }
        let keep = try XCTUnwrap(app.left.items.first { $0.name == "middle" }?.id)
        for panel in [app.left, app.right] { panel.setCursor(keep); panel.setSelection([keep]) }
        await listing.removeFirst()
        app.refreshAfterNetworkDelete(in: origin, panel: app.left, tab: tab, removing: [removed])
        try await waitUntil(seconds: 2) { [app.left, app.right].allSatisfy { $0.hasCurrentListing && !$0.items.contains { $0.id == removed } } }
        for panel in [app.left, app.right] {
            XCTAssertFalse(panel.items.contains { $0.id == removed })
            XCTAssertEqual(panel.selection, [keep])
            XCTAssertEqual(panel.cursorID, keep)
        }
    }

    func test_NetworkDeleteCompletion_ReloadsRemainingViewOfMountWithoutTouchingNavigatedPanel() async throws {
        let app = app(), mount = try folder("mount"), away = try folder("away")
        let removed = mount.appendingPathComponent("removed")
        try Data().write(to: removed)
        for panel in [app.left, app.right] { panel.navigate(to: mount) }
        try await waitUntil(seconds: 2) { app.right.items.contains { $0.name == "removed" } && app.left.hasCurrentListing }
        let item = try XCTUnwrap(app.right.items.first { $0.name == "removed" })
        let tab = app.left.activeTabID
        app.left.navigate(to: away)
        try await waitUntil(seconds: 2) { app.left.hasCurrentListing && !app.left.isLoading }
        // No watcher masks a missing completion refresh.
        app.left.autoReloadSuspended = true
        app.right.autoReloadSuspended = true
        let left = app.left.loadGeneration, right = app.right.loadGeneration
        try FileManager.default.removeItem(at: removed)
        app.refreshAfterNetworkDelete(in: mount, panel: app.left, tab: tab, removing: [item.id])
        XCTAssertEqual(app.left.loadGeneration, left)
        XCTAssertGreaterThan(app.right.loadGeneration, right)
        try await waitUntil(seconds: 2) { !app.right.items.contains { $0.id == item.id } && app.right.hasCurrentListing }
        XCTAssertFalse(app.right.items.contains { $0.id == item.id })
    }

    func test_RefreshMatchesRemotePortUserAndLiteralPathBytes() async throws {
        let app = app(remote: RemoteFileService(commandRunner: { _, _ in (0, Data(), Data()) }))
        let origin = try XCTUnwrap(URL(string: "sftp://one@fixture.invalid:22/%C3%9C"))
        for other in ["sftp://one@fixture.invalid:23/%C3%9C", "sftp://two@fixture.invalid:22/%C3%9C",
                      "sftp://one@fixture.invalid:22/U%CC%88"] {
            let otherURL = try XCTUnwrap(URL(string: other))
            XCTAssertFalse(RemoteLocation.sameDirectory(origin, otherURL))
            app.right.navigate(to: otherURL)
            try await waitUntil(seconds: 2) { app.right.hasCurrentListing && !app.right.isLoading }
            let generation = app.right.loadGeneration
            app.refreshAfterNetworkDelete(in: origin, panel: app.left, tab: app.left.activeTabID, removing: [])
            XCTAssertEqual(app.right.loadGeneration, generation)
        }
    }

    func test_PartialDelete_LeavesCursorAndMarksOnTheSurvivingRequestedItem() async throws {
        actor Listing {
            var names = ["a", "b", "c"]
            func removeOnlyA() { names = ["b", "c"] }
            func changeAgain() { names = ["aa", "c"] }
            func rows() -> Data { Data(names.map { "f\tf\t1\t1.0\t\($0)\0" }.joined().utf8) }
        }
        let listing = Listing(), origin = try XCTUnwrap(URL(string: "sftp://fixture.invalid/test"))
        let app = app(remote: RemoteFileService(commandRunner: { _, _ in (0, await listing.rows(), Data()) }))
        app.left.navigate(to: origin)
        try await waitUntil(seconds: 2) { app.left.hasCurrentListing && app.left.items.count == 4 }
        let removed = try XCTUnwrap(app.left.items.first { $0.name == "a" }?.id)
        let survivor = try XCTUnwrap(app.left.items.first { $0.name == "b" }?.id)
        app.left.setCursor(survivor)
        app.left.setSelection([removed, survivor])
        await listing.removeOnlyA()
        app.refreshAfterNetworkDelete(in: origin, panel: app.left, tab: app.left.activeTabID, removing: [removed, survivor])
        try await waitUntil(seconds: 2) { app.left.hasCurrentListing && app.left.items.count == 3 }
        XCTAssertEqual(app.left.cursorID, survivor)
        XCTAssertEqual(app.left.selection, [survivor])
        await listing.changeAgain()
        app.left.reload()
        try await waitUntil(seconds: 2) { app.left.hasCurrentListing }
        XCTAssertEqual(app.left.cursorItem?.name, "aa", "the previous fallback must not fire on a later independent reload")
    }

    func test_RequestCursor_PicksExactRemoteNameFromTwoEquivalentSpellings() async throws {
        let rows = Data("f\tf\t1\t1.0\tU\u{0308}\0f\tf\t1\t1.0\t\u{00DC}\0".utf8)
        let app = app(remote: RemoteFileService(commandRunner: { _, _ in (0, rows, Data()) }))
        app.left.navigate(to: try XCTUnwrap(URL(string: "sftp://fixture.invalid/test")))
        try await waitUntil(seconds: 2) { app.left.hasCurrentListing && app.left.items.count == 3 }
        let pair = app.left.items.filter { !$0.isParentEntry }
        XCTAssertEqual(pair.count, 2)
        let desired = try XCTUnwrap(pair.last)
        app.left.reload(focusURL: desired.url)
        try await waitUntil(seconds: 2) { app.left.hasCurrentListing }
        XCTAssertEqual(app.left.cursorID, desired.id)
    }

    func test_RequestCursor_AcceptsEquivalentURLSpellingsForTheSameRemoteFolderName() async throws {
        let name = "dir@; % #", rows = Data("d\td\t0\t1.0\talpha\0d\td\t0\t1.0\t\(name)\0".utf8)
        let app = app(remote: RemoteFileService(commandRunner: { _, _ in (0, rows, Data()) }))
        let host = RemoteEndpoint(hostname: "fixture.invalid", user: nil, port: nil)
        app.left.navigate(to: try XCTUnwrap(RemoteLocation.url(host: host, path: "/test")))
        try await waitUntil(seconds: 2) { app.left.hasCurrentListing && app.left.items.count == 3 }
        let alpha = try XCTUnwrap(app.left.items.first { $0.name == "alpha" }?.id)
        let wanted = try XCTUnwrap(app.left.items.first { $0.name == name }?.id)
        for url in [try XCTUnwrap(RemoteLocation.url(host: host, path: "/test/" + name)),
                    try XCTUnwrap(URL(string: "sftp://fixture.invalid/test/%64ir%40%3B%20%25%20%23/"))] {
            app.left.setCursor(alpha)
            app.left.reload(focusURL: url)
            try await waitUntil(seconds: 2) { app.left.hasCurrentListing }
            XCTAssertEqual(app.left.cursorID, wanted)
        }
    }
}
