import XCTest
@testable import SudoCommander

/// Where the cursor lands after items are moved away or removed
/// (`PanelViewModel.focusTarget(in:afterRemoving:)`) and after going up a level
/// (`ascendingChildCursorURL`). Also the "Open with" submenu: one entry per app.
final class FocusTargetTests: XCTestCase {

    // MARK: - "Open with": one entry per app, not per on-disk copy

    /// Builds a minimal app bundle whose Info.plist carries `bundleID`.
    private func makeAppBundle(at url: URL, bundleID: String) throws {
        let contents = url.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundlePackageType": "APPL"]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
    }

    /// Regression: LaunchServices reports every copy of an app on disk (installed
    /// plus build products), so the submenu listed the same app several times.
    func test_PreferredAppCopies_CollapsesSameBundleID() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("apps-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let installed = root.appendingPathComponent("Viewer.app")
        let buildCopy = root.appendingPathComponent("dist/release/Viewer.app")
        let other = root.appendingPathComponent("Editor.app")
        try makeAppBundle(at: installed, bundleID: "com.example.viewer")
        try makeAppBundle(at: buildCopy, bundleID: "com.example.viewer")
        try makeAppBundle(at: other, bundleID: "com.example.editor")

        let result = NativeFileTableView.preferredAppCopies(
            from: [buildCopy, installed, other], defaultApp: nil)

        XCTAssertEqual(result.count, 2, "the same bundle ID may yield only ONE entry")
        XCTAssertTrue(result.contains(installed), "Shorter path wins over the build copy")
        XCTAssertFalse(result.contains(buildCopy))
        XCTAssertTrue(result.contains(other), "an unrelated app must be kept")
    }

    func test_PreferredAppCopies_PrefersDefaultAppCopy() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("apps-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let shortPath = root.appendingPathComponent("A.app")
        let deepDefault = root.appendingPathComponent("deep/nested/B.app")
        try makeAppBundle(at: shortPath, bundleID: "com.example.dup")
        try makeAppBundle(at: deepDefault, bundleID: "com.example.dup")

        // The default app wins even though its path is longer — clicking the
        // entry must launch the copy the system actually associates.
        let result = NativeFileTableView.preferredAppCopies(
            from: [shortPath, deepDefault], defaultApp: deepDefault.standardizedFileURL)
        XCTAssertEqual(result, [deepDefault])
    }

    func test_PreferredAppCopies_KeepsBundlesWithoutIdentifier() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("apps-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // No Info.plist → no identifier; such entries must not collapse into one.
        let a = root.appendingPathComponent("One.app")
        let b = root.appendingPathComponent("Two.app")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)

        let result = NativeFileTableView.preferredAppCopies(from: [a, b], defaultApp: nil)
        XCTAssertEqual(result.count, 2)
    }

    // MARK: - focusTarget (cursor after removing items)

    private func item(_ name: String, parent: Bool = false) -> FileItem {
        FileItem(
            id: "/tmp/\(name)",
            url: URL(fileURLWithPath: "/tmp/\(name)"),
            name: name,
            displayName: name,
            kind: parent ? .parent : .regularFile,
            size: 1,
            modificationDate: nil,
            typeDescription: "",
            isHidden: false,
            isDirectoryLike: parent
        )
    }

    func test_RemoveMiddle_FocusesItemBelow() {
        let items = [item("..", parent: true), item("a"), item("b"), item("c"), item("d")]
        let target = PanelViewModel.focusTarget(in: items, afterRemoving: [item("b").id])
        XCTAssertEqual(target?.lastPathComponent, "c")
    }

    func test_RemoveLast_FocusesItemAbove() {
        let items = [item("..", parent: true), item("a"), item("b"), item("c"), item("d")]
        let target = PanelViewModel.focusTarget(in: items, afterRemoving: [item("d").id])
        XCTAssertEqual(target?.lastPathComponent, "c")
    }

    func test_RemoveFirst_FocusesItemBelow_NotParent() {
        let items = [item("..", parent: true), item("a"), item("b"), item("c")]
        let target = PanelViewModel.focusTarget(in: items, afterRemoving: [item("a").id])
        XCTAssertEqual(target?.lastPathComponent, "b")
    }

    func test_RemoveContiguousRange_FocusesBelowLast() {
        let items = [item("..", parent: true), item("a"), item("b"), item("c"), item("d")]
        let target = PanelViewModel.focusTarget(in: items, afterRemoving: [item("b").id, item("c").id])
        XCTAssertEqual(target?.lastPathComponent, "d")
    }

    func test_RemoveLastTwo_FocusesAbove() {
        let items = [item("..", parent: true), item("a"), item("b"), item("c"), item("d")]
        let target = PanelViewModel.focusTarget(in: items, afterRemoving: [item("c").id, item("d").id])
        XCTAssertEqual(target?.lastPathComponent, "b")
    }

    /// When only ".." remains, the result is nil; the caller falls back to its default.
    func test_RemoveAll_ReturnsNil() {
        let items = [item("..", parent: true), item("a"), item("b")]
        let target = PanelViewModel.focusTarget(in: items, afterRemoving: [item("a").id, item("b").id])
        XCTAssertNil(target)
    }

    func test_EmptyRemoved_ReturnsNil() {
        let items = [item("..", parent: true), item("a")]
        XCTAssertNil(PanelViewModel.focusTarget(in: items, afterRemoving: []))
    }

    func test_RemoveScattered_FocusesBelowLastRemoved() {
        let items = [item("..", parent: true), item("a"), item("b"), item("c"), item("d"), item("e")]
        let target = PanelViewModel.focusTarget(in: items, afterRemoving: [item("b").id, item("d").id])
        XCTAssertEqual(target?.lastPathComponent, "e")
    }

    // MARK: - ascendingChildCursorURL (cursor when navigating up)

    func test_Ascending_Local_FocusesChildComingFrom() {
        let source = URL(fileURLWithPath: "/Users/x/a/b/c")
        let dest = URL(fileURLWithPath: "/Users/x/a")
        let child = PanelViewModel.ascendingChildCursorURL(from: source, to: dest)
        XCTAssertEqual(child?.standardizedFileURL.path, "/Users/x/a/b",
                       "Ascending from c → cursor lands on b (the child on the way back)")
    }

    func test_Ascending_RemoteSFTP_FocusesChild() {
        let source = URL(string: "sftp://myserver/home/user/info")!
        let dest = URL(string: "sftp://myserver/home/user")!
        let child = PanelViewModel.ascendingChildCursorURL(from: source, to: dest)
        XCTAssertEqual(child?.standardizedFileURL.path, "/home/user/info",
                       "sftp: going up from info → cursor stays on info")
        // Must match the item URL, the way applyCurrentItems compares (.path).
        let itemURL = URL(string: "sftp://myserver/home/user/info")!
        XCTAssertEqual(child?.standardizedFileURL.path, itemURL.standardizedFileURL.path)
    }

    func test_Ascending_DescendingOrSideways_ReturnsNil() {
        // Navigating in (destination below source): no child focus → nil.
        XCTAssertNil(PanelViewModel.ascendingChildCursorURL(
            from: URL(fileURLWithPath: "/a"),
            to: URL(fileURLWithPath: "/a/b")))
        // Sideways (no ancestor relationship): nil.
        XCTAssertNil(PanelViewModel.ascendingChildCursorURL(
            from: URL(fileURLWithPath: "/a/b"),
            to: URL(fileURLWithPath: "/a/c")))
        // Same location: nil.
        XCTAssertNil(PanelViewModel.ascendingChildCursorURL(
            from: URL(fileURLWithPath: "/a/b"),
            to: URL(fileURLWithPath: "/a/b")))
    }

    func test_Ascending_MultipleLevelsUp_FocusesImmediateChild() {
        let source = URL(string: "sftp://h/home/user/info/deep/x")!
        let dest = URL(string: "sftp://h/home/user")!
        let child = PanelViewModel.ascendingChildCursorURL(from: source, to: dest)
        XCTAssertEqual(child?.standardizedFileURL.path, "/home/user/info",
                       "several levels up → direct child folder of the destination")
    }

    func test_Ascending_ToRoot_FocusesTopComponent() {
        let child = PanelViewModel.ascendingChildCursorURL(
            from: URL(fileURLWithPath: "/home/user"),
            to: URL(fileURLWithPath: "/"))
        XCTAssertEqual(child?.standardizedFileURL.path, "/home")
    }
}
