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

    func test_WindowTitleAndAboutPanel_ShowTheReleaseStage() throws {
        let expected = "\(bundleVersion) \(AppViewModel.releaseStage)"
        XCTAssertEqual(AppViewModel.displayVersion, expected)
        XCTAssertEqual(AppViewModel.aboutPanelOptions[.applicationVersion] as? String, expected)

        let root = FileManager.default.temporaryDirectory
        let suite = "VersionDisplayTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let persistence = PanelTabsPersistence(defaults: defaults)
        let app = AppViewModel(
            testingLeft: PanelViewModel(side: .left, fallbackURL: root, showHidden: false, persistence: persistence),
            right: PanelViewModel(side: .right, fallbackURL: root, showHidden: false, persistence: persistence))
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        XCTAssertFalse(build.isEmpty)
        XCTAssertEqual(app.versionLabel, "v\(expected) (\(build))")
    }

    /// Beta builds that share a version are told apart by the build number in
    /// the window title; a final release shows the plain version.
    func test_VersionLabel_ShowsTheBuildNumberOnlyWithAStage() {
        XCTAssertEqual(AppViewModel.versionLabel(displayVersion: "0.8.6 beta", build: "57", stage: "beta"), "v0.8.6 beta (57)")
        XCTAssertEqual(AppViewModel.versionLabel(displayVersion: "1.0.0", build: "60", stage: ""), "v1.0.0")
        XCTAssertEqual(AppViewModel.versionLabel(displayVersion: "0.9.0 beta", build: "", stage: "beta"), "v0.9.0 beta")
    }

    /// The update check compares tag and bundle version numerically; a stage
    /// suffix belongs in the display only (METHODOLOGY.md §9).
    func test_BundleVersion_StaysNumeric() {
        XCTAssertNotNil(bundleVersion.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression),
                        "CFBundleShortVersionString must stay numeric, got '\(bundleVersion)'")
    }
}
