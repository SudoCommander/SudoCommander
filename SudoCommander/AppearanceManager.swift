import AppKit
import SwiftUI

/// Light/dark appearance of the app.
///
/// `system` follows macOS and is the default; `light` and `dark` override it for this app only.
/// A change applies immediately, without a relaunch.
enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .system: return "Use System Setting"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    /// The appearance to set on `NSApplication`; `nil` inherits the system appearance.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// Stores the user's appearance choice and applies it to the whole app.
@MainActor
final class AppearanceManager: ObservableObject {
    static let shared = AppearanceManager()
    /// UserDefaults key of the appearance choice.
    static let choiceKey = "SudoCommander.Appearance"

    @Published private(set) var current: AppAppearance
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        current = AppAppearance(rawValue: defaults.string(forKey: Self.choiceKey) ?? "") ?? .system
    }

    /// Applies the stored choice; called once the application object exists.
    func applyAtLaunch() {
        NSApplication.shared.appearance = current.nsAppearance
    }

    /// Persists `appearance` and applies it immediately.
    func setAppearance(_ appearance: AppAppearance) {
        current = appearance
        defaults.set(appearance.rawValue, forKey: Self.choiceKey)
        NSApplication.shared.appearance = appearance.nsAppearance
    }
}
