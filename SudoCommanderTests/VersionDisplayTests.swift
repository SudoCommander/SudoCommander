import XCTest
import AppKit
@testable import SudoCommander

/// The version is shown with its release stage ("0.8.0 beta") in the window
/// title and the About panel, while the bundle version stays numeric for the
/// update check.
@MainActor
final class VersionDisplayTests: XCTestCase {

    private var bundleVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    func test_DisplayVersion_AppendsTheStageOnlyWhenSet() {
        XCTAssertEqual(AppViewModel.displayVersion("0.8.0", stage: "beta"), "0.8.0 beta")
        XCTAssertEqual(AppViewModel.displayVersion("1.0.0", stage: ""), "1.0.0")
    }

    func test_WindowTitle_ShowsOnlyTheMarketingVersionAndStage() throws {
        let root = FileManager.default.temporaryDirectory
        let suite = "VersionDisplayTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let persistence = PanelTabsPersistence(defaults: defaults)
        let app = AppViewModel(
            testingLeft: PanelViewModel(side: .left, fallbackURL: root, showHidden: false, persistence: persistence),
            right: PanelViewModel(side: .right, fallbackURL: root, showHidden: false, persistence: persistence))
        XCTAssertEqual(app.versionLabel, "v\(AppViewModel.displayVersion)")
    }

    func test_AboutPanel_SuppressesAppKitsAutomaticBuildNumber() {
        let expected = [bundleVersion, AppViewModel.releaseStage].filter { !$0.isEmpty }.joined(separator: " ")
        XCTAssertEqual(AppViewModel.displayVersion, expected)
        XCTAssertEqual(AppViewModel.aboutPanelOptions[.applicationVersion] as? String, expected)
        XCTAssertEqual(AppViewModel.aboutPanelOptions[.version] as? String, "")
    }

    /// The update check compares tag and bundle version numerically; a stage
    /// suffix belongs in the display only (METHODOLOGY.md §9).
    func test_BundleVersion_StaysNumeric() {
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        XCTAssertNotNil(build.range(of: #"^[1-9]\d*$"#, options: .regularExpression))
        XCTAssertNotNil(bundleVersion.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression),
                        "CFBundleShortVersionString must stay numeric, got '\(bundleVersion)'")
    }
}
