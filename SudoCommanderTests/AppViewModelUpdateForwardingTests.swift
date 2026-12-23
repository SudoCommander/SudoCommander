import XCTest
import Combine
@testable import SudoCommander

/// Regression: SwiftUI does not observe the nested `updateChecker`. AppViewModel
/// must forward its `objectWillChange`; otherwise the update banner never
/// appears (details in `AppViewModel.init`).
@MainActor
final class AppViewModelUpdateForwardingTests: XCTestCase {

    func test_UpdateCheckerChange_ForwardsToAppViewModelObjectWillChange() {
        let app = AppViewModel()
        var cancellables = Set<AnyCancellable>()
        var forwarded = false
        app.objectWillChange
            .sink { forwarded = true }
            .store(in: &cancellables)

        // Simulates the asynchronous arrival of an update after the
        // startup network call.
        app.updateChecker.availableUpdate = UpdateChecker.AvailableUpdate(
            version: "9.9.9",
            releaseURL: URL(string: "https://github.com/x/y/releases/download/v9.9.9/SudoCommander.dmg")!
        )

        XCTAssertTrue(
            forwarded,
            "AppViewModel must forward its updateChecker's objectWillChange, "
            + "otherwise the update banner never appears."
        )
    }
}
