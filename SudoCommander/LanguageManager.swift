import Foundation
import AppKit

/// Supported UI languages.
///
/// English is the default, also on non-English systems; German is the alternative.
enum AppLanguage: String, CaseIterable, Identifiable {
    case english = "en"
    case german = "de"

    var id: String { rawValue }

    /// Native display name for the language menu (each in its own language).
    var displayName: String {
        switch self {
        case .english: return "English"
        case .german: return "Deutsch"
        }
    }
}

/// Runtime UI-language override with English as the default.
///
/// macOS apps normally follow the system language. SudoCommander instead
/// defaults to **English regardless of the system language** and lets the
/// user switch to German. Switching is **restart-based**: the choice is
/// persisted, `AppleLanguages` is overridden, and the app relaunches so the
/// whole UI (including the menu bar built at launch) renders consistently in
/// the new language — no half-translated live views.
@MainActor
final class LanguageManager: ObservableObject {
    static let shared = LanguageManager()

    /// UserDefaults key of the app's own language choice, independent of `AppleLanguages`.
    private static let choiceKey = "SudoCommander.AppLanguage"
    /// The standard key macOS reads to pick an app's localization.
    private static let appleLanguagesKey = "AppleLanguages"

    @Published private(set) var current: AppLanguage
    /// Controls only the distinct, initially hidden instance created by this request.
    struct Replacement {
        let reveal: @MainActor () -> Bool
        let dismiss: @MainActor () -> Bool
    }
    enum SwitchResult {
        case unchanged, cancelled, blocked, failed, spareOpen, launched

        var note: String? {
            switch self {
            case .blocked: return String(localized: "Language unchanged. Finish the current action before restarting.")
            case .failed: return String(localized: "Could not restart. The language is unchanged; you can try again.")
            case .spareOpen: return String(localized: "Language unchanged. A second instance could not be closed; the original stays open.")
            default: return nil
            }
        }
    }
    @Published private(set) var isSwitching = false
    private static let restartOption = "--sudocommander-relaunch-language="
    private let defaults: UserDefaults
    private let confirm: @MainActor (AppLanguage) async -> Bool
    private let launch: @MainActor (AppLanguage) async -> Replacement?
    private let terminate: @MainActor () -> Void

    private convenience init() {
        self.init(defaults: .standard, arguments: ProcessInfo.processInfo.arguments, confirm: Self.confirmRestart, launch: Self.launchReplacement,
                  terminate: { NSApp.terminate(nil) })
    }

    init(defaults: UserDefaults, arguments: [String] = [], confirm: @escaping @MainActor (AppLanguage) async -> Bool,
         launch: @escaping @MainActor (AppLanguage) async -> Replacement?, terminate: @escaping @MainActor () -> Void) {
        self.defaults = defaults
        self.confirm = confirm
        self.launch = launch
        self.terminate = terminate
        current = Self.launchOverride(in: arguments) ?? Self.storedLanguage(defaults)
    }

    private static func storedLanguage(_ defaults: UserDefaults) -> AppLanguage {
        let stored = defaults.string(forKey: choiceKey)
        return AppLanguage(rawValue: stored ?? "") ?? .english
    }

    /// Applies the persisted language override at launch.
    ///
    /// The `App` initializer calls it as early as possible, so all localized lookups use the chosen
    /// language, the menu bar included. Without a stored choice it applies English, overriding the
    /// system language.
    static func applyAtLaunch(defaults: UserDefaults = .standard, arguments: [String] = ProcessInfo.processInfo.arguments) {
        // The replacement already has a process-local AppleLanguages argument. Do not publish
        // it to normal preferences before LaunchServices acknowledges a successful start.
        guard launchOverride(in: arguments) == nil else { return }
        defaults.set([storedLanguage(defaults).rawValue], forKey: appleLanguagesKey)
    }

    /// LaunchServices passes the arguments before AppKit loads menu strings. The marker also
    /// lets the new manager show the same selection even if the old process is still awaiting its reply.
    static func restartArguments(for language: AppLanguage) -> [String] {
        ["-AppleLanguages", "(\(language.rawValue))", restartOption + language.rawValue]
    }

    private static func launchOverride(in arguments: [String]) -> AppLanguage? {
        AppLanguage.allCases.first { language in
            let requested = restartArguments(for: language)
            return arguments.indices.contains { index in arguments[index...].starts(with: requested) }
        }
    }

    /// Asks for confirmation, starts the replacement, and commits its language only after acknowledgement.
    ///
    /// The alert runs as an asynchronous sheet.
    /// Nothing changes if the language is the current one or the user cancels.
    @discardableResult
    func setLanguage(_ language: AppLanguage, permitted: @MainActor () -> Bool) async -> SwitchResult {
        guard !isSwitching, language != current else { return .unchanged }
        isSwitching = true
        defer { isSwitching = false }
        guard await confirm(language) else { return .cancelled }
        guard permitted() else { return .blocked }
        guard let replacement = await launch(language) else { return .failed }
        // LaunchServices may take time; the old instance may now be copying, or have an
        // unsaved editor open. Never terminate that instance or persist a half-completed switch.
        guard permitted() else { return replacement.dismiss() ? .blocked : .spareOpen }
        guard replacement.reveal() else { return replacement.dismiss() ? .failed : .spareOpen }
        defaults.set(language.rawValue, forKey: Self.choiceKey)
        defaults.set([language.rawValue], forKey: Self.appleLanguagesKey)
        current = language
        terminate()
        return .launched
    }

    private static func confirmRestart(_ language: AppLanguage) async -> Bool {
        // The switch relaunches the app. Say so first; otherwise the window
        // vanishes for a few seconds without explanation.
        let alert = NSAlert()
        alert.messageText = String(localized: "Switch the language and restart?")
        alert.informativeText = String(localized:
            "SudoCommander restarts to show the interface in \(language.displayName). Open viewers and unsaved edits are closed.")
        alert.addButton(withTitle: String(localized: "Restart"))
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        cancel.keyEquivalent = "\u{1b}"
        return await AppViewModel.presentSheetAlert(alert) == .alertFirstButtonReturn
    }

    /// Starts a distinct process already configured for the requested language.
    /// A positive LaunchServices reply is separate from a visual check of its menu.
    private static func launchReplacement(_ language: AppLanguage) async -> Replacement? {
        let bundleURL = URL(fileURLWithPath: Bundle.main.bundlePath)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        configuration.hides = true
        configuration.arguments = restartArguments(for: language)
        let started: NSRunningApplication? = await withCheckedContinuation { continuation in
            NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration) { app, error in
                continuation.resume(returning: error == nil ? app : nil)
            }
        }
        guard let started, started.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        return Replacement(reveal: {
            guard !started.isTerminated, !started.isHidden || started.unhide() else { return false }
            NSApp.yieldActivation(to: started)
            return started.activate(from: .current, options: [])
        }, dismiss: {
            if started.isTerminated || started.terminate() { return true }
            _ = started.unhide() // if a normal quit is refused, don't leave an invisible process
            return false
        })
    }
}
