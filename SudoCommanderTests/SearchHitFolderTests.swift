import XCTest
@testable import SudoCommander

/// The title-bar path follows the selected recursive search hit. It shows the
/// folder that "Show in Enclosing Folder" would open, before the user switches
/// there.
@MainActor
final class SearchHitFolderTests: XCTestCase {

    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SearchHitFolder-\(UUID().uuidString)")
        let deeper = root.appendingPathComponent("sub/deeper")
        try FileManager.default.createDirectory(at: deeper, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: deeper.appendingPathComponent("deep.msg").path, contents: Data())
        FileManager.default.createFile(atPath: root.appendingPathComponent("top.msg").path, contents: Data())
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func item(_ path: String, hit: Bool) -> FileItem {
        let url = URL(fileURLWithPath: path)
        return FileItem(id: path, url: url, name: url.lastPathComponent, displayName: url.lastPathComponent,
                        kind: .regularFile, size: 1, modificationDate: nil, typeDescription: "",
                        isHidden: false, isDirectoryLike: false, isRecursiveSearchResult: hit)
    }

    private func names(_ panel: PanelViewModel) -> Set<String> {
        Set(panel.items.filter { !$0.isParentEntry }.map(\.name))
    }

    /// Compares folders independent of the /var → /private/var symlink of the temp directory.
    private func resolvedPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<600 where !condition() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), "Condition not reached in time")
    }

    func test_DisplayedFolder_SingleHit_IsTheHitsFolder() {
        let current = URL(fileURLWithPath: "/root")
        let hit = item("/root/a/b/x.msg", hit: true)
        XCTAssertEqual(PanelViewModel.displayedFolder(currentURL: current, targets: [hit]).path, "/root/a/b")
    }

    func test_DisplayedFolder_WithoutSingleHit_IsThePanelFolder() {
        let current = URL(fileURLWithPath: "/root")
        let plain = item("/root/x.msg", hit: false)
        let hitA = item("/root/a/x.msg", hit: true)
        let hitB = item("/root/b/y.msg", hit: true)
        XCTAssertEqual(PanelViewModel.displayedFolder(currentURL: current, targets: []), current,
                       "no target, e.g. cursor on '..'")
        XCTAssertEqual(PanelViewModel.displayedFolder(currentURL: current, targets: [plain]), current,
                       "flat listing")
        XCTAssertEqual(PanelViewModel.displayedFolder(currentURL: current, targets: [hitA, hitB]), current,
                       "several marks: Show in Enclosing Folder refuses, so the path stays")
    }

    func test_TitleBarPath_FollowsSelectedSearchHit() async throws {
        let suite = "SearchHitFolder-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let persistence = PanelTabsPersistence(defaults: defaults)
        let left = PanelViewModel(side: .left, fallbackURL: root, showHidden: false, persistence: persistence)
        let right = PanelViewModel(side: .right, fallbackURL: root, showHidden: false, persistence: persistence)
        let app = AppViewModel(testingLeft: left, right: right)
        app.activate(.left)
        left.setSearchIncludesSubfolders(true)
        left.reload()
        try await waitUntil { !left.isLoading && self.names(left).contains("top.msg") }
        XCTAssertEqual(resolvedPath(app.activePanelURL), resolvedPath(root))

        left.searchQuery = ".msg"
        try await waitUntil { !left.isSearchingRecursively && self.names(left) == ["deep.msg", "top.msg"] }
        let deep = try XCTUnwrap(left.items.first { $0.name == "deep.msg" })
        let top = try XCTUnwrap(left.items.first { $0.name == "top.msg" })
        let deeper = resolvedPath(root.appendingPathComponent("sub/deeper"))

        left.setCursor(deep.id)
        XCTAssertEqual(resolvedPath(app.activePanelURL), deeper, "cursor on a hit: the hit's folder")

        left.setCursor(top.id)
        XCTAssertEqual(resolvedPath(app.activePanelURL), resolvedPath(root))

        left.setSelection([deep.id])
        XCTAssertEqual(resolvedPath(app.activePanelURL), deeper, "a single mark wins, as in Show in Enclosing Folder")

        left.clearSearch()
        XCTAssertEqual(app.activePanelURL, left.currentURL, "without a search the panel folder again")
    }
}
