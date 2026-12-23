import XCTest
@testable import SudoCommander

/// Regression: the `claude://code/new?folder=<path>` deep link must escape `&`,
/// `=` and `+` in the path. `.urlQueryAllowed` alone keeps them, which breaks the
/// query for paths like "/R&D/…".
final class ClaudeDeepLinkTests: XCTestCase {

    func test_PlainPath_RoundTrips() {
        let url = AppViewModel.claudeCodeDeepLink(forFolderPath: "/Users/me/Project")
        XCTAssertEqual(url?.scheme, "claude")
        let comps = URLComponents(url: url!, resolvingAgainstBaseURL: false)!
        XCTAssertEqual(comps.queryItems?.first { $0.name == "folder" }?.value, "/Users/me/Project")
    }

    func test_AmpersandEqualsPlus_AreEncoded_SingleQueryParam() {
        // Path with all three critical characters.
        let path = "/Users/me/R&D/Q=A+B"
        let url = AppViewModel.claudeCodeDeepLink(forFolderPath: path)!
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let items = comps.queryItems ?? []
        // Exactly one query item "folder" holds the whole path. An unescaped `&`
        // would split it into several parameters.
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.name, "folder")
        XCTAssertEqual(items.first?.value, path)
        // In the raw query string, all three characters are percent-encoded.
        let rawQuery = url.absoluteString.components(separatedBy: "folder=").last ?? ""
        XCTAssertFalse(rawQuery.contains("&"), "& must be escaped")
        XCTAssertTrue(rawQuery.contains("%26"), "& → %26")
        XCTAssertTrue(rawQuery.contains("%3D"), "= → %3D")
        XCTAssertTrue(rawQuery.contains("%2B"), "+ → %2B")
    }
}

/// Tests of the dynamic dev-tool catalog ("Open in …" context menu).
final class DevToolCatalogTests: XCTestCase {

    /// The "Open in …" tools are peers, so the submenu lists them alphabetically
    /// (case-insensitive), independent of the catalog order.
    func test_MenuOrder_IsAlphabeticalByTitle() {
        let titles = DevToolCatalog.menuOrder(DevToolCatalog.all).map(\.title)
        XCTAssertEqual(titles, titles.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending })
        XCTAssertEqual(Set(titles), Set(DevToolCatalog.all.map(\.title)), "sorting keeps every tool")
        XCTAssertNotEqual(DevToolCatalog.all.map(\.title), titles, "the catalog itself is not alphabetical")
    }

    func test_ToolIDs_AreUnique() {
        let ids = DevToolCatalog.all.map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count, "Tool IDs must be unique (defaults hiding + menu dispatch)")
    }

    func test_BundleIDs_AreUnique_AndNonEmpty() {
        let bundleIDs = DevToolCatalog.all.map(\.bundleID)
        XCTAssertEqual(bundleIDs.count, Set(bundleIDs).count)
        XCTAssertFalse(bundleIDs.contains(where: \.isEmpty))
    }

    func test_ClaudeEntry_UsesDeepLink() throws {
        let claude = try XCTUnwrap(DevToolCatalog.all.first { $0.id == "claude" })
        guard case .urlScheme(let makeURL) = claude.launch else {
            return XCTFail("Claude must launch via a deep link")
        }
        let url = try XCTUnwrap(makeURL("/tmp/project"))
        XCTAssertEqual(url.scheme, "claude")
    }

    func test_DisabledDefaults_HideTool() {
        let key = DevToolCatalog.disabledKey
        let previous = UserDefaults.standard.stringArray(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        // Hide all catalog IDs → installed() must be empty,
        // regardless of what is installed on this machine.
        UserDefaults.standard.set(DevToolCatalog.all.map(\.id), forKey: key)
        XCTAssertTrue(DevToolCatalog.installed().isEmpty)
    }
}
