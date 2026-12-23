import AppKit
import SwiftUI

/// Text colors tuned for WCAG AA contrast (at least 4.5 : 1 for small text) in light and dark mode.
///
/// The system colors fall short on tinted backgrounds in light mode, measured on rendered windows:
/// accent text on the accent-tinted "Subfolders" button reaches 2.5 : 1,
/// secondary captions on tinted panel bars 3.8 : 1.
enum Theme {
    /// Accent-colored text on an accent-tinted background: the user's accent
    /// darkened in light mode, lightened in dark mode.
    static let accentText = NSColor(name: nil) { appearance in
        var color = NSColor.controlAccentColor
        appearance.performAsCurrentDrawingAppearance {
            let base = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? .systemBlue
            color = isDark(appearance)
                ? base.blended(withFraction: 0.55, of: .white) ?? base
                : base.blended(withFraction: 0.45, of: .black) ?? base
        }
        return color
    }

    /// Captions and secondary info (path, free space, hints).
    ///
    /// Dark mode keeps the system secondary label color. Light mode uses a darker gray:
    /// the system color (about 3.9 : 1 on white) falls below AA on tinted bars.
    static let infoText = NSColor(name: nil) { appearance in
        isDark(appearance) ? .secondaryLabelColor : NSColor(white: 0.36, alpha: 1)
    }

    /// Text color of the low-free-space warning.
    static let warningText = NSColor(name: nil) { appearance in
        isDark(appearance)
            ? NSColor(red: 1.0, green: 0.62, blue: 0.25, alpha: 1)
            : NSColor(red: 0.62, green: 0.30, blue: 0.0, alpha: 1)
    }

    static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }
}

extension Color {
    static let themeAccentText = Color(nsColor: Theme.accentText)
    static let themeInfoText = Color(nsColor: Theme.infoText)
    static let themeWarningText = Color(nsColor: Theme.warningText)
}
