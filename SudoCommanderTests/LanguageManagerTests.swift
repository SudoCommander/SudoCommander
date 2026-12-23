import XCTest
@testable import SudoCommander

/// Uses only a temporary defaults suite; never opens or terminates an actual application.
@MainActor
final class LanguageManagerTests: XCTestCase {
    private let choice = "SudoCommander.AppLanguage"
    // A -testLanguage argument overrides stringArray(forKey:) process-wide.
    // Test the persisted selection independently of that launch override.
    private let languages = "AppleLanguages"
    private var readyReplacement: LanguageManager.Replacement { .init(reveal: { true }, dismiss: { true }) }

    private func suite() throws -> (UserDefaults, String) {
        let name = "LanguageSwitch-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return (defaults, name)
    }

    func test_FailedLaunchLeavesExactPreferencesAndSameChoiceCanBeRetried() async throws {
        let (defaults, name) = try suite()
        defaults.set(["en", "fr"], forKey: languages)
        var tries = 0, exits = 0
        let manager = LanguageManager(defaults: defaults, confirm: { _ in true }, launch: { language in
            tries += 1
            XCTAssertEqual(language, .german)
            return tries == 2 ? self.readyReplacement : nil
        }, terminate: { exits += 1 })
        let failed = await manager.setLanguage(.german) { true }
        XCTAssertEqual(failed, .failed)
        XCTAssertEqual(manager.current, .english)
        XCTAssertNil(defaults.persistentDomain(forName: name)?[choice])
        XCTAssertEqual(defaults.persistentDomain(forName: name)?[languages] as? [String], ["en", "fr"])
        XCTAssertEqual(exits, 0)
        let retry = await manager.setLanguage(.german) { true }
        XCTAssertEqual(retry, .launched)
        XCTAssertEqual(tries, 2)
        XCTAssertEqual(exits, 1)
        XCTAssertEqual(defaults.string(forKey: choice), "de")
        XCTAssertEqual(defaults.persistentDomain(forName: name)?[languages] as? [String], ["de"])
    }

    func test_CancelAndBlockedRestartDoNotTouchEitherOwnedPreference() async throws {
        let (defaults, name) = try suite()
        var consent = false, calls = 0
        let manager = LanguageManager(defaults: defaults, confirm: { _ in consent },
                                      launch: { _ in calls += 1; return self.readyReplacement }, terminate: { XCTFail("must stay running") })
        let cancel = await manager.setLanguage(.german) { true }
        XCTAssertEqual(cancel, .cancelled)
        consent = true
        let blocked = await manager.setLanguage(.german) { false }
        XCTAssertEqual(blocked, .blocked)
        XCTAssertEqual(manager.current, .english)
        XCTAssertNil(defaults.persistentDomain(forName: name)?[choice])
        XCTAssertNil(defaults.persistentDomain(forName: name)?[languages])
        XCTAssertEqual(calls, 0)
    }

    func test_ReplacementKnowsItsLanguageBeforeParentCommits_WithoutChangingSharedSettings() async throws {
        let (defaults, name) = try suite()
        defaults.set("en", forKey: choice)
        defaults.set(["en", "fr"], forKey: languages)
        let parent = LanguageManager(defaults: defaults, confirm: { _ in true }, launch: { language in
            let arguments = ["SudoCommander"] + LanguageManager.restartArguments(for: language)
            XCTAssertEqual(Array(arguments[1...3]), ["-AppleLanguages", "(de)", "--sudocommander-relaunch-language=de"])
            LanguageManager.applyAtLaunch(defaults: defaults, arguments: arguments)
            let child = LanguageManager(defaults: defaults, arguments: arguments, confirm: { _ in false },
                                        launch: { _ in nil }, terminate: {})
            XCTAssertEqual(child.current, .german)
            XCTAssertEqual(defaults.persistentDomain(forName: name)?[self.choice] as? String, "en")
            XCTAssertEqual(defaults.persistentDomain(forName: name)?[self.languages] as? [String], ["en", "fr"])
            return self.readyReplacement
        }, terminate: {})
        let outcome = await parent.setLanguage(.german) { true }
        XCTAssertEqual(outcome, .launched)
        LanguageManager.applyAtLaunch(defaults: defaults, arguments: ["SudoCommander"])
        XCTAssertEqual(defaults.persistentDomain(forName: name)?[languages] as? [String], ["de"], "a later normal launch uses the acknowledged choice")
    }

    func test_NewWorkDuringLaunchKeepsOriginalProcessAndPreferencesUntouched() async throws {
        let (defaults, name) = try suite()
        var permitted = true, exits = 0, dismissals = 0
        let manager = LanguageManager(defaults: defaults, confirm: { _ in true }, launch: { _ in
            permitted = false  // a copy or a new sheet started before LaunchServices replied
            return .init(reveal: { XCTFail("must not bring the unused replacement forward"); return false },
                         dismiss: { dismissals += 1; return true })
        }, terminate: { exits += 1 })
        let outcome = await manager.setLanguage(.german) { permitted }
        XCTAssertEqual(outcome, .blocked)
        XCTAssertEqual(exits, 0)
        XCTAssertEqual(dismissals, 1)
        XCTAssertEqual(manager.current, .english)
        XCTAssertNil(defaults.persistentDomain(forName: name)?[choice])
        XCTAssertNil(defaults.persistentDomain(forName: name)?[languages])
    }

    func test_RevealFailureNeverTerminatesOriginalAndReportsAnUnclosedSpare() async throws {
        for canDismiss in [true, false] {
            let (defaults, name) = try suite()
            var dismissals = 0
            let manager = LanguageManager(defaults: defaults, confirm: { _ in true }, launch: { _ in
                .init(reveal: { false }, dismiss: { dismissals += 1; return canDismiss })
            }, terminate: { XCTFail("must not close the original") })
            let outcome = await manager.setLanguage(.german) { true }
            XCTAssertEqual(outcome, canDismiss ? .failed : .spareOpen)
            XCTAssertEqual(dismissals, 1)
            XCTAssertEqual(manager.current, .english)
            XCTAssertNil(defaults.persistentDomain(forName: name)?[choice])
            XCTAssertNil(defaults.persistentDomain(forName: name)?[languages])
        }
    }

    func test_OverlappingLanguageRequestsStartAtMostOneReplacement() async throws {
        let (defaults, _) = try suite()
        let started = expectation(description: "replacement start requested")
        var finish: CheckedContinuation<Bool, Never>?, calls = 0, exits = 0
        let manager = LanguageManager(defaults: defaults, confirm: { _ in true }, launch: { _ in
            calls += 1
            let success = await withCheckedContinuation { finish = $0; started.fulfill() }
            return success ? self.readyReplacement : nil
        }, terminate: { exits += 1 })
        let first = Task { await manager.setLanguage(.german) { true } }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(manager.isSwitching)
        let second = await manager.setLanguage(.german) { true }
        XCTAssertEqual(second, .unchanged)
        finish?.resume(returning: true)
        let result = await first.value
        XCTAssertEqual(result, .launched)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(exits, 1)
        XCTAssertFalse(manager.isSwitching)
    }
}
