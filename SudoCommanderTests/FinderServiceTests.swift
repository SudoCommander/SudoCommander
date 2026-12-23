import XCTest
@testable import SudoCommander

/// The Finder service title in Info.plist, its German translation and the key
/// the app writes into the `pbs` service status must agree. Regression: the
/// title used to be German-only, so English users saw a German Finder menu.
final class FinderServiceTests: XCTestCase {

    private var serviceEntry: [String: Any]? {
        (Bundle.main.infoDictionary?["NSServices"] as? [[String: Any]])?.first
    }

    func test_InfoPlistTitle_IsEnglishAndMatchesTheCode() throws {
        let menuItem = try XCTUnwrap(serviceEntry?["NSMenuItem"] as? [String: String])
        XCTAssertEqual(menuItem["default"], AppDelegate.finderServiceTitle)
        XCTAssertEqual(AppDelegate.finderServiceTitle, "Show in SudoCommander")
    }

    func test_StatusKey_CombinesBundleIDTitleAndMessage() throws {
        let message = try XCTUnwrap(serviceEntry?["NSMessage"] as? String)
        XCTAssertEqual(AppDelegate.finderServiceStatusKey(bundleID: "io.github.sudocommander.SudoCommander"),
                       "io.github.sudocommander.SudoCommander - Show in SudoCommander - \(message)")
    }

    func test_GermanTranslation_IsBundled() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "ServicesMenu", withExtension: "strings",
                                                subdirectory: nil, localization: "de"))
        let table = try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String])
        XCTAssertEqual(table[AppDelegate.finderServiceTitle], "In SudoCommander anzeigen")
    }

    func test_BundleIdentifier_IsProjectBased() {
        XCTAssertEqual(Bundle.main.bundleIdentifier, "io.github.sudocommander.SudoCommander")
    }
}
