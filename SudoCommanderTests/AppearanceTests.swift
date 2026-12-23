import XCTest
import AppKit
@testable import SudoCommander

/// Light/dark switch and contrast-tuned text colors.
@MainActor
final class AppearanceTests: XCTestCase {

    private func defaults() -> UserDefaults {
        let suite = "AppearanceTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return UserDefaults(suiteName: suite)!
    }

    override func tearDown() async throws {
        NSApplication.shared.appearance = nil   // back to the system appearance
    }

    func test_Appearance_DefaultsToSystem_PersistsAndApplies() {
        let store = defaults()
        let manager = AppearanceManager(defaults: store)
        XCTAssertEqual(manager.current, .system)

        manager.setAppearance(.light)
        XCTAssertEqual(NSApplication.shared.appearance?.name, .aqua)
        XCTAssertEqual(AppearanceManager(defaults: store).current, .light, "choice survives a relaunch")

        manager.setAppearance(.dark)
        XCTAssertEqual(NSApplication.shared.appearance?.name, .darkAqua)

        manager.setAppearance(.system)
        XCTAssertNil(NSApplication.shared.appearance, "system = inherit macOS setting")
    }

    // MARK: - WCAG contrast

    private func resolved(_ color: NSColor, _ name: NSAppearance.Name) -> NSColor {
        var out = color
        NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
            out = color.usingColorSpace(.sRGB) ?? color
        }
        return out
    }

    private func luminance(_ color: NSColor) -> Double {
        func channel(_ value: CGFloat) -> Double {
            let linear = Double(value)
            return linear <= 0.03928 ? linear / 12.92 : pow((linear + 0.055) / 1.055, 2.4)
        }
        let srgb = color.usingColorSpace(.sRGB)!
        return 0.2126 * channel(srgb.redComponent) + 0.7152 * channel(srgb.greenComponent)
            + 0.0722 * channel(srgb.blueComponent)
    }

    private func contrast(_ first: NSColor, _ second: NSColor) -> Double {
        let (lumA, lumB) = (luminance(first), luminance(second))
        return (max(lumA, lumB) + 0.05) / (min(lumA, lumB) + 0.05)
    }

    private func rgb(_ red: Int, _ green: Int, _ blue: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
    }

    /// Backgrounds measured on rendered windows with the default blue accent.
    /// Light: white list, tinted panel bar, neutral gray. Dark: list, tinted bar, neutral gray.
    func test_ThemeTextColors_MeetWCAG_AA_InBothModes() {
        let lightBackgrounds = [rgb(255, 255, 255), rgb(215, 229, 254), rgb(228, 228, 228)]
        let darkBackgrounds = [rgb(30, 30, 30), rgb(35, 49, 74), rgb(55, 55, 55)]
        for background in lightBackgrounds {
            XCTAssertGreaterThanOrEqual(contrast(resolved(Theme.infoText, .aqua), background), 4.5)
            XCTAssertGreaterThanOrEqual(contrast(resolved(Theme.warningText, .aqua), background), 4.5)
        }
        for background in darkBackgrounds {
            XCTAssertGreaterThanOrEqual(contrast(resolved(Theme.infoText, .darkAqua), background), 4.5)
            XCTAssertGreaterThanOrEqual(contrast(resolved(Theme.warningText, .darkAqua), background), 4.5)
        }
        // Accent text on the accent-tinted button. `Theme.accentText` follows the system
        // accent color, so these values hold for the default blue accent only.
        XCTAssertGreaterThanOrEqual(contrast(resolved(Theme.accentText, .aqua), rgb(179, 202, 244)), 4.5)
        XCTAssertGreaterThanOrEqual(contrast(resolved(Theme.accentText, .darkAqua), rgb(45, 70, 111)), 4.5)
    }
}
